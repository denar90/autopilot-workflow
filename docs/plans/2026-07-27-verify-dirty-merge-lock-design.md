# Verify: dirty-tree merge, cross-instance lock, restart broadcast — design

Extends the `--verify` pipeline (see `2026-07-27-verify-pipeline-design.md`) for
shared dev environments: the source repo may carry WIP, and multiple autopilot
instances (plus a human dev-setup session) may merge into local main and
restart services concurrently.

## 1. Dirty-tree merge (WIP-safe, in-place)

`verify_merge_to_local_main` no longer refuses a dirty source repo.

- Checkout and `merge --no-ff` run in-place over the WIP. Git is the safety
  net: both refuse when WIP overlaps files they would touch. On refusal return
  the existing precondition code `1` — "WIP overlaps merged files — commit or
  stash just those files" — nothing changed.
- The pre-flight dirty check downgrades to `log_warn` so the log records that
  verify ran over a dirty tree.
- Rollback becomes WIP-safe. `verify_reset_local_main` uses `git reset --keep`
  (moves main back, preserves uncommitted changes, refuses rather than
  clobbers). If `--keep` refuses: auto-stash (incl. untracked) → `reset --hard`
  → `stash pop`. Invariant: **a failed verify never destroys WIP.**
- Consequence (accepted): `AUTOPILOT_VERIFY_CMD` and the health check run
  against main **plus WIP**. A verify failure may be caused by the WIP; the
  failure log notes the tree was dirty.

## 2. Cross-instance verify lock (standby + auto-start)

New helpers in `lib/verify.sh`; `bin/autopilot` wraps the whole verify phase
(merge → verify cmd → env health → browser-verify → rollback/cleanup).

- **Location:** `$SOURCE_REPO/.git/autopilot-verify.lock/` — a directory;
  `mkdir` is atomic and portable (no `flock` on macOS, bash 3.2).
- **Acquire:** try `mkdir`; on success write `owner` (PID, ticket, ISO ts,
  hostname). On failure enter **standby**: poll every 5s, heartbeat log every
  ~60s, start the instant the lock frees. No overall timeout by design.
- **Stale reclaim:** each poll checks the owner PID with `kill -0`; a dead
  holder's lock is removed and taken over (logged).
- **Release:** remove the dir; wired via `trap` on EXIT/INT/TERM inside the
  verify block so success, failure+rollback, and Ctrl-C all release.
- **Re-entrancy:** owner PID == our PID (resumed run) → proceed.
- **Ordering:** the lock is taken *before* reading the pre-merge backup SHA,
  so standby instances compute restore points from the main the previous
  holder left behind — restore points cannot interleave.

## 3. Restart broadcast protocol (no locks for dev-setup)

One well-known file: `$SOURCE_REPO/.autopilot-state/restart.json`.

```json
{ "status": "restarting" | "ready",
  "actor": "dev-setup" | "autopilot:<ticket>",
  "ts": "2026-07-27T15:00:59Z",
  "epoch": 3 }
```

`epoch` increments on every `restarting` write; readers compare epochs to
detect "a restart happened since I last looked".

**Writers**
- dev-setup skill (template addition for `autopilot-bootstrap`-scaffolded
  skills): write `restarting` before touching services, `ready` (same epoch)
  after health passes — the literal "I'm restarting — standby / retry your
  latest failed instructions" announcement.
- autopilot verify: writes the same pair around its merge + env-reload window.

**Readers (autopilot)**
- `env_healthy` pre-check: `status == restarting` with a live writer →
  standby-poll instead of failing the health check.
- Browser-verify prompt: record epoch at start; if it changes mid-run, mark
  affected steps "rerun required — env restarted" and retry once instead of
  reporting false failures.
- dev-setup template note: sessions seeing a newer epoch retry their most
  recent *failed* commands before diagnosing.

Corrupt or missing file = no signal; behaviour degrades to today's.

## Decisions log

- Merge in-place over dirty tree (not auto-stash, not a --force flag) — git's
  overlap refusal is the guard; rollback must be WIP-safe.
- Lock covers the whole verify phase; waiters standby and auto-start (no
  fail-fast, no timeout).
- dev-setup does not lock — broadcast-only via restart.json.
