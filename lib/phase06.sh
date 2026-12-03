#!/usr/bin/env bash
# Phase 06: merge / pr / preview / hold.

# gh_available: succeeds when `gh` CLI is installed AND authenticated.
gh_available() {
  command -v gh >/dev/null 2>&1 || return 1
  gh auth status >/dev/null 2>&1
}

# emit_ready_file <ticket> <branch> <action> <ticketUrl> <prUrl> <baseSha> <headSha> <worktree>
# Writes a .ready.json into $AUTOPILOT_QUEUE_DIR for the autopilot-pipeline
# daemon to consume. No-op when AUTOPILOT_QUEUE_DIR is unset.
emit_ready_file() {
  [[ -n "${AUTOPILOT_QUEUE_DIR:-}" ]] || return 0
  mkdir -p "$AUTOPILOT_QUEUE_DIR"
  local ticket="$1" branch="$2" action="$3" ticketUrl="$4" prUrl="$5" baseSha="$6" headSha="$7" wt="$8"
  local now; now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  local paths_json="[]"
  if [[ -d "$wt/.git" || -d "$wt" ]] && git -C "$wt" rev-parse --git-dir >/dev/null 2>&1; then
    paths_json=$(git -C "$wt" diff --name-only "$baseSha..$headSha" 2>/dev/null \
                  | jq -R . | jq -s .) || paths_json="[]"
  fi
  jq -n \
    --arg t "$ticket" --arg tu "$ticketUrl" --arg b "$branch" \
    --arg a "$action" --arg pr "$prUrl" --arg bs "$baseSha" \
    --arg hs "$headSha" --arg w "$wt" --arg now "$now" \
    --argjson paths "$paths_json" \
    '{ticket:$t,ticketUrl:$tu,branch:$b,actionTaken:$a,prUrl:$pr,changedPaths:$paths,baseSha:$bs,headSha:$hs,worktree:$w,completedAt:$now}' \
    > "$AUTOPILOT_QUEUE_DIR/$ticket.ready.json.tmp"
  mv -f "$AUTOPILOT_QUEUE_DIR/$ticket.ready.json.tmp" "$AUTOPILOT_QUEUE_DIR/$ticket.ready.json"
}

# phase06_action — the review decision for this run. The in-process env var
# wins (classic loop: checkpoint_review exported it moments ago in this very
# shell); otherwise the decision checkpoint_review persisted into state.json
# (managed mode: `step 07-checkpoint` and `step 06-merged` are SEPARATE
# processes, so the export never arrives); hold when neither exists.
phase06_action() {
  local a="${_AUTOPILOT_REVIEW_DECISION:-}"
  [[ -n "$a" ]] || a=$(jq -r '.review_decision // empty' "$WT/.autopilot/state.json" 2>/dev/null) || a=""
  [[ -n "$a" ]] || a="hold"
  printf '%s\n' "$a"
}

phase06_merge_or_pr() {
  local branch base ticket ticket_url head_sha pr_url="" main_branch action
  branch=$(jq -r .branch "$WT/.autopilot/state.json")
  main_branch=$(default_branch "$WT")
  base=$(git -C "$WT" merge-base "$(base_ref "$WT")" HEAD)
  ticket=$(jq -r '.identifier // .ticket // empty' "$WT/.autopilot/ticket.json" 2>/dev/null)
  ticket_url=$(jq -r '.url // empty' "$WT/.autopilot/ticket.json" 2>/dev/null)
  head_sha=$(git -C "$WT" rev-parse HEAD)
  action="$(phase06_action)"

  # Repo pre-push hooks built on turbo `--affected` compare against local main
  # and die ("fatal: multiple merge bases found") when local main has diverged
  # from origin. Pin them to the base this pipeline validated against; inert in
  # repos that don't use turbo.
  export TURBO_SCM_BASE="$base"

  # merge/pr/preview all need an origin remote. On a local-only repo, skip the
  # push and leave the work on its branch for manual integration.
  if [[ "$action" != "hold" ]] && ! remote_exists "$WT"; then
    log_warn "No 'origin' remote — cannot '$action'. Work is committed on branch '$branch'."
    log_info "Integrate it with: git -C \"$WT\" push -u origin \"$branch\"  (after adding a remote), or merge locally."
    emit_ready_file "$ticket" "$branch" hold "$ticket_url" "" "$base" "$head_sha" "$WT"
    return 0
  fi

  # NOTE: this function is called as `phase06_merge_or_pr || …`, which disables
  # set -e inside it — so every push/merge MUST be checked explicitly. A rejected
  # push (e.g. a pre-push hook running tests) must fail the phase, not be recorded
  # as merged.
  case "$action" in
    merge)
      ( cd "$WT" && git checkout "$main_branch" && git pull --ff-only && \
        git merge --no-ff "$branch" -m "merge: $branch" && \
        git push origin "$main_branch" ) \
        || { log_err "merge/push of '$branch' into '$main_branch' failed (conflict, non-ff, or a rejected push — check pre-push hooks/tests). Nothing merged; work is on '$branch' in $WT."; return 1; }
      emit_ready_file "$ticket" "$branch" merge "$ticket_url" "" "$base" "$head_sha" "$WT"
      ;;
    pr)
      local body="$WT/.autopilot/pr-body.md"
      if gh_available; then
        # Push before generating the PR body: a rejected push must not burn a
        # (paid) 06-pr-body agent run whose output nothing would consume.
        ( cd "$WT" && git push -u origin "$branch" ) \
          || { log_err "push of '$branch' failed (a rejected push — check pre-push hooks/tests). No PR opened; work is on '$branch' in $WT."; return 1; }
        # Re-runs must converge: reuse an existing open PR for this branch
        # instead of failing on `gh pr create`'s "already exists" error. The
        # body phase only feeds `gh pr create`, so it too is skipped then.
        pr_url=$(cd "$WT" && gh pr list --head "$branch" --json url --jq '.[0].url // empty' 2>/dev/null) || pr_url=""
        if [[ -n "$pr_url" ]]; then
          log_info "PR already exists for '$branch': $pr_url"
        else
          export BASE_SHA="$base"
          run_phase 06-pr-body || return 1
          # Stacked work targets its parent branch: against the default branch
          # the PR would show every ancestor's commits as part of this ticket.
          # Strip any remote prefix — gh wants a branch name, not a ref.
          local pr_base="${AUTOPILOT_BASE_REF:-}"
          pr_base="${pr_base#origin/}"
          # The body phase may write a title for what the PR actually does
          # (a ticket split into parts often ships less than its title says).
          local pr_title=""
          [[ -s "$WT/.autopilot/pr-title.txt" ]] && pr_title=$(head -n1 "$WT/.autopilot/pr-title.txt")
          [[ -n "$pr_title" ]] || pr_title=$(jq -r .title "$WT/.autopilot/ticket.json")
          ( cd "$WT" && gh pr create --title "$pr_title" \
                         ${pr_base:+--base "$pr_base"} \
                         --body-file "$body" ) \
            || { log_err "PR-create for '$branch' failed (gh error). Branch is pushed; open a PR manually."; return 1; }
          pr_url=$(cd "$WT" && gh pr view "$branch" --json url -q .url 2>/dev/null || echo "")
        fi
        emit_ready_file "$ticket" "$branch" pr "$ticket_url" "$pr_url" "$base" "$head_sha" "$WT"
      else
        export BASE_SHA="$base"
        run_phase 06-pr-body || return 1
        log_warn "gh CLI not available or not authenticated — pushing branch only. Open a PR manually."
        ( cd "$WT" && git push -u origin "$branch" ) \
          || { log_err "push of '$branch' failed (check pre-push hooks/tests). Work is on '$branch' in $WT."; return 1; }
        log_info "Branch pushed: $branch"
        log_info "PR body drafted at: $body"
        emit_ready_file "$ticket" "$branch" push_only "$ticket_url" "" "$base" "$head_sha" "$WT"
      fi
      ;;
    preview)
      log_info "Preview: pushing branch $branch (not merged)."
      ( cd "$WT" && git push -u origin "$branch" ) \
        || { log_err "push of '$branch' failed (check pre-push hooks/tests). Work is on '$branch' in $WT."; return 1; }
      ;;
    hold)
      log_info "Hold: nothing to push. Worktree preserved at $WT."
      ;;
  esac
}
