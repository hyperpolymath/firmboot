defmodule Firmboot.VerifierReceipt do
  @moduledoc """
  Canonical Ochránce verifier receipt for the firmboot bridge.

  A receipt is the verifier's warrant, not admission: warrant is not
  factive, so the resident still decides admission, consumes the
  manifest nonce, and binds the digest through preparation to the
  frame boundary. The receipt binds exactly:

    * `digest` — 64-byte BLAKE3 XOF candidate digest, opaque binary;
    * `manifest_ref` — the Ochránce manifest the verifier checked;
    * `nonce` — manifest nonce, consumed by the resident at admission;
    * `strictness` — `:checked` (may prepare) or `:attested`
      (required to activate);
    * `verifier_key_id` — which verifier key pair signed.

  Both signatures are required, over the same canonical encoding:
  Ed448 and ML-DSA-87. There is no one-signature fallback. If either
  algorithm is unavailable in the runtime crypto backend, verification
  fails closed with `:ed448_unavailable` or `:mldsa87_unavailable`
  rather than weakening to the signature that happens to work.

  Availability, checked 26/12/2026: Ed448 is provided by Erlang/OTP
  `crypto` (`:eddsa` with `:ed448`) on the pinned toolchain. ML-DSA
  (`:mldsa87` in `crypto:verify/5`) requires OTP 28.1 or later built
  against OpenSSL 3.5 or later; the pinned CI toolchain (Debian 13,
  Elixir 1.18.3) does not provide it, so on that toolchain every
  receipt fails closed at the ML-DSA step and the dual-signature
  receipt is not yet earned there. `availability/0` reports what the
  running backend actually offers.

  ML-KEM-1024 is deliberately absent: it is a key-encapsulation
  mechanism for confidential transport, never admission evidence, and
  no KEM output is accepted anywhere in this module.
  """

  @enforce_keys [
    :digest,
    :manifest_ref,
    :nonce,
    :strictness,
    :verifier_key_id,
    :ed448_signature,
    :mldsa87_signature
  ]
  defstruct [
    :digest,
    :manifest_ref,
    :nonce,
    :strictness,
    :verifier_key_id,
    :ed448_signature,
    :mldsa87_signature
  ]

  @type strictness :: :checked | :attested
  @type t :: %__MODULE__{
          digest: binary(),
          manifest_ref: binary(),
          nonce: binary(),
          strictness: strictness(),
          verifier_key_id: binary(),
          ed448_signature: binary(),
          mldsa87_signature: binary()
        }
  @type keys :: %{ed448: binary(), mldsa87: binary()}

  @doc """
  Behaviour for receipt verification, so the resident's binding logic
  can be exercised in tests without pretending a test double is
  cryptography. The production implementation is this module; any
  other implementation must not be configured outside tests.
  """
  @callback verify(t(), keys()) :: :ok | {:error, term()}

  @behaviour __MODULE__

  @digest_bytes 64
  @ed448_signature_bytes 114
  @mldsa87_signature_bytes 4_627
  @domain "firmboot-verifier-receipt/v1"

  @doc "Digest size in bytes: 64-byte BLAKE3 XOF output, opaque binary."
  def digest_bytes, do: @digest_bytes

  @doc """
  Canonical signing encoding. Length-prefixed fields under a domain
  separator, so no field boundary can be shifted to make one receipt
  parse as another. Signatures are not part of the signed bytes.
  """
  def canonical(%__MODULE__{} = receipt) do
    IO.iodata_to_binary([
      @domain,
      field(receipt.digest),
      field(receipt.manifest_ref),
      field(receipt.nonce),
      <<strictness_byte(receipt.strictness)>>,
      field(receipt.verifier_key_id)
    ])
  end

  defp field(binary) when is_binary(binary),
    do: <<byte_size(binary)::unsigned-big-32, binary::binary>>

  defp strictness_byte(:checked), do: 1
  defp strictness_byte(:attested), do: 2

  @doc """
  Shape validation only: sizes and strictness, no cryptography.
  Returns `:ok` or `{:error, :malformed_receipt}`.
  """
  def validate(%__MODULE__{} = receipt) do
    cond do
      not (is_binary(receipt.digest) and byte_size(receipt.digest) == @digest_bytes) ->
        {:error, :malformed_receipt}

      not (is_binary(receipt.manifest_ref) and byte_size(receipt.manifest_ref) in 1..256) ->
        {:error, :malformed_receipt}

      not (is_binary(receipt.nonce) and byte_size(receipt.nonce) in 16..64) ->
        {:error, :malformed_receipt}

      receipt.strictness not in [:checked, :attested] ->
        {:error, :malformed_receipt}

      not (is_binary(receipt.verifier_key_id) and
               byte_size(receipt.verifier_key_id) in 1..128) ->
        {:error, :malformed_receipt}

      not (is_binary(receipt.ed448_signature) and
               byte_size(receipt.ed448_signature) == @ed448_signature_bytes) ->
        {:error, :malformed_receipt}

      not (is_binary(receipt.mldsa87_signature) and
               byte_size(receipt.mldsa87_signature) == @mldsa87_signature_bytes) ->
        {:error, :malformed_receipt}

      true ->
        :ok
    end
  end

  def validate(_other), do: {:error, :malformed_receipt}

  @doc """
  Verify both signatures over the canonical encoding. Both are
  required; an unavailable algorithm fails closed, never open.
  """
  @impl true
  def verify(%__MODULE__{} = receipt, %{ed448: ed448_key, mldsa87: mldsa87_key}) do
    with :ok <- validate(receipt),
         :ok <- verify_ed448(receipt, ed448_key),
         :ok <- verify_mldsa87(receipt, mldsa87_key) do
      :ok
    end
  end

  def verify(%__MODULE__{}, _keys), do: {:error, :verifier_not_configured}
  def verify(_receipt, _keys), do: {:error, :malformed_receipt}

  defp verify_ed448(receipt, public_key) when is_binary(public_key) do
    if :crypto.verify(:eddsa, :none, canonical(receipt), receipt.ed448_signature, [
         public_key,
         :ed448
       ]) do
      :ok
    else
      {:error, :ed448_invalid}
    end
  rescue
    _error -> {:error, :ed448_unavailable}
  end

  defp verify_ed448(_receipt, _public_key), do: {:error, :verifier_not_configured}

  defp verify_mldsa87(receipt, public_key) when is_binary(public_key) do
    if :crypto.verify(:mldsa87, :none, canonical(receipt), receipt.mldsa87_signature, [
         public_key
       ]) do
      :ok
    else
      {:error, :mldsa87_invalid}
    end
  rescue
    _error -> {:error, :mldsa87_unavailable}
  end

  defp verify_mldsa87(_receipt, _public_key), do: {:error, :verifier_not_configured}

  @doc """
  What the running crypto backend actually offers. Reported, never
  assumed: a `false` here means receipts fail closed on that leg.
  """
  def availability do
    public_keys =
      case :crypto.supports()[:public_keys] do
        list when is_list(list) -> list
        _other -> []
      end

    curves =
      case :crypto.supports()[:curves] do
        list when is_list(list) -> list
        _other -> []
      end

    %{
      ed448: :eddsa in public_keys and :ed448 in curves,
      mldsa87: :mldsa87 in public_keys
    }
  rescue
    _error -> %{ed448: false, mldsa87: false}
  end
end
