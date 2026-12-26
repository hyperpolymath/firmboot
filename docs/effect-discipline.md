# Prepare effect discipline: cessation of the tracked tree

Status: implemented for the cooperative case, limits named below.
This document states exactly what retirement acknowledges, because
the previous protocol acknowledged less than its wording suggested.

## The counterexample that forced this

`prepare` was an arbitrary closure run in one monitored, linked
worker. It could spawn an unlinked process and block. On cancel, the
resident killed the worker, the worker's `DOWN` cleared the retiring
slot, a successor was admitted, and the spawned process was still
alive and acting. Kill plus `DOWN` acknowledged one pid's death, not
cessation of the computation that pid had started. The same survivor
could write ETS, message named processes, or hold a port. Cancel
also replied `:ok` before the `DOWN`, so external observers were
told "cancelled" while the worker could still act.

Heap isolation is not effect isolation. That sentence is the whole
problem; the rest of this document is the boundary of the fix.

## What is enforced now

Each attempt runs under `Firmboot.PrepareGuardian`:

1. The guardian spawns the worker and, before releasing it to run
   `prepare`, traces it with `:procs` and `:set_on_spawn`. Every
   process spawned by the worker or by any descendant, linked or
   not, is reported to the guardian and inherits the tracing.
2. On a prepared result, the guardian kills every tracked descendant
   still alive and forwards the result only once the tracked set is
   empty and its trace mailbox is drained. A candidate cannot become
   ready while preparation helpers still act.
3. On cancel, tick timeout, or wall timeout, the resident asks the
   guardian to retire instead of killing it. The guardian kills the
   worker and every tracked descendant and exits only once the tree
   is dead. The retiring slot, successor admission, and the outcome
   receipt all wait for the guardian's `DOWN`.
4. On worker death without a result, the guardian reaps the tree and
   forwards `worker_failed`. On resident death, the guardian reaps
   the tree and exits silently.
5. `cancel/2` returning `:ok` means retirement was accepted. The
   outcome receipt `{:firmboot_outcome, token, outcome, after_seq}`
   is the cessation acknowledgement for the tracked tree.

Consequences that follow from BEAM ownership, not from extra code:
ETS tables owned by reaped processes are deleted unless an heir was
set, and ports owned by reaped processes are closed.

## What is not enforced, by name

- **Not a sandbox.** `prepare` is trusted, cooperative code in the
  same VM with full BEAM powers. A hostile closure can clear its
  trace flags, kill the guardian or the resident, read state, or
  spawn on another node. Containing hostile code needs a different
  boundary: a data-only preparation specification executed by
  registered, allowlisted code, or a separate OS process. Neither
  is claimed here.
- **Not rollback.** Writes already made to shared state (public ETS,
  named processes, files, network) are not undone. The discipline
  stops the tracked tree acting further; it does not erase effects
  already performed. A test pins this limit.
- **Ports are closed, external programs are not governed.** Closing
  a port does not kill an external program that daemonised or
  ignores its stdin closing.
- **Guardian death is tree leakage.** If the guardian itself is
  killed or crashes, the resident resolves the attempt as
  `worker_failed` and the tracked set is lost. The guardian is small
  and runs no caller code, but the failure mode is named, not hidden.
- **No resource bound.** A cooperative but fork-happy `prepare` can
  create tracked processes faster than they are reaped; tracing
  reports go to the guardian's mailbox, not the resident's, but no
  descendant cap or heap bound is imposed in this slice.
- **Reaping time counts against the wall deadline.** A prepared
  result is forwarded after reaping, so a slow tree can turn a
  timely preparation into `wall_timeout`. At the deadline both
  resolutions were already legitimate nondeterministic outcomes; the
  receipt pins which happened.

## Options considered and why they were not the slice

| Option | Verdict |
|---|---|
| Static allowlist scan of the closure | Unsound in-VM: aliases, `apply/3`, captured funs, and NIFs bypass any scan. |
| Capability context (`ctx.spawn`, `ctx.ets`) | Cooperative only, and changes the `prepare` API; direct `spawn` still bypasses it. A future API may still offer it for clarity. |
| Linked children only | Normal worker exit does not kill linked children; kill propagates only to non-trapping links; unlinked spawn bypasses entirely. |
| Process group / `pg` | Group leader is an IO concept and `pg` is membership, not ownership. BEAM has no process-group kill. |
| Supervisor-owned children | Owns only children registered with it; arbitrary `spawn` in the closure bypasses it, same cooperation assumption with more machinery. |
| Guardian with `:set_on_spawn` tracing | Chosen: catches unlinked descendants without an API change, keeps trace traffic out of the resident mailbox, and makes the existing retiring gate and receipt mean cessation. |
| Data-only spec / registered prepare | The enforceable direction for untrusted preparation, and the natural bridge shape (a manifest names the preparation; no closure crosses). Larger API change; not this slice. |
| Separate node or OS process | The real sandbox boundary. Distribution still trusts the peer node; an OS process is the honest version. Priced as future work, not smuggled in. |

## Contract for `prepare` authors

`prepare` must be disposable: it may spawn helpers, and they will be
killed when the attempt resolves, including on success. It must not
expect descendants, ETS tables, or ports to outlive the attempt, and
must not write shared state it would need rolled back. If a future
preparation genuinely needs a surviving effect, that effect belongs
in the admitted update or in a registered, named step, not in a
helper process that outlives its attempt.
