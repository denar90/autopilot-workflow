#!/usr/bin/env bash
# Interactive checkpoints. Reads from /dev/tty so checkpoints work when stdout
# is piped to tee. Honors $AUTOPILOT_MODE (interactive|full).
# Requires ui.sh + state.sh sourced and $WT set: checkpoint_review persists its
# decision via state_set (see the note on _AUTOPILOT_REVIEW_DECISION below).

# _ask fails fast (rc 1) when no usable tty is attached — a headless
# interactive run (nohup, CI, a managed master driving checkpoints without a
# terminal) must surface "no tty" once instead of burning retries on EIO or
# hanging. The open-probe (not -r/-w, which only checks mode bits) is the real
# test: opening /dev/tty fails without a controlling terminal.
# _AUTOPILOT_TTY is a test seam only — there is no way to fake the absence of
# a controlling tty inside bats portably; production always uses /dev/tty.
_ask() {
  local prompt="$1" reply="" tty="${_AUTOPILOT_TTY:-/dev/tty}"
  if ! { : < "$tty" && : > "$tty"; } 2>/dev/null; then
    log_err "Checkpoint needs a usable tty and none is attached (headless run?) — use --full (auto-approve), or run from a real terminal."
    return 1
  fi
  printf "%s " "$prompt" > "$tty"
  IFS= read -r reply < "$tty"
  echo "$reply"
}

# checkpoint_plan <plan_path>
checkpoint_plan() {
  local plan="$1"
  if [[ "${AUTOPILOT_MODE:-interactive}" == "full" ]]; then
    log_info "Plan auto-approved (full mode)."
    return 0
  fi
  set_term_title "${TICKET:-autopilot} · plan ✋"
  print_tldr "$plan"
  while :; do
    local ans
    ans=$(_ask "Proceed? [go / changes / stop]")
    case "$ans" in
      go)      return 0 ;;
      changes*)
        local fb="${ans#changes}"
        fb="${fb# }"
        [[ -z "$fb" ]] && fb=$(_ask "What should change?")
        log_info "Re-running plan with feedback: $fb"
        FEEDBACK="$fb" run_phase 03-plan || return 1
        print_tldr "$plan"
        ;;
      stop)    log_info "Stopping at plan checkpoint."; exit 0 ;;
      *)       log_warn "Unknown response: $ans" ;;
    esac
  done
}

# checkpoint_review <branch> <commit_count>
checkpoint_review() {
  local branch="$1" commits="$2"
  set_term_title "${TICKET:-autopilot} · review ✋"
  feedback_summary "$WT/.autopilot/feedback.json"
  if [[ -f "$WT/.autopilot/visual-report.md" ]]; then
    echo "Visual report: $WT/.autopilot/visual-report.md"
    local shots="$WT/.autopilot/screenshots"
    [[ -d "$shots" ]] && echo "Screenshots:   $shots ($(find "$shots" -type f | wc -l | tr -d ' ') file(s))"
  fi
  echo
  echo "Branch:  $branch"
  echo "Commits: $commits"

  # The decision is BOTH exported and persisted: the env var serves the classic
  # loop (checkpoint and phase06 share one process, and it keeps winning there —
  # see phase06_action), while state.json .review_decision is what survives the
  # verb-process boundary in managed mode, where `step 07-checkpoint` and
  # `step 06-merged` are separate processes and an export dies with its shell.
  if [[ "${AUTOPILOT_MODE:-interactive}" == "full" ]]; then
    local act="${AUTOPILOT_DEFAULT_ACTION:-pr}"
    log_info "Review auto-action (full mode): $act"
    _AUTOPILOT_REVIEW_DECISION="$act"
    export _AUTOPILOT_REVIEW_DECISION
    state_set review_decision "$act"
    return 0
  fi

  while :; do
    local ans
    ans=$(_ask "Action? [merge / pr / preview / hold]")
    case "$ans" in
      merge|pr|preview|hold)
        _AUTOPILOT_REVIEW_DECISION="$ans"
        export _AUTOPILOT_REVIEW_DECISION
        state_set review_decision "$ans"
        return 0
        ;;
      *) log_warn "Unknown response: $ans" ;;
    esac
  done
}
