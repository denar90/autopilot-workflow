#!/usr/bin/env bash
# Per-step report emission — the subagent→master channel. Each pipeline step
# ends with one compact JSON report (~15 lines) on stdout, appended as one
# line to $WT/.autopilot/reports.jsonl. The master reads reports, never raw
# logs (it greps a log only when diagnosing a failure).
#
# Uses $WT (worktree root, consistent with the rest of the lib; unset degrades,
# see report_emit) and these sourced first: ui.sh (log_warn), review.sh
# (feedback_open_count), agent.sh (phase_session_id).
#
# report_emit is the failure-path reporter for EVERYTHING, so it must never
# itself fail: it is set -e safe as a bare statement under `set -euo pipefail`,
# and every input failure (missing state.json, missing feedback.json, garbage
# numbers, even a bare/empty $WT) degrades to nulls/0s instead of erroring.

# _report_int <value> — <value> if it is a plain non-negative integer, else 0.
_report_int() {
  case "${1:-}" in
    ''|*[!0-9]*) printf '0\n' ;;
    *)           printf '%s\n' "$1" ;;
  esac
}

# _report_num <value> — <value> if jq can parse it as a number, else 0.
_report_num() {
  jq -n --arg x "${1:-}" '$x | tonumber' 2>/dev/null || echo 0
}

# report_emit <phase> <rc> <duration_s> <cost_before> [logfile]
# Assemble and emit the step report:
#   phase, rc, duration_s, ts (UTC ISO)
#   cost_usd       state .total_cost_usd minus <cost_before>, 4dp, floor 0
#   open_findings  feedback_open_count of $WT/.autopilot/feedback.json —
#                  but null when the file exists yet is not valid JSON: 0 is
#                  the convergence signal and the resumed master's memory, so
#                  a corrupt file must read as "unknown", never as "converged"
#   artifacts      fixed per-phase map, filtered to files that exist on disk
#   error_tail     rc != 0: last 3 log lines, ANSI/control-stripped, ~200
#                  chars per line; null on success or when the log is missing
#   session_id     phase_session_id of the phase log, else null
# [logfile] overrides the derived $WT/.autopilot/logs/<phase>.log — for
# aggregate phases (e.g. 05-review-cycles) that have no log of their own but
# should report the tail/session of the sub-phase log that actually failed.
# Prints the JSON to stdout AND appends it (compact, one line) to
# $WT/.autopilot/reports.jsonl. ALWAYS returns 0 (see file header).
report_emit() {
  # ${WT:-.} — an unset WT (set -u) must degrade like every other bad input,
  # not abort; "." never resolves to a run dir, so everything nulls out.
  local phase="${1:-}" wt="${WT:-.}" rc dur before total cost open ts
  rc=$(_report_int "${2:-0}")
  dur=$(_report_num "${3:-0}")
  before=$(_report_num "${4:-0}")
  ts=$(date -u +"%Y-%m-%dT%H:%M:%SZ") || ts=""

  # Cost delta: state total minus the caller's pre-step snapshot.
  total=$(jq -r '.total_cost_usd // 0' "$wt/.autopilot/state.json" 2>/dev/null) || total=0
  total=$(_report_num "$total")
  cost=$(jq -n --argjson t "$total" --argjson b "$before" \
    '((($t - $b) * 10000 | round) / 10000) | if . < 0 then 0 else . end' 2>/dev/null) || cost=0

  # open_findings as a JSON literal: a number, or null when feedback.json is
  # present but corrupt (report_emit-local check — feedback_open_count itself
  # stays 0-on-garbage, the convergence loop depends on that).
  if [[ -f "$wt/.autopilot/feedback.json" ]] \
      && ! jq empty "$wt/.autopilot/feedback.json" >/dev/null 2>&1; then
    open="null"
  else
    open=$(feedback_open_count "$wt/.autopilot/feedback.json" 2>/dev/null) || open=0
    open=$(_report_int "$open")
  fi

  # Fixed per-phase artifact map; only paths that actually exist make the list.
  # 07a/07b/07c is deliberate (the test-plan phases only) — 07-visual-verify
  # writes feedback items, not test-plan.md, and stays unmapped.
  local art="" artifacts='[]'
  case "$phase" in
    03*)            art=".autopilot/plan.md" ;;
    05*)            art=".autopilot/feedback.json" ;;
    07a*|07b*|07c*) art=".autopilot/test-plan.md" ;;
    07r*)           art=".autopilot/prod-replay.md" ;;
    09*)            art=".autopilot/test-results.md" ;;
  esac
  if [[ -n "$art" && -f "$wt/$art" ]]; then
    artifacts=$(jq -n --arg p "$art" '[$p]' 2>/dev/null) || artifacts='[]'
  fi

  # Failure tail: printable text only (ANSI + control chars stripped, each
  # line cut to ~200 chars) — JSON-safe via --arg below. Empty ⇒ null.
  local logf="${5:-$wt/.autopilot/logs/${phase}.log}" tail_txt="" esc
  if [[ "$rc" -ne 0 && -f "$logf" ]]; then
    esc=$(printf '\033')
    tail_txt=$(tail -n 3 "$logf" 2>/dev/null \
      | sed -e "s/${esc}\[[0-9;]*[A-Za-z]//g" \
      | tr -d '\000-\010\013\014\016-\037\177' \
      | cut -c 1-200) || tail_txt=""
  fi

  local sid=""
  sid=$(phase_session_id "$logf" 2>/dev/null) || sid=""

  local json=""
  json=$(jq -n \
    --arg phase "$phase" \
    --argjson rc "$rc" \
    --argjson dur "$dur" \
    --arg ts "$ts" \
    --argjson cost "$cost" \
    --argjson open "$open" \
    --argjson artifacts "$artifacts" \
    --arg tail "$tail_txt" \
    --arg sid "$sid" \
    '{phase: $phase, rc: $rc, duration_s: $dur, ts: $ts, cost_usd: $cost,
      open_findings: $open, artifacts: $artifacts,
      error_tail: (if $tail == "" then null else $tail end),
      session_id: (if $sid == "" then null else $sid end)}' 2>/dev/null) || json=""
  [[ -n "$json" ]] || return 0   # inputs are sanitized; belt-and-braces only

  printf '%s\n' "$json"

  # Append one compact line; a failed append (unwritable dir) warns, never errors.
  local line=""
  line=$(printf '%s\n' "$json" | jq -c . 2>/dev/null) || line=""
  if [[ -n "$line" ]]; then
    mkdir -p "$wt/.autopilot" 2>/dev/null || true
    printf '%s\n' "$line" >> "$wt/.autopilot/reports.jsonl" 2>/dev/null \
      || log_warn "report_emit: could not append to $wt/.autopilot/reports.jsonl"
  fi
  return 0
}

# report_last <phase> — print the LAST reports.jsonl line whose .phase matches;
# rc 1 with nothing on stdout when there is none (or no reports.jsonl yet).
# `autopilot report <phase>` is a thin wrapper over this.
report_last() {
  local phase="${1:-}" f="${WT:-.}/.autopilot/reports.jsonl" line=""
  [[ -f "$f" ]] || return 1
  line=$(jq -c --arg p "$phase" 'select(.phase == $p)' "$f" 2>/dev/null | tail -n 1) || line=""
  [[ -n "$line" ]] || return 1
  printf '%s\n' "$line"
}
