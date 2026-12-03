#!/usr/bin/env bash
# Integration judge: resolve a conflicted integration branch with project
# context. Requires lib/ui.sh, lib/config.sh and lib/agent.sh sourced.
#
# The caller (the factory worker) has already merged a ticket's independent
# dependency tips into one branch and hit a conflict. Rather than giving up, we
# put the decision in front of an agent that can read what each parent was for,
# what the child ticket needs, and which later tickets consume the result.
#
# Every rung writes its outcome to a file in the integration worktree rather than
# returning it through stdout: the agent's stdout is a stream of tool calls, and
# a decision we cannot parse reliably is a decision we cannot act on.

# integration_decision_file / integration_review_file <wt>
integration_decision_file() { printf '%s/.autopilot/integration-decision.json\n' "$1"; }
integration_review_file()   { printf '%s/.autopilot/integration-review.json\n' "$1"; }

# _integration_verdict <wt> — the verdict the judge recorded, or empty.
_integration_verdict() {
  local f; f=$(integration_decision_file "$1")
  [[ -f "$f" ]] || return 1
  jq -r '.verdict // empty' "$f" 2>/dev/null
}

# _integration_conflict_paths <wt> — unmerged paths, space separated.
_integration_conflict_paths() {
  git -C "$1" diff --name-only --diff-filter=U 2>/dev/null | tr '\n' ' ' | sed 's/ $//'
}

# _integration_lockfiles <paths…> — the subset that are package lockfiles. The
# judge regenerates these with the package manager; a hand-merged lockfile looks
# resolved and is wrong, which no test reliably catches.
_integration_lockfiles() {
  local p out=""
  for p in $1; do
    case "${p##*/}" in
      package-lock.json|yarn.lock|pnpm-lock.yaml|poetry.lock|Cargo.lock|Pipfile.lock)
        out="$out $p" ;;
    esac
  done
  printf '%s' "${out# }"
}

# integration_checks <wt> — run the repository's own checks in the integration
# worktree. With no pinned command there is nothing bash can discover on its own,
# so an unpinned repo skips this rung loudly rather than reporting a pass it did
# not earn. rc 0 pass, 1 fail, 2 skipped.
integration_checks() {
  local wt="$1"
  if [[ -z "${AUTOPILOT_VERIFY_CMD:-}" ]]; then
    log_warn "No AUTOPILOT_VERIFY_CMD set — cannot gate the integration branch on repository checks."
    return 2
  fi
  ( cd "$wt" && eval "$AUTOPILOT_VERIFY_CMD" ) && return 0
  return 1
}

# integration_result_file <wt> — the ladder's own outcome, distinct from the
# judge's decision file: a resolution the checks or the reviewer rejected still
# leaves `"verdict":"resolved"` in the decision the judge wrote.
integration_result_file() { printf '%s/.autopilot/integration-result.json\n' "$1"; }

# _integration_record <wt> <verdict> <rung> <checks> <review>
_integration_record() {
  local f; f=$(integration_result_file "$1")
  jq -n --arg verdict "$2" --arg rung "$3" --arg checks "$4" --arg review "$5" \
    '{verdict:$verdict,rung:$rung,checks:$checks,review:$review}' > "$f" 2>/dev/null || true
  printf '%s\n' "$2"
}

# _integration_child_ticket <wt> <child> — the child ticket as JSON, in
# the integration worktree. The child has not run yet, so its own worktree
# usually does not exist; Linear is the source of truth. Prints the path, or
# the string `none` when nothing could be gathered — the prompt handles that.
_integration_child_ticket() {
  local wt="$1" child="$2" out="$1/.autopilot/child-ticket.json" parent
  if [[ -s "$out" ]]; then printf '%s' "$out"; return 0; fi
  if declare -F linear_fetch >/dev/null 2>&1; then
    # The identifier, not the URL: the REST path queries by issue id and a URL
    # comes back "Entity not found".
    if WT="$wt" linear_fetch "${child}" "$out" >/dev/null 2>&1 && [[ -s "$out" ]]; then
      printf '%s' "$out"; return 0
    fi
    log_warn "integration: could not fetch $child from Linear — the judge decides without the child ticket" >&2
  fi
  # Fall back to a worktree the ticket left behind on an earlier attempt.
  parent="$(_integration_parent_dir)/$(printf '%s' "$child" | tr '[:upper:]' '[:lower:]')/.autopilot/ticket.json"
  if [[ -s "$parent" ]]; then printf '%s' "$parent"; return 0; fi
  printf 'none'
}

# _integration_parent_dir — where each parent ticket left its worktree, one
# directory per lowercased ticket. Empty base means we cannot point at any.
_integration_parent_dir() {
  if [[ -n "${AUTOPILOT_WORKTREE_BASE:-}" ]]; then
    printf '%s/%s' "$AUTOPILOT_WORKTREE_BASE" "${PROJECT:-$(config_project_name 2>/dev/null)}"
  else
    printf 'none'
  fi
}

# integration_resolve <wt> <child-ticket> <tips…>
#
# Runs judge → checks (one repair round) → reviewer. Prints the final verdict on
# stdout. rc 0 when the branch is safe to build on, rc 1 otherwise — the caller
# discards the branch on rc 1, so a wrong resolution never becomes a base.
integration_resolve() {
  local wt="$1" child="$2"; shift 2
  local tips="$*" paths locks verdict approved checks=skipped review=not_reached

  [[ -d "$wt" ]] || { log_err "integration: no worktree at $wt"; return 1; }
  # The phase machinery renders prompts through envsubst. A supervisor started
  # with a thin PATH would otherwise fail inside the phase and look like a judge
  # that could not decide.
  command -v envsubst >/dev/null 2>&1 || {
    log_err "integration: envsubst is not on PATH — install gettext or fix the supervisor's PATH"
    return 1; }
  mkdir -p "$wt/.autopilot"
  paths=$(_integration_conflict_paths "$wt")
  locks=$(_integration_lockfiles "$paths")

  # The judge phase reuses run_phase, so it inherits the agent profile, cost
  # accounting and logging every other phase gets. WT is what run_phase renders
  # into and runs from; the rest are the prompt's placeholders, exported because
  # render_prompt substitutes them through envsubst.
  export WT="$wt"
  export INTEGRATION_WT="$wt"
  export CHILD_TICKET="$child"
  export TIP_BRANCHES="$tips"
  export CONFLICT_PATHS="${paths:-none}"
  export LOCKFILE_PATHS="${locks:-none}"
  export CHILD_TICKET_JSON="$(_integration_child_ticket "$wt" "$child")"
  export PARENT_CONTEXT_DIR="$(_integration_parent_dir)"
  export PROJECT_BRIEF="${AUTOPILOT_FACTORY_PROJECT_BRIEF:-none}"
  export DEFAULT_BRANCH="$(default_branch "$wt" 2>/dev/null || printf 'main')"

  run_phase 08b-integration-resolve review \
    || { log_err "integration: the judge did not complete"
         _integration_record "$wt" declined judge "$checks" "$review" >/dev/null
         printf 'declined\n'; return 1; }

  verdict=$(_integration_verdict "$wt") || verdict=""
  case "$verdict" in
    resolved) ;;
    merge_parents_first|declined|rescope_child)
      # A considered deferral is a successful run of the judge and a refusal to
      # proceed. The caller surfaces the reasoning; nothing builds on the branch.
      _integration_record "$wt" "$verdict" judge "$checks" "$review"; return 1 ;;
    *)
      log_err "integration: judge wrote no usable verdict"
      _integration_record "$wt" declined judge "$checks" "$review"; return 1 ;;
  esac

  # A claimed resolution that left conflict markers is not a resolution.
  if [[ -n "$(_integration_conflict_paths "$wt")" ]]; then
    log_err "integration: judge reported 'resolved' but paths are still unmerged"
    _integration_record "$wt" declined judge unmerged "$review"; return 1
  fi

  # `autopilot` runs under `set -e`: a bare call returning 2 would kill the
  # process mid-ladder, discarding a resolution that was already made.
  local crc=0
  integration_checks "$wt" || crc=$?
  case "$crc" in
    0) checks=pass; log_ok "integration: repository checks pass on the resolved branch" ;;
    2) checks=skipped ;;  # already warned
    *)
      log_warn "integration: checks failed — giving the judge one repair round"
      MASTER_NOTE="The repository checks FAILED on your resolution. Fix your own resolution so they pass, or change the verdict to declined. Do not weaken or skip the checks." \
        run_phase 08b-integration-resolve review || true
      if integration_checks "$wt"; then
        checks=pass_after_repair
        log_ok "integration: repository checks pass after the repair round"
      else
        log_err "integration: checks still failing after one repair round"
        _integration_record "$wt" declined checks fail "$review"; return 1
      fi
      ;;
  esac

  run_phase 08c-integration-review review \
    || { log_err "integration: the reviewer did not complete"
         _integration_record "$wt" declined review "$checks" incomplete; return 1; }

  approved=$(jq -r '.approved // false' "$(integration_review_file "$wt")" 2>/dev/null) || approved=false
  if [[ "$approved" != "true" ]]; then
    log_err "integration: reviewer found a parent's intent was dropped"
    _integration_record "$wt" declined review "$checks" rejected; return 1
  fi

  _integration_record "$wt" resolved review "$checks" approved
}
