#!/usr/bin/env bats

load helpers

setup() {
  source "$LIB_DIR/ui.sh"
  source "$LIB_DIR/phase06.sh"
}

make_fake_wt() {
  local dir="$BATS_TEST_TMPDIR/wt"
  mkdir -p "$dir"
  ( cd "$dir" && git init -q && git config user.email t@t.t && git config user.name t \
      && echo a > a.txt && git add . && git commit -q -m a )
  echo "$dir"
}

@test "emit_ready_file: writes ready file when AUTOPILOT_QUEUE_DIR is set" {
  wt=$(make_fake_wt)
  base=$(git -C "$wt" rev-parse HEAD)
  ( cd "$wt" && echo b > b.txt && git add . && git commit -q -m b )
  head=$(git -C "$wt" rev-parse HEAD)

  export AUTOPILOT_QUEUE_DIR="$BATS_TEST_TMPDIR/q"
  emit_ready_file TRA-1 feature/tra-1 pr "https://linear/TRA-1" "https://gh/pr/1" "$base" "$head" "$wt"
  [ -f "$AUTOPILOT_QUEUE_DIR/TRA-1.ready.json" ]
  jq -e '.ticket == "TRA-1" and .actionTaken == "pr"' "$AUTOPILOT_QUEUE_DIR/TRA-1.ready.json"
  jq -e '.changedPaths | index("b.txt")' "$AUTOPILOT_QUEUE_DIR/TRA-1.ready.json"
}

@test "emit_ready_file: skips when AUTOPILOT_QUEUE_DIR is unset" {
  unset AUTOPILOT_QUEUE_DIR || true
  emit_ready_file TRA-2 feature/tra-2 pr "" "" "a" "b" "/tmp/x"
  # Should be a no-op; no assertion required beyond non-failure.
}

@test "gh_available: fails when gh is not installed" {
  # Force PATH to a dir with no `gh` binary.
  PATH="$BATS_TEST_TMPDIR" run gh_available
  [ "$status" -ne 0 ]
}

@test "gh_available: fails when gh exists but auth status is non-zero" {
  # Shim gh with a stub that exits non-zero on `gh auth status`.
  local bin="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$bin"
  cat > "$bin/gh" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "auth" && "$2" == "status" ]]; then exit 1; fi
exit 0
EOF
  chmod +x "$bin/gh"
  PATH="$bin:$PATH" run gh_available
  [ "$status" -ne 0 ]
}

@test "gh_available: succeeds when gh exists and auth status is OK" {
  local bin="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$bin"
  cat > "$bin/gh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$bin/gh"
  PATH="$bin:$PATH" run gh_available
  [ "$status" -eq 0 ]
}

# Regression: a rejected push (e.g. a pre-push hook running tests) must FAIL the
# phase, not be silently recorded as done. set -e is disabled inside this function
# (it's called as `phase06_merge_or_pr || …`), so each push is checked explicitly.
_phase06_stubs() {  # shared stubs: real dir, fake git that rejects `push`
  WT="$BATS_TEST_TMPDIR/wt"; mkdir -p "$WT/.autopilot"; export WT
  echo '{"branch":"feature/x"}' > "$WT/.autopilot/state.json"
  echo '{"identifier":"TRA-1","title":"t","url":""}' > "$WT/.autopilot/ticket.json"
  default_branch() { echo main; }
  base_ref() { echo main; }
  remote_exists() { return 0; }
  run_phase() { return 0; }
  git() {
    case "$*" in
      *push*)      return 1 ;;   # push rejected
      *merge-base*) echo base000 ;;
      *rev-parse*)  echo head000 ;;
      *)           return 0 ;;
    esac
  }
}

@test "phase06_merge_or_pr fails when the push is rejected (preview)" {
  _phase06_stubs
  export _AUTOPILOT_REVIEW_DECISION=preview
  run phase06_merge_or_pr
  [ "$status" -ne 0 ]
}

@test "phase06_merge_or_pr fails and emits no ready file when push is rejected (pr, push-only)" {
  _phase06_stubs
  gh_available() { return 1; }   # push-only fallback
  emit_ready_file() { echo emitted >> "$BATS_TEST_TMPDIR/emit"; }
  export _AUTOPILOT_REVIEW_DECISION=pr
  run phase06_merge_or_pr
  [ "$status" -ne 0 ]
  [ ! -f "$BATS_TEST_TMPDIR/emit" ]
}

@test "phase06_merge_or_pr fails when merge push is rejected (merge)" {
  _phase06_stubs
  emit_ready_file() { echo emitted >> "$BATS_TEST_TMPDIR/emit"; }
  export _AUTOPILOT_REVIEW_DECISION=merge
  run phase06_merge_or_pr
  [ "$status" -ne 0 ]
  [ ! -f "$BATS_TEST_TMPDIR/emit" ]
}

# The validated base must reach repo pre-push hooks: turbo's `--affected`
# compares against local main by default and fails hard ("multiple merge bases
# found") when local main has diverged. Phase06 pins TURBO_SCM_BASE to the base
# it already validated against.
@test "phase06_merge_or_pr exports TURBO_SCM_BASE=merge-base for push hooks" {
  _phase06_stubs
  git() {
    case "$*" in
      *push*)       echo "${TURBO_SCM_BASE:-unset}" > "$BATS_TEST_TMPDIR/scm_base"; return 0 ;;
      *merge-base*) echo base000 ;;
      *rev-parse*)  echo head000 ;;
      *)            return 0 ;;
    esac
  }
  export _AUTOPILOT_REVIEW_DECISION=preview
  run phase06_merge_or_pr
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/scm_base")" = "base000" ]
}

# Re-runs must converge: when the branch is already pushed and an open PR
# already exists, the pr action reuses it instead of failing on `gh pr create` —
# and skips the (paid) 06-pr-body agent phase, whose output only `gh pr create`
# consumes.
@test "phase06 pr action: reuses an existing open PR instead of failing" {
  _phase06_stubs
  run_phase() { echo ran >> "$BATS_TEST_TMPDIR/body_gen"; return 0; }
  git() {
    case "$*" in
      *merge-base*) echo base000 ;;
      *rev-parse*)  echo head000 ;;
      *)            return 0 ;;
    esac
  }
  gh_available() { return 0; }
  gh() {
    case "$*" in
      "pr list"*)   echo "https://gh/pr/7" ;;
      "pr create"*) echo created >> "$BATS_TEST_TMPDIR/created"; return 1 ;;
      "pr view"*)   echo "https://gh/pr/7" ;;
    esac
  }
  emit_ready_file() { echo "$5" > "$BATS_TEST_TMPDIR/pr_url"; }
  export _AUTOPILOT_REVIEW_DECISION=pr
  run phase06_merge_or_pr
  [ "$status" -eq 0 ]
  [ ! -f "$BATS_TEST_TMPDIR/created" ]
  [ ! -f "$BATS_TEST_TMPDIR/body_gen" ]
  [ "$(cat "$BATS_TEST_TMPDIR/pr_url")" = "https://gh/pr/7" ]
}

@test "phase06 pr action: creates a PR when none exists" {
  _phase06_stubs
  git() {
    case "$*" in
      *merge-base*) echo base000 ;;
      *rev-parse*)  echo head000 ;;
      *)            return 0 ;;
    esac
  }
  gh_available() { return 0; }
  gh() {
    case "$*" in
      "pr list"*)   : ;;  # no existing PR
      "pr create"*) echo created >> "$BATS_TEST_TMPDIR/created"; return 0 ;;
      "pr view"*)   echo "https://gh/pr/8" ;;
    esac
  }
  emit_ready_file() { echo "$5" > "$BATS_TEST_TMPDIR/pr_url"; }
  export _AUTOPILOT_REVIEW_DECISION=pr
  run phase06_merge_or_pr
  [ "$status" -eq 0 ]
  [ -f "$BATS_TEST_TMPDIR/created" ]
  [ "$(cat "$BATS_TEST_TMPDIR/pr_url")" = "https://gh/pr/8" ]
}

@test "phase06 pr action: uses the title the body phase wrote, not the ticket title" {
  _phase06_stubs
  run_phase() { printf 'Refuse oversized workbooks before parsing\n' > "$WT/.autopilot/pr-title.txt"; }
  git() {
    case "$*" in
      *merge-base*) echo base000 ;;
      *rev-parse*)  echo head000 ;;
      *)            return 0 ;;
    esac
  }
  gh_available() { return 0; }
  gh() {
    case "$*" in
      "pr list"*)   : ;;
      "pr create"*) printf '%s\n' "$4" > "$BATS_TEST_TMPDIR/title" ;;
      "pr view"*)   echo "https://gh/pr/9" ;;
    esac
  }
  emit_ready_file() { :; }
  export _AUTOPILOT_REVIEW_DECISION=pr
  run phase06_merge_or_pr
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/title")" = "Refuse oversized workbooks before parsing" ]
}

@test "phase06 pr action: falls back to the ticket title when no title file is written" {
  _phase06_stubs
  git() {
    case "$*" in
      *merge-base*) echo base000 ;;
      *rev-parse*)  echo head000 ;;
      *)            return 0 ;;
    esac
  }
  gh_available() { return 0; }
  gh() {
    case "$*" in
      "pr list"*)   : ;;
      "pr create"*) printf '%s\n' "$4" > "$BATS_TEST_TMPDIR/title" ;;
      "pr view"*)   echo "https://gh/pr/9" ;;
    esac
  }
  emit_ready_file() { :; }
  export _AUTOPILOT_REVIEW_DECISION=pr
  run phase06_merge_or_pr
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/title")" = "t" ]
}

@test "emit_ready_file: action push_only is recorded when set" {
  wt=$(make_fake_wt)
  base=$(git -C "$wt" rev-parse HEAD)
  ( cd "$wt" && echo c > c.txt && git add . && git commit -q -m c )
  head=$(git -C "$wt" rev-parse HEAD)

  export AUTOPILOT_QUEUE_DIR="$BATS_TEST_TMPDIR/q"
  emit_ready_file TRA-3 feature/tra-3 push_only "https://linear/TRA-3" "" "$base" "$head" "$wt"
  jq -e '.actionTaken == "push_only" and .prUrl == ""' "$AUTOPILOT_QUEUE_DIR/TRA-3.ready.json"
}
