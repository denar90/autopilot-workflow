#!/usr/bin/env bash
# Phase 01: bash-driven worktree creation.

_worktree_bootstrap_common_dir() {
  local repo="$1" common
  common=$(git -C "$repo" rev-parse --git-common-dir 2>/dev/null) || return 1
  case "$common" in
    /*) printf '%s\n' "$common" ;;
    *) (cd "$repo/$common" 2>/dev/null && pwd -P) ;;
  esac
}

_worktree_bootstrap_lock_dir() {
  local common
  common=$(_worktree_bootstrap_common_dir "$1") || return 1
  printf '%s/autopilot-worktree.lock\n' "$common"
}

_worktree_bootstrap_start_token() {
  ps -p "$1" -o lstart= 2>/dev/null \
    | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' \
    | grep -v '^$'
}

_worktree_bootstrap_owner_live() {
  local lock="$1" pid token current
  [[ -f "$lock/owner.json" ]] || return 1
  pid=$(jq -r '.pid // empty' "$lock/owner.json" 2>/dev/null) || return 1
  token=$(jq -r '.start_token // empty' "$lock/owner.json" 2>/dev/null) || return 1
  [[ "$pid" =~ ^[1-9][0-9]*$ && -n "$token" ]] || return 1
  current=$(_worktree_bootstrap_start_token "$pid") || return 1
  [[ "$current" == "$token" ]]
}

_worktree_bootstrap_lock_inode() {
  [[ -d "$1" ]] || return 1
  # shellcheck disable=SC2012  # exact quoted path; -d makes field one the inode.
  ls -di "$1" 2>/dev/null | awk '{print $1}'
}

_worktree_bootstrap_lock_acquire() {
  local repo="$1" lock wait_s waited=0 inode current observed moved stale token tmp
  lock=$(_worktree_bootstrap_lock_dir "$repo") || return 1
  wait_s="${AUTOPILOT_WORKTREE_LOCK_WAIT:-120}"
  case "$wait_s" in ''|*[!0-9]*|0) wait_s=120 ;; esac
  while ! mkdir "$lock" 2>/dev/null; do
    if _worktree_bootstrap_owner_live "$lock"; then
      if [[ "$waited" -ge "$wait_s" ]]; then
        log_err "Timed out waiting for the repository worktree/fetch lock: $lock"
        return 1
      fi
      sleep 1; waited=$((waited + 1)); continue
    fi
    inode=$(_worktree_bootstrap_lock_inode "$lock") || return 1
    if [[ ! -f "$lock/owner.json" ]]; then
      sleep 1; waited=$((waited + 1))
      current=$(_worktree_bootstrap_lock_inode "$lock") || continue
      [[ "$current" == "$inode" ]] || continue
      _worktree_bootstrap_owner_live "$lock" && continue
    fi
    observed=$(cat "$lock/owner.json" 2>/dev/null || true)
    stale="$lock.stale.$$"
    mv "$lock" "$stale" 2>/dev/null || continue
    moved=$(cat "$stale/owner.json" 2>/dev/null || true)
    if [[ "$observed" == "$moved" ]]; then
      rm -rf "$stale"
    else
      [[ -e "$lock" ]] || mv "$stale" "$lock" 2>/dev/null || true
    fi
  done
  token=$(_worktree_bootstrap_start_token "$$") || { rmdir "$lock" 2>/dev/null || true; return 1; }
  tmp="$lock/owner.json.tmp.$$"
  if ! jq -nc --argjson pid "$$" --arg token "$token" \
      '{pid:$pid,start_token:$token}' > "$tmp" || ! mv "$tmp" "$lock/owner.json"; then
    rm -f "$tmp"; rmdir "$lock" 2>/dev/null || true; return 1
  fi
  _WORKTREE_BOOTSTRAP_LOCK="$lock"
  _WORKTREE_BOOTSTRAP_TOKEN="$token"
}

_worktree_bootstrap_lock_release() {
  local lock="${_WORKTREE_BOOTSTRAP_LOCK:-}" pid token
  [[ -n "$lock" && -f "$lock/owner.json" ]] || return 0
  pid=$(jq -r '.pid // empty' "$lock/owner.json" 2>/dev/null) || return 0
  token=$(jq -r '.start_token // empty' "$lock/owner.json" 2>/dev/null) || return 0
  if [[ "$pid" == "$$" && "$token" == "${_WORKTREE_BOOTSTRAP_TOKEN:-}" ]]; then
    rm -rf "$lock"
  fi
  _WORKTREE_BOOTSTRAP_LOCK=""
  _WORKTREE_BOOTSTRAP_TOKEN=""
}

# Serialize only shared-Git bootstrap mutations. Dependency install, Codex, and
# tests remain parallel inside the ticket worktrees.
worktree_bootstrap_add() {
  local source_repo="$1" wt="$2" branch="$3" base rc=0
  [[ ! -d "$wt" ]] || return 0
  _worktree_bootstrap_lock_acquire "$source_repo" || return 1
  if [[ -d "$wt" ]]; then
    : # A concurrent launcher finished this exact worktree while we waited.
  else
    base=$(base_ref "$source_repo")
    # A pinned base (stacked work) must exist before we branch: without this a
    # typo or an un-pushed parent would silently produce a branch off main whose
    # PR then contains the parent's commits as if they were this ticket's.
    if [[ -n "${AUTOPILOT_BASE_REF:-}" ]] \
       && ! git -C "$source_repo" rev-parse --verify -q "${base}^{commit}" >/dev/null; then
      log_err "AUTOPILOT_BASE_REF='${base}' does not resolve in $source_repo — refusing to branch from the default branch instead."
      _worktree_bootstrap_lock_release
      return 1
    fi
    if remote_exists "$source_repo"; then
      if (cd "$source_repo" && git fetch origin "$(default_branch "$source_repo")"); then :; else rc=$?; fi
    else
      log_warn "No 'origin' remote — branching from local '$base'; push/PR will be skipped."
    fi
    if [[ "$rc" -eq 0 ]]; then
      if (cd "$source_repo" && git worktree add "$wt" -b "$branch" "$base"); then :; else rc=$?; fi
    fi
  fi
  _worktree_bootstrap_lock_release
  return "$rc"
}

phase01_worktree() {
  local linear_input="$1"
  local source_repo="$2"

  local ticket slug branch project ticket_lc wt
  ticket=$(linear_parse_ticket "$linear_input") || { log_err "Bad Linear input"; return 1; }
  slug=$(linear_parse_slug "$linear_input")
  branch=$(linear_branch_name "$ticket" "$slug")
  project=$(cd "$source_repo" && config_project_name)
  ticket_lc=$(echo "$ticket" | tr '[:upper:]' '[:lower:]')
  wt="${AUTOPILOT_WORKTREE_BASE}/${project}/${ticket_lc}"

  export WT="$wt"
  log_info "Worktree target: $WT"
  log_info "Branch:          $branch"
  log_info "Source repo:     $source_repo"

  if [[ -d "$WT" ]]; then
    log_warn "Worktree dir already exists — assuming resume; skipping git worktree add"
  else
    worktree_bootstrap_add "$source_repo" "$WT" "$branch" || return 1
  fi

  mkdir -p "$WT/.autopilot/prompts" "$WT/.autopilot/logs"
  # Keep pipeline artifacts out of commits even if an agent runs `git add -A`:
  # exclude .autopilot/ via the repo's info/exclude (shared across worktrees,
  # never committed, no .gitignore churn in the PR).
  local _ex
  _ex=$(cd "$WT" && git rev-parse --git-path info/exclude)
  case "$_ex" in /*) ;; *) _ex="$WT/$_ex" ;; esac
  mkdir -p "$(dirname "$_ex")"
  grep -qxF '.autopilot/' "$_ex" 2>/dev/null || printf '.autopilot/\n' >> "$_ex"
  [[ -f "$WT/.autopilot/state.json" ]] \
    || cp "$AUTOPILOT_ROOT/templates/state.json" "$WT/.autopilot/state.json"
  [[ -f "$WT/.autopilot/feedback.json" ]] \
    || cp "$AUTOPILOT_ROOT/templates/feedback.json" "$WT/.autopilot/feedback.json"

  if [[ -n "$AUTOPILOT_SYMLINKS" ]]; then
    while IFS= read -r rel; do
      [[ -z "$rel" ]] && continue
      local src="$source_repo/$rel"
      local dst="$WT/$rel"
      if [[ -e "$src" && ! -e "$dst" ]]; then
        mkdir -p "$(dirname "$dst")"
        ln -s "$src" "$dst"
        log_info "Symlinked $rel"
      fi
    done <<< "$AUTOPILOT_SYMLINKS"
  fi

  linear_fetch "$ticket" "$WT/.autopilot/ticket.json"
  # Pull any design mockups/screenshots referenced in the ticket so the
  # visual-verify phase has a baseline to compare against (best-effort).
  linear_fetch_criteria_images "$WT/.autopilot/ticket.json" "$WT/.autopilot/criteria" || true
  # Follow the ticket's links — a linked design doc, spec or PR is part of the
  # spec, and no phase agent can reach one on its own (no web tool, and Linear
  # assets need the API key). Best-effort: a dead link is recorded, not fatal.
  linear_fetch_references "$WT/.autopilot/ticket.json" "$WT/.autopilot/references" || true

  state_set ticket "$ticket"
  state_set worktree "$WT"
  state_set branch "$branch"

  if [[ -n "${AUTOPILOT_SETUP_CMD:-}" ]]; then
    log_info "Running setup: $AUTOPILOT_SETUP_CMD"
    ( cd "$WT" && eval "$AUTOPILOT_SETUP_CMD" ) || { log_err "Setup failed"; return 1; }
  fi
}
