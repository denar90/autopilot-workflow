#!/usr/bin/env bats
load helpers

setup() {
  source "$LIB_DIR/ui.sh"; source "$LIB_DIR/config.sh"; source "$LIB_DIR/agent.sh"
  source "$LIB_DIR/integration.sh"
  WT_DIR="$BATS_TEST_TMPDIR/int"
  git init -q "$WT_DIR"
  git -C "$WT_DIR" config user.email t@t; git -C "$WT_DIR" config user.name t
  echo base > "$WT_DIR/a.txt"; git -C "$WT_DIR" add -A; git -C "$WT_DIR" commit -q -m init
  mkdir -p "$WT_DIR/.autopilot"
  AUTOPILOT_VERIFY_CMD=""
}

# Replace run_phase with a stub that writes whatever the test wants each phase
# to produce, so every rung is exercised without a model call.
_stub_phases() {
  local decision="$1" review="${2:-}"
  eval "run_phase() {
    case \"\$1\" in
      08b-integration-resolve) printf '%s' '$decision' > '$WT_DIR/.autopilot/integration-decision.json' ;;
      08c-integration-review)  printf '%s' '$review'   > '$WT_DIR/.autopilot/integration-review.json' ;;
    esac
    return 0
  }"
}

@test "a resolved branch that passes checks and review is safe to build on" {
  _stub_phases '{"verdict":"resolved","reasoning":"kept both exports"}' '{"approved":true,"findings":[]}'
  AUTOPILOT_VERIFY_CMD="true"
  run integration_resolve "$WT_DIR" TRA-1949 feat-a feat-b
  [ "$status" -eq 0 ]
  [[ "$output" == *resolved* ]]
}

@test "a deferral verdict is a successful judge run but refuses the branch" {
  _stub_phases '{"verdict":"merge_parents_first","reasoning":"land the parents in order"}'
  run integration_resolve "$WT_DIR" TRA-1949 feat-a feat-b
  # rc 1: the caller must discard the branch. The verdict still reaches it.
  [ "$status" -eq 1 ]
  [[ "$output" == *merge_parents_first* ]]
}

@test "a claimed resolution that left conflict markers is rejected" {
  # Manufacture a real unmerged path so the tree still reports a conflict.
  git -C "$WT_DIR" checkout -q -b other
  echo theirs > "$WT_DIR/a.txt"; git -C "$WT_DIR" commit -qam theirs
  git -C "$WT_DIR" checkout -q -
  echo mine > "$WT_DIR/a.txt"; git -C "$WT_DIR" commit -qam mine
  git -C "$WT_DIR" merge other >/dev/null 2>&1 || true

  _stub_phases '{"verdict":"resolved","reasoning":"claims done"}' '{"approved":true,"findings":[]}'
  AUTOPILOT_VERIFY_CMD="true"
  run integration_resolve "$WT_DIR" TRA-1949 feat-a
  [ "$status" -eq 1 ]
  [[ "$output" == *declined* ]]
}

@test "failing checks get one repair round, then the branch is refused" {
  _stub_phases '{"verdict":"resolved","reasoning":"r"}' '{"approved":true,"findings":[]}'
  AUTOPILOT_VERIFY_CMD="false"
  run integration_resolve "$WT_DIR" TRA-1949 feat-a
  [ "$status" -eq 1 ]
  [[ "$output" == *declined* ]]
  [[ "$output" == *"repair round"* ]]
}

@test "a reviewer finding overrides passing checks" {
  _stub_phases '{"verdict":"resolved","reasoning":"r"}' \
    '{"approved":false,"findings":[{"parent":"TRA-1947","lost":"publish() export","evidence":"src/index.ts"}]}'
  AUTOPILOT_VERIFY_CMD="true"
  run integration_resolve "$WT_DIR" TRA-1949 feat-a feat-b
  [ "$status" -eq 1 ]
  [[ "$output" == *declined* ]]
  [[ "$output" == *"intent was dropped"* ]]
}

@test "an unparseable decision refuses rather than assuming success" {
  _stub_phases 'not json at all'
  run integration_resolve "$WT_DIR" TRA-1949 feat-a
  [ "$status" -eq 1 ]
  [[ "$output" == *declined* ]]
}

@test "lockfiles are identified so the judge regenerates rather than merges them" {
  run _integration_lockfiles "src/index.ts pnpm-lock.yaml docs/a.md Cargo.lock"
  [ "$output" = "pnpm-lock.yaml Cargo.lock" ]
}

@test "checks skip loudly when the repo pins no verify command" {
  AUTOPILOT_VERIFY_CMD=""
  run integration_checks "$WT_DIR"
  [ "$status" -eq 2 ]
  [[ "$output" == *"cannot gate"* ]]
}

@test "the ladder records its own outcome, not just the judge's decision" {
  # Checks reject a resolution the judge believes in: the decision file still
  # says resolved, so the caller must read the result file instead.
  _stub_phases '{"verdict":"resolved","reasoning":"r"}' '{"approved":true,"findings":[]}'
  AUTOPILOT_VERIFY_CMD="false"
  run integration_resolve "$WT_DIR" TRA-1949 feat-a
  [ "$status" -eq 1 ]
  result="$WT_DIR/.autopilot/integration-result.json"
  [ "$(jq -r .verdict "$result")" = declined ]
  [ "$(jq -r .rung "$result")" = checks ]
  [ "$(jq -r .checks "$result")" = fail ]
  [ "$(jq -r .verdict "$WT_DIR/.autopilot/integration-decision.json")" = resolved ]
}

@test "a repair round that fixes the checks is recorded as such and approved" {
  _stub_phases '{"verdict":"resolved","reasoning":"r"}' '{"approved":true,"findings":[]}'
  # Fail once, pass after the repair round.
  AUTOPILOT_VERIFY_CMD='[ -f '"$BATS_TEST_TMPDIR"'/repaired ] || { touch '"$BATS_TEST_TMPDIR"'/repaired; false; }'
  run integration_resolve "$WT_DIR" TRA-1949 feat-a
  [ "$status" -eq 0 ]
  [ "$(jq -r .checks "$WT_DIR/.autopilot/integration-result.json")" = pass_after_repair ]
  [ "$(jq -r .review "$WT_DIR/.autopilot/integration-result.json")" = approved ]
}

@test "every placeholder the judge prompt names is exported before the phase runs" {
  # A placeholder envsubst cannot resolve renders as an empty path, and the
  # judge then reads nothing without saying so.
  run_phase() { env | grep -E '^(WT|INTEGRATION_WT|CHILD_TICKET|TIP_BRANCHES|CONFLICT_PATHS|LOCKFILE_PATHS|CHILD_TICKET_JSON|PARENT_CONTEXT_DIR|PROJECT_BRIEF|DEFAULT_BRANCH)=' | sort > "$BATS_TEST_TMPDIR/env"; return 1; }
  AUTOPILOT_WORKTREE_BASE="$BATS_TEST_TMPDIR/wt"; PROJECT=harness
  integration_resolve "$WT_DIR" TRA-1949 feat-a feat-b || true
  for v in $(grep -o '{{[A-Z_]*}}' "$LIB_DIR/../prompts/08b-integration-resolve.md" \
             "$LIB_DIR/../prompts/08c-integration-review.md" \
             | sed 's/.*{{//;s/}}//' | sort -u); do
    grep -q "^${v}=" "$BATS_TEST_TMPDIR/env" || { echo "missing placeholder: $v"; return 1; }
  done
  grep -q "^PARENT_CONTEXT_DIR=$BATS_TEST_TMPDIR/wt/harness$" "$BATS_TEST_TMPDIR/env"
}

@test "the ladder survives set -e, which is how autopilot actually runs it" {
  # `integration_checks` returns 2 when no check is pinned. As a bare call under
  # `set -e` that killed the process after the judge had already resolved the
  # merge, throwing away the work and reporting an undecided judge.
  _stub_phases '{"verdict":"resolved","reasoning":"r"}' '{"approved":true,"findings":[]}'
  cat > "$BATS_TEST_TMPDIR/run.sh" <<EOF
set -euo pipefail
source "$LIB_DIR/ui.sh"; source "$LIB_DIR/config.sh"; source "$LIB_DIR/agent.sh"
source "$LIB_DIR/integration.sh"
$(declare -f run_phase)
AUTOPILOT_VERIFY_CMD=""
integration_resolve "$WT_DIR" TRA-1949 feat-a feat-b
EOF
  run bash "$BATS_TEST_TMPDIR/run.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *resolved* ]]
  [ "$(jq -r .checks "$WT_DIR/.autopilot/integration-result.json")" = skipped ]
}
