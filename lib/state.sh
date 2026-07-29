#!/usr/bin/env bash
# State management. Requires $WT and phases.sh to be sourced.
# (Exception: resolve_wt below takes no $WT — it's how verb commands FIND it.)

_state_file() { echo "$WT/.autopilot/state.json"; }

state_phase() {
  jq -r .phase "$(_state_file)" 2>/dev/null || echo "none"
}

state_set() {
  local key="$1" value="$2"
  local tmp
  tmp=$(mktemp)
  jq --arg v "$value" ".${key} = \$v" "$(_state_file)" > "$tmp"
  mv "$tmp" "$(_state_file)"
}

mark_phase() {
  local phase="$1"
  phase_index "$phase" >/dev/null || return 1
  local tmp now
  tmp=$(mktemp)
  now=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
  jq --arg p "$phase" --arg t "$now" '.phase = $p | .updated_at = $t' \
    "$(_state_file)" > "$tmp"
  mv "$tmp" "$(_state_file)"
}

need() {
  phase_lt "$(state_phase)" "$1"
}

# state_add_cost <logfile> — extract total_cost_usd from the final result event
# in <logfile> and add it to state.total_cost_usd. No-op when log lacks a result.
state_add_cost() {
  local logf="$1"
  [[ -f "$logf" ]] || return 0
  local cost
  cost=$(grep '"type":"result"' "$logf" | tail -n1 \
          | jq -r '.total_cost_usd // empty' 2>/dev/null) || return 0
  [[ -z "$cost" ]] && return 0
  local tmp
  tmp=$(mktemp)
  jq --argjson c "$cost" '.total_cost_usd = ((.total_cost_usd // 0) + $c)' \
    "$(_state_file)" > "$tmp"
  mv "$tmp" "$(_state_file)"
}

state_total_cost() {
  jq -r '.total_cost_usd // 0' "$(_state_file)" 2>/dev/null || echo "0"
}

# Global marker: last worktree autopilot was driving. Read by the optional
# shell wrapper (see README "Auto-cd") to cd the parent shell into the worktree.
_last_wt_marker() {
  echo "${XDG_STATE_HOME:-$HOME/.local/state}/autopilot/last-wt"
}

state_write_last_wt() {
  local wt="$1" marker
  marker=$(_last_wt_marker)
  mkdir -p "$(dirname "$marker")"
  printf '%s\n' "$wt" > "$marker"
}

state_read_last_wt() {
  local marker
  marker=$(_last_wt_marker)
  [[ -f "$marker" ]] && cat "$marker"
  return 0
}

# resolve_wt <ticket-or-slug> [project]
# Print the worktree dir of an EXISTING run (one phase01 already created) on
# stdout; rc 1 (with log_err on stderr) when it can't be resolved. Does NOT
# re-derive from a Linear URL — it locates dirs bin/autopilot composed as
# ${AUTOPILOT_WORKTREE_BASE}/${PROJECT}/<lowercased ticket> (Linear mode) or
# …/<plan slug> (plan-file mode). Resolution, on the lowercased argument:
#   1. exact dir match carrying .autopilot/state.json  → print it
#   2. else a UNIQUE prefix match `<arg>-*` among dirs carrying
#      .autopilot/state.json → print it; >1 match is ambiguous → rc 1 listing
#      candidates (never guess); 0 matches → rc 1.
# PROJECT precedence: $2 > preset $PROJECT > config_project_name — the latter
# reads the CURRENT repo, so without $2/$PROJECT this must be called from
# within the source repo. set -e safe as `if resolve_wt X; then` and as
# `wt=$(resolve_wt X)`.
resolve_wt() {
  local arg="${1:-}" project="${2:-${PROJECT:-}}"
  if [[ -z "$arg" ]]; then
    log_err "resolve_wt: missing ticket/slug argument"
    return 1
  fi
  [[ -n "$project" ]] || project=$(config_project_name)
  local key base
  key=$(printf '%s' "$arg" | tr '[:upper:]' '[:lower:]')
  base="${AUTOPILOT_WORKTREE_BASE}/${project}"

  # Exact dir name (Linear mode: dir == lowercased ticket; plan mode: == slug).
  if [[ -f "$base/$key/.autopilot/state.json" ]]; then
    printf '%s\n' "$base/$key"
    return 0
  fi

  # Unique prefix match among run dirs. An unmatched glob stays literal in
  # bash 3.2 (no nullglob) — the -d test filters it out.
  local dir matches="" count=0
  for dir in "$base/$key"-*; do
    [[ -d "$dir" && -f "$dir/.autopilot/state.json" ]] || continue
    matches="${matches}${dir}"$'\n'
    count=$((count + 1))
  done
  if [[ "$count" -eq 1 ]]; then
    printf '%s' "$matches"
    return 0
  fi
  if [[ "$count" -gt 1 ]]; then
    log_err "resolve_wt: '$arg' is ambiguous under $base — candidates:"
    printf '%s' "$matches" >&2
    return 1
  fi
  log_err "resolve_wt: no run worktree for '$arg' under $base (no $key or unique $key-* dir with .autopilot/state.json)"
  return 1
}
