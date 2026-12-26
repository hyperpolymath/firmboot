defmodule Firmboot.LiveEffectsTest do
  @moduledoc """
  Falsification tests for the prepare effect discipline.

  Against the pre-guardian protocol every survivor assertion here
  fails: `prepare` could spawn an unlinked process, cancel replied
  `:ok`, the worker's DOWN cleared retirement, a successor was
  admitted, and the spawned process was still alive and acting.
  Kill plus DOWN acknowledged one pid's death, not cessation of the
  computation it started.

  The contract these tests pin is cessation of the tracked process
  tree for a cooperative `prepare`, acknowledged by the outcome
  receipt and by successor admission. Shared-state writes are
  explicitly not rolled back; that limit is pinned as a test so it
  cannot silently become a claim.
  """
  use ExUnit.Case, async: true
  alias Firmboot.{Live, Update}

  defp runner(options \\ []), do: start_supervised!({Live, options})

  defp change(options \\ []),
    do: struct!(Update, Keyword.merge([id: :up, target: :v2, prepare_ticks: 0], options))

  defp await_state(pid, predicate, attempts \\ 200)
  defp await_state(_pid, _predicate, 0), do: flunk("runner did not reach expected state")

  defp await_state(pid, predicate, attempts) do
    state = Live.status(pid)

    if predicate.(state) do
      state
    else
      Process.sleep(2)
      await_state(pid, predicate, attempts - 1)
    end
  end

  # A prepare that spawns an unlinked survivor and then blocks, so the
  # attempt stays in :preparing until the test retires it.
  defp spawning_blocked(parent) do
    fn ->
      spawn(fn ->
        send(parent, {:survivor, self()})

        receive do
          :never -> :ok
        end
      end)

      send(parent, {:worker_started, self()})

      receive do
        :release -> :ok
      end
    end
  end

  test "an unlinked survivor is reaped before the cancelled receipt and successor admission" do
    pid = runner()
    assert {:ok, token} = Live.update(pid, change(), spawning_blocked(self()))
    assert_receive {:worker_started, _worker}
    assert_receive {:survivor, survivor}
    survivor_monitor = Process.monitor(survivor)
    assert Process.alive?(survivor)

    # Cancel acknowledgement means retirement was accepted. The
    # receipt is the cessation acknowledgement: by the time it
    # arrives the survivor must already be dead.
    assert :ok == Live.cancel(pid, token)
    assert_receive {:firmboot_outcome, ^token, :cancelled, 0}
    assert_receive {:DOWN, ^survivor_monitor, :process, ^survivor, :killed}
    refute Process.alive?(survivor)

    # The successor gate opens only after the same acknowledgement.
    assert {:ok, _successor_token} = Live.update(pid, change())
    await_state(pid, &(&1.attempt != nil and &1.attempt.phase == :ready))
  end

  test "a grandchild spawned by a survivor is reaped with the tree" do
    pid = runner()
    parent = self()

    prepare = fn ->
      spawn(fn ->
        spawn(fn ->
          send(parent, {:grandchild, self()})

          receive do
            :never -> :ok
          end
        end)

        send(parent, {:survivor, self()})

        receive do
          :never -> :ok
        end
      end)

      receive do
        :never -> :ok
      end
    end

    assert {:ok, token} = Live.update(pid, change(), prepare)
    assert_receive {:survivor, survivor}
    assert_receive {:grandchild, grandchild}
    assert Process.alive?(survivor)
    assert Process.alive?(grandchild)

    assert :ok == Live.cancel(pid, token)
    assert_receive {:firmboot_outcome, ^token, :cancelled, 0}
    refute Process.alive?(survivor)
    refute Process.alive?(grandchild)
  end

  test "descendants are reaped before a prepared candidate becomes ready" do
    pid = runner()
    parent = self()

    prepare = fn ->
      worker = self()

      spawn(fn ->
        send(parent, {:survivor, self()})
        send(worker, :survivor_up)

        receive do
          :never -> :ok
        end
      end)

      # Wait until the survivor exists before reporting prepared, so
      # the test cannot race the guardian reaping it unreported.
      receive do
        :survivor_up -> :ok
      end
    end

    assert {:ok, token} = Live.update(pid, change(), prepare)
    assert_receive {:survivor, survivor}
    await_state(pid, &(&1.attempt != nil and &1.attempt.phase == :ready))
    refute Process.alive?(survivor)

    # Model history/budget: activation lands on the third sample.
    for seq <- 1..2, do: assert({:ok, _} = Live.sample(pid, seq, 0))
    assert {:ok, %{active_after: :v2}} = Live.sample(pid, 3, 0)
    assert_receive {:firmboot_outcome, ^token, :activated, 3}
  end

  test "an ETS table owned by a survivor dies with the tree" do
    pid = runner()
    parent = self()

    prepare = fn ->
      spawn(fn ->
        table = :ets.new(:firmboot_effects_probe, [:public])
        send(parent, {:survivor_table, self(), table})

        receive do
          :never -> :ok
        end
      end)

      receive do
        :never -> :ok
      end
    end

    assert {:ok, token} = Live.update(pid, change(), prepare)
    assert_receive {:survivor_table, _survivor, table}
    assert :ets.info(table) != :undefined

    assert :ok == Live.cancel(pid, token)
    assert_receive {:firmboot_outcome, ^token, :cancelled, 0}
    assert :ets.info(table) == :undefined
  end

  test "killing the worker externally still reaps its survivor" do
    pid = runner()
    assert {:ok, token} = Live.update(pid, change(), spawning_blocked(self()))
    assert_receive {:worker_started, worker}
    assert_receive {:survivor, survivor}

    Process.exit(worker, :kill)
    assert_receive {:firmboot_outcome, ^token, :worker_failed, 0}
    refute Process.alive?(survivor)
    assert %{attempt: nil, last_outcome: %{outcome: :worker_failed}} = Live.status(pid)
  end

  test "stopping the resident reaps the preparation tree" do
    pid = runner()
    assert {:ok, _token} = Live.update(pid, change(), spawning_blocked(self()))
    assert_receive {:worker_started, _worker}
    assert_receive {:survivor, survivor}
    survivor_monitor = Process.monitor(survivor)

    stop_supervised!(Live)
    assert_receive {:DOWN, ^survivor_monitor, :process, ^survivor, :killed}
  end

  test "writes to shared ETS are not rolled back: cessation, not undo" do
    pid = runner()
    table = :ets.new(:firmboot_shared_probe, [:public])
    parent = self()

    prepare = fn ->
      :ets.insert(table, {:written_by_prepare, true})
      send(parent, :shared_write_done)

      receive do
        :never -> :ok
      end
    end

    assert {:ok, token} = Live.update(pid, change(), prepare)
    assert_receive :shared_write_done
    assert :ok == Live.cancel(pid, token)
    assert_receive {:firmboot_outcome, ^token, :cancelled, 0}

    # Named limit, pinned: the discipline stops the tree acting
    # further; it does not undo effects already performed on shared
    # state. Any future rollback claim must change this test first.
    assert :ets.lookup(table, :written_by_prepare) == [{:written_by_prepare, true}]
    :ets.delete(table)
  end
end
