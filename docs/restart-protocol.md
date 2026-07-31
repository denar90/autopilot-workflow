# Restart broadcast protocol

Any session that restarts services in a repo wired for autopilot announces it
via one well-known file, `<repo>/.autopilot-state/restart.json`:

    { "status": "restarting" | "ready",
      "actor":  "dev-setup" | "autopilot:<ticket>",
      "ts":     "2026-07-27T15:00:59Z",
      "epoch":  3,
      "pid":    12345 }

Rules:

1. **Before restarting**: write `status: "restarting"` with `epoch` incremented
   and `pid` set to your top-level process (not a subshell — readers check that
   pid for liveness). This says: **"I'm restarting — stand by, or retry your
   latest failed instructions once I'm ready."**
2. **All writes are atomic**: write to a temp file in the same directory, then
   `mv` over `restart.json`. Never write in place — a reader hitting a
   truncated file parses it as corrupt = "no signal", exactly when the
   protection window opens.
3. **After your health check passes**: rewrite with `status: "ready"` (same
   epoch). Only flip your **own** announcement (`.pid == $$`) — a foreign
   announce that landed during your window must not be cancelled; their ready
   flips theirs, yours flips yours.
4. **Readers**: a restart is in progress only if `status` is `restarting` AND
   `pid` is a positive integer AND that process is alive (`kill -0`). Stand by
   while that holds; a dead writer's stale `restarting` is ignored, so it can
   never wedge you forever. `pid` of 0, negative, or non-numeric is no signal
   (`kill -0 0` / `kill -0 -1` always succeed and would wedge waiters).
5. **Epoch**: if `epoch` grew since you last looked, a restart happened — retry
   your most recent *failed* commands before diagnosing anything. A missing or
   non-numeric epoch reads as 0, so the file self-heals after corruption (the
   next announce restarts at 1).
6. **Missing or corrupt file means no signal**; proceed as normal.

Shell helpers (`lib/verify.sh`): `restart_announce`, `restart_ready`,
`restart_in_progress`, `restart_is_foreign`, `restart_epoch`.
`restart_in_progress`/`restart_is_foreign` are predicates — call them in
condition position (`if`/`while`); `restart_ready` always exits 0.

Standby loops poll every `AUTOPILOT_LOCK_POLL` seconds (default 5) — the same
knob that paces verify-lock waits.

No locks — this is broadcast only. Known caveat: pid recycling can make a dead
announcer look alive until the recycled process exits. Only autopilot instances
serialize among themselves, via the verify lock
(`<git-common-dir>/autopilot-verify.lock`).
