defmodule Firmboot.PrepareGuardian do
  @moduledoc """
  Owns one preparation attempt's process tree so that retirement
  acknowledges cessation of the tree, not only death of one pid.

  The resident spawns a guardian; the guardian spawns the worker that
  runs the caller's `prepare` closure. Before the worker is released
  to run `prepare`, the guardian traces it with `:procs` and
  `:set_on_spawn`, so every process the worker (or any descendant)
  spawns, linked or not, is reported to the guardian and inherits the
  same tracing. The guardian tracks the live descendant set.

  The attempt resolves through the guardian in every case:

    * worker returns a result: the guardian kills every tracked
      descendant still alive, waits until the tracked set is empty
      and its trace mailbox is drained, and only then forwards
      `{:firmboot_prepared, token, digest, result}` to the resident,
      where `digest` is the admitted candidate digest bound at
      admission (`nil` for a plain, unattested attempt). A
      candidate therefore cannot become ready while preparation
      helpers still act.
    * worker dies without a result: same reaping, then
      `{:firmboot_worker_failed, token}` is forwarded. The result
      message and the worker `DOWN` are a sender-receiver pair, so a
      result sent before death is always seen first.
    * resident sends `{:firmboot_retire, token}` (cancel, tick or
      wall timeout): the guardian kills the worker and every tracked
      descendant and exits only once the tracked set is empty and
      drained. The resident's retiring slot waits for the guardian's
      `DOWN`, so the successor gate and the outcome receipt both
      acknowledge cessation of the tracked tree.
    * resident dies: the guardian monitors it, reaps the tree, and
      exits without forwarding anything.

  This is cessation for a cooperative closure, not a sandbox and not
  rollback. `prepare` runs in the same VM with full BEAM powers: a
  hostile closure can clear its trace flags, kill the guardian or the
  resident, write shared ETS, message named processes, or daemonise
  through a port, and none of that is prevented or undone here. What
  is enforced is narrower and stated exactly: processes spawned by a
  `prepare` that does not attack the mechanism do not survive the
  attempt, ETS tables and ports they own die with them (unless an
  heir was set), and no successor is admitted and no outcome receipt
  is delivered until that tracked tree is dead. Writes already made
  to shared state are not rolled back; see
  `docs/effect-discipline.md`.
  """

  @doc """
  Spawn a guardian for one attempt, linked and monitored by the
  caller (the resident). Returns `{guardian_pid, monitor}` in the
  same shape the resident previously used for the worker itself.
  """
  def start(owner, token, prepare) when is_pid(owner) and is_function(prepare, 0),
    do: start(owner, token, nil, prepare)

  def start(owner, token, digest, prepare)
      when is_pid(owner) and is_function(prepare, 0) and
             (is_nil(digest) or is_binary(digest)) do
    :erlang.spawn_opt(fn -> run(owner, token, digest, prepare) end, [:link, :monitor])
  end

  defp run(owner, token, digest, prepare) do
    Process.flag(:trap_exit, true)
    owner_monitor = Process.monitor(owner)
    guardian = self()

    {worker, worker_monitor} =
      :erlang.spawn_opt(
        fn ->
          receive do
            :firmboot_go -> :ok
          end

          result =
            try do
              prepare.()
            catch
              _kind, _reason -> :failed
            end

          send(guardian, {:firmboot_result, self(), result})
        end,
        [:link, :monitor]
      )

    # Trace before releasing the worker, so no spawn can precede the
    # tracing that is supposed to observe it.
    _ = :erlang.trace(worker, true, [:procs, :set_on_spawn, {:tracer, guardian}])
    send(worker, :firmboot_go)

    loop(%{
      owner: owner,
      owner_monitor: owner_monitor,
      token: token,
      digest: digest,
      worker: worker,
      worker_monitor: worker_monitor,
      live: MapSet.new([worker]),
      pending: nil
    })
  end

  defp loop(state) do
    worker = state.worker
    worker_monitor = state.worker_monitor
    owner_monitor = state.owner_monitor
    token = state.token

    receive do
      {:firmboot_result, ^worker, result} ->
        reap_or_loop(%{state | pending: state.pending || {:prepared, result}})

      {:firmboot_retire, ^token} ->
        reap_or_loop(%{state | pending: state.pending || :retire})

      {:DOWN, ^worker_monitor, :process, ^worker, _reason} ->
        # A result, if one was sent, precedes this DOWN in the
        # guardian's mailbox (same sender-receiver pair), so reaching
        # here with no pending resolution means the worker died
        # without producing one.
        state = %{state | live: MapSet.delete(state.live, worker)}
        reap_or_loop(%{state | pending: state.pending || :worker_failed})

      {:DOWN, ^owner_monitor, :process, _owner, _reason} ->
        reap_or_loop(%{state | pending: :owner_gone})

      {:trace, _spawner, :spawn, child, _mfa} ->
        reap_or_loop(%{state | live: MapSet.put(state.live, child)})

      {:trace, pid, :exit, _reason} ->
        reap_or_loop(%{state | live: MapSet.delete(state.live, pid)})

      {:trace, _pid, _tag, _info} ->
        loop(state)

      {:trace, _pid, _tag, _info, _extra} ->
        loop(state)

      {:EXIT, _pid, _reason} ->
        loop(state)

      _other ->
        loop(state)
    end
  end

  # Not resolving yet: keep tracking. Resolving with tracked
  # processes alive: kill them all (untrappable, including the worker
  # itself once it has produced a result or is being retired) and
  # keep tracking their exits and any last spawns. Resolving with an
  # empty tracked set: drain trace messages already queued, because
  # a spawn reported late must not be mistaken for cessation.
  defp reap_or_loop(%{pending: nil} = state), do: loop(state)

  defp reap_or_loop(state) do
    if MapSet.size(state.live) == 0 do
      drain(state)
    else
      Enum.each(state.live, &Process.exit(&1, :kill))
      loop(state)
    end
  end

  defp drain(state) do
    receive do
      {:trace, _spawner, :spawn, child, _mfa} ->
        drain(%{state | live: MapSet.put(state.live, child)})

      {:trace, pid, :exit, _reason} ->
        drain(%{state | live: MapSet.delete(state.live, pid)})

      {:trace, _pid, _tag, _info} ->
        drain(state)

      {:trace, _pid, _tag, _info, _extra} ->
        drain(state)
    after
      0 ->
        if MapSet.size(state.live) == 0 do
          finish(state)
        else
          reap_or_loop(state)
        end
    end
  end

  defp finish(state) do
    case state.pending do
      {:prepared, result} ->
        send(state.owner, {:firmboot_prepared, state.token, state.digest, result})

      :worker_failed ->
        send(state.owner, {:firmboot_worker_failed, state.token})

      _retire_or_owner_gone ->
        :ok
    end

    :ok
  end
end
