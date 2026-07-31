#!/usr/bin/env bash
# --verify pipeline helpers: agent-browser gate, dev-env health-check, and the
# guarded merge of the feature branch into LOCAL main. The merge is WIP-safe:
# it runs in-place over a dirty tree, and git itself refuses (changing nothing)
# when WIP overlaps files the merge would touch. Requires lib/ui.sh and
# lib/config.sh (default_branch). See docs/plans/2026-07-27-*.

# browser_available — true when AUTOPILOT_BROWSER_CMD is set and its binary (the
# first word) resolves on PATH. Like codex_available, an empty value disables it.
browser_available() {
  [[ -n "${AUTOPILOT_BROWSER_CMD:-}" ]] || return 1
  command -v "${AUTOPILOT_BROWSER_CMD%% *}" >/dev/null 2>&1
}

# env_healthy — run AUTOPILOT_HEALTHCHECK (a command that exits 0 when the attached
# dev env is up and serving). Returns non-zero (never blocks) when unset.
env_healthy() {
  [[ -n "${AUTOPILOT_HEALTHCHECK:-}" ]] || return 1
  ( eval "$AUTOPILOT_HEALTHCHECK" ) >/dev/null 2>&1
}

# verify_merge_to_local_main <source_repo> <branch>
# Merge <branch> into the source repo's LOCAL main, guarded so a failure never
# leaves main half-merged and NEVER pushes. WIP in the repo is allowed: checkout
# and merge run in-place, and git itself refuses when WIP overlaps files they
# would touch (nothing changes on refusal). On success stdout is the pre-merge
# main SHA (a restore point). Returns:
#   0  clean merge (main now contains the branch)
#   2  merge hit conflicts — main is left mid-merge for the caller's resolver
#      phase; on any later failure the caller resets to the printed backup SHA
#   1  a precondition failed (mid-merge repo, WIP overlap, unknown branch) — nothing changed,
#      and the repo is back on whatever was checked out before the call
verify_merge_to_local_main() {
  local repo="$1" branch="$2" main backup orig merr
  main=$(default_branch "$repo")
  # Pre-flight: never start over an existing in-progress merge (e.g. a SIGKILLed
  # instance mid-conflict-resolution). Without this, the same-branch checkout
  # below silently clears MERGE_HEAD and the run dies with a misleading
  # "WIP overlaps" refusal instead of surfacing the real state.
  if git -C "$repo" rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1; then
    log_err "Source repo $repo is mid-merge — resolve or abort it first."
    return 1
  fi
  if [[ -n "$(git -C "$repo" status --porcelain 2>/dev/null)" ]]; then
    log_warn "Source repo $repo has WIP — merging in-place (git refuses on overlap)."
  fi
  git -C "$repo" rev-parse --verify "$branch" >/dev/null 2>&1 \
    || { log_err "Branch '$branch' not found in $repo."; return 1; }
  backup=$(git -C "$repo" rev-parse "$main" 2>/dev/null) \
    || { log_err "Local branch '$main' not found in $repo."; return 1; }
  printf '%s\n' "$backup"    # restore point for the caller
  orig=$(git -C "$repo" symbolic-ref --short HEAD 2>/dev/null || git -C "$repo" rev-parse HEAD)
  git -C "$repo" checkout "$main" >/dev/null 2>&1 \
    || { log_err "Could not checkout '$main' in $repo — WIP overlaps branch differences, or it's checked out elsewhere."; return 1; }
  if merr=$(git -C "$repo" merge --no-ff "$branch" -m "verify-merge: $branch" 2>&1); then
    return 0
  fi
  # Distinguish a mid-merge conflict (resolver's job) from an outright refusal
  # (WIP overlaps merged files — git aborted, tree untouched). rev-parse, not a
  # .git/MERGE_HEAD path test: in a linked worktree .git is a file.
  git -C "$repo" rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1 && return 2
  # Refusal: undo the checkout so the repo is exactly as we found it. The forward
  # checkout succeeded with this WIP, so the way back succeeds too.
  git -C "$repo" checkout "$orig" >/dev/null 2>&1 || true
  log_err "Merge refused in $repo: $merr"
  log_err "WIP overlaps files '$branch' changes — commit or stash those files."
  return 1
}

# verify_reset_local_main <source_repo> <backup_sha>
# Undo a verify-merge: abort any in-progress merge, then move main back to
# <backup> WITHOUT destroying WIP. `reset --keep` preserves uncommitted changes
# and refuses to clobber; if it refuses, stash WIP (incl. untracked), hard-reset,
# and restore the stash. Invariant: a failed verify never destroys WIP — so if
# the abort itself fails (still mid-merge) we stop rather than reset --hard over
# tracked changes. Returns 0 when main is back at <backup>, 1 when it is not.
verify_reset_local_main() {
  local repo="$1" backup="$2" before after rc=0
  git -C "$repo" merge --abort >/dev/null 2>&1 || true
  if git -C "$repo" rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1; then
    log_err "merge --abort failed in $repo — resolve or abort the merge manually; main NOT reset to $backup."
    return 1
  fi
  git -C "$repo" reset --keep "$backup" >/dev/null 2>&1 && return 0
  before=$(git -C "$repo" stash list 2>/dev/null | wc -l)
  git -C "$repo" stash push -u -m "autopilot-verify rollback WIP guard" >/dev/null 2>&1 || true
  after=$(git -C "$repo" stash list 2>/dev/null | wc -l)
  git -C "$repo" reset --hard "$backup" >/dev/null 2>&1 || rc=1
  if [ "$after" -gt "$before" ]; then
    git -C "$repo" stash pop >/dev/null 2>&1 \
      || log_warn "WIP left stashed (pop conflicted) — run 'git stash pop' in $repo."
  fi
  if [ "$rc" -ne 0 ]; then
    log_err "Could not reset '$repo' to $backup — main may still contain the verify-merge."
    return 1
  fi
  return 0
}

# ---- cross-instance verify lock -------------------------------------------
# Serializes the whole verify phase (merge → verify cmd → env health → browser)
# across autopilot instances sharing one source repo. mkdir is the atomic
# primitive (no flock on macOS bash 3.2). Waiters stand by and start the moment
# the lock frees; a dead holder's lock is reclaimed. Poll every
# AUTOPILOT_LOCK_POLL seconds (default 5), heartbeat-log every ~60s.
# verify_lock_acquire must run in the TOP-LEVEL shell — not a subshell or
# $(...) — or VERIFY_LOCK_REPO can't propagate and the trap-safe release
# (verify_lock_release_if_held) silently loses coverage.
# kill -0 caveats: EPERM counts as failure, so a live holder owned by ANOTHER
# user looks dead (all autopilot instances run as one user, so acceptable);
# conversely a recycled pid makes a dead holder look live — waiters then stand
# by until the recycled process exits.

# _verify_lock_dir <source_repo> — print the lock dir (worktree-safe: linked
# worktrees share the common git dir, so all checkouts contend on one lock).
_verify_lock_dir() {
  local repo="$1" gitdir
  gitdir=$(git -C "$repo" rev-parse --git-common-dir 2>/dev/null) || gitdir="$repo/.git"
  case "$gitdir" in
    /*) ;;
    *)  gitdir="$repo/$gitdir" ;;
  esac
  printf '%s\n' "$gitdir/autopilot-verify.lock"
}

# verify_lock_acquire <source_repo> <ticket> — blocks until the lock is ours.
# Every $(sed …) carries `|| true`: callers run under set -euo pipefail, and
# the owner file legitimately vanishes between a failed mkdir and the read
# (holder released, or holder hasn't written it yet) — that must mean "keep
# polling", never "die".
verify_lock_acquire() {
  local repo="$1" ticket="$2" lock poll="${AUTOPILOT_LOCK_POLL:-5}" waited=0 opid otick spid
  case "$poll" in ''|*[!0-9]*|0) poll=5 ;; esac
  lock=$(_verify_lock_dir "$repo")
  while ! mkdir "$lock" 2>/dev/null; do
    [ -d "${lock%/*}" ] || { log_err "verify lock parent gone: ${lock%/*}"; return 1; }
    opid=$(sed -n 1p "$lock/owner" 2>/dev/null || true)
    otick=$(sed -n 2p "$lock/owner" 2>/dev/null || true)
    if [[ -n "$opid" && "$opid" == "$$" ]]; then
      VERIFY_LOCK_REPO="$repo"
      return 0                                   # re-entrant (resumed run)
    fi
    if [[ -n "$opid" ]] && ! kill -0 "$opid" 2>/dev/null; then
      # mv-then-validate: the mv is atomic, but between our dead-pid read and
      # the mv another waiter may have reclaimed AND reacquired — so confirm
      # what we moved really is the dead holder's lock before destroying it.
      if mv "$lock" "$lock.stale.$$" 2>/dev/null; then
        spid=$(sed -n 1p "$lock.stale.$$/owner" 2>/dev/null || true)
        if [[ "$spid" == "$opid" ]]; then
          rm -rf "$lock.stale.$$"
          log_warn "Reclaimed stale verify lock (holder ${otick:-?}/pid $opid is dead)."
        else
          # we grabbed a freshly re-taken live lock — put it back untouched.
          # Caveat: if a third party recreated $lock meanwhile, BSD mv of a dir
          # onto an existing dir NESTS (lock/lock.stale.$$) instead of failing,
          # so the `|| rm -rf` fallback is effectively dead code for that
          # scenario. Residual: a transient double-hold that self-heals when
          # the interloper releases — accepted (triple-coincidence race).
          mv "$lock.stale.$$" "$lock" 2>/dev/null || rm -rf "$lock.stale.$$"
        fi
      fi
      continue
    fi
    if [ $((waited % 60)) -eq 0 ]; then
      log_info "Verify lock held by ${otick:-?} (pid ${opid:-?}) at $lock — standing by…"
    fi
    sleep "$poll"; waited=$((waited + poll))
  done
  # Tidy orphans from killed reclaimers. This can remove another waiter's
  # in-flight moved-aside dir mid-validation — harmless in the dead-lock case,
  # same coincidence class otherwise.
  rm -rf "$lock".stale.* 2>/dev/null || true
  { printf '%s\n' "$$"; printf '%s\n' "$ticket"; date -u +%Y-%m-%dT%H:%M:%SZ; hostname; } > "$lock/owner"
  VERIFY_LOCK_REPO="$repo"
}

# verify_lock_release <source_repo> — remove the lock iff we own it.
verify_lock_release() {
  local lock
  lock=$(_verify_lock_dir "$1")
  [[ "$(sed -n 1p "$lock/owner" 2>/dev/null || true)" == "$$" ]] || return 0
  rm -rf "$lock"
  VERIFY_LOCK_REPO=""
}

# verify_lock_release_if_held — trap-safe: release only if this process holds it.
verify_lock_release_if_held() {
  [[ -n "${VERIFY_LOCK_REPO:-}" ]] && verify_lock_release "$VERIFY_LOCK_REPO"
  return 0
}

# ---- restart broadcast ------------------------------------------------------
# One well-known file, <repo>/.autopilot-state/restart.json, announces service
# restarts to every session sharing the env (no locks — broadcast only):
#   { status: restarting|ready, actor, ts, epoch, pid }
# `epoch` increments on each `restarting` write; readers compare epochs to know
# a restart happened since they last looked. Missing/corrupt file = no signal.

_restart_file() { printf '%s\n' "$1/.autopilot-state/restart.json"; }

# restart_epoch <repo> — current epoch (0 when missing/corrupt). Callers run
# under set -euo pipefail and use it in assignment position
# (RESTART_EPOCH=$(restart_epoch …)), so it must ALWAYS exit 0: the `|| e=0`
# guards the jq, and the final printf is the function's exit status.
# Epoch overflow self-heals via the case-guard (wraps negative → non-numeric
# → 0 → the next announce restarts at 1).
restart_epoch() {
  local e
  e=$(jq -r '.epoch // 0' "$(_restart_file "$1")" 2>/dev/null) || e=0
  case "$e" in (''|*[!0-9]*) e=0;; esac
  printf '%s\n' "$e"
}

# restart_announce <repo> <actor> — "I'm restarting: standby."
# tmp+mv, never in-place: a reader hitting a truncated write would parse
# corrupt = "no signal" exactly when the protection window opens.
# Call from the TOP-LEVEL shell, not a subshell/$(...) — the recorded pid is
# $$, and liveness checks must track the real worker process.
restart_announce() {
  local repo="$1" actor="$2" f tmp epoch
  f=$(_restart_file "$repo")
  mkdir -p "$repo/.autopilot-state"
  rm -f "$f".tmp.* 2>/dev/null || true           # tidy orphans from killed announcers
  epoch=$(restart_epoch "$repo")
  tmp="$f.tmp.$$"
  # shellcheck disable=SC2015  # || branch is cleanup+fail, runs only when jq or mv failed
  jq -n --arg actor "$actor" --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        --argjson epoch $((epoch + 1)) --argjson pid "$$" \
        '{status:"restarting", actor:$actor, ts:$ts, epoch:$epoch, pid:$pid}' > "$tmp" \
    && mv "$tmp" "$f" || { rm -f "$tmp"; return 1; }
}

# restart_ready <repo> — "restart done: retry your latest failed steps."
# Flips only OUR OWN announcement (pid == $$): a foreign announce that landed
# during our window must not be cancelled — ready is scoped to our own epoch
# (accepted-race class: their ready flips theirs, ours flips ours).
# Always exits 0 (set -e callers): a corrupt/vanished file just means there is
# no announcement to flip, and `rm -f` of a missing tmp still exits 0.
restart_ready() {
  local f tmp
  f=$(_restart_file "$1")
  [[ -f "$f" ]] || return 0
  tmp="$f.tmp.$$"
  # shellcheck disable=SC2015  # || rm -f is cleanup, not else: exits 0 either way
  jq --argjson pid "$$" 'if .pid == $pid then .status = "ready" else . end' \
     "$f" > "$tmp" 2>/dev/null && mv "$tmp" "$f" || rm -f "$tmp"
}

# restart_in_progress <repo> — 0 iff status==restarting AND the writer is alive
# (a dead writer's stale "restarting" must not wedge health checks forever).
# One jq read (no status/pid torn read across two parses). pid must be a
# positive integer: kill -0 0 (own process group) and kill -0 -1 always
# succeed, so a hand-written pid 0/-1 would wedge waiters forever.
# A predicate: call it in condition position (if/while/&&) — under set -e a
# bare call would kill the caller on "no restart", which is the common case.
restart_in_progress() {
  local f line status pid
  f=$(_restart_file "$1")
  line=$(jq -r '[(.status // "none"), (.pid // 0 | tostring)] | join(" ")' "$f" 2>/dev/null) \
    || return 1
  status=${line%% *}; pid=${line##* }
  [[ "$status" == "restarting" ]] || return 1
  case "$pid" in (''|0|*[!0-9]*) return 1;; esac
  kill -0 "$pid" 2>/dev/null
}

# restart_is_foreign <repo> — 0 iff a restart is in progress AND the announcer
# is not us (pid != $$). Standby loops key on this: our own announcement must
# never make us wait on ourselves. Single jq read (same join pattern as
# restart_in_progress) — pairing restart_in_progress with a second raw pid read
# would tear if the file flips between the two parses. A predicate: call in
# condition position (see restart_in_progress). Same kill -0 pid-recycling
# caveat as the lock (see the caveat block above verify_lock_acquire): a
# recycled pid makes a dead announcer look alive until that process exits.
restart_is_foreign() {
  local f line status pid
  f=$(_restart_file "$1")
  line=$(jq -r '[(.status // "none"), (.pid // 0 | tostring)] | join(" ")' "$f" 2>/dev/null) \
    || return 1
  status=${line%% *}; pid=${line##* }
  [[ "$status" == "restarting" ]] || return 1
  case "$pid" in (''|0|*[!0-9]*) return 1;; esac
  [[ "$pid" != "$$" ]] || return 1
  kill -0 "$pid" 2>/dev/null
}

# env_remediate <repo> <actor> — one broadcast-wrapped restart attempt after a
# failed health gate: announce "restarting" → run AUTOPILOT_ENV_RESTART_CMD →
# poll env_healthy (1s cadence — cheap, and small AUTOPILOT_ENV_RESTART_WAIT
# values stay testable) up to AUTOPILOT_ENV_RESTART_WAIT seconds → flip our
# announcement to ready on BOTH exit paths (pid-scoped: a foreign announce is
# untouched, and a failed remediation never leaves a stuck "restarting").
# rc 0 iff the env is healthy after remediation. rc 1 with NO broadcast when
# AUTOPILOT_ENV_RESTART_CMD is empty — the caller falls to its skip path.
# The restart cmd's own failure is not fatal (log_warn, poll anyway — the env
# may come up regardless). Call from the TOP-LEVEL shell (the announce records
# $$, see restart_announce), in condition position (set -e safe as a condition).
env_remediate() {
  local repo="$1" actor="$2" wait="${AUTOPILOT_ENV_RESTART_WAIT:-120}" waited=0 rc=1
  [[ -n "${AUTOPILOT_ENV_RESTART_CMD:-}" ]] || return 1
  case "$wait" in (''|*[!0-9]*|0) wait=120 ;; esac   # garbage must not errexit the poll
  restart_announce "$repo" "$actor" || log_warn "could not write restart broadcast"
  log_info "Dev env unhealthy — running AUTOPILOT_ENV_RESTART_CMD (up to ${wait}s for health)…"
  ( eval "$AUTOPILOT_ENV_RESTART_CMD" ) \
    || log_warn "AUTOPILOT_ENV_RESTART_CMD exited non-zero — polling health anyway."
  while :; do
    if env_healthy; then rc=0; break; fi
    [ "$waited" -ge "$wait" ] && break
    sleep 1; waited=$((waited + 1))
  done
  restart_ready "$repo"
  return "$rc"
}
