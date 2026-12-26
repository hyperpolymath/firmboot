defmodule Firmboot.BridgeBindingTest.TestVerifier do
  @moduledoc """
  Test double for the resident's binding logic only. It checks that
  the receipt carries the expected marker signatures; it is not
  cryptography and must never be configured outside tests. The real
  dual-signature verification is exercised separately against
  `Firmboot.VerifierReceipt` in this file.
  """
  @behaviour Firmboot.VerifierReceipt

  @impl true
  def verify(receipt, _keys) do
    with :ok <- Firmboot.VerifierReceipt.validate(receipt) do
      if receipt.ed448_signature == :binary.copy(<<0xE4>>, 114) and
           receipt.mldsa87_signature == :binary.copy(<<0x87>>, 4_627) do
        :ok
      else
        {:error, :test_signature_invalid}
      end
    end
  end
end

defmodule Firmboot.BridgeBindingTest do
  @moduledoc """
  Falsification traces for the Ochránce manifest-digest binding.

  The eight traces from the bridge design, as tests: substituted
  candidate, replayed nonce, stale token with fresh manifest, forged
  prepared with leaked token (wrong digest retires; token plus digest
  is the named capability-secrecy residual), deadline race with the
  digest pinned in the receipt, guardian survivor reaped before
  ready, duplicate prepared, and cancel during preparation. Plus the
  Checked-prepares / Attested-activates floor and status redaction.
  """
  use ExUnit.Case, async: true
  alias Firmboot.{Live, Update, VerifierReceipt}
  alias Firmboot.BridgeBindingTest.TestVerifier

  @digest :binary.copy(<<0xD1>>, 64)
  @other_digest :binary.copy(<<0xD2>>, 64)

  defp runner(options \\ []) do
    defaults = [verifier: TestVerifier, verifier_keys: %{}, wait_ticks: 32]
    start_supervised!({Live, Keyword.merge(defaults, options)})
  end

  defp change(options \\ []),
    do: struct!(Update, Keyword.merge([id: :up, target: :v2, prepare_ticks: 0], options))

  defp receipt(options \\ []) do
    struct!(
      VerifierReceipt,
      Keyword.merge(
        [
          digest: @digest,
          manifest_ref: "manifest-1",
          nonce: :crypto.strong_rand_bytes(32),
          strictness: :attested,
          verifier_key_id: "ochrance-verifier-1",
          ed448_signature: :binary.copy(<<0xE4>>, 114),
          mldsa87_signature: :binary.copy(<<0x87>>, 4_627)
        ],
        options
      )
    )
  end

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

  defp await_retired(pid), do: await_state(pid, &(&1.retiring == nil and &1.attempt == nil))

  # Model clock: three priming samples put the next boundary sample
  # in the activation position, as in the mailbox-ordering suite.
  defp prime(pid) do
    for seq <- 1..3, do: assert({:ok, _} = Live.sample(pid, seq, 0))
    pid
  end

  test "trace 1: substituted candidate digest retires, no activation, receipt pins digest" do
    pid = runner()
    assert {:ok, token} = Live.update_attested(pid, change(), receipt(), blocked(self()))
    assert_receive {:worker_started, _worker}

    send(pid, {:firmboot_prepared, token, @other_digest, :ok})
    assert_receive {:firmboot_outcome, ^token, :digest_mismatch, 0, @digest}
    await_retired(pid)
    assert {:ok, %{active_after: :v1}} = Live.sample(pid, 1, 0)
  end

  test "trace 2: replayed manifest nonce is refused at admission, no attempt created" do
    pid = runner()
    nonce = :crypto.strong_rand_bytes(32)

    assert {:ok, token} =
             Live.update_attested(pid, change(), receipt(nonce: nonce), blocked(self()))

    assert_receive {:worker_started, _worker}
    assert :ok == Live.cancel(pid, token)
    assert_receive {:firmboot_outcome, ^token, :cancelled, 0, @digest}
    await_retired(pid)

    assert {:error, :nonce_replayed} =
             Live.update_attested(pid, change(), receipt(nonce: nonce), blocked(self()))

    assert Live.status(pid).attempt == nil
  end

  test "trace 3: fresh manifest with stale token cannot release the current attempt" do
    pid = runner()
    assert {:ok, old} = Live.update_attested(pid, change(), receipt(), blocked(self()))
    assert_receive {:worker_started, _first}
    assert :ok == Live.cancel(pid, old)
    assert_receive {:firmboot_outcome, ^old, :cancelled, 0, @digest}
    await_retired(pid)

    assert {:ok, _current} = Live.update_attested(pid, change(), receipt(), blocked(self()))
    assert_receive {:worker_started, _second}
    send(pid, {:firmboot_prepared, old, @digest, :ok})
    assert %{attempt: %{phase: :preparing}} = Live.status(pid)
    assert {:ok, %{active_after: :v1}} = Live.sample(pid, 1, 0)
  end

  test "trace 4a: forged prepared with leaked token and wrong digest retires the attempt" do
    pid = runner()
    assert {:ok, token} = Live.update_attested(pid, change(), receipt(), blocked(self()))
    assert_receive {:worker_started, _worker}
    send(pid, {:firmboot_prepared, token, @other_digest, :ok})
    assert_receive {:firmboot_outcome, ^token, :digest_mismatch, 0, @digest}
  end

  test "trace 4b: forged prepared with leaked token and digest is the named residual" do
    pid = prime(runner())
    assert {:ok, token} = Live.update_attested(pid, change(), receipt(), blocked(self()))
    assert_receive {:worker_started, _worker}
    send(pid, {:firmboot_prepared, token, @digest, :ok})
    await_state(pid, &(&1.attempt != nil and &1.attempt.phase == :ready))
    assert {:ok, %{active_after: :v2}} = Live.sample(pid, 4, 0)
    assert_receive {:firmboot_outcome, ^token, :activated, 4, @digest}
  end

  test "trace 5a: prepared before the deadline activates, receipt pins digest" do
    pid = prime(runner(timeout_ms: 5_000))
    assert {:ok, token} = Live.update_attested(pid, change(), receipt())
    await_state(pid, &(&1.attempt != nil and &1.attempt.phase == :ready))
    assert {:ok, %{active_after: :v2}} = Live.sample(pid, 4, 0)
    assert_receive {:firmboot_outcome, ^token, :activated, 4, @digest}
  end

  test "trace 5b: prepared dequeued after the deadline loses, receipt pins digest" do
    pid = runner(timeout_ms: 30)
    assert {:ok, token} = Live.update_attested(pid, change(), receipt(), blocked(self()))
    assert_receive {:worker_started, _worker}
    Process.sleep(60)
    send(pid, {:firmboot_prepared, token, @digest, :ok})
    assert_receive {:firmboot_outcome, ^token, :wall_timeout, 0, @digest}
  end

  test "trace 6: guardian survivor is reaped before ready, digest does not bypass cessation" do
    pid = prime(runner())
    parent = self()

    prepare = fn ->
      worker = self()

      spawn(fn ->
        send(parent, {:survivor, self()})
        send(worker, :survivor_started)

        receive do
          :never -> :ok
        end
      end)

      receive do
        :survivor_started -> :ok
      end
    end

    assert {:ok, token} = Live.update_attested(pid, change(), receipt(), prepare)
    assert_receive {:survivor, survivor}, 1_000
    monitor = Process.monitor(survivor)
    await_state(pid, &(&1.attempt != nil and &1.attempt.phase == :ready))
    assert_receive {:DOWN, ^monitor, :process, ^survivor, _reason}, 1_000
    assert {:ok, %{active_after: :v2}} = Live.sample(pid, 4, 0)
    assert_receive {:firmboot_outcome, ^token, :activated, 4, @digest}
  end

  test "trace 7: duplicate prepared after ready does not rewind, exactly one receipt" do
    pid = prime(runner())
    assert {:ok, token} = Live.update_attested(pid, change(), receipt())
    await_state(pid, &(&1.attempt != nil and &1.attempt.phase == :ready))
    send(pid, {:firmboot_prepared, token, @digest, :ok})
    send(pid, {:firmboot_prepared, token, @other_digest, :ok})
    assert %{attempt: %{phase: :ready}} = Live.status(pid)
    assert {:ok, %{active_after: :v2}} = Live.sample(pid, 4, 0)
    assert_receive {:firmboot_outcome, ^token, :activated, 4, @digest}
    refute_receive {:firmboot_outcome, ^token, _outcome, _seq, _digest}, 50
  end

  test "trace 8: cancel during preparation, receipt carries digest, successor gated on DOWN" do
    pid = runner()
    assert {:ok, token} = Live.update_attested(pid, change(), receipt(), blocked(self()))
    assert_receive {:worker_started, _worker}
    assert :ok == Live.cancel(pid, token)
    # Successor admission is gated on the guardian DOWN; the receipt
    # is delivered on that same DOWN, so receipt-then-successor is
    # the observable order (the busy window itself is racy to sample).
    assert_receive {:firmboot_outcome, ^token, :cancelled, 0, @digest}
    await_retired(pid)
    assert {:ok, _successor} = Live.update_attested(pid, change(), receipt(), blocked(self()))
  end

  test "Checked may prepare but only an Attested receipt for the same digest activates" do
    pid = runner()
    assert {:ok, token} = Live.update_attested(pid, change(), receipt(strictness: :checked))
    await_state(pid, &(&1.attempt != nil and &1.attempt.phase == :ready_checked))

    # Samples pass; the checked candidate does not activate.
    assert {:ok, %{active_after: :v1}} = Live.sample(pid, 1, 0)
    assert {:ok, %{active_after: :v1}} = Live.sample(pid, 2, 0)

    # Wrong digest and wrong strictness are both refused.
    assert {:error, :digest_mismatch} = Live.attest(pid, token, receipt(digest: @other_digest))

    assert {:error, :not_attested} = Live.attest(pid, token, receipt(strictness: :checked))

    assert :ok == Live.attest(pid, token, receipt())
    await_state(pid, &(&1.attempt != nil and &1.attempt.phase == :ready))
    assert {:ok, %{active_after: :v2}} = Live.sample(pid, 3, 0)
    assert_receive {:firmboot_outcome, ^token, :activated, 3, @digest}
  end

  test "status exposes no digest, nonce, manifest reference or token" do
    pid = runner()
    nonce = :crypto.strong_rand_bytes(32)

    assert {:ok, _token} =
             Live.update_attested(pid, change(), receipt(nonce: nonce), blocked(self()))

    assert_receive {:worker_started, _worker}
    status = Live.status(pid)
    assert status.attempt.phase == :preparing
    refute Map.has_key?(status.attempt, :digest)
    refute Map.has_key?(status.attempt, :nonce)
    refute Map.has_key?(status.attempt, :manifest_ref)
    refute Map.has_key?(status.attempt, :token)
    refute inspect(status) =~ Base.encode16(@digest)
  end

  test "malformed digest size and unconfigured verifier fail closed at admission" do
    pid = runner()

    assert {:error, :malformed_receipt} =
             Live.update_attested(pid, change(), receipt(digest: :binary.copy(<<1>>, 32)))

    assert Live.status(pid).attempt == nil

    unconfigured = start_supervised!({Live, []}, id: :unconfigured)

    assert {:error, :verifier_not_configured} =
             Live.update_attested(unconfigured, change(), receipt())
  end

  test "consumed nonce set is bounded; eviction is the named replay residual" do
    pid = runner(nonce_limit: 2)
    nonces = for _ <- 1..3, do: :crypto.strong_rand_bytes(32)

    for nonce <- nonces do
      assert {:ok, token} =
               Live.update_attested(pid, change(), receipt(nonce: nonce), blocked(self()))

      assert_receive {:worker_started, _worker}
      assert :ok == Live.cancel(pid, token)
      assert_receive {:firmboot_outcome, ^token, :cancelled, 0, @digest}
      await_retired(pid)
    end

    # Oldest nonce has been evicted by the bound, so it is admissible
    # again: the bound prices memory against replay window, exactly.
    assert {:ok, _token} =
             Live.update_attested(pid, change(), receipt(nonce: hd(nonces)), blocked(self()))
  end

  describe "real VerifierReceipt cryptography" do
    test "canonical encoding binds every field" do
      base = receipt()

      refute VerifierReceipt.canonical(base) ==
               VerifierReceipt.canonical(receipt(digest: @other_digest))

      refute VerifierReceipt.canonical(base) ==
               VerifierReceipt.canonical(receipt(strictness: :checked))

      refute VerifierReceipt.canonical(base) ==
               VerifierReceipt.canonical(receipt(manifest_ref: "manifest-2"))
    end

    test "real Ed448 signature verifies on its leg; ML-DSA leg fails closed if unavailable" do
      {public, private} = :crypto.generate_key(:eddsa, :ed448)
      unsigned = receipt(ed448_signature: :binary.copy(<<0>>, 114))

      signature =
        :crypto.sign(:eddsa, :none, VerifierReceipt.canonical(unsigned), [private, :ed448])

      signed = %{unsigned | ed448_signature: signature}
      keys = %{ed448: public, mldsa87: :binary.copy(<<0>>, 2_592)}

      # Both signatures are required: with a dummy ML-DSA signature the
      # receipt must not verify, whether the backend lacks ML-DSA-87
      # (pinned CI toolchain) or rejects the signature.
      assert {:error, reason} = VerifierReceipt.verify(signed, keys)
      assert reason in [:mldsa87_unavailable, :mldsa87_invalid]

      # Tampering after signing fails on the Ed448 leg itself.
      tampered = %{signed | digest: @other_digest}
      assert {:error, :ed448_invalid} = VerifierReceipt.verify(tampered, keys)
    end

    test "availability is reported from the backend, not assumed" do
      availability = VerifierReceipt.availability()
      assert is_boolean(availability.ed448)
      assert is_boolean(availability.mldsa87)
    end
  end
end
