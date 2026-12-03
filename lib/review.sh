#!/usr/bin/env bash
# Review cycle driver. Requires $WT and prior libs sourced.

# Sentinel return code from run_review_cycle: the finder pass (reviewer + adversary
# + codex) left no open findings, so the cycle converged and the driver should stop
# the loop instead of running more cycles. Distinct from 0 (ran fixer, continue) and
# 1 (a phase failed).
REVIEW_CONVERGED=10

# Sentinel from run_inline_cycle: the inline path can't or shouldn't finish this
# cycle (escalation requested, resume impossible, codex mid-phase failure) —
# the driver falls back to the phased cycle for the SAME cycle number.
REVIEW_INLINE_FALLBACK=11

# feedback_open_count <feedback.json> — number of items still needing a fix (status
# == "open"). The convergence signal for early-exit. 0 on a missing/malformed file.
feedback_open_count() {
  jq '[.items[] | select(.status == "open")] | length' "$1" 2>/dev/null || echo 0
}

# feedback_open_count_from <feedback.json> <source> — open items raised by one
# source (e.g. "prod-replay"). 0 on a missing/malformed file.
feedback_open_count_from() {
  jq --arg s "$2" '[.items[] | select(.status == "open" and .source == $s)] | length' "$1" 2>/dev/null || echo 0
}

# feedback_restore_if_corrupt <file> <backup>
# Codex writes feedback.json directly; a malformed write must not poison the fixer.
# If <file> is not valid JSON, restore <backup> over it and return 1. Otherwise 0.
feedback_restore_if_corrupt() {
  local f="$1" bak="$2"
  if jq empty "$f" >/dev/null 2>&1; then
    return 0
  fi
  log_err "Codex corrupted ${f}; restoring from backup"
  mv "$bak" "$f"
  return 1
}

# run_review_cycle <N>
run_review_cycle() {
  local n="$1"
  local base head
  base=$(git -C "$WT" merge-base "$(base_ref "$WT")" HEAD)
  head=$(git -C "$WT" rev-parse HEAD)

  local tmp
  tmp=$(mktemp)
  jq --argjson n "$n" --arg b "$base" --arg h "$head" --arg t "$(date -u +%FT%TZ)" \
    '.cycles += [{n: $n, started_at: $t, base_sha: $b, head_sha: $h}]' \
    "$WT/.autopilot/feedback.json" > "$tmp"
  mv "$tmp" "$WT/.autopilot/feedback.json"

  export CYCLE="$n" BASE_SHA="$base" HEAD_SHA="$head"

  # Finder pass: reviewer + adversary + (second-model) codex. All three append
  # open findings to feedback.json before the convergence check below.
  run_phase 05a-reviewer  review || return 1
  run_phase 05b-adversary review || return 1

  if codex_available; then
    local fb="$WT/.autopilot/feedback.json"
    cp "$fb" "$fb.bak"
    if run_phase 05bx-codex cross; then
      feedback_restore_if_corrupt "$fb" "$fb.bak" || return 1
      rm -f "$fb.bak"
    else
      log_err "Codex phase failed; restoring feedback.json"
      mv "$fb.bak" "$fb"
      return 1
    fi
  else
    log_warn "codex not on PATH; skipping cross-review (set/clear AUTOPILOT_CODEX_CMD to control)"
  fi

  # Early-exit: if the finder pass (including codex) left nothing open, there is
  # nothing for the fixer to do and re-reviewing an unchanged, clean diff would
  # only burn tokens. Signal convergence so the driver stops the cycle loop.
  if [[ "$(feedback_open_count "$WT/.autopilot/feedback.json")" -eq 0 ]]; then
    log_ok "Cycle ${n}: no open findings after review — converged, skipping fixer."
    return "$REVIEW_CONVERGED"
  fi

  run_phase 05c-fixer     review || return 1
  return 0
}

# review_mode_choice — resolve the review path for this run: honors
# AUTOPILOT_REVIEW_MODE (inline/phased pin it), else the implement agent's
# state.json .review.mode; anything missing/unknown resolves to phased.
# Prints "inline" or "phased". Under AUTOPILOT_AGENT=codex it is always
# "phased" — inline resumes a claude session via --resume, which codex has no
# equivalent for in this pipeline — gated explicitly here (cheaper and clearer
# than falling through to the session-id fallback), overriding even a pinned
# inline. Stdout is the captured value, so the log line goes to stderr.
review_mode_choice() {
  local mode="${AUTOPILOT_REVIEW_MODE:-agent}" choice
  if [[ "${AUTOPILOT_AGENT:-claude}" == "codex" ]]; then
    log_info "AUTOPILOT_AGENT=codex — inline review unavailable; using phased review." >&2
    printf 'phased\n'
    return 0
  fi
  case "$mode" in
    inline|phased) printf '%s\n' "$mode"; return 0 ;;
  esac
  choice=$(jq -r '.review.mode // "phased"' "$WT/.autopilot/state.json" 2>/dev/null) || choice="phased"
  case "$choice" in
    inline) printf 'inline\n' ;;
    *)      printf 'phased\n' ;;
  esac
}

# review_escalate_requested — true when the inline phase asked for the phased
# pipeline (state.json .review.escalate == true).
review_escalate_requested() {
  [[ "$(jq -r '.review.escalate // false' "$WT/.autopilot/state.json" 2>/dev/null || echo false)" == "true" ]]
}

# run_inline_cycle <N>
# One-phase inline review: resume the prior session (implement for cycle 1,
# the previous 05i for later cycles) and let it run codex as the independent
# finder, triage, fix, and re-check. Returns:
#   0                       cycle ran, findings were fixed — driver re-loops
#   REVIEW_CONVERGED        codex re-pass clean, nothing open — stop cycling
#   REVIEW_INLINE_FALLBACK  can't/shouldn't continue inline — run phased cycle N
run_inline_cycle() {
  local n="$1" sid logbase="$WT/.autopilot/logs"
  # Later cycles resume the previous inline session so context stays warm.
  sid=$(phase_session_id "$logbase/05i-inline-review.log" 2>/dev/null) \
    || sid=$(phase_session_id "$logbase/04-implement.log" 2>/dev/null) || sid=""
  if [[ -z "$sid" ]]; then
    log_warn "Inline review: no resumable session id found — falling back to phased."
    return "$REVIEW_INLINE_FALLBACK"
  fi

  local base head tmp fb="$WT/.autopilot/feedback.json"
  base=$(git -C "$WT" merge-base "$(base_ref "$WT")" HEAD)
  head=$(git -C "$WT" rev-parse HEAD)
  tmp=$(mktemp)
  jq --argjson n "$n" --arg b "$base" --arg h "$head" --arg t "$(date -u +%FT%TZ)" \
    '.cycles += [{n: $n, mode: "inline", started_at: $t, base_sha: $b, head_sha: $h}]' \
    "$fb" > "$tmp" && mv "$tmp" "$fb"

  export CYCLE="$n" BASE_SHA="$base" HEAD_SHA="$head" CODEX_CMD="$AUTOPILOT_CODEX_CMD"
  cp "$fb" "$fb.bak"
  # Primary profile: a resumed session keeps the model it started with.
  if ! run_phase 05i-inline-review primary "$sid"; then
    log_warn "Inline review phase failed; restoring feedback.json and falling back to phased."
    mv "$fb.bak" "$fb"
    return "$REVIEW_INLINE_FALLBACK"
  fi
  feedback_restore_if_corrupt "$fb" "$fb.bak" || return "$REVIEW_INLINE_FALLBACK"
  rm -f "$fb.bak"

  if review_escalate_requested; then
    log_warn "Inline review escalated (see state.json .review.reason) — running phased cycle ${n}."
    return "$REVIEW_INLINE_FALLBACK"
  fi
  if [[ "$(feedback_open_count "$fb")" -gt 0 ]]; then
    log_warn "Inline review left open findings without escalating — falling back to phased."
    return "$REVIEW_INLINE_FALLBACK"
  fi
  # Nothing open. If this cycle actually fixed things, one more cycle re-checks
  # them; if it changed nothing (codex clean on first pass), we're converged.
  if jq -e --argjson n "$n" \
       '[.items[] | select(.cycle == $n and .found_by == "codex-inline")] | length == 0' \
       "$fb" >/dev/null 2>&1; then
    log_ok "Inline cycle ${n}: codex found nothing — converged."
    return "$REVIEW_CONVERGED"
  fi
  return 0
}
