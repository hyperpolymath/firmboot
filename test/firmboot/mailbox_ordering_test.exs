defmodule Firmboot.MailboxOrderingTest do
  @moduledoc """
  Mailbox-ordering rows ported from the trace-refinement harness
  (9,420 states, allowances 1..3, depth <= 9; finite falsification,
  not a refinement proof). Each test drives the real `Firmboot.Live`
  with a suspended resident so cross-sender messages are queued in
  one exact order before any of them is dequeued.

  Rows covered here: stale/duplicate prepared, stale timeout, stale
  DOWN and EXIT harmless; tick expiry at allowances 1..3 in both
  preparing and ready phases; the deadline race resolving both ways
  by dequeue order; version changing only on a sample boundary;
  successor refused while ready; exactly one outcome receipt on the
  tick/wall/worker-failed paths; bounded diagnostics under a stale
  flood.

  Two rows pin capability assumptions instead of safety, matching the
  harness counterexamples: a forged prepared carrying the leaked
  token reaches ready, and a forged DOWN carrying both the leaked
  monitor and worker pid retires the attempt while the real worker
  still runs, admitting a successor. Sender authentication does not
  exist in Erlang; capability secrecy is the assumption. The
  monitor-only forged DOWN row (wrong pid) is covered by the
  forged-DOWN hardening change, not duplicated here, so this file
  passes with or without that change.
  """
  use ExUnit.Case, async: true
  alias Firmboot.{Live, Update}

  defp runner(options \\ []), do: start_supervised!({Live, options})

  defp change(options \\ []),
    do: struct!(Update, Keyword.merge([id: :up, target: :v2, prepare_ticks: 0], options))

  defp blocked(parent) do
    fn ->
      send(parent, {:worker_started, self()})

      receive do
        :release -> :ok
      end
    end
  end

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

  # Queue a real GenServer call behind whatever is already in the
  # suspended resident's mailbox; returns the reply reference.
  defp queue_call(pid, request) do
    reply = make_ref()
    send(pid, {:"$gen_call", {self(), reply}, request})
    reply
  end

  defp prime(pid, count \\ 3) do
    for seq <- 1..count, do: assert({:ok, _} = Live.sample(pid, seq, 0))
  end

  for wait <- 1..3 do
    test "stale prepared, timeout, DOWN and EXIT are harmless at allowance #{wait}" do
      wait = unquote(wait)
      pid = runner(wait_ticks: wait)
      assert {:ok, token} = Live.update(pid, change(), blocked(self()))
      assert_receive {:worker_started, worker}

      :sys.suspend(pid)

      try do
        send(pid, {:firmboot_prepared, make_ref(), nil, :ok})
        send(pid, {:firmboot_prepared, make_ref(), nil, :failed})
        send(pid, {:firmboot_timeout, make_ref()})
        send(pid, {:DOWN, make_ref(), :process, worker, :normal})
        send(pid, {:DOWN, make_ref(), :process, self(), :killed})
        send(pid, {:EXIT, worker, :normal})
        send(pid, {:EXIT, worker, :boom})
        send(pid, {:EXIT, self(), :boom})
      after
        :sys.resume(pid)
      end

      # Status is dequeued after every queued forgery above.
      assert %{attempt: %{phase: :preparing, remaining: ^wait}} = Live.status(pid)
      assert Process.alive?(worker)
      refute_receive {:firmboot_outcome, ^token, _outcome, _after_seq}, 20
      assert :ok == Live.cancel(pid, token)
      assert_receive {:firmboot_outcome, ^token, :cancelled, 0}
    end
  end

  test "duplicate prepared and stale timeout after ready change nothing" do
    pid = runner()
    prime(pid)
    assert {:ok, token} = Live.update(pid, change(prepare_ticks: 2))
    await_state(pid, &(&1.attempt != nil and &1.attempt.phase == :ready))
    left = Live.status(pid).model.pending.left

    :sys.suspend(pid)

    try do
      send(pid, {:firmboot_prepared, token, nil, :ok})
      send(pid, {:firmboot_prepared, token, nil, :failed})
      send(pid, {:firmboot_timeout, make_ref()})
      send(pid, {:EXIT, self(), :normal})
    after
      :sys.resume(pid)
    end

    state = Live.status(pid)
    assert %{attempt: %{phase: :ready}, model: %{version: :v1}} = state
    assert state.model.pending.left == left
    refute_receive {:firmboot_outcome, ^token, _outcome, _after_seq}, 20

    # The genuine attempt still resolves exactly once, on a sample.
    replies =
      for seq <- 4..8 do
        assert {:ok, reply} = Live.sample(pid, seq, 0)
        reply
      end

    assert List.last(replies).active_after == :v2
    assert_receive {:firmboot_outcome, ^token, :activated, after_seq}
    assert after_seq in 4..8
    refute_receive {:firmboot_outcome, ^token, _outcome, _after_seq}, 20
  end

  test "deadline race: prepared dequeued before the deadline activates" do
    pid = runner(timeout_ms: 250)
    prime(pid)
    assert {:ok, token} = Live.update(pid, change(), blocked(self()))
    assert_receive {:worker_started, worker}
    monitor = Process.monitor(worker)

    :sys.suspend(pid)

    sample_reply =
      try do
        send(worker, :release)
        assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}
        queue_call(pid, {:sample, 4, 0})
      after
        :sys.resume(pid)
      end

    assert_receive {^sample_reply, {:ok, %{frame: %{version: :v1}, active_after: :v2}}}
    assert_receive {:firmboot_outcome, ^token, :activated, 4}
  end

  test "deadline race: prepared queued before the deadline but dequeued after it loses" do
    pid = runner(timeout_ms: 250)
    prime(pid)
    assert {:ok, token} = Live.update(pid, change(), blocked(self()))
    assert_receive {:worker_started, worker}
    monitor = Process.monitor(worker)

    :sys.suspend(pid)

    sample_reply =
      try do
        send(worker, :release)
        assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}
        reply = queue_call(pid, {:sample, 4, 0})
        Process.sleep(300)
        reply
      after
        :sys.resume(pid)
      end

    assert_receive {^sample_reply, {:ok, %{frame: %{version: :v1}, active_after: :v1}}}
    assert_receive {:firmboot_outcome, ^token, :wall_timeout, 3}
    refute_receive {:firmboot_outcome, ^token, _outcome, _after_seq}, 20
    assert %{attempt: nil, model: %{version: :v1}} = Live.status(pid)
  end

  test "deadline race: sample queued ahead of prepared expires first after the deadline" do
    pid = runner(timeout_ms: 250)
    prime(pid)
    assert {:ok, token} = Live.update(pid, change(), blocked(self()))
    assert_receive {:worker_started, worker}
    monitor = Process.monitor(worker)

    :sys.suspend(pid)

    sample_reply =
      try do
        reply = queue_call(pid, {:sample, 4, 0})
        send(worker, :release)
        assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}
        Process.sleep(300)
        reply
      after
        :sys.resume(pid)
      end

    # expire_if_due retires before the tick, so the receipt is pinned
    # to seq 3 and the prepared message behind the sample is stale.
    assert_receive {^sample_reply, {:ok, %{frame: %{seq: 4, version: :v1}, active_after: :v1}}}
    assert_receive {:firmboot_outcome, ^token, :wall_timeout, 3}
    refute_receive {:firmboot_outcome, ^token, _outcome, _after_seq}, 20
    assert %{attempt: nil, model: %{version: :v1, pending: nil}} = Live.status(pid)
  end

  for wait <- 1..3 do
    test "blocked worker tick-expires exactly at allowance #{wait}, then successor admitted" do
      wait = unquote(wait)
      pid = runner(wait_ticks: wait)
      assert {:ok, token} = Live.update(pid, change(), blocked(self()))
      assert_receive {:worker_started, worker}
      monitor = Process.monitor(worker)

      for seq <- 1..wait do
        assert {:ok, %{frame: %{version: :v1}, active_after: :v1}} = Live.sample(pid, seq, 0)
      end

      assert_receive {:firmboot_outcome, ^token, :tick_timeout, ^wait}
      assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}
      await_state(pid, &(&1.attempt == nil and &1.retiring == nil))
      assert {:ok, _successor} = Live.update(pid, change(), blocked(self()))
      assert_receive {:worker_started, _successor_worker}
    end

    test "ready attempt tick-expires at allowance #{wait} while model preparation runs" do
      wait = unquote(wait)
      pid = runner(wait_ticks: wait)
      assert {:ok, token} = Live.update(pid, change(prepare_ticks: 8))
      await_state(pid, &(&1.attempt != nil and &1.attempt.phase == :ready))

      for seq <- 1..wait do
        assert {:ok, %{active_after: :v1}} = Live.sample(pid, seq, 0)
      end

      assert_receive {:firmboot_outcome, ^token, :tick_timeout, ^wait}

      assert %{attempt: nil, model: %{version: :v1, pending: nil}} = Live.status(pid)
    end
  end

  test "prepared from the worker is not undone by its DOWN or a forged EXIT" do
    pid = runner()
    prime(pid)
    assert {:ok, token} = Live.update(pid, change(), blocked(self()))
    assert_receive {:worker_started, worker}
    monitor = Process.monitor(worker)

    :sys.suspend(pid)

    try do
      send(worker, :release)
      # Per sender-receiver pair ordering queues the worker's prepared
      # message ahead of its DOWN; the forged EXITs queue behind both.
      assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}
      send(pid, {:EXIT, worker, :normal})
      send(pid, {:EXIT, worker, :boom})
    after
      :sys.resume(pid)
    end

    assert %{attempt: %{phase: :ready}, model: %{version: :v1}} = Live.status(pid)
    assert {:ok, %{frame: %{version: :v1}, active_after: :v2}} = Live.sample(pid, 4, 0)
    assert_receive {:firmboot_outcome, ^token, :activated, 4}
  end

  test "version changes only on the sample boundary, not when prepared lands" do
    pid = runner()
    prime(pid)
    assert {:ok, token} = Live.update(pid, change(), blocked(self()))
    assert_receive {:worker_started, worker}
    monitor = Process.monitor(worker)

    :sys.suspend(pid)

    status_reply =
      try do
        send(worker, :release)
        # Prepared is queued to the resident before the worker exits,
        # so waiting for its DOWN pins prepared ahead of the status.
        assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}
        queue_call(pid, :status)
      after
        :sys.resume(pid)
      end

    # The queued status is dequeued after prepared: ready, still v1,
    # and no receipt has been emitted off a sample boundary.
    assert_receive {^status_reply, %{attempt: %{phase: :ready}, model: %{version: :v1}}}
    refute_receive {:firmboot_outcome, ^token, _outcome, _after_seq}, 20
    assert {:ok, %{frame: %{seq: 4, version: :v1}, active_after: :v2}} = Live.sample(pid, 4, 0)
    assert {:ok, %{frame: %{seq: 5, version: :v2}}} = Live.sample(pid, 5, 0)
    assert_receive {:firmboot_outcome, ^token, :activated, 4}
  end

  test "a second update while ready is busy and starts no second worker" do
    pid = runner()
    prime(pid)
    assert {:ok, token} = Live.update(pid, change(), blocked(self()))
    assert_receive {:worker_started, worker}
    send(worker, :release)
    await_state(pid, &(&1.attempt != nil and &1.attempt.phase == :ready))

    assert {:error, :busy} = Live.update(pid, change(), blocked(self()))
    refute_receive {:worker_started, _second_worker}, 20
    assert {:ok, %{active_after: :v2}} = Live.sample(pid, 4, 0)
    assert_receive {:firmboot_outcome, ^token, :activated, 4}
  end

  test "wall timeout with no sample delivers exactly one receipt" do
    pid = runner(timeout_ms: 30)
    assert {:ok, token} = Live.update(pid, change(), blocked(self()))
    assert_receive {:worker_started, _worker}
    assert_receive {:firmboot_outcome, ^token, :wall_timeout, 0}
    refute_receive {:firmboot_outcome, ^token, _outcome, _after_seq}, 50
    assert %{attempt: nil, last_outcome: %{outcome: :wall_timeout}} = Live.status(pid)
  end

  test "killed worker delivers one worker_failed receipt and successor waits for the ack" do
    pid = runner()
    assert {:ok, token} = Live.update(pid, change(), blocked(self()))
    assert_receive {:worker_started, worker}
    Process.exit(worker, :kill)
    assert_receive {:firmboot_outcome, ^token, :worker_failed, 0}
    refute_receive {:firmboot_outcome, ^token, _outcome, _after_seq}, 50
    await_state(pid, &(&1.attempt == nil and &1.retiring == nil))
    assert {:ok, _successor} = Live.update(pid, change(), blocked(self()))
    assert_receive {:worker_started, _successor_worker}
    assert {:ok, %{frame: %{seq: 1, version: :v1}}} = Live.sample(pid, 1, 0)
  end

  test "a stale-message flood does not grow the bounded diagnostics" do
    pid = runner(trace_limit: 3)
    prime(pid)
    before = Live.status(pid)

    :sys.suspend(pid)

    try do
      for _ <- 1..50 do
        send(pid, {:firmboot_prepared, make_ref(), nil, :ok})
        send(pid, {:firmboot_timeout, make_ref()})
        send(pid, {:DOWN, make_ref(), :process, self(), :normal})
        send(pid, {:EXIT, self(), :boom})
      end
    after
      :sys.resume(pid)
    end

    state = Live.status(pid)
    assert state.model.seq == before.model.seq
    assert length(state.model.frames) == length(before.model.frames)
    assert length(state.model.events) == length(before.model.events)
    assert length(state.model.audit) == length(before.model.audit)
    assert {:ok, %{frame: %{seq: 4}}} = Live.sample(pid, 4, 0)
  end

  test "capability pin: forged prepared with the leaked token reaches ready" do
    pid = runner()
    prime(pid)
    assert {:ok, token} = Live.update(pid, change(), blocked(self()))
    assert_receive {:worker_started, worker}

    # The worker has not prepared anything; token knowledge alone is
    # accepted as attempt ownership. This pins the trust assumption.
    send(pid, {:firmboot_prepared, token, nil, :ok})
    assert %{attempt: %{phase: :ready}} = Live.status(pid)
    assert Process.alive?(worker)
    assert {:ok, %{active_after: :v2}} = Live.sample(pid, 4, 0)
    assert_receive {:firmboot_outcome, ^token, :activated, 4}
  end

  test "known break: forged DOWN with monitor and pid both leaked admits a successor" do
    pid = runner()
    assert {:ok, token} = Live.update(pid, change(), blocked(self()))
    assert_receive {:worker_started, worker}
    # Test-only state access to obtain the capabilities; status/1
    # deliberately exposes neither monitor nor worker pid.
    # The attempt handle is the prepare guardian, not the worker pid.
    %{attempt: %{monitor: monitor, worker: guardian}} = :sys.get_state(pid)
    assert guardian != worker

    send(pid, {:DOWN, monitor, :process, guardian, :normal})

    # The attempt retires as worker_failed, the real worker is never
    # killed because its handle was discarded, and a successor is
    # admitted while it still runs. Capability secrecy, not sender
    # authentication, is what stands against this trace.
    assert_receive {:firmboot_outcome, ^token, :worker_failed, 0}
    assert %{attempt: nil, retiring: nil} = Live.status(pid)
    assert Process.alive?(worker)
    assert {:ok, successor} = Live.update(pid, change(), blocked(self()))
    assert_receive {:worker_started, _successor_worker}
    assert Process.alive?(worker)

    assert :ok == Live.cancel(pid, successor)
    assert_receive {:firmboot_outcome, ^successor, :cancelled, 0}
    Process.exit(worker, :kill)
  end
end
