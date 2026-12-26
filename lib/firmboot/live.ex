defmodule Firmboot.Live do
  @moduledoc """
  A live process experiment around the two known detector implementations.

  Update preparation runs in a separate monitored, linked BEAM process. Each
  attempt has a fresh token, a source-tick allowance and a wall-clock timeout.
  Only a matching successful result can release the already-admitted update to
  the reference model; migration still reads current state at a sample boundary.

  Samples use an explicit source sequence and return their frame/event directly.
  Retained traces are bounded diagnostics, not a durable output journal. This is
  not a hard-real-time scheduler, a security sandbox, or arbitrary code loading.

  The update caller is sent exactly one outcome receipt,
  `{:firmboot_outcome, token, outcome, after_seq}`, when its attempt resolves
  (activated, rejected, cancelled, preparation/worker failure, or tick/wall
  timeout). The token is the one already returned by `update/3`, so the caller
  can pin the receipt to its attempt instead of polling `status/1`, whose
  redacted view deliberately cannot distinguish the outcome branches. Like the
  other token-fenced messages, a receipt is only as trustworthy as token
  secrecy: mailbox senders are not authenticated.

  Capabilities, named: the attempt token, the worker monitor reference and
  the worker pid are capabilities. `status/1` exposes none of them. A
  `DOWN` is accepted only when monitor and worker pid both match the
  attempt (or the retiring slot); a forged `DOWN` carrying a leaked
  monitor but the wrong pid is ignored like any stale message. Forgery
  with both monitor and pid leaked remains possible, because Erlang
  messages carry no authenticated sender: capability secrecy, not sender
  authentication, is the assumption, and the models must name it as such.

  Deadline policy: the wall deadline is judged at dequeue, not at send.
  A prepared message sent before the deadline but dequeued at or after it
  loses to `wall_timeout`; a sample dequeued first expires the attempt
  before ticking. Cross-sender mailbox order is not guaranteed, so at
  the deadline both resolutions, activated and wall_timeout, are
  legitimate nondeterministic outcomes. The abstract contract must allow
  both; the outcome receipt pins which one happened.

  Effect discipline: `prepare` is a trusted, cooperative closure, not
  sandboxed code. It runs under `Firmboot.PrepareGuardian`, which
  traces the worker's process tree (`:procs` + `:set_on_spawn`) and
  reaps every tracked descendant before forwarding a prepared result,
  before the retiring slot clears, and therefore before a successor
  is admitted or the outcome receipt is delivered. `cancel/2`
  returning `:ok` means retirement was accepted, not that effects
  have ceased; the outcome receipt is the cessation acknowledgement
  for the tracked tree. This does not roll back writes to shared
  state (public ETS, named processes, files, ports that daemonise)
  and does not contain a hostile closure, which has full BEAM powers
  in this VM. See `docs/effect-discipline.md` for the exact boundary.

  Call timeout policy: `sample/3`, `update/3` and `cancel/2` wait
  indefinitely (`:infinity`). A finite `GenServer.call` timeout does not
  retract a queued request: the caller would exit believing the work
  failed while the resident later consumes the sample sequence, starts
  the attempt (its token and outcome receipt going to a dead caller), or
  applies the cancel. Waiting indefinitely makes the caller block under
  mailbox backlog or suspension instead of diverging from resident
  state; the call still exits if the resident dies. A caller that needs
  its own deadline must impose it outside this API and reconcile on
  retry (for a sample, `{:expected_sequence, _}` shows the queued
  observation landed). `status/1` is read-only and retry-safe, so it
  keeps an explicit finite timeout.

  Bridge binding: `update_attested/4` admits a candidate only under
  a `Firmboot.VerifierReceipt` (64-byte BLAKE3 XOF digest, manifest
  reference, nonce, strictness, verifier key identity, dual-signed
  Ed448 + ML-DSA-87, both required, fail-closed if either algorithm
  is unavailable). Warrant is not factive: the receipt does not
  admit, the resident does, consuming the manifest nonce into a
  bounded set (`nonce_limit`) and binding the digest into the
  attempt. The guardian forwards the digest with its prepared
  result; a prepared digest different from the admitted digest
  retires the attempt as `:digest_mismatch`. A `:checked` receipt
  may prepare (`:ready_checked`, pending not installed); activation
  requires a second, `:attested` receipt for the same digest and
  manifest reference via `attest/3`. The outcome receipt for an
  attested attempt gains the digest as a fifth element. Digest,
  nonce and manifest reference are capabilities like the token:
  `status/1` exposes none of them. Leaked token plus leaked digest
  can still forge prepared; that capability-secrecy residual is
  named, not hidden. See `docs/bridge-binding.md`.

  Queueing precondition: the mailbox is unbounded and cross-sender
  ordering does not exist, so deadline *liveness* is conditional on
  bounded queueing delay ahead of the timeout, prepared and sample
  messages. A result prepared before the wall deadline can still be
  dequeued after expiry and resolve as `:wall_timeout`; that
  nondeterministic resolution is the contract, not a failure. Deadline
  *safety* is unconditional: expiry is rechecked when a prepared result
  or sample is dequeued, so no attempt activates after its deadline
  however long its messages queued.
  """
  use GenServer
  alias Firmboot.{Model, PrepareGuardian, Update, VerifierReceipt}

  def start_link(options \\ []), do: GenServer.start_link(__MODULE__, options)

  # Read-only and retry-safe, unlike the state-changing calls below.
  @status_timeout_ms 5_000

  def sample(server, seq, value),
    do: GenServer.call(server, {:sample, seq, value}, :infinity)

  def update(server, %Update{} = update, prepare \\ fn -> :ok end)
      when is_function(prepare, 0),
      do: GenServer.call(server, {:update, update, prepare}, :infinity)

  def update_attested(
        server,
        %Update{} = update,
        %VerifierReceipt{} = receipt,
        prepare \\ fn -> :ok end
      )
      when is_function(prepare, 0),
      do: GenServer.call(server, {:update_attested, update, receipt, prepare}, :infinity)

  def attest(server, token, %VerifierReceipt{} = receipt),
    do: GenServer.call(server, {:attest, token, receipt}, :infinity)

  def cancel(server, token), do: GenServer.call(server, {:cancel, token}, :infinity)
  def status(server), do: GenServer.call(server, :status, @status_timeout_ms)

  @impl true
  def init(options) do
    options =
      Keyword.validate!(options,
        model: [],
        wait_ticks: 32,
        timeout_ms: 5_000,
        trace_limit: 256,
        verifier: VerifierReceipt,
        verifier_keys: nil,
        nonce_limit: 1_024
      )

    unless Enum.all?([:wait_ticks, :timeout_ms, :trace_limit, :nonce_limit], fn key ->
             is_integer(options[key]) and options[key] > 0
           end) do
      raise ArgumentError,
            "wait_ticks, timeout_ms, trace_limit and nonce_limit must be positive integers"
    end

    Process.flag(:trap_exit, true)

    {:ok,
     %{
       model: Model.new(options[:model]),
       attempt: nil,
       retiring: nil,
       last_outcome: nil,
       wait_ticks: options[:wait_ticks],
       timeout_ms: options[:timeout_ms],
       trace_limit: options[:trace_limit],
       verifier: options[:verifier],
       verifier_keys: options[:verifier_keys],
       nonce_limit: options[:nonce_limit],
       consumed_nonces: []
     }}
  end

  @impl true
  def handle_call(:status, _from, state), do: {:reply, public_status(state), state}

  def handle_call({:sample, seq, value}, _from, state) do
    state = expire_if_due(state)

    cond do
      value not in [0, 1] ->
        {:reply, {:error, :non_binary_sample}, state}

      not is_integer(seq) or seq < 1 ->
        {:reply, {:error, :invalid_sequence}, state}

      seq != state.model.seq + 1 ->
        {:reply, {:error, {:expected_sequence, state.model.seq + 1}}, state}

      true ->
        model = Model.tick(state.model, value)
        frame = hd(model.frames)
        event = Enum.find(model.events, &(&1.detected_at == seq))
        state = settle_tick(%{state | model: model}) |> trim()

        {:reply, {:ok, %{frame: frame, event: event, active_after: state.model.version}}, state}
    end
  end

  def handle_call({:update, _update, _prepare}, _from, %{attempt: attempt} = state)
      when attempt != nil,
      do: {:reply, {:error, :busy}, state}

  def handle_call({:update, _update, _prepare}, _from, %{retiring: retiring} = state)
      when retiring != nil,
      do: {:reply, {:error, :busy}, state}

  def handle_call(
        {:update_attested, _update, _receipt, _prepare},
        _from,
        %{attempt: attempt} = state
      )
      when attempt != nil,
      do: {:reply, {:error, :busy}, state}

  def handle_call(
        {:update_attested, _update, _receipt, _prepare},
        _from,
        %{retiring: retiring} = state
      )
      when retiring != nil,
      do: {:reply, {:error, :busy}, state}

  def handle_call({:update, update, prepare}, {caller, _tag}, state) do
    checked = Model.request(state.model, update)

    if checked.pending == nil do
      {:reply, {:error, hd(checked.audit).reason}, trim(%{state | model: checked})}
    else
      {token, state} = start_attempt(state, checked, caller, prepare, nil)
      {:reply, {:ok, token}, state}
    end
  end

  # Admission is the resident's act, not the receipt's: shape, nonce
  # freshness and both signatures are checked here, the nonce is
  # consumed only on admission, and the digest is bound into the
  # attempt beside the token.
  def handle_call({:update_attested, update, receipt, prepare}, {caller, _tag}, state) do
    checked = Model.request(state.model, update)

    cond do
      checked.pending == nil ->
        {:reply, {:error, hd(checked.audit).reason}, trim(%{state | model: checked})}

      receipt.nonce in state.consumed_nonces ->
        {:reply, {:error, :nonce_replayed}, state}

      true ->
        case verify_receipt(state, receipt) do
          :ok ->
            binding = %{
              digest: receipt.digest,
              manifest_ref: receipt.manifest_ref,
              strictness: receipt.strictness
            }

            state = consume_nonce(state, receipt.nonce)
            {token, state} = start_attempt(state, checked, caller, prepare, binding)
            {:reply, {:ok, token}, state}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end
    end
  end

  # Checked may prepare; Attested activates. The stronger receipt
  # must name the same digest and manifest reference, carry a fresh
  # nonce, and verify under both signatures.
  def handle_call(
        {:attest, token, receipt},
        _from,
        %{attempt: %{token: token} = attempt} = state
      ) do
    cond do
      attempt[:digest] == nil ->
        {:reply, {:error, :not_attested_attempt}, state}

      receipt.strictness != :attested ->
        {:reply, {:error, :not_attested}, state}

      receipt.digest != attempt.digest ->
        {:reply, {:error, :digest_mismatch}, state}

      receipt.manifest_ref != attempt.manifest_ref ->
        {:reply, {:error, :manifest_mismatch}, state}

      receipt.nonce in state.consumed_nonces ->
        {:reply, {:error, :nonce_replayed}, state}

      attempt.phase not in [:preparing, :ready_checked] ->
        {:reply, {:error, :stale_attempt}, state}

      true ->
        case verify_receipt(state, receipt) do
          :ok ->
            state = consume_nonce(state, receipt.nonce)
            attempt = %{attempt | strictness: :attested}

            state =
              if attempt.phase == :ready_checked do
                %{
                  state
                  | model: %{state.model | pending: attempt.staged},
                    attempt: %{attempt | phase: :ready}
                }
              else
                %{state | attempt: attempt}
              end

            {:reply, :ok, state}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end
    end
  end

  def handle_call({:attest, _token, _receipt}, _from, state),
    do: {:reply, {:error, :stale_attempt}, state}

  def handle_call({:cancel, token}, _from, %{attempt: %{token: token}} = state),
    do: {:reply, :ok, retire(state, :cancelled)}

  def handle_call({:cancel, _token}, _from, state), do: {:reply, {:error, :stale_attempt}, state}

  defp verify_receipt(state, receipt) do
    if state.verifier_keys == nil do
      {:error, :verifier_not_configured}
    else
      state.verifier.verify(receipt, state.verifier_keys)
    end
  end

  # Bounded consumed set: oldest nonces are evicted past the limit,
  # which prices memory against replay window. Named residual.
  defp consume_nonce(state, nonce) do
    consumed = Enum.take([nonce | state.consumed_nonces], state.nonce_limit)
    %{state | consumed_nonces: consumed}
  end

  defp start_attempt(state, checked, caller, prepare, binding) do
    token = make_ref()
    owner = self()
    deadline_ms = System.monotonic_time(:millisecond) + state.timeout_ms
    digest = if binding, do: binding.digest

    # The attempt's `worker` handle is the guardian, not the process
    # running `prepare`: the guardian owns and reaps the worker's
    # whole tracked process tree, and its DOWN is the cessation
    # acknowledgement the retiring slot waits for.
    {worker, monitor} = PrepareGuardian.start(owner, token, digest, prepare)

    timer_delay = max(0, deadline_ms - System.monotonic_time(:millisecond))
    timer = Process.send_after(self(), {:firmboot_timeout, token}, timer_delay)

    attempt = %{
      token: token,
      worker: worker,
      monitor: monitor,
      timer: timer,
      deadline_ms: deadline_ms,
      remaining: state.wait_ticks,
      phase: :preparing,
      staged: checked.pending,
      notify: caller,
      digest: digest,
      manifest_ref: if(binding, do: binding.manifest_ref),
      strictness: if(binding, do: binding.strictness),
      prepared_digest: nil
    }

    state = %{state | model: %{checked | pending: nil}, attempt: attempt} |> trim()
    {token, state}
  end

  @impl true
  def handle_info(
        {:firmboot_prepared, token, digest, result},
        %{attempt: %{token: token, phase: :preparing} = attempt} = state
      ) do
    cond do
      attempt.digest != nil and digest != attempt.digest ->
        {:noreply, retire(state, :digest_mismatch)}

      result != :ok ->
        {:noreply, retire(state, :preparation_failed)}

      System.monotonic_time(:millisecond) >= attempt.deadline_ms ->
        {:noreply, retire(state, :wall_timeout)}

      attempt.strictness == :checked ->
        # Checked may prepare: ready, but pending is not installed
        # until an Attested receipt for the same digest arrives.
        {:noreply,
         %{state | attempt: %{attempt | phase: :ready_checked, prepared_digest: digest}}}

      true ->
        {:noreply,
         %{
           state
           | model: %{state.model | pending: attempt.staged},
             attempt: %{attempt | phase: :ready, prepared_digest: digest}
         }}
    end
  end

  def handle_info({:firmboot_timeout, token}, %{attempt: %{token: token}} = state),
    do: {:noreply, retire(state, :wall_timeout)}

  # The guardian forwards this only after reaping the worker's tracked
  # tree, so retiring here waits only for the guardian's own DOWN.
  def handle_info(
        {:firmboot_worker_failed, token},
        %{attempt: %{token: token, phase: :preparing}} = state
      ),
      do: {:noreply, retire(state, :worker_failed)}

  # Both monitor and worker pid must match: a forged DOWN with a leaked
  # monitor but wrong pid falls through to the catch-all and changes
  # nothing, so the real worker handle is never discarded while it runs.
  def handle_info(
        {:DOWN, monitor, :process, worker, reason},
        %{attempt: %{monitor: monitor, worker: worker} = attempt} = state
      ) do
    if reason == :normal and attempt.phase in [:ready, :ready_checked] do
      {:noreply, %{state | attempt: %{attempt | worker: nil, monitor: nil}}}
    else
      state = %{state | attempt: %{attempt | worker: nil, monitor: nil}}
      {:noreply, retire(state, :worker_failed)}
    end
  end

  # The guardian's DOWN is the cessation acknowledgement: the tracked
  # preparation tree is dead. Only now may a successor be admitted
  # and the outcome receipt be delivered.
  def handle_info(
        {:DOWN, monitor, :process, worker, _reason},
        %{retiring: %{monitor: monitor, worker: worker} = retiring} = state
      ) do
    deliver_receipt(retiring[:receipt])
    {:noreply, %{state | retiring: nil}}
  end

  # Retired tokens, duplicate replies, late timer messages and worker link exits
  # cannot change ownership or release another attempt's candidate.
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    cleanup(state.attempt)

    if state.attempt && state.attempt.monitor,
      do: Process.demonitor(state.attempt.monitor, [:flush])

    if state.retiring do
      Process.demonitor(state.retiring.monitor, [:flush])
      send(state.retiring.worker, {:firmboot_retire, state.retiring.token})
    end

    :ok
  end

  defp expire_if_due(%{attempt: nil} = state), do: state

  defp expire_if_due(state) do
    if System.monotonic_time(:millisecond) >= state.attempt.deadline_ms,
      do: retire(state, :wall_timeout),
      else: state
  end

  defp settle_tick(%{attempt: nil} = state), do: state

  defp settle_tick(%{attempt: attempt} = state) do
    cond do
      attempt.phase == :ready and state.model.pending == nil and
          attempt.strictness == :checked ->
        retire(state, :not_attested)

      attempt.phase == :ready and state.model.pending == nil and
        attempt.digest != nil and attempt.prepared_digest != attempt.digest ->
        retire(state, :digest_mismatch)

      attempt.phase == :ready and state.model.pending == nil ->
        retire(state, hd(state.model.audit).kind)

      attempt.remaining <= 1 ->
        retire(state, :tick_timeout)

      true ->
        %{state | attempt: %{attempt | remaining: attempt.remaining - 1}}
    end
  end

  # Every resolution path funnels through retire/2 with the attempt still
  # present, and retire/2 clears it, so the receipt is sent exactly once.
  # When a guardian is still alive the receipt is held in the retiring
  # slot and delivered on its DOWN, so the receipt acknowledges
  # cessation of the tracked preparation tree, not merely the decision
  # to retire. When no guardian remains (ready phase, or the guardian
  # itself died) the tree is already reaped or already unowned, and
  # the receipt is delivered immediately.
  defp retire(%{attempt: attempt} = state, outcome) do
    cleanup(attempt)

    receipt = {attempt[:notify], attempt.token, outcome, state.model.seq, attempt[:digest]}

    retiring =
      if attempt.monitor do
        %{
          worker: attempt.worker,
          monitor: attempt.monitor,
          token: attempt.token,
          receipt: receipt
        }
      end

    if retiring == nil, do: deliver_receipt(receipt)

    %{
      state
      | attempt: nil,
        retiring: retiring,
        model: %{state.model | pending: nil},
        last_outcome: %{token: attempt.token, outcome: outcome, after_seq: state.model.seq}
    }
  end

  defp deliver_receipt({notify, token, outcome, after_seq, nil}) when is_pid(notify) do
    send(notify, {:firmboot_outcome, token, outcome, after_seq})
    :ok
  end

  defp deliver_receipt({notify, token, outcome, after_seq, digest}) when is_pid(notify) do
    send(notify, {:firmboot_outcome, token, outcome, after_seq, digest})
    :ok
  end

  defp deliver_receipt(_receipt), do: :ok

  defp cleanup(nil), do: :ok

  # Ask the guardian to reap the tree; killing the guardian directly
  # would orphan exactly the descendants this discipline exists to
  # retire. The guardian also reaps on resident death, so terminate/2
  # needs no stronger action.
  defp cleanup(attempt) do
    Process.cancel_timer(attempt.timer)
    if attempt.worker, do: send(attempt.worker, {:firmboot_retire, attempt.token})
    :ok
  end

  # Status is diagnostic, not a capability channel: the attempt token is the
  # fencing credential for prepared/timeout/cancel messages, so it (and the
  # worker/monitor/timer handles) must not be learnable by any pid holder.
  # The update caller still receives the token from update/3 for cancel/2.
  defp public_status(state) do
    %{
      state
      | attempt: public_attempt(state.attempt),
        retiring: if(state.retiring, do: :retiring),
        last_outcome: public_outcome(state.last_outcome)
    }
  end

  defp public_attempt(nil), do: nil

  defp public_attempt(attempt),
    do: Map.take(attempt, [:phase, :remaining, :deadline_ms, :strictness])

  defp public_outcome(nil), do: nil
  defp public_outcome(outcome), do: Map.take(outcome, [:outcome, :after_seq])

  defp trim(state) do
    model = %{
      state.model
      | frames: Enum.take(state.model.frames, state.trace_limit),
        events: Enum.take(state.model.events, state.trace_limit),
        audit: Enum.take(state.model.audit, state.trace_limit)
    }

    %{state | model: model}
  end
end
