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
#   1  a precondition failed (WIP overlap, unknown branch) — nothing changed,
#      and the repo is back on whatever was checked out before the call
verify_merge_to_local_main() {
  local repo="$1" branch="$2" main backup orig merr
  main=$(default_branch "$repo")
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
