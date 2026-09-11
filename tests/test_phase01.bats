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

@test "a stacked worktree branches from the dependency, not the default branch" {
  git -C "$REPO" checkout -q -b feature/parent
  echo parent > "$REPO/parent.txt"
  git -C "$REPO" add parent.txt && git -C "$REPO" -c user.email=t@t -c user.name=t commit -q -m "parent work"
  git -C "$REPO" checkout -q -
  parent_sha=$(git -C "$REPO" rev-parse feature/parent)

  AUTOPILOT_BASE_REF=feature/parent \
    worktree_bootstrap_add "$REPO" "$TMP/child" feature/child
  # The child starts at the parent's tip and carries the parent's commit.
  [ "$(git -C "$TMP/child" rev-parse HEAD)" = "$parent_sha" ]
  [ -f "$TMP/child/parent.txt" ]
}

@test "an unresolvable AUTOPILOT_BASE_REF fails loudly instead of branching from main" {
  run env AUTOPILOT_BASE_REF=feature/does-not-exist \
    bash -c 'source "$1/ui.sh"; source "$1/config.sh"; source "$1/phase01.sh"
             worktree_bootstrap_add "$2" "$3/child" feature/child' _ "$LIB_DIR" "$REPO" "$TMP"
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not resolve"* ]]
  [ ! -d "$TMP/child" ]
  # The lock must not be left held for the next run.
  [ ! -d "$(git -C "$REPO" rev-parse --git-common-dir)/autopilot-worktree.lock" ]
}
