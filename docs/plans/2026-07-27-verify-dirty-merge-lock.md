# Verify Dirty-Merge + Lock + Restart Broadcast Implementation Plan

> **For Claude:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task.

**Goal:** Let several autopilot instances merge into the same (possibly dirty) local main and verify serially — WIP is never destroyed, instances queue on a standby lock, and service restarts are broadcast so sessions recheck instead of misdiagnosing.

**Architecture:** All logic lands in `lib/verify.sh` (pure bash 3.2, no flock/GNU-isms) with bats tests over throwaway git fixture repos. `bin/autopilot` wires it: lock around the whole verify block (release folded into the two existing traps), restart.json events around the merge+env window, standby before health checks. Design: `docs/plans/2026-07-27-verify-dirty-merge-lock-design.md`.

**Tech Stack:** bash 3.2, git, jq, bats (tests in `tests/`, run with `bats tests/`).

---

**Conventions for every task:** run tests from repo root as `bats tests/test_verify.bats`. All new shell code must run on macOS bash 3.2: no `declare -A`, no `${var,,}`, no `flock`, no `mapfile`. Use `log_info/log_warn/log_err` from `lib/ui.sh` (already sourced before `lib/verify.sh`).

### Task 1: Git fixture helper for verify tests

**Files:**
- Modify: `tests/helpers.bash`

**Step 1: Add the fixture (no test yet — it's test infrastructure)**

Append to `tests/helpers.bash`:

```bash
# make_src_repo — build a throwaway source repo in $TMP/src with:
#   main:  file.txt = "base", other.txt = "keep"
#   feat:  file.txt gets a second line ("feat change")
# Prints the repo path. Callers pre-create $TMP.
make_src_repo() {
  local r="$TMP/src"
  git init -q "$r"
  git -C "$r" config user.email test@test
  git -C "$r" config user.name test
  git -C "$r" checkout -q -b main 2>/dev/null || true
  printf 'base\n' > "$r/file.txt"
  printf 'keep\n' > "$r/other.txt"
  git -C "$r" add -A && git -C "$r" commit -q -m base
  git -C "$r" checkout -q -b feat
  printf 'base\nfeat change\n' > "$r/file.txt"
  git -C "$r" commit -q -am feat
  git -C "$r" checkout -q main
  printf '%s\n' "$r"
}
```

**Step 2: Smoke-check it**

Run: `cd /Users/artemdenysov/projects/autopilot_sh && TMP=$(mktemp -d) bash -c 'source tests/helpers.bash; r=$(make_src_repo); git -C "$r" log --oneline main feat | wc -l'`
Expected: a number ≥ 2, no errors.

**Step 3: Commit**

```bash
git add tests/helpers.bash
git commit -m "test: git fixture repo helper for verify merge/lock tests"
```

### Task 2: WIP-safe rollback (`verify_reset_local_main`)

**Files:**
- Modify: `lib/verify.sh:48-54`
- Test: `tests/test_verify.bats`

**Step 1: Write the failing tests**

Append to `tests/test_verify.bats`:

```bash
@test "verify_reset_local_main preserves non-overlapping WIP (reset --keep path)" {
  r=$(make_src_repo)
  backup=$(git -C "$r" rev-parse main)
  git -C "$r" merge -q --no-ff feat -m m
  printf 'wip\n' > "$r/wip.txt"                # untracked WIP
  printf 'keep\nwip\n' > "$r/other.txt"        # tracked WIP, untouched by merge
  verify_reset_local_main "$r" "$backup"
  [ "$(git -C "$r" rev-parse main)" = "$backup" ]
  [ "$(cat "$r/wip.txt")" = "wip" ]
  grep -q wip "$r/other.txt"
}

@test "verify_reset_local_main preserves WIP on merge-touched file (stash fallback)" {
  r=$(make_src_repo)
  backup=$(git -C "$r" rev-parse main)
  git -C "$r" merge -q --no-ff feat -m m
  printf 'base\nfeat change\nwip line\n' > "$r/file.txt"   # WIP on file the reset touches
  verify_reset_local_main "$r" "$backup"
  [ "$(git -C "$r" rev-parse main)" = "$backup" ]
  grep -q "wip line" "$r/file.txt"             # WIP survived (stash pop may leave conflict markers; line must exist)
}

@test "verify_reset_local_main does not pop a pre-existing stash" {
  r=$(make_src_repo)
  printf 'stashed\n' >> "$r/other.txt"
  git -C "$r" stash push -q -m preexisting
  backup=$(git -C "$r" rev-parse main)
  git -C "$r" merge -q --no-ff feat -m m
  verify_reset_local_main "$r" "$backup"       # clean tree: nothing to stash, must not pop
  [ "$(git -C "$r" stash list | wc -l | tr -d ' ')" = "1" ]
}
```

**Step 2: Run to verify the new tests fail**

Run: `bats tests/test_verify.bats`
Expected: first two FAIL (current `reset --hard` destroys WIP; second may also fail), third may pass by luck — confirm at least the first two fail.

**Step 3: Replace the implementation**

In `lib/verify.sh`, replace `verify_reset_local_main` (lines 48–54) with:

```bash
# verify_reset_local_main <source_repo> <backup_sha>
# Undo a verify-merge: abort any in-progress merge, then move main back to
# <backup> WITHOUT destroying WIP. `reset --keep` preserves uncommitted changes
# and refuses to clobber; if it refuses, stash WIP (incl. untracked), hard-reset,
# and restore the stash. Invariant: a failed verify never destroys WIP.
verify_reset_local_main() {
  local repo="$1" backup="$2" before after
  git -C "$repo" merge --abort >/dev/null 2>&1 || true
  git -C "$repo" reset --keep "$backup" >/dev/null 2>&1 && return 0
  before=$(git -C "$repo" stash list 2>/dev/null | wc -l)
  git -C "$repo" stash push -u -m "autopilot-verify rollback WIP guard" >/dev/null 2>&1 || true
  after=$(git -C "$repo" stash list 2>/dev/null | wc -l)
  git -C "$repo" reset --hard "$backup" >/dev/null 2>&1
  if [ "$after" -gt "$before" ]; then
    git -C "$repo" stash pop >/dev/null 2>&1 \
      || log_warn "WIP left stashed (pop conflicted) — run 'git stash pop' in $repo."
  fi
}
```

**Step 4: Run tests**

Run: `bats tests/test_verify.bats`
Expected: all PASS. Note: in the stash-fallback test, if `stash pop` conflicts the WIP line still exists in the file (conflict markers are acceptable there).

**Step 5: Commit**

```bash
git add lib/verify.sh tests/test_verify.bats
git commit -m "feat(verify): WIP-safe rollback — reset --keep with stash fallback"
```

### Task 3: Allow dirty-tree merge in `verify_merge_to_local_main`

**Files:**
- Modify: `lib/verify.sh:20-46`
- Test: `tests/test_verify.bats`

**Step 1: Write the failing tests**

Append to `tests/test_verify.bats`:

```bash
@test "verify_merge_to_local_main merges over non-overlapping WIP" {
  r=$(make_src_repo)
  printf 'wip\n' > "$r/wip.txt"
  run verify_merge_to_local_main "$r" feat
  [ "$status" -eq 0 ]
  grep -q "feat change" "$r/file.txt"          # merged
  [ "$(cat "$r/wip.txt")" = "wip" ]            # WIP intact
}

@test "verify_merge_to_local_main returns 1 and changes nothing when WIP overlaps" {
  r=$(make_src_repo)
  printf 'base\nlocal wip\n' > "$r/file.txt"   # WIP on the file feat changes
  before=$(git -C "$r" rev-parse main)
  run verify_merge_to_local_main "$r" feat
  [ "$status" -eq 1 ]
  [ "$(git -C "$r" rev-parse main)" = "$before" ]
  grep -q "local wip" "$r/file.txt"            # WIP untouched
  [ ! -e "$r/.git/MERGE_HEAD" ]                # not left mid-merge
}

@test "verify_merge_to_local_main still returns 2 on real conflicts (clean tree)" {
  r=$(make_src_repo)
  printf 'base\nmain change\n' > "$r/file.txt"
  git -C "$r" commit -q -am "main side"
  run verify_merge_to_local_main "$r" feat
  [ "$status" -eq 2 ]
  [ -e "$r/.git/MERGE_HEAD" ]                  # left mid-merge for the resolver
}
```

**Step 2: Run to verify they fail**

Run: `bats tests/test_verify.bats`
Expected: the two WIP tests FAIL (current code returns 1 on any dirty tree). The conflict test should already pass — keep it as a regression guard.

**Step 3: Rewrite the function**

Replace `verify_merge_to_local_main` in `lib/verify.sh` with:

```bash
# verify_merge_to_local_main <source_repo> <branch>
# Merge <branch> into the source repo's LOCAL main, guarded so a failure never
# leaves main half-merged and NEVER pushes. WIP in the repo is allowed: checkout
# and merge run in-place, and git itself refuses when WIP overlaps files they
# would touch (nothing changes on refusal). On success stdout is the pre-merge
# main SHA (a restore point). Returns:
#   0  clean merge (main now contains the branch)
#   2  merge hit conflicts — main is left mid-merge for the caller's resolver
#      phase; on any later failure the caller resets to the printed backup SHA
#   1  a precondition failed (WIP overlap, unknown branch) — nothing changed
verify_merge_to_local_main() {
  local repo="$1" branch="$2" main backup
  main=$(default_branch "$repo")
  if [[ -n "$(git -C "$repo" status --porcelain 2>/dev/null)" ]]; then
    log_warn "Source repo $repo has WIP — merging in-place (git refuses on overlap)."
  fi
  git -C "$repo" rev-parse --verify "$branch" >/dev/null 2>&1 \
    || { log_err "Branch '$branch' not found in $repo."; return 1; }
  backup=$(git -C "$repo" rev-parse "$main" 2>/dev/null) \
    || { log_err "Local branch '$main' not found in $repo."; return 1; }
  printf '%s\n' "$backup"    # restore point for the caller
  git -C "$repo" checkout "$main" >/dev/null 2>&1 \
    || { log_err "Could not checkout '$main' in $repo — WIP overlaps branch differences, or it's checked out elsewhere."; return 1; }
  if git -C "$repo" merge --no-ff "$branch" -m "verify-merge: $branch" >/dev/null 2>&1; then
    return 0
  fi
  # Distinguish a mid-merge conflict (resolver's job) from an outright refusal
  # (WIP overlaps merged files — git aborted, tree untouched).
  [[ -e "$repo/.git/MERGE_HEAD" ]] && return 2
  log_err "Merge refused — WIP overlaps files '$branch' changes. Commit or stash just those files."
  return 1
}
```

Also update the file's header comment (lines 2–4): the merge is no longer blocked by a dirty tree; it is WIP-safe.

**Step 4: Run tests**

Run: `bats tests/test_verify.bats`
Expected: all PASS.

**Step 5: Commit**

```bash
git add lib/verify.sh tests/test_verify.bats
git commit -m "feat(verify): allow in-place merge over dirty source repo (git guards overlap)"
```

### Task 4: Cross-instance verify lock with standby

> **Errata (from Task 3 review):** the code below hardcodes `$repo/.git/…`,
> which breaks when the source repo is a linked worktree (`.git` is a file).
> Implement the lock dir as `$(git -C "$repo" rev-parse --git-common-dir)/autopilot-verify.lock`
> (resolve once into a local, note --git-common-dir may print a relative path —
> resolve against `$repo`). Tests on the primary-checkout fixture may still
> assert via `$r/.git/…`, which is the same location there.

**Files:**
- Modify: `lib/verify.sh` (append)
- Test: `tests/test_verify.bats`

**Step 1: Write the failing tests**

Append to `tests/test_verify.bats`:

```bash
@test "verify_lock_acquire takes a free lock and records owner pid" {
  r=$(make_src_repo)
  verify_lock_acquire "$r" TICK-1
  [ -d "$r/.git/autopilot-verify.lock" ]
  [ "$(sed -n 1p "$r/.git/autopilot-verify.lock/owner")" = "$$" ]
}

@test "verify_lock_acquire is re-entrant for the same pid" {
  r=$(make_src_repo)
  verify_lock_acquire "$r" TICK-1
  run verify_lock_acquire "$r" TICK-1
  [ "$status" -eq 0 ]
}

@test "verify_lock_acquire reclaims a stale lock (dead owner pid)" {
  r=$(make_src_repo)
  mkdir "$r/.git/autopilot-verify.lock"
  sh -c 'echo $$' > /dev/null   # spawn+reap a pid
  ( sleep 0.01 ) & deadpid=$!
  wait "$deadpid"
  printf '%s\nOTHER-TICKET\n' "$deadpid" > "$r/.git/autopilot-verify.lock/owner"
  AUTOPILOT_LOCK_POLL=1 run verify_lock_acquire "$r" TICK-2
  [ "$status" -eq 0 ]
  [ "$(sed -n 2p "$r/.git/autopilot-verify.lock/owner")" = "TICK-2" ]
}

@test "verify_lock_acquire stands by until a live holder releases" {
  r=$(make_src_repo)
  sleep 30 & holder=$!
  mkdir "$r/.git/autopilot-verify.lock"
  printf '%s\nHOLDER\n' "$holder" > "$r/.git/autopilot-verify.lock/owner"
  ( sleep 2; rm -rf "$r/.git/autopilot-verify.lock" ) &
  start=$SECONDS
  AUTOPILOT_LOCK_POLL=1 verify_lock_acquire "$r" TICK-3
  waited=$((SECONDS - start))
  kill "$holder" 2>/dev/null || true
  [ "$waited" -ge 1 ]                            # actually stood by
  [ "$(sed -n 2p "$r/.git/autopilot-verify.lock/owner")" = "TICK-3" ]
}

@test "verify_lock_release removes only our own lock" {
  r=$(make_src_repo)
  verify_lock_acquire "$r" TICK-1
  verify_lock_release "$r"
  [ ! -d "$r/.git/autopilot-verify.lock" ]
  mkdir "$r/.git/autopilot-verify.lock"
  printf '%s\n' "999999" > "$r/.git/autopilot-verify.lock/owner"
  verify_lock_release "$r"
  [ -d "$r/.git/autopilot-verify.lock" ]         # not ours — left alone
}
```

**Step 2: Run to verify they fail**

Run: `bats tests/test_verify.bats`
Expected: new tests FAIL with "command not found".

**Step 3: Implement**

Append to `lib/verify.sh`:

```bash
# ---- cross-instance verify lock -------------------------------------------
# Serializes the whole verify phase (merge → verify cmd → env health → browser)
# across autopilot instances sharing one source repo. mkdir is the atomic
# primitive (no flock on macOS bash 3.2). Waiters stand by and start the moment
# the lock frees; a dead holder's lock is reclaimed. Poll every
# AUTOPILOT_LOCK_POLL seconds (default 5), heartbeat-log every ~60s.

# verify_lock_acquire <source_repo> <ticket> — blocks until the lock is ours.
verify_lock_acquire() {
  local repo="$1" ticket="$2" lock="$1/.git/autopilot-verify.lock"
  local poll="${AUTOPILOT_LOCK_POLL:-5}" waited=0 opid otick
  while ! mkdir "$lock" 2>/dev/null; do
    opid=$(sed -n 1p "$lock/owner" 2>/dev/null)
    otick=$(sed -n 2p "$lock/owner" 2>/dev/null)
    if [[ -n "$opid" && "$opid" == "$$" ]]; then
      return 0                                   # re-entrant (resumed run)
    fi
    if [[ -n "$opid" ]] && ! kill -0 "$opid" 2>/dev/null; then
      log_warn "Reclaiming stale verify lock (holder ${otick:-?}/pid $opid is dead)."
      # mv-then-remove so two waiters can't both delete a freshly re-taken lock
      mv "$lock" "$lock.stale.$$" 2>/dev/null && rm -rf "$lock.stale.$$"
      continue
    fi
    if [ $((waited % 60)) -eq 0 ]; then
      log_info "Verify lock held by ${otick:-?} (pid ${opid:-?}) — standing by…"
    fi
    sleep "$poll"; waited=$((waited + poll))
  done
  { printf '%s\n' "$$"; printf '%s\n' "$ticket"; date -u +%Y-%m-%dT%H:%M:%SZ; hostname; } > "$lock/owner"
  VERIFY_LOCK_REPO="$repo"
}

# verify_lock_release <source_repo> — remove the lock iff we own it.
verify_lock_release() {
  local lock="$1/.git/autopilot-verify.lock"
  [[ "$(sed -n 1p "$lock/owner" 2>/dev/null)" == "$$" ]] || return 0
  rm -rf "$lock"
  VERIFY_LOCK_REPO=""
}

# verify_lock_release_if_held — trap-safe: release only if this process holds it.
verify_lock_release_if_held() {
  [[ -n "${VERIFY_LOCK_REPO:-}" ]] && verify_lock_release "$VERIFY_LOCK_REPO"
  return 0
}
```

**Step 4: Run tests**

Run: `bats tests/test_verify.bats`
Expected: all PASS. The standby test takes ~2–3s.

**Step 5: Commit**

```bash
git add lib/verify.sh tests/test_verify.bats
git commit -m "feat(verify): cross-instance verify lock — standby waiters, stale reclaim"
```

### Task 5: Restart broadcast protocol (`restart.json`)

**Files:**
- Modify: `lib/verify.sh` (append)
- Test: `tests/test_verify.bats`

**Step 1: Write the failing tests**

Append to `tests/test_verify.bats`:

```bash
@test "restart_announce creates restart.json with epoch 1, then increments" {
  r=$(make_src_repo)
  restart_announce "$r" "autopilot:TICK-1"
  [ "$(jq -r .status "$r/.autopilot-state/restart.json")" = "restarting" ]
  [ "$(jq -r .epoch  "$r/.autopilot-state/restart.json")" = "1" ]
  [ "$(jq -r .pid    "$r/.autopilot-state/restart.json")" = "$$" ]
  restart_announce "$r" "dev-setup"
  [ "$(jq -r .epoch  "$r/.autopilot-state/restart.json")" = "2" ]
  [ "$(jq -r .actor  "$r/.autopilot-state/restart.json")" = "dev-setup" ]
}

@test "restart_ready flips status and keeps epoch" {
  r=$(make_src_repo)
  restart_announce "$r" "autopilot:TICK-1"
  restart_ready "$r"
  [ "$(jq -r .status "$r/.autopilot-state/restart.json")" = "ready" ]
  [ "$(jq -r .epoch  "$r/.autopilot-state/restart.json")" = "1" ]
}

@test "restart_in_progress: live restarting=0, ready=1, dead writer=1, missing=1" {
  r=$(make_src_repo)
  run restart_in_progress "$r";  [ "$status" -ne 0 ]   # no file
  restart_announce "$r" "autopilot:TICK-1"             # pid $$ — alive
  run restart_in_progress "$r";  [ "$status" -eq 0 ]
  restart_ready "$r"
  run restart_in_progress "$r";  [ "$status" -ne 0 ]
  restart_announce "$r" x
  jq '.pid = 999999' "$r/.autopilot-state/restart.json" > "$TMP/rj" \
    && mv "$TMP/rj" "$r/.autopilot-state/restart.json"
  run restart_in_progress "$r";  [ "$status" -ne 0 ]   # dead writer ignored
}

@test "restart_epoch: 0 when missing or corrupt, N otherwise" {
  r=$(make_src_repo)
  [ "$(restart_epoch "$r")" = "0" ]
  restart_announce "$r" x
  [ "$(restart_epoch "$r")" = "1" ]
  echo garbage > "$r/.autopilot-state/restart.json"
  [ "$(restart_epoch "$r")" = "0" ]
}
```

**Step 2: Run to verify they fail**

Run: `bats tests/test_verify.bats`
Expected: FAIL with "command not found".

> **Errata (from review):** announce must write tmp+mv (atomic — a reader
> hitting a truncated in-place write parses corrupt = "no signal" exactly when
> the protection window opens), ready must scope to own pid (a foreign announce
> during our window must not be cancelled), and restart_in_progress must reject
> pid 0/non-numeric (`kill -0 0`/`kill -0 -1` always succeed and would wedge
> waiters forever).

**Step 3: Implement**

Append to `lib/verify.sh`:

```bash
# ---- restart broadcast ------------------------------------------------------
# One well-known file, <repo>/.autopilot-state/restart.json, announces service
# restarts to every session sharing the env (no locks — broadcast only):
#   { status: restarting|ready, actor, ts, epoch, pid }
# `epoch` increments on each `restarting` write; readers compare epochs to know
# a restart happened since they last looked. Missing/corrupt file = no signal.

_restart_file() { printf '%s\n' "$1/.autopilot-state/restart.json"; }

# restart_epoch <repo> — current epoch (0 when missing/corrupt).
restart_epoch() {
  local e
  e=$(jq -r '.epoch // 0' "$(_restart_file "$1")" 2>/dev/null) || e=0
  case "$e" in (''|*[!0-9]*) e=0;; esac
  printf '%s\n' "$e"
}

# restart_announce <repo> <actor> — "I'm restarting: standby."
restart_announce() {
  local repo="$1" actor="$2" f epoch
  f=$(_restart_file "$repo")
  mkdir -p "$repo/.autopilot-state"
  epoch=$(restart_epoch "$repo")
  jq -n --arg actor "$actor" --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        --argjson epoch $((epoch + 1)) --argjson pid "$$" \
        '{status:"restarting", actor:$actor, ts:$ts, epoch:$epoch, pid:$pid}' > "$f"
}

# restart_ready <repo> — "restart done: retry your latest failed steps."
restart_ready() {
  local f tmp
  f=$(_restart_file "$1")
  [[ -f "$f" ]] || return 0
  tmp="$f.tmp.$$"
  jq '.status = "ready"' "$f" > "$tmp" 2>/dev/null && mv "$tmp" "$f" || rm -f "$tmp"
}

# restart_in_progress <repo> — 0 iff status==restarting AND the writer is alive
# (a dead writer's stale "restarting" must not wedge health checks forever).
restart_in_progress() {
  local f status pid
  f=$(_restart_file "$1")
  status=$(jq -r '.status // empty' "$f" 2>/dev/null) || return 1
  [[ "$status" == "restarting" ]] || return 1
  pid=$(jq -r '.pid // empty' "$f" 2>/dev/null)
  [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null
}
```

**Step 4: Run tests**

Run: `bats tests/test_verify.bats`
Expected: all PASS.

**Step 5: Commit**

```bash
git add lib/verify.sh tests/test_verify.bats
git commit -m "feat(verify): restart broadcast protocol (restart.json, epoch-based)"
```

### Task 6: Wire lock + broadcast into `bin/autopilot`

**Files:**
- Modify: `bin/autopilot:154,158` (traps), `bin/autopilot:288-353` (verify block)

No bats here (top-level script); verification is the full suite plus a syntax check.

**Step 1: Fold lock release into the existing traps**

`bin/autopilot:154` and `:158` currently:

```bash
trap 'set_term_title "$TICKET · done"; metrics_emit "$WT"' EXIT
trap 'log_err "Interrupted — stopping. State not advanced; re-run to resume this phase."; exit 130' INT TERM
```

Change to (a new `trap EXIT` would REPLACE these — fold in, don't add):

```bash
trap 'verify_lock_release_if_held; set_term_title "$TICKET · done"; metrics_emit "$WT"' EXIT
trap 'verify_lock_release_if_held; log_err "Interrupted — stopping. State not advanced; re-run to resume this phase."; exit 130' INT TERM
```

**Step 2: Acquire the lock for the whole verify phase**

At `bin/autopilot:288`, right after `if verify_enabled; then` and BEFORE the `vbase=` line (the lock must precede the backup-SHA read — restore points must not interleave):

```bash
  verify_lock_acquire "$SOURCE_REPO" "$TICKET"
```

**Step 3: Broadcast around the merge + env window, stand by during foreign restarts**

In the `local_merge_done` block, immediately before `vbackup=$(verify_merge_to_local_main ...)` (line ~308):

```bash
    restart_announce "$SOURCE_REPO" "autopilot:$TICKET"
```

In the `env_verify_done` block, replace the plain `elif env_healthy; then` check (line ~341) with a standby that respects someone else's in-flight restart, and mark ready once healthy:

```bash
    elif { while restart_in_progress "$SOURCE_REPO" \
                 && [ "$(jq -r '.pid // 0' "$SOURCE_REPO/.autopilot-state/restart.json" 2>/dev/null)" != "$$" ]; do
             log_info "Env restart in progress (another session) — standing by…"
             sleep "${AUTOPILOT_LOCK_POLL:-5}"
           done; env_healthy; }; then
      restart_ready "$SOURCE_REPO"
```

And in the two failure paths of that block (`skip` reply and unhealthy-env `else`), add `restart_ready "$SOURCE_REPO"` too, so our own `restarting` never leaks past the verify phase.

After `mark_phase env_verify_done` (line ~351), release early so standby instances start while we do PR work:

```bash
  verify_lock_release "$SOURCE_REPO"
```

(The traps still cover every abnormal exit between acquire and here.)

**Step 4: Verify**

Run: `bash -n bin/autopilot && bats tests/`
Expected: syntax OK, full suite PASS.

**Step 5: Commit**

```bash
git add bin/autopilot
git commit -m "feat(verify): serialize verify phase across instances; broadcast restarts"
```

### Task 7: Teach the browser-verify prompt about epochs

**Files:**
- Modify: `prompts/09-browser-verify.md`
- Modify: `bin/autopilot` (env_verify block: export the starting epoch)

**Step 1: Export the epoch for the phase**

In `bin/autopilot`, where the env_verify block exports `APP_URL`/`BROWSER_CMD` (line ~329), add:

```bash
    RESTART_EPOCH=$(restart_epoch "$SOURCE_REPO")
    export RESTART_EPOCH RESTART_FILE="$SOURCE_REPO/.autopilot-state/restart.json"
```

**Step 2: Add the rerun rule to the prompt**

Append to `prompts/09-browser-verify.md`:

```markdown
## Environment restarts mid-run

The env is shared; another session may restart services while you test.
`$RESTART_FILE` (JSON) carries `{status, epoch}`; your starting epoch is
`$RESTART_EPOCH`.

- Before declaring any step FAILED, re-read that file. If `epoch` >
  `$RESTART_EPOCH`: the env restarted under you. Wait until `status` is
  `ready`, re-run the failed step once, and record the second result with a
  note "re-run after env restart (epoch N)".
- Never report a failure observed while `status` was `restarting`.
```

> **Errata (from review):** as written, our OWN `restart_announce` (merge block)
> leaves `status:"restarting"` at epoch == RESTART_EPOCH for the entire browser
> phase (`restart_ready` only ran after `run_phase`), so the bare "never report
> while restarting" rule would suppress every genuine failure or deadlock the
> agent waiting for a ready that can't arrive. Fixed both sides: bin/autopilot
> flips our announcement to ready right after the `env_healthy` gate and BEFORE
> `run_phase 09-browser-verify` (the protected merge+reload window is over; the
> verify lock still serializes other instances; the post-fi and EXIT-trap
> `restart_ready` calls remain as idempotent backstops), and the prompt's
> never-report rule is scoped to fresh epochs (`restarting` at epoch >
> RESTART_EPOCH) as a strict companion of the epoch-grew rule. The prompt also
> states precedence (this section overrides the earlier "record it as a failure
> and continue" rule for steps caught by a restart) and missing-file semantics
> (missing/unparsable file = no restart, proceed normally). Placeholders use the
> repo's `{{VAR}}` envsubst convention, and the epoch capture happens after the
> foreign-restart standby loop for a fresher baseline.

**Step 3: Verify**

Run: `bash -n bin/autopilot && bats tests/`
Expected: PASS.

**Step 4: Commit**

```bash
git add prompts/09-browser-verify.md bin/autopilot
git commit -m "feat(verify): browser-verify retries steps invalidated by env restarts"
```

### Task 8: dev-setup template — announce restarts, recheck after them

**Files:**
- Modify: `~/.claude/skills/autopilot-bootstrap/templates/dev-setup-SKILL.md` (outside this repo — user-level skill template)
- Modify: `docs/plans/2026-07-27-verify-dirty-merge-lock-design.md` — no; instead Create: `docs/restart-protocol.md`

**Step 1: Document the protocol in-repo**

Create `docs/restart-protocol.md`:

```markdown
# Restart broadcast protocol

Any session that restarts services in a repo wired for autopilot announces it
via `<repo>/.autopilot-state/restart.json`:

    { "status": "restarting" | "ready",
      "actor":  "dev-setup" | "autopilot:<ticket>",
      "ts":     "2026-07-27T15:00:59Z",
      "epoch":  3,
      "pid":    12345 }

Rules:
1. Before restarting: write `status: restarting`, increment `epoch`, set your
   `pid`. This says: **"I'm restarting — standby, or retry your latest failed
   instructions once I'm ready."**
2. After your health check passes: rewrite with `status: "ready"` (same epoch).
3. Readers: if `status` is `restarting` and the writer `pid` is alive, stand
   by. If `epoch` grew since you last looked, a restart happened — retry your
   most recent *failed* commands before diagnosing anything.
4. Missing or corrupt file means no signal; proceed as normal.

Shell helpers (`lib/verify.sh`): `restart_announce`, `restart_ready`,
`restart_in_progress`, `restart_epoch`. No locks — broadcast only; only
autopilot instances serialize among themselves via the verify lock
(`.git/autopilot-verify.lock`).
```

**Step 2: Update the dev-setup skill template**

Append to `~/.claude/skills/autopilot-bootstrap/templates/dev-setup-SKILL.md`:

```markdown
## Restarting services (shared env etiquette)

Autopilot sessions may be testing against this env. Before any service
restart, announce it; after your health check passes, mark it ready:

    # announce: "I'm restarting — standby / retry your latest failed steps after"
    epoch=$(jq -r '.epoch // 0' .autopilot-state/restart.json 2>/dev/null || echo 0)
    jq -n --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson e $((epoch+1)) --argjson pid $$ \
      '{status:"restarting", actor:"dev-setup", ts:$ts, epoch:$e, pid:$pid}' \
      > .autopilot-state/restart.json
    # ... restart + health check ...
    jq '.status="ready"' .autopilot-state/restart.json > .autopilot-state/restart.json.tmp \
      && mv .autopilot-state/restart.json.tmp .autopilot-state/restart.json

If YOU hit unexpected failures (connection refused, 502s): check whether
`epoch` in that file grew since you last looked — if so, an autopilot verify
restarted the env; wait for `status: "ready"` and retry your last failed
commands before diagnosing.

Note: autopilot may also merge verified branches into local main and run over
your WIP tree; a dirty tree here is normal and is never destroyed by it.
```

**Step 3: Verify + commit (repo file only)**

Run: `bats tests/`
Expected: PASS.

```bash
git add docs/restart-protocol.md
git commit -m "docs: restart broadcast protocol for shared dev envs"
```

(The `~/.claude` template edit lives outside the repo — apply it, no commit.)

### Task 9: Update README/docs for the changed guardrails

**Files:**
- Modify: `README.md` (the --verify section) and `docs/plans/2026-07-27-verify-pipeline-design.md` is historical — leave it; only README.

**Step 1: Fix the stale claims**

In `README.md`, find the --verify pipeline section (grep for "uncommitted" / "verify"). Update:
- "commit or stash before --verify" → WIP is allowed; git refuses only on overlapping files; rollback is WIP-safe (`reset --keep` + stash fallback).
- Add: concurrent instances serialize on `.git/autopilot-verify.lock` (standby, auto-start, stale-reclaim; `AUTOPILOT_LOCK_POLL` tunes the poll).
- Add one line pointing to `docs/restart-protocol.md`.

**Step 2: Final full run + commit**

Run: `bats tests/ && bash -n bin/autopilot`
Expected: everything PASS.

```bash
git add README.md
git commit -m "docs: dirty-tree verify, instance lock, restart protocol in README"
```
