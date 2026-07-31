#!/usr/bin/env bash
# The managed-master control surface: `autopilot step|status|report|next`.
# bin/autopilot hands off to verb_main BEFORE its flag loop; verbs never fall
# through to the classic pipeline. Requires ui.sh config.sh phases.sh state.sh
# agent.sh checkpoint.sh review.sh verify.sh reports.sh steps.sh sourced first,
# and — like lib/steps.sh — a caller running `set -euo pipefail` (bin/autopilot
# does; the exit-1 convention inside steps depends on it).
#
# Stdout discipline: a verb's stdout carries ONLY its answer — report_emit's
# JSON (step), one compact JSON object (status), a report line (report), or a
# phase name (next). Step display output (run_phase tee/filter, log_info/log_ok)
# is redirected to stderr in the verb path only; the classic loop is untouched.
# Gate refusals are rc 3 with one JSON error object on stdout; parsing errors
# are rc 2 with a message on stderr. Callers classify a verb outcome by the
# payload shape — {"error":…} is a gate refusal, {"phase":…} a step report —
# never by rc alone: a step propagates whatever exit code it died with.
#
# Concurrency and ownership notes:
#   - ONE in-flight step per worktree: retrying a phase while its step still
#     runs races the worktree and the phase logfile — wait for it or kill it
#     first. A concurrent 08-local-merge retry stands by on the verify lock
#     silently (no output until it acquires).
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
# 08-local-merge special-casing — option (a) of the two sanctioned in the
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
  f=$(ls -t "$WT/.autopilot/logs"/05*.log 2>/dev/null | head -n 1) || f=""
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
  restart_ready "${SOURCE_REPO:-.}"
  verify_lock_release_if_held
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
  trap 'verify_lock_release_if_held; log_err "Interrupted — stopping. State not advanced; re-run to resume this phase."; exit 130' INT TERM
  step_local_merge >&2
  _VERB_MERGE_DONE=1
  report_emit 08-local-merge 0 $((SECONDS - _VERB_MERGE_START)) "$_VERB_MERGE_COST_BEFORE"
  # The EXIT trap stays installed: at verb exit it repeats the pid-scoped
  # restart_ready + release backstop exactly like bin/autopilot's EXIT trap
  # (both are no-ops now — lock released, _VERB_MERGE_DONE=1).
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
  local had_e=0
  case $- in *e*) had_e=1 ;; esac
  set +e
  ( set -e; "$func" ) >&2
  rc=$?
  if [[ "$had_e" -eq 1 ]]; then set -e; fi

  dur=$((SECONDS - start))
  if [[ "$phase" == "05-review-cycles" ]]; then
    logf=$(_verb_review_logfile) || logf=""
  fi
  if [[ -n "$logf" ]]; then
    report_emit "$phase" "$rc" "$dur" "$cost_before" "$logf"
  else
    report_emit "$phase" "$rc" "$dur" "$cost_before"
  fi
  return "$rc"
}

# verb_status — one compact JSON object: where the run is and what comes next.
# Keys are schema-stable (absent values are null, never missing keys).
verb_status() {
  local sf="$WT/.autopilot/state.json"
  local phase next open cost ticket branch rmu last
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
    '{ticket: (if $ticket == "" then null else $ticket end),
      phase: $phase,
      next: (if $next == "" then null else $next end),
      open_findings: $open,
      total_cost_usd: $cost,
      branch: (if $branch == "" then null else $branch end),
      worktree: $wt,
      verify: $verify,
      review_mode_used: (if $rmu == "" then null else $rmu end),
      last_report: $last}'
}

# verb_next — next phase NAME only; rc 1 + nothing when complete.
verb_next() { verb_next_phase; }

# verb_report <phase> — thin passthrough over report_last (rc and stdout).
verb_report() { report_last "${1:-}"; }

# verb_main <verb> [args] — parse, resolve the run context exactly like the
# classic path (source_repo_resolve + config_load + WT via resolve_wt or CWD),
# set the env the steps read, dispatch. rc = the verb's rc.
verb_main() {
  local verb="${1:-}"
  case "$verb" in
    step|status|report|next) ;;
    *) log_err "autopilot: unknown verb '$verb' (expected step | status | report | next)"; return 2 ;;
  esac
  shift

  local phase="" ticket="" note=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --ticket)   [[ $# -ge 2 ]] || { log_err "autopilot $verb: --ticket needs a value"; return 2; }
                  ticket="$2"; shift 2 ;;
      --ticket=*) ticket="${1#--ticket=}"; shift ;;
      --note)     [[ $# -ge 2 ]] || { log_err "autopilot $verb: --note needs a value"; return 2; }
                  note="$2"; shift 2 ;;
      --note=*)   note="${1#--note=}"; shift ;;
      -*)         log_err "autopilot $verb: unknown flag '$1'"; return 2 ;;
      *)          if [[ -z "$phase" ]]; then phase="$1"; shift
                  else log_err "autopilot $verb: unexpected argument '$1'"; return 2; fi ;;
    esac
  done
  case "$verb" in
    step|report)
      [[ -n "$phase" ]] || { log_err "autopilot $verb: missing <phase> argument"; return 2; } ;;
    *)
      [[ -z "$phase" ]] || { log_err "autopilot $verb: unexpected argument '$phase'"; return 2; } ;;
  esac
  if [[ -n "$note" && "$verb" != "step" ]]; then
    log_err "autopilot $verb: --note is only valid with 'step'"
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
    status) verb_status ;;
    report) verb_report "$phase" ;;
    next)   verb_next ;;
  esac
}
