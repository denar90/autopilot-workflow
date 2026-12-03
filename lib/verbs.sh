#!/usr/bin/env bash
# The managed-master control surface: `autopilot step|status|report|next`.
# bin/autopilot hands off to verb_main BEFORE its flag loop; verbs never fall
# through to the classic pipeline. Requires ui.sh config.sh phases.sh state.sh
# agent.sh checkpoint.sh review.sh verify.sh reports.sh steps.sh sourced first,
# and — like lib/steps.sh — a caller running `set -euo pipefail` (bin/autopilot
# does; the exit-1 convention inside steps depends on it).
#
# Stdout discipline: a verb's stdout carries ONLY its answer — report_emit's
# JSON (step/runtime-context/status/report), or a phase name (next). Step display
# output (run_phase tee/filter, log_info/log_ok)
# is redirected to stderr in the verb path only; the classic loop is untouched.
# Gate refusals are rc 3 with one JSON error object on stdout; parsing errors
# are rc 2 with a message on stderr. Callers classify a verb outcome by the
# payload shape — {"error":…} is a gate refusal, {"phase":…} a step report —
# never by rc alone: a step propagates whatever exit code it died with.
#
# Concurrency and ownership notes:
#   - ONE in-flight step per worktree is enforced by an atomic step lease. A
#     second step gets a structured gate refusal, while status exposes the live
#     owner/child identity. Dead leases are reclaimed without trusting a reused
#     pid. In full verify, 08-local-merge still additionally uses the shared
#     source-repo verify lock; in light it is a no-git compatibility marker.
#   - Metrics stay with the launching process: verbs install no metrics_emit
#     trap, so a fully verb-driven run writes no runs.jsonl record (the
#     classic/managed entrypoint's EXIT trap owns that).
#   - `--note` on 05-review-cycles is broadcast to ALL subphase prompts
#     (reviewer, adversary, codex, fixer, inline) — not just the fixer.
#
# Phase table (_VERB_TABLE) — the single source of truth mapping phase name →
# step function → done-marker, consumed by verb_step's dispatch+gating and by
# verb_next. Rows flagged `verify` exist only when the --verify pipeline is on
# (AUTOPILOT_VERIFY): stepping one with verify off is rc 3 "verify disabled",
# and `next` skips them. 05-review-cycles is ONE aggregate phase (the whole
# remaining cycle loop — see the contract note on step_review_cycles in
# lib/steps.sh); its effective done-marker is review_cycle_<N>_done for
# N=AUTOPILOT_REVIEW_CYCLES, because a non-converged run never reaches
# review_cycle_3_done when N<3 (the classic loop proceeds regardless).
#
# Plan-file mode: PLAN_MODE is NOT recorded in state.json, and verbs require an
# existing run dir (resolve_wt, or CWD inside a worktree carrying
# .autopilot/state.json) — so verb driving necessarily starts AFTER the
# worktree exists. In plan mode, step_plan_setup creates the worktree AND marks
# plan_approved in one classic invocation; by the time a verb can see the run,
# `next` already answers 04-implement. The only ambiguous state (a state.json
# whose phase predates plan_approved in a plan-mode dir) is the crash window
# inside plan setup — resume that with the classic `autopilot <plan.md>`
# invocation. step_plan_setup is therefore deliberately absent from the table.
#
# 08-local-merge special-casing — retained for full mode (light is a no-op
# marker). Option (a) of the two sanctioned in the
# lib/steps.sh header: step_local_merge runs in the verb's TOP-LEVEL shell
# (never a subshell — VERIFY_LOCK_REPO must reach the traps) with
# bin/autopilot-equivalent EXIT/INT traps installed first (pid-scoped
# restart_ready + verify_lock_release_if_held). Chosen over option (b) because
# it reuses the canonical lock/announce/release choreography inside
# step_local_merge unchanged. A mid-step `exit 1` therefore still releases the
# lock AND emits the failure report from the EXIT trap before the verb dies
# with the step's rc. Broadcast semantics across processes: our announce can
# only be flipped by our own pid, and a later `step 09-env-verify` is a
# DIFFERENT pid — so the EXIT trap flips our announcement to ready at verb
# exit, exactly as bin/autopilot's EXIT trap would. The merge→env-reload
# protection window does not survive the verb process either way (readers
# liveness-check the announcer's pid, which dies at exit); what persists — and
# what the browser agents key on — is the epoch bump.

# name → step function → done-marker → verify-only flag ('-' = always active).
# REVIEW_CYCLES is a placeholder resolved by _verb_review_marker (the marker
# depends on AUTOPILOT_REVIEW_CYCLES; see the file header).
_VERB_TABLE='01-worktree step_worktree worktree_done -
02-research step_research research_done -
03-plan step_plan plan_done -
03-checkpoint step_plan_approved plan_approved -
04-implement step_implement implement_done -
04b-commit-review step_commit_review commit_review_done -
05-review-cycles step_review_cycles REVIEW_CYCLES -
07-visual-verify step_visual_verify visual_verify_done -
07r-prod-replay step_prod_replay prod_replay_done -
07-checkpoint step_review_approved review_approved -
07a-test-plan step_test_plan test_plan_done verify
08-local-merge step_local_merge local_merge_done verify
09-env-verify step_env_verify env_verify_done verify
06-merged step_merged merged -'

# _verb_review_marker — the aggregate review phase's effective done-marker:
# review_cycle_<N>_done for N=AUTOPILOT_REVIEW_CYCLES (config_load clamps N to
# 1..3; the case-guard covers direct sourcing without config_load).
_verb_review_marker() {
  local n="${AUTOPILOT_REVIEW_CYCLES:-2}"
  case "$n" in 1|2|3) ;; *) n=2 ;; esac
  printf 'review_cycle_%s_done\n' "$n"
}

# _verb_lookup <phase> — print "func marker verify-flag" for a table row
# (marker already resolved); rc 1 when the phase is not in the table.
_verb_lookup() {
  local name func marker vflag
  while read -r name func marker vflag; do
    if [[ "$name" == "$1" ]]; then
      if [[ "$marker" == "REVIEW_CYCLES" ]]; then
        marker=$(_verb_review_marker)
      fi
      printf '%s %s %s\n' "$func" "$marker" "$vflag"
      return 0
    fi
  done <<< "$_VERB_TABLE"
  return 1
}

# _verb_prev <phase> — name of the nearest ACTIVE phase before <phase> in the
# table (verify-only rows don't count while verify is off). Prints nothing for
# the first row; rc 1 when <phase> is not in the table.
_verb_prev() {
  local name func marker vflag prev=""
  while read -r name func marker vflag; do
    if [[ "$name" == "$1" ]]; then
      printf '%s\n' "$prev"
      return 0
    fi
    if [[ "$vflag" == "verify" ]] && ! verify_enabled; then
      continue
    fi
    prev="$name"
  done <<< "$_VERB_TABLE"
  return 1
}

# verb_next_phase — the first table phase whose done-marker is still needed
# (skipping verify rows when verify is off). Prints the name; rc 1 + nothing
# when the pipeline is complete. By construction this is exactly the phase the
# classic loop would run next: the loop calls the same step functions in table
# order and each one no-ops via the same `need <marker>` gate.
verb_next_phase() {
  local name func marker vflag
  while read -r name func marker vflag; do
    if [[ "$vflag" == "verify" ]] && ! verify_enabled; then
      continue
    fi
    if [[ "$marker" == "REVIEW_CYCLES" ]]; then
      marker=$(_verb_review_marker)
    fi
    if need "$marker"; then
      printf '%s\n' "$name"
      return 0
    fi
  done <<< "$_VERB_TABLE"
  return 1
}

# _verb_review_logfile — the LAST 05x subphase log by mtime (05a/05b/05bx/05c/
# 05i). 05-review-cycles is an aggregate with no log of its own; the newest
# subphase log is the one that ran (and, on failure, failed) most recently, so
# report_emit's tail/session come from there. Empty + rc 1 when none exist.
_verb_review_logfile() {
  local f
  # shellcheck disable=SC2012  # ls -t IS the mtime sort; log names are fixed ASCII (05a-reviewer.log …)
  # The aggregate phase wants the newest SUB-PHASE agent log (05a/05b/05c…):
  # that is what carries the session id and the failure. Its own display capture
  # (05-review-cycles.step.log) also matches 05*.log and is always the newest,
  # so it must be filtered out or it would shadow every sub-phase log.
  f=$(ls -t "$WT/.autopilot/logs"/05*.log 2>/dev/null \
        | grep -v '\.step\.log$' | head -n 1) || f=""
  [[ -n "$f" ]] || return 1
  printf '%s\n' "$f"
}

# --- 08-local-merge (option (a) — see file header) ---------------------------

# Trap state for _verb_merge_on_exit (globals: traps can't take arguments).
_VERB_MERGE_DONE=1
_VERB_MERGE_START=0
_VERB_MERGE_COST_BEFORE=0

# EXIT trap during (and after) the top-level local-merge: the classic
# choreography (pid-scoped restart_ready + lock release, in bin/autopilot's
# trap order), plus the failure report when the step died mid-flight — a
# `exit 1` inside step_local_merge lands here, so the report line exists
# before the verb process dies with that rc. Fd 1 here is the verb's real
# stdout (the >&2 redirect below applies only to the step call itself).
_verb_merge_on_exit() {
  local rc=$?
  if verify_full; then restart_ready "${SOURCE_REPO:-.}"; fi
  verify_lock_release_if_held
  step_lease_release
  if [[ "${_VERB_MERGE_DONE:-1}" -eq 0 ]]; then
    report_emit 08-local-merge "$rc" $((SECONDS - _VERB_MERGE_START)) "$_VERB_MERGE_COST_BEFORE"
  fi
}

# _verb_step_local_merge <cost_before> — run step_local_merge in THIS shell
# with the traps above installed first (caller REQUIREMENTS, lib/steps.sh
# header). Returns 0 with the success report emitted; every failure path exits
# the process via the EXIT trap (report + lock release + broadcast ready).
_verb_step_local_merge() {
  _VERB_MERGE_COST_BEFORE="$1"
  _VERB_MERGE_START=$SECONDS
  _VERB_MERGE_DONE=0
  trap '_verb_merge_on_exit' EXIT
  trap '_step_lease_on_signal' INT TERM
  step_local_merge >&2
  _VERB_MERGE_DONE=1
  report_emit 08-local-merge 0 $((SECONDS - _VERB_MERGE_START)) "$_VERB_MERGE_COST_BEFORE"
  step_lease_release
  # The EXIT trap stays installed: at verb exit it repeats the pid-scoped
  # restart_ready + release backstop exactly like bin/autopilot's EXIT trap
  # (both are no-ops now — lock released, _VERB_MERGE_DONE=1).
}

# --- one-step ownership ---------------------------------------------------------

# A managed master can lose the command-tool handle while `autopilot step` is
# still healthy. Prompt discipline alone did not prevent it from launching a
# retry, so the worktree itself owns an atomic lease. The supervisor pid and the
# actual step child both carry start tokens: a dead supervisor with a still-live
# child remains in-flight, while pid reuse cannot make a dead run look alive.
_STEP_LEASE_OWNED=0
_STEP_LEASE_PHASE=""
_STEP_LEASE_STARTED_AT=""
_STEP_LEASE_OWNER_TOKEN=""
_STEP_CHILD_PID=""
_STEP_CHILD_TOKEN=""
_STEP_LEASE_BLOCKED_JSON="null"
_STEP_LEASE_INODE=""
_MANAGED_SESSION_LEASE_OWNED=0
_MANAGED_SESSION_LEASE_TOKEN=""

step_lease_dir() { printf '%s\n' "$1/.autopilot/step.lock"; }

# Directory identity closes the tiny mkdir→owner.json publication window. A
# contender may move a genuinely abandoned ownerless directory after the grace
# period, but the creator must never remove a replacement lock if that happens.
_step_lease_inode() {
  [[ -d "$1" ]] || return 1
  # shellcheck disable=SC2012  # -d makes the first field the inode; quoted exact path is safe with spaces.
  ls -di "$1" 2>/dev/null | awk '{print $1}'
}

managed_session_lease_dir() { printf '%s\n' "$1/.autopilot/master.lock"; }

managed_session_lease_status_json() {
  local wt="${1:-$WT}" lock snap pid token
  lock=$(managed_session_lease_dir "$wt")
  [[ -f "$lock/owner.json" ]] || return 1
  snap=$(jq -c '{pid,start_token,started_at}' "$lock/owner.json" 2>/dev/null) || return 1
  pid=$(_step_lease_field "$snap" pid)
  token=$(_step_lease_field "$snap" start_token)
  _step_lease_identity_live "$pid" "$token" || return 1
  printf '%s\n' "$snap"
}

# One managed master per ticket worktree. The step lease protects mutations;
# this outer lease also prevents duplicate master-model sessions from polling
# and racing for the next step (a significant factory credit leak).
managed_session_lease_acquire() {
  local lock observed moved stale inode current tmp
  lock=$(managed_session_lease_dir "$WT")
  mkdir -p "$WT/.autopilot"
  while ! mkdir "$lock" 2>/dev/null; do
    if managed_session_lease_status_json "$WT" >/dev/null; then return 3; fi
    inode=$(_step_lease_inode "$lock") || return 3
    if [[ ! -f "$lock/owner.json" ]]; then
      sleep 1
      current=$(_step_lease_inode "$lock") || return 3
      [[ "$inode" == "$current" ]] || return 3
      if managed_session_lease_status_json "$WT" >/dev/null; then return 3; fi
    fi
    observed=$(cat "$lock/owner.json" 2>/dev/null || true)
    stale="$lock.stale.$$"
    mv "$lock" "$stale" 2>/dev/null || return 3
    moved=$(cat "$stale/owner.json" 2>/dev/null || true)
    if [[ "$observed" == "$moved" ]]; then
      rm -rf "$stale"
    else
      [[ -e "$lock" ]] || mv "$stale" "$lock" 2>/dev/null || true
      return 3
    fi
  done
  inode=$(_step_lease_inode "$lock") || return 1
  if ! _MANAGED_SESSION_LEASE_TOKEN=$(_managed_runtime_start_token "$$"); then
    current=$(_step_lease_inode "$lock" 2>/dev/null || true)
    [[ "$current" != "$inode" ]] || rmdir "$lock" 2>/dev/null || true
    return 1
  fi
  tmp="$lock/owner.json.tmp.$$"
  if ! jq -nc --argjson pid "$$" --arg token "$_MANAGED_SESSION_LEASE_TOKEN" \
      --arg started "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      '{pid:$pid,start_token:$token,started_at:$started}' > "$tmp" \
      || ! mv "$tmp" "$lock/owner.json"; then
    rm -f "$tmp"
    current=$(_step_lease_inode "$lock" 2>/dev/null || true)
    [[ "$current" != "$inode" ]] || rmdir "$lock" 2>/dev/null || true
    return 1
  fi
  _MANAGED_SESSION_LEASE_OWNED=1
}

managed_session_lease_release() {
  local lock snap pid token
  [[ "${_MANAGED_SESSION_LEASE_OWNED:-0}" -eq 1 ]] || return 0
  lock=$(managed_session_lease_dir "$WT")
  if snap=$(jq -c '{pid,start_token}' "$lock/owner.json" 2>/dev/null); then
    pid=$(_step_lease_field "$snap" pid)
    token=$(_step_lease_field "$snap" start_token)
    if [[ "$pid" == "$$" && "$token" == "$_MANAGED_SESSION_LEASE_TOKEN" ]]; then
      rm -rf "$lock"
    fi
  fi
  _MANAGED_SESSION_LEASE_OWNED=0
  _MANAGED_SESSION_LEASE_TOKEN=""
}

_step_lease_snapshot() {
  local lock="$1"
  [[ -f "$lock/owner.json" ]] || return 1
  jq -c '{phase:(.phase // null), pid:(.pid // null), start_token:(.start_token // null),
          child_pid:(.child_pid // null), child_start_token:(.child_start_token // null),
          started_at:(.started_at // null)}' "$lock/owner.json" 2>/dev/null
}

_step_lease_field() {
  printf '%s\n' "$1" | jq -r ".$2 // empty" 2>/dev/null
}

_step_lease_identity_live() {
  local pid="$1" token="$2"
  [[ -n "$pid" && -n "$token" ]] || return 1
  _managed_runtime_identity_matches "$pid" "$token"
}

# step_lease_status_json [worktree] — print the live lease as compact JSON.
# A dead/corrupt/absent lease is not reported; acquisition is the only path that
# mutates/reclaims it, keeping status read-only.
step_lease_status_json() {
  local wt="${1:-$WT}" lock snap opid otoken cpid ctoken
  lock=$(step_lease_dir "$wt")
  snap=$(_step_lease_snapshot "$lock") || return 1
  opid=$(_step_lease_field "$snap" pid)
  otoken=$(_step_lease_field "$snap" start_token)
  cpid=$(_step_lease_field "$snap" child_pid)
  ctoken=$(_step_lease_field "$snap" child_start_token)
  if _step_lease_identity_live "$opid" "$otoken" \
      || _step_lease_identity_live "$cpid" "$ctoken"; then
    printf '%s\n' "$snap"
    return 0
  fi
  return 1
}

_step_lease_write() {
  local lock tmp child_json="null"
  lock=$(step_lease_dir "$WT")
  [[ -d "$lock" ]] || return 1
  tmp="$lock/owner.json.tmp.$$"
  [[ -z "$_STEP_CHILD_PID" ]] || child_json="$_STEP_CHILD_PID"
  jq -nc \
    --arg phase "$_STEP_LEASE_PHASE" \
    --argjson pid "$$" \
    --arg token "$_STEP_LEASE_OWNER_TOKEN" \
    --argjson child "$child_json" \
    --arg child_token "$_STEP_CHILD_TOKEN" \
    --arg started "$_STEP_LEASE_STARTED_AT" \
    '{phase:$phase,pid:$pid,start_token:$token,child_pid:$child,
      child_start_token:(if $child == null then null else $child_token end),
      started_at:$started}' > "$tmp" || { rm -f "$tmp"; return 1; }
  mv "$tmp" "$lock/owner.json"
}

# step_lease_acquire <phase> — 0 acquired; 3 another live/contended lease; 1
# local I/O failure. On rc 3, _STEP_LEASE_BLOCKED_JSON is safe for --argjson.
step_lease_acquire() {
  local phase="$1" lock observed moved stale observed_inode current_inode
  lock=$(step_lease_dir "$WT")
  mkdir -p "$WT/.autopilot"
  _STEP_LEASE_BLOCKED_JSON="null"
  while ! mkdir "$lock" 2>/dev/null; do
    if _STEP_LEASE_BLOCKED_JSON=$(step_lease_status_json "$WT"); then
      return 3
    fi

    # mkdir is atomic, but owner.json is published immediately afterwards. If
    # we caught that short window, give the creator time to publish instead of
    # misclassifying its live lock as stale. Directory identity ensures the
    # decision still applies to the same lock after the wait.
    observed_inode=$(_step_lease_inode "$lock") || return 3
    if [[ ! -f "$lock/owner.json" ]]; then
      sleep 1
      current_inode=$(_step_lease_inode "$lock") || return 3
      if [[ "$observed_inode" != "$current_inode" ]]; then
        return 3
      fi
      if _STEP_LEASE_BLOCKED_JSON=$(step_lease_status_json "$WT"); then
        return 3
      fi
    fi

    # Reclaim only the exact dead snapshot we observed. If an owner finished
    # writing between our reads, restore the moved directory and refuse rather
    # than deleting a potentially live lease.
    observed=$(cat "$lock/owner.json" 2>/dev/null || true)
    stale="$lock.stale.$$"
    if ! mv "$lock" "$stale" 2>/dev/null; then
      _STEP_LEASE_BLOCKED_JSON=$(_step_lease_snapshot "$lock" 2>/dev/null || printf 'null')
      return 3
    fi
    moved=$(cat "$stale/owner.json" 2>/dev/null || true)
    if [[ "$observed" == "$moved" ]]; then
      rm -rf "$stale"
      log_warn "Reclaimed stale managed-step lease for ${phase}." >&2
    else
      if [[ ! -e "$lock" ]]; then
        mv "$stale" "$lock" 2>/dev/null || true
      fi
      _STEP_LEASE_BLOCKED_JSON=$(_step_lease_snapshot "$lock" 2>/dev/null || printf 'null')
      return 3
    fi
  done

  _STEP_LEASE_INODE=$(_step_lease_inode "$lock") || return 1
  _STEP_LEASE_OWNED=1
  _STEP_LEASE_PHASE="$phase"
  _STEP_LEASE_STARTED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  _STEP_LEASE_OWNER_TOKEN=$(_managed_runtime_start_token "$$")
  _STEP_CHILD_PID=""
  _STEP_CHILD_TOKEN=""
  if ! _step_lease_write; then
    # Remove only the directory created above. A contender may have reclaimed
    # and replaced it while the owner record was being written.
    current_inode=$(_step_lease_inode "$lock" 2>/dev/null || true)
    if [[ -n "$current_inode" && "$current_inode" == "$_STEP_LEASE_INODE" ]]; then
      rmdir "$lock" 2>/dev/null || true
    fi
    _STEP_LEASE_OWNED=0
    _STEP_LEASE_INODE=""
    return 1
  fi
}

_step_lease_set_child() {
  _STEP_CHILD_PID="$1"
  _STEP_CHILD_TOKEN=$(_managed_runtime_start_token "$1")
  [[ -n "$_STEP_CHILD_TOKEN" ]] || return 1
  _step_lease_write
}

step_lease_release() {
  local lock snap opid otoken
  [[ "${_STEP_LEASE_OWNED:-0}" -eq 1 ]] || return 0
  lock=$(step_lease_dir "$WT")
  snap=$(_step_lease_snapshot "$lock") || { _STEP_LEASE_OWNED=0; return 0; }
  opid=$(_step_lease_field "$snap" pid)
  otoken=$(_step_lease_field "$snap" start_token)
  if [[ "$opid" == "$$" && "$otoken" == "$_STEP_LEASE_OWNER_TOKEN" ]]; then
    rm -rf "$lock"
  fi
  _STEP_LEASE_OWNED=0
  _STEP_LEASE_INODE=""
}

_step_child_stop() {
  local pid="${_STEP_CHILD_PID:-}" token="${_STEP_CHILD_TOKEN:-}"
  _step_lease_identity_live "$pid" "$token" || return 0
  _managed_runtime_signal_tree "$pid" TERM
  sleep 1
  _step_lease_identity_live "$pid" "$token" || return 0
  _managed_runtime_signal_tree "$pid" KILL
}

_step_lease_on_exit() {
  local rc=$?
  _step_child_stop
  step_lease_release
  return "$rc"
}

_step_lease_on_signal() {
  trap - INT TERM
  _step_child_stop
  verify_lock_release_if_held
  step_lease_release
  log_err "Interrupted — terminated the managed step process tree. State was not advanced; re-run to resume this phase."
  exit 130
}

# step_lease_stop <worktree> — launcher EXIT/INT backstop. Stop only identities
# recorded by this worktree's live lease; never pattern-kill Codex/Node globally.
step_lease_stop() {
  local wt="$1" lock snap opid otoken cpid ctoken signaled=0
  lock=$(step_lease_dir "$wt")
  snap=$(_step_lease_snapshot "$lock") || return 0
  opid=$(_step_lease_field "$snap" pid)
  otoken=$(_step_lease_field "$snap" start_token)
  cpid=$(_step_lease_field "$snap" child_pid)
  ctoken=$(_step_lease_field "$snap" child_start_token)

  if [[ "$opid" != "$$" ]] && _step_lease_identity_live "$opid" "$otoken"; then
    _managed_runtime_signal_tree "$opid" TERM
    signaled=1
  elif _step_lease_identity_live "$cpid" "$ctoken"; then
    _managed_runtime_signal_tree "$cpid" TERM
    signaled=1
  fi
  [[ "$signaled" -eq 0 ]] || sleep 1
  if [[ "$opid" != "$$" ]] && _step_lease_identity_live "$opid" "$otoken"; then
    _managed_runtime_signal_tree "$opid" KILL
  elif _step_lease_identity_live "$cpid" "$ctoken"; then
    _managed_runtime_signal_tree "$cpid" KILL
  fi
}

# --- verbs -------------------------------------------------------------------

# verb_step <phase> [note] — run exactly one pipeline step, gated by the same
# `need` logic as the classic loop, wrapped in a report. Exit code = the
# step's rc (the report is emitted either way); rc 3 + one JSON error object
# on stdout for gate refusals; rc 2 for an unknown phase.
verb_step() {
  local phase="${1:-}" note="${2:-}"
  local row func marker vflag prev prow pmarker
  if ! row=$(_verb_lookup "$phase"); then
    log_err "autopilot step: unknown phase '$phase' — one of: $(printf '%s\n' "$_VERB_TABLE" | while read -r n _; do printf '%s ' "$n"; done)"
    return 2
  fi
  read -r func marker vflag <<< "$row"

  if [[ "$vflag" == "verify" ]] && ! verify_enabled; then
    # "off" is the effective state whatever AUTOPILOT_VERIFY literally holds.
    jq -nc --arg p "$phase" '{error: "verify disabled", phase: $p, verify: "off"}'
    return 3
  fi
  if ! need "$marker"; then
    # Point the master at what to run instead (null when the run is complete).
    local nxt
    nxt=$(verb_next_phase) || nxt=""
    jq -nc --arg p "$phase" --arg n "$nxt" \
      '{error: "phase already done", phase: $p, next: (if $n == "" then null else $n end)}'
    return 3
  fi
  prev=$(_verb_prev "$phase")
  if [[ -n "$prev" ]]; then
    prow=$(_verb_lookup "$prev")
    read -r _ pmarker _ <<< "$prow"
    if need "$pmarker"; then
      jq -nc --arg n "$prev" '{error: "prerequisite missing", needs: $n}'
      return 3
    fi
  fi

  if [[ -n "$note" ]]; then
    MASTER_NOTE="$note"
    export MASTER_NOTE
    # Note usage is logged, not reported: the report schema stays untouched
    # (note-tracking is the master prompt's discipline, not the report's).
    log_info "step $phase: --note attached (rendered into the phase prompt)" >&2
  else
    # An ambient MASTER_NOTE inherited from the environment must not steer a
    # step invoked WITHOUT --note — the byte-identical rendering guarantee
    # holds only when the variable is genuinely unset.
    unset MASTER_NOTE
  fi

  local lease_rc=0
  if step_lease_acquire "$phase"; then
    trap '_step_lease_on_exit' EXIT
    trap '_step_lease_on_signal' INT TERM
  else
    lease_rc=$?
    if [[ "$lease_rc" -eq 3 ]]; then
      jq -nc --arg p "$phase" --argjson f "${_STEP_LEASE_BLOCKED_JSON:-null}" \
        '{error:"step already running",phase:$p,in_flight:$f}'
      return 3
    fi
    log_err "autopilot step: could not acquire the managed-step lease at $(step_lease_dir "$WT")"
    return 1
  fi

  local cost_before start rc=0 dur logf=""
  cost_before=$(state_total_cost)
  start=$SECONDS

  if [[ "$phase" == "08-local-merge" ]]; then
    _verb_step_local_merge "$cost_before"   # only returns on success (rc 0)
    return 0
  fi

  # Subshell converts the steps' exit-1 convention into a reportable rc
  # (sanctioned for every step EXCEPT 08-local-merge — lib/steps.sh header).
  # set +e around it so a failure reaches `rc=$?` instead of killing the verb;
  # `set -e` INSIDE re-arms errexit for the step body (bash ignores the
  # inherited -e in a tested context, and `( … ) || rc=$?` would disable it
  # for the whole subshell). Display output goes to stderr — stdout is
  # reserved for the report.
  # Capture what the step said. Agent phases get a log from run_phase, but a
  # shell step (06-merged pushing and opening the PR, 08-local-merge) had no log
  # at all, so a failure reported rc 1 with error_tail null and the master was
  # left to re-step blind. Truncated per attempt: the tail must describe THIS
  # attempt, not a previous one.
  local steplog="$WT/.autopilot/logs/${phase}.step.log"
  mkdir -p "$WT/.autopilot/logs" 2>/dev/null || true
  : > "$steplog" 2>/dev/null || steplog=""

  local had_e=0
  case $- in *e*) had_e=1 ;; esac
  set +e
  # Copy the step's output to the log through a FIFO rather than a pipeline or a
  # process substitution. A pipeline would make `wait` yield tee's status
  # instead of the step's; a process substitution leaves no pid to wait on, so
  # the report could read the log before tee had flushed it — which is how a
  # fast failure still came out with a null tail. Here the writer closing gives
  # tee EOF, and we wait for tee itself before reading.
  local fifo="" teepid=""
  if [[ -n "$steplog" ]]; then
    fifo="$WT/.autopilot/logs/.${phase}.step.fifo"
    rm -f "$fifo"
    if mkfifo "$fifo" 2>/dev/null; then
      tee -a "$steplog" < "$fifo" >&2 &
      teepid=$!
    else
      fifo=""; steplog=""
    fi
  fi
  if [[ -n "$fifo" ]]; then
    ( set -e; "$func" ) > "$fifo" 2>&1 &
  else
    ( set -e; "$func" ) >&2 &
  fi
  _STEP_CHILD_PID=$!
  if ! _step_lease_set_child "$_STEP_CHILD_PID"; then
    if kill -0 "$_STEP_CHILD_PID" 2>/dev/null; then
      # Live but unrecordable: we could not guarantee being able to stop it
      # later, so stop it now rather than leave an unkillable orphan.
      log_err "autopilot step: could not record child process identity; terminating it"
      _step_child_stop
      wait "$_STEP_CHILD_PID" 2>/dev/null || true
      rc=1
    else
      # Already finished — both ps and kill -0 fail on a child that exited
      # before we could look it up. There is nothing left to orphan, and its own
      # status is the honest answer: reporting rc 1 here replaced every fast
      # failure's real exit code (and its diagnosis) with a generic one.
      wait "$_STEP_CHILD_PID"
      rc=$?
    fi
  else
    wait "$_STEP_CHILD_PID"
    rc=$?
  fi
  if [[ -n "$teepid" ]]; then
    wait "$teepid" 2>/dev/null || true   # drains the FIFO, then exits on EOF
    rm -f "$fifo"
  fi
  if [[ "$had_e" -eq 1 ]]; then set -e; fi

  dur=$((SECONDS - start))
  if [[ "$phase" == "05-review-cycles" ]]; then
    logf=$(_verb_review_logfile) || logf=""
  elif [[ ! -s "$WT/.autopilot/logs/${phase}.log" && -s "$steplog" ]]; then
    # No agent log for this phase — the step log is the only diagnostic there is.
    # Where an agent log does exist it stays preferred: it carries the session id
    # a resumed phase needs, which the display capture does not.
    logf="$steplog"
  fi
  if [[ -n "$logf" ]]; then
    report_emit "$phase" "$rc" "$dur" "$cost_before" "$logf"
  else
    report_emit "$phase" "$rc" "$dur" "$cost_before"
  fi
  step_lease_release
  trap - EXIT INT TERM
  return "$rc"
}

# verb_status — one compact JSON object: where the run is and what comes next.
# Keys are schema-stable (absent values are null, never missing keys).
verb_status() {
  local sf="$WT/.autopilot/state.json"
  local phase next open cost ticket branch rmu last in_flight
  phase=$(state_phase)
  next=$(verb_next_phase) || next=""
  open=$(feedback_open_count "$WT/.autopilot/feedback.json" 2>/dev/null) || open=0
  case "$open" in ''|*[!0-9]*) open=0 ;; esac
  cost=$(state_total_cost)
  cost=$(jq -n --arg x "$cost" '$x | tonumber' 2>/dev/null) || cost=0
  ticket=$(jq -r '.ticket // ""' "$sf" 2>/dev/null) || ticket=""
  branch=$(jq -r '.branch // ""' "$sf" 2>/dev/null) || branch=""
  rmu=$(jq -r '.review_mode_used // ""' "$sf" 2>/dev/null) || rmu=""
  last="null"
  if [[ -f "$WT/.autopilot/reports.jsonl" ]]; then
    last=$(tail -n 1 "$WT/.autopilot/reports.jsonl" 2>/dev/null | jq -c . 2>/dev/null) || last=""
    [[ -n "$last" ]] || last="null"
  fi
  in_flight="null"
  if in_flight=$(step_lease_status_json "$WT"); then :; else in_flight="null"; fi
  jq -nc \
    --arg ticket "$ticket" \
    --arg phase "$phase" \
    --arg next "$next" \
    --argjson open "$open" \
    --argjson cost "$cost" \
    --arg branch "$branch" \
    --arg wt "$WT" \
    --arg verify "${AUTOPILOT_VERIFY:-off}" \
    --arg rmu "$rmu" \
    --argjson last "$last" \
    --argjson in_flight "$in_flight" \
    '{ticket: (if $ticket == "" then null else $ticket end),
      phase: $phase,
      next: (if $next == "" then null else $next end),
      open_findings: $open,
      total_cost_usd: $cost,
      branch: (if $branch == "" then null else $branch end),
      worktree: $wt,
      verify: $verify,
      in_flight: $in_flight,
      review_mode_used: (if $rmu == "" then null else $rmu end),
      last_report: $last}'
}

# verb_next — next phase NAME only; rc 1 + nothing when complete.
verb_next() { verb_next_phase; }

# verb_report <phase> — thin passthrough over report_last (rc and stdout).
verb_report() { report_last "${1:-}"; }

# Phases the master may send a run back to, and the marker that puts it there.
# Only the two a root-cause correction re-runs: re-planning when the plan aims at
# the symptom, and re-implementing when the implementation drifted from a sound
# plan. Every later phase re-runs on its own once the run moves forward again.
_VERB_REWIND_TABLE='03-plan research_done
04-implement plan_approved'

# verb_rewind <phase> <note> — set the run back so <phase> runs again. Refused
# (rc 3, one JSON error object) when the run has not got past <phase> yet, once
# the change has reached local main, while a step is in flight, and once the
# run's rewind budget (AUTOPILOT_REWIND_BUDGET, default 1) is spent. Each rewind
# is recorded in state.json `.rewinds` with its reason. rc 2 for usage errors.
verb_rewind() {
  local phase="${1:-}" note="${2:-}" target cur budget used now tmp
  target=$(printf '%s\n' "$_VERB_REWIND_TABLE" | awk -v p="$phase" '$1 == p { print $2 }')
  if [[ -z "$target" ]]; then
    log_err "autopilot rewind: '$phase' cannot be rewound to — one of: 03-plan 04-implement"
    return 2
  fi
  if [[ -z "$note" ]]; then
    log_err "autopilot rewind: --note is required — say what the earlier pass got wrong"
    return 2
  fi
  cur=$(state_phase)
  if ! phase_lt "$target" "$cur"; then
    jq -nc --arg p "$phase" --arg c "$cur" '{error: "nothing to rewind", phase: $p, current: $c}'
    return 3
  fi
  if ! phase_lt "$cur" local_merge_done; then
    jq -nc --arg p "$phase" --arg c "$cur" '{error: "past local merge", phase: $p, current: $c}'
    return 3
  fi
  budget="${AUTOPILOT_REWIND_BUDGET:-1}"
  case "$budget" in ''|*[!0-9]*) budget=1 ;; esac
  used=$(jq -r '(.rewinds // []) | length' "$WT/.autopilot/state.json" 2>/dev/null) || used=0
  if [[ "$used" -ge "$budget" ]]; then
    jq -nc --argjson u "$used" --argjson b "$budget" '{error: "rewind budget spent", used: $u, budget: $b}'
    return 3
  fi

  local lease_rc=0
  step_lease_acquire "rewind" || lease_rc=$?
  if [[ "$lease_rc" -eq 3 ]]; then
    jq -nc --arg p "$phase" --argjson f "${_STEP_LEASE_BLOCKED_JSON:-null}" \
      '{error: "step already running", phase: $p, in_flight: $f}'
    return 3
  elif [[ "$lease_rc" -ne 0 ]]; then
    log_err "autopilot rewind: could not acquire the managed-step lease at $(step_lease_dir "$WT")"
    return 1
  fi

  now=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
  tmp=$(mktemp)
  jq --arg t "$target" --arg p "$phase" --arg c "$cur" --arg n "$note" --arg at "$now" \
    '.phase = $t | .updated_at = $at
     | .rewinds = ((.rewinds // []) + [{to: $p, from: $c, note: $n, at: $at}])' \
    "$WT/.autopilot/state.json" > "$tmp" && mv "$tmp" "$WT/.autopilot/state.json"
  step_lease_release
  log_info "rewind: $cur → $target ($phase runs next)" >&2

  local nxt
  nxt=$(verb_next_phase) || nxt=""
  jq -nc --arg p "$phase" --arg c "$cur" --arg n "$nxt" --argjson left "$((budget - used - 1))" \
    '{rewound: $p, from: $c, next: (if $n == "" then null else $n end), rewinds_left: $left}'
}

# _runtime_manifest_for_path <changed-path> — print the nearest package.json at
# or above a changed path (relative to WT). The root manifest is considered too.
# This is discovery only: no package-manager command runs here.
_runtime_manifest_for_path() {
  local path="$1" dir candidate parent
  dir="${path%/*}"
  [[ "$dir" == "$path" ]] && dir=""
  while :; do
    candidate="${dir:+$dir/}package.json"
    if [[ -f "$WT/$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
    [[ -n "$dir" ]] || return 1
    parent="${dir%/*}"
    [[ "$parent" == "$dir" ]] && parent=""
    dir="$parent"
  done
}

# verb_runtime_context — one read-only JSON briefing for the managed master.
# It resolves the actual review diff and exposes scripts from the root, the
# nearest package manifest for every changed path, and tracked manifests with
# likely runtime entry scripts (so a changed client can still reveal a separate
# server). The model still decides the minimum topology; no script executes here.
# Invalid manifests are surfaced, never fatal.
verb_runtime_context() {
  local base head changedf manifestsf packagesf hintsf path manifest pkg_json
  base=$(git -C "$WT" merge-base "$(base_ref "$WT")" HEAD 2>/dev/null) \
    || { log_err "runtime-context: could not resolve the diff base for $WT"; return 1; }
  head=$(git -C "$WT" rev-parse HEAD 2>/dev/null) \
    || { log_err "runtime-context: could not resolve HEAD for $WT"; return 1; }
  changedf=$(mktemp) || return 1
  manifestsf=$(mktemp) || { rm -f "$changedf"; return 1; }
  packagesf=$(mktemp) || { rm -f "$changedf" "$manifestsf"; return 1; }
  hintsf=$(mktemp) || { rm -f "$changedf" "$manifestsf" "$packagesf"; return 1; }

  git -C "$WT" diff --name-only "$base..$head" > "$changedf"
  [[ -f "$WT/package.json" ]] && printf '%s\n' package.json >> "$manifestsf"
  while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    manifest=$(_runtime_manifest_for_path "$path") || manifest=""
    [[ -n "$manifest" ]] && printf '%s\n' "$manifest" >> "$manifestsf"
  done < "$changedf"
  # Include plausible sibling runtimes in a monorepo. This matters when the diff
  # is client-only but the acceptance flow genuinely needs a separately packaged
  # API (or the inverse). Tracked files only: node_modules/vendor copies cannot
  # flood the briefing.
  while IFS= read -r manifest; do
    [[ -n "$manifest" && -f "$WT/$manifest" ]] || continue
    if jq -e '
      [(.scripts // {} | keys[]) |
       select(test("(^|[-:])(dev|start|serve|preview|storybook|client|server|web|api)([-:]|$)"; "i"))]
      | length > 0' "$WT/$manifest" >/dev/null 2>&1; then
      printf '%s\n' "$manifest" >> "$manifestsf"
    fi
  done <<< "$(git -C "$WT" ls-files '*package.json' 2>/dev/null)"
  sort -u "$manifestsf" -o "$manifestsf"

  while IFS= read -r manifest; do
    [[ -n "$manifest" ]] || continue
    if pkg_json=$(jq -c --arg path "$manifest" \
        '{path:$path, name:(.name // null), package_manager:(.packageManager // null), scripts:(.scripts // {})}' \
        "$WT/$manifest" 2>/dev/null); then
      printf '%s\n' "$pkg_json" >> "$packagesf"
    else
      jq -nc --arg path "$manifest" '{path:$path, error:"invalid package.json"}' >> "$packagesf"
    fi
  done < "$manifestsf"

  # Small, high-signal root hints. The master may read these and files adjacent
  # to a relevant manifest, but this verb intentionally does not dump their
  # contents into its context window.
  for path in README.md README package-lock.json pnpm-lock.yaml yarn.lock bun.lockb \
              pnpm-workspace.yaml turbo.json nx.json Makefile compose.yml compose.yaml \
              docker-compose.yml docker-compose.yaml; do
    [[ -f "$WT/$path" ]] && printf '%s\n' "$path" >> "$hintsf"
  done

  jq -nc \
    --arg worktree "$WT" --arg base_sha "$base" --arg head_sha "$head" \
    --argjson changed_files "$(jq -Rsc 'split("\n") | map(select(length > 0))' "$changedf")" \
    --argjson packages "$(jq -sc '.' "$packagesf")" \
    --argjson runtime_hints "$(jq -Rsc 'split("\n") | map(select(length > 0))' "$hintsf")" \
    '{worktree:$worktree, base_sha:$base_sha, head_sha:$head_sha,
      changed_files:$changed_files, packages:$packages, runtime_hints:$runtime_hints}'
  rm -f "$changedf" "$manifestsf" "$packagesf" "$hintsf"
}

verb_runtime_port() { managed_runtime_free_port; }

verb_runtime_start() {
  managed_runtime_start "$WT" "$1" "$2" "$3" "$4"
}

verb_runtime_stop() {
  managed_runtime_stop_all "$WT"
  local file
  file=$(managed_runtime_file "$WT")
  if [[ -f "$file" ]]; then
    jq -c '{owner,status,services:[.services[]? | {name,pid,url,status,log}]}' "$file"
  else
    printf '%s\n' '{"owner":"managed-master","status":"stopped","services":[]}'
  fi
}

# verb_main <verb> [args] — parse, resolve the run context exactly like the
# classic path (source_repo_resolve + config_load + WT via resolve_wt or CWD),
# set the env the steps read, dispatch. rc = the verb's rc.
verb_main() {
  local verb="${1:-}"
  case "$verb" in
    step|rewind|status|report|next|runtime-context|runtime-port|runtime-start|runtime-stop) ;;
    *) log_err "autopilot: unknown verb '$verb' (expected step | rewind | status | report | next | runtime-context | runtime-port | runtime-start | runtime-stop)"; return 2 ;;
  esac
  shift

  local phase="" ticket="" note="" runtime_cwd="." runtime_url="" runtime_command=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --ticket)   [[ $# -ge 2 ]] || { log_err "autopilot $verb: --ticket needs a value"; return 2; }
                  ticket="$2"; shift 2 ;;
      --ticket=*) ticket="${1#--ticket=}"; shift ;;
      --note)     [[ $# -ge 2 ]] || { log_err "autopilot $verb: --note needs a value"; return 2; }
                  note="$2"; shift 2 ;;
      --note=*)   note="${1#--note=}"; shift ;;
      --cwd)      [[ $# -ge 2 ]] || { log_err "autopilot $verb: --cwd needs a value"; return 2; }
                  runtime_cwd="$2"; shift 2 ;;
      --cwd=*)    runtime_cwd="${1#--cwd=}"; shift ;;
      --url)      [[ $# -ge 2 ]] || { log_err "autopilot $verb: --url needs a value"; return 2; }
                  runtime_url="$2"; shift 2 ;;
      --url=*)    runtime_url="${1#--url=}"; shift ;;
      --command)  [[ $# -ge 2 ]] || { log_err "autopilot $verb: --command needs a value"; return 2; }
                  runtime_command="$2"; shift 2 ;;
      --command=*) runtime_command="${1#--command=}"; shift ;;
      -*)         log_err "autopilot $verb: unknown flag '$1'"; return 2 ;;
      *)          if [[ -z "$phase" ]]; then phase="$1"; shift
                  else log_err "autopilot $verb: unexpected argument '$1'"; return 2; fi ;;
    esac
  done
  case "$verb" in
    step|rewind|report|runtime-start)
      [[ -n "$phase" ]] || { log_err "autopilot $verb: missing <phase> argument"; return 2; } ;;
    *)
      [[ -z "$phase" ]] || { log_err "autopilot $verb: unexpected argument '$phase'"; return 2; } ;;
  esac
  if [[ -n "$note" && "$verb" != "step" && "$verb" != "rewind" ]]; then
    log_err "autopilot $verb: --note is only valid with 'step' or 'rewind'"
    return 2
  fi
  if [[ "$verb" != "runtime-start" && ( "$runtime_cwd" != "." || -n "$runtime_url" || -n "$runtime_command" ) ]]; then
    log_err "autopilot $verb: --cwd/--url/--command are only valid with 'runtime-start'"
    return 2
  fi
  if [[ "$verb" == "runtime-start" && -z "$runtime_command" ]]; then
    log_err "autopilot runtime-start: --command is required"
    return 2
  fi

  # Same context derivation as the classic path (shared function — its
  # log_info goes to stderr here; stdout is reserved for the verb's answer).
  # config_load too: it sources the repo's .autopilotrc, and a stray echo in
  # a user rc must not prepend garbage to the verb's JSON.
  source_repo_resolve >&2 || return 1
  config_load >&2

  PROJECT="$(cd "$SOURCE_REPO" && config_project_name)"
  if [[ -n "$ticket" ]]; then
    WT="$(resolve_wt "$ticket" "$PROJECT")" || return 1
  else
    local top
    top="$(git -C "$CWD" rev-parse --show-toplevel 2>/dev/null || true)"
    if [[ -z "$top" || ! -f "$top/.autopilot/state.json" ]]; then
      log_err "autopilot $verb: no run context — pass --ticket <id>, or run from inside a worktree carrying .autopilot/state.json"
      return 1
    fi
    WT="$top"
  fi

  # Managed invocation flags belong to the run, not to whichever environment
  # a Codex command tool happened to use for this verb process.
  state_run_settings_restore

  # The env the classic loop sets before steps run. TICKET: state.json first
  # (authoritative once phase01 recorded it), then the --ticket argument, then
  # the run-dir name (which IS the lowercased ticket/slug by construction).
  TICKET="$(jq -r '.ticket // empty' "$WT/.autopilot/state.json" 2>/dev/null)" || TICKET=""
  [[ -n "$TICKET" ]] || TICKET="$ticket"
  [[ -n "$TICKET" ]] || TICKET="$(basename "$WT")"
  TICKET_LC="$(printf '%s' "$TICKET" | tr '[:upper:]' '[:lower:]')"
  # SLUG (used only by the 03-plan prompt): recovered from the recorded branch
  # (Linear mode names it feature/<ticket_lc>-<slug>); empty when the branch
  # carries no slug — same as a classic run given a bare ticket id.
  local _branch
  _branch="$(jq -r '.branch // ""' "$WT/.autopilot/state.json" 2>/dev/null)" || _branch=""
  SLUG=""
  case "$_branch" in
    "feature/${TICKET_LC}-"*) SLUG="${_branch#feature/"${TICKET_LC}"-}" ;;
  esac
  DATE="$(date -u +%F)"
  # INPUT feeds step_worktree on the (rare) resume of a crashed phase 01: the
  # bare ticket id is a valid Linear input for the classic derivation.
  # shellcheck disable=SC2034  # read by lib/steps.sh step_worktree
  INPUT="$TICKET"
  export WT SOURCE_REPO TICKET SLUG PROJECT TICKET_LC DATE

  case "$verb" in
    step)   verb_step "$phase" "$note" ;;
    rewind) verb_rewind "$phase" "$note" ;;
    status) verb_status ;;
    report) verb_report "$phase" ;;
    next)   verb_next ;;
    runtime-context) verb_runtime_context ;;
    runtime-port) verb_runtime_port ;;
    runtime-start) verb_runtime_start "$phase" "$runtime_cwd" "$runtime_url" "$runtime_command" ;;
    runtime-stop) verb_runtime_stop ;;
  esac
}
