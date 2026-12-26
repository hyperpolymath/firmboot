# Ochránce bridge: manifest-digest binding

Status: binding implemented and falsification-tested; dual-signature
receipt not yet earned on the pinned toolchain (exact blocker below).
Attested = admitted = prepared is therefore a tested binding with
named residuals, not a composition proof over Ochránce's Idris2 core.
That proof is the following rung.

Decisions (Jonathan, 26/12/2026): 64-byte BLAKE3 XOF digest as opaque
binary; manifest nonce consumed at admission in a bounded set, no
timestamp window; Checked may prepare, Attested required to activate;
verifier receipt route, dual-signed Ed448 + ML-DSA-87, both required;
ML-KEM-1024 only for confidential transport, never admission evidence
(not implemented here, no transport seam needs it yet).

## Shape

`Firmboot.VerifierReceipt` is the canonical receipt: digest,
manifest reference, nonce, strictness and verifier key identity,
length-prefixed under a domain separator, signed by both algorithms
over the same bytes. Warrant is not factive: the receipt does not
admit. `Firmboot.Live.update_attested/4` is the resident's admission
act: it validates shape, refuses a consumed nonce, verifies both
signatures through the configured verifier, and only then consumes
the nonce and binds the digest into the attempt beside the token.
`status/1` exposes none of digest, nonce, manifest reference or token.

The guardian forwards `{:firmboot_prepared, token, digest, result}`
only after reaping the tracked preparation tree. The resident accepts
ready only when the prepared digest equals the admitted digest; a
mismatch retires as `:digest_mismatch`. A Checked receipt reaches
`:ready_checked` without installing the pending update;
`Live.attest/3` accepts a second, Attested receipt for the same
digest and manifest reference, with a fresh nonce, and only then
installs pending. Activation rechecks strictness and the prepared
digest at the frame boundary. The outcome receipt for an attested
attempt is `{:firmboot_outcome, token, outcome, after_seq, digest}`,
so the caller holds the pinned fibre point; plain `update/3`
attempts keep the original four-element receipt.

## Crypto availability, checked 26/12/2026

- Ed448: real on the pinned toolchain via Erlang/OTP `crypto`
  (`:eddsa` with `:ed448`); exercised with a real key pair in
  `bridge_binding_test.exs`, including tamper rejection.
- ML-DSA-87: `:mldsa87` in `crypto:verify/5` requires OTP 28.1 or
  later built against OpenSSL 3.5 or later. The pinned CI toolchain
  (Debian 13 container, Elixir 1.18.3) does not provide it, so
  verification fails closed with `:mldsa87_unavailable` there. No
  one-signature fallback exists: on that toolchain no attested
  attempt can be admitted through the production verifier, which is
  the honest state until the toolchain pin moves.
- Ochránce side: the current FFI surface
  (`ochrance-core/Ochrance/FFI/Crypto.idr`) offers 32-byte BLAKE3 and
  Ed25519 only. Producing 64-byte BLAKE3 XOF digests and Ed448 +
  ML-DSA-87 receipt signatures is Ochránce-side work still owed;
  nothing here claims it exists.

The resident's binding logic is tested through the verifier
behaviour with a clearly labelled test double; the production
default is `Firmboot.VerifierReceipt` itself. A test double must
never be configured outside tests.

## Residuals, named

- Leaked token plus leaked digest can still forge prepared and reach
  ready: capability secrecy, not sender authentication (trace 4b
  pins it).
- The consumed-nonce set is bounded (`nonce_limit`, default 1024);
  an evicted nonce is admissible again. The bound prices memory
  against replay window.
- Verifier key management and trust root are configuration, not
  solved here: `verifier_keys` must be provisioned by the operator,
  and an unconfigured resident refuses attested updates.
- Composition over Ochránce's Idris2 core remains unproved.
