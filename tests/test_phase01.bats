#!/usr/bin/env bats

load helpers

setup() {
  source "$LIB_DIR/ui.sh"
  source "$LIB_DIR/config.sh"
  source "$LIB_DIR/phase01.sh"
  TMP="$(mktemp -d)"
  REPO=$(make_src_repo)
  HOLDER=""
}

teardown() {
  if [[ -n "$HOLDER" ]] && kill -0 "$HOLDER" 2>/dev/null; then
    kill "$HOLDER" 2>/dev/null || true
    wait "$HOLDER" 2>/dev/null || true
  fi
  rm -rf "$TMP"
}

@test "repository bootstrap lock serializes parallel fetch and worktree setup" {
  marker="$TMP/holder-ready"
  bash -c "set -euo pipefail
    source '$LIB_DIR/ui.sh'
    source '$LIB_DIR/config.sh'
    source '$LIB_DIR/phase01.sh'
    _worktree_bootstrap_lock_acquire '$REPO'
    touch '$marker'
    sleep 2
    _worktree_bootstrap_lock_release
  " &
  HOLDER=$!
  i=0
  while [[ ! -f "$marker" && "$i" -lt 100 ]]; do
    sleep 0.05; i=$((i + 1))
  done
  [ -f "$marker" ]

  started=$SECONDS
  _worktree_bootstrap_lock_acquire "$REPO"
  elapsed=$((SECONDS - started))
  [ "$elapsed" -ge 1 ]
  _worktree_bootstrap_lock_release
  wait "$HOLDER"
  HOLDER=""
  [ ! -d "$(_worktree_bootstrap_lock_dir "$REPO")" ]
}

@test "worktree bootstrap creates isolated branches and releases the shared lock" {
  worktree_bootstrap_add "$REPO" "$TMP/wt-one" feature/one
  worktree_bootstrap_add "$REPO" "$TMP/wt-two" feature/two

  [ -d "$TMP/wt-one/.git" ] || [ -f "$TMP/wt-one/.git" ]
  [ -d "$TMP/wt-two/.git" ] || [ -f "$TMP/wt-two/.git" ]
  [ ! -d "$(_worktree_bootstrap_lock_dir "$REPO")" ]
}
