#!/usr/bin/env bats
# Verbs (lib/verbs.sh): step / status / report / next — the managed-master
# control surface. Fixtures are seeded state.json files (plus a real git repo
# for the 08-local-merge choreography tests); step functions are overridden as
# plain bash functions after sourcing where a cheap stand-in suffices.

bats_require_minimum_version 1.5.0

load helpers

setup() {
  source "$LIB_DIR/ui.sh"
  source "$LIB_DIR/config.sh"
  source "$LIB_DIR/phases.sh"
  source "$LIB_DIR/state.sh"
  source "$LIB_DIR/agent.sh"
  source "$LIB_DIR/checkpoint.sh"
  source "$LIB_DIR/review.sh"
  source "$LIB_DIR/verify.sh"
  source "$LIB_DIR/reports.sh"
  source "$LIB_DIR/steps.sh"
  source "$LIB_DIR/verbs.sh"
  TMP="$(mktemp -d)"
  WT="$TMP/wtree"
  mkdir -p "$WT/.autopilot/logs"
  export WT
  export AUTOPILOT_VERIFY=off
  export AUTOPILOT_REVIEW_CYCLES=2
  unset MASTER_NOTE
  # One string that re-sources everything inside `bash -c` fixtures.
  SRCS="source '$LIB_DIR/ui.sh'; source '$LIB_DIR/config.sh'; source '$LIB_DIR/phases.sh'; source '$LIB_DIR/state.sh'; source '$LIB_DIR/agent.sh'; source '$LIB_DIR/checkpoint.sh'; source '$LIB_DIR/review.sh'; source '$LIB_DIR/verify.sh'; source '$LIB_DIR/reports.sh'; source '$LIB_DIR/steps.sh'; source '$LIB_DIR/verbs.sh'"
}

teardown() {
  rm -rf "$TMP"
}

# seed_state <phase> [total_cost_usd] [branch]
seed_state() {
  printf '{"ticket":"TRA-9","branch":"%s","plan_path":".autopilot/plan.md","phase":"%s","total_cost_usd":%s}\n' \
    "${3:-feature/tra-9}" "$1" "${2:-0}" > "$WT/.autopilot/state.json"
}

# --- parsing ---------------------------------------------------------------------

@test "verb_main: unknown verb is a usage error (rc 2)" {
  run verb_main frobnicate
  [ "$status" -eq 2 ]
  [[ "$output" == *frobnicate* ]]
}

@test "verb_main: step without a phase argument is rc 2" {
  run verb_main step --ticket tra-9
  [ "$status" -eq 2 ]
}

@test "verb_main: --note on a non-step verb is rc 2" {
  run verb_main status --note "nope"
  [ "$status" -eq 2 ]
}

@test "verb_main: unknown flag is rc 2" {
  run verb_main next --frob
  [ "$status" -eq 2 ]
}

@test "verb_main: no worktree context (git repo without state.json) is a clear rc 1 error" {
  git init -q "$TMP/plain"
  run bash -c "cd '$TMP/plain' || exit 9; $SRCS; verb_main status"
  [ "$status" -eq 1 ]
  [[ "$output" == *"--ticket"* ]]
}

@test "verb_step: unknown phase is rc 2" {
  seed_state worktree_done
  run verb_step 42-bogus
  [ "$status" -eq 2 ]
}

# --- step gating -----------------------------------------------------------------

@test "verb_step: already-done phase is rc 3 with the exact error JSON (incl. next hint)" {
  seed_state implement_done
  run --separate-stderr verb_step 04-implement
  [ "$status" -eq 3 ]
  [ "$output" = '{"error":"phase already done","phase":"04-implement","next":"04b-commit-review"}' ]
}

@test "verb_step: already-done on a complete run carries next: null" {
  seed_state merged
  run --separate-stderr verb_step 06-merged
  [ "$status" -eq 3 ]
  [ "$output" = '{"error":"phase already done","phase":"06-merged","next":null}' ]
}

@test "verb_step: missing prerequisite is rc 3 naming the previous phase" {
  seed_state plan_done
  run --separate-stderr verb_step 04-implement
  [ "$status" -eq 3 ]
  [ "$output" = '{"error":"prerequisite missing","needs":"03-checkpoint"}' ]
}

@test "verb_step: verify phase with verify off is rc 3 'verify disabled'" {
  seed_state review_approved
  export AUTOPILOT_VERIFY=off
  run --separate-stderr verb_step 07a-test-plan
  [ "$status" -eq 3 ]
  [ "$output" = '{"error":"verify disabled","phase":"07a-test-plan","verify":"off"}' ]
}

# --- step execution --------------------------------------------------------------

@test "verb_step success: stdout is only the report JSON, marker advances, reports.jsonl appended" {
  seed_state worktree_done
  step_research() { mark_phase research_done; }
  run --separate-stderr verb_step 02-research
  [ "$status" -eq 0 ]
  echo "$output" | jq -e . > /dev/null           # pure JSON on stdout
  [ "$(echo "$output" | jq -r .phase)" = "02-research" ]
  [ "$(echo "$output" | jq -r .rc)" = "0" ]
  [ "$(wc -l < "$WT/.autopilot/reports.jsonl")" -eq 1 ]
  [ "$(jq -r .phase "$WT/.autopilot/state.json")" = "research_done" ]
}

@test "verb_step failure: verb rc = step rc, report line records rc 1, state not advanced" {
  seed_state worktree_done
  step_research() { echo "kaboom" >&2; exit 1; }
  run --separate-stderr verb_step 02-research
  [ "$status" -eq 1 ]
  [ "$(echo "$output" | jq -r .rc)" = "1" ]
  [ "$(jq -r .rc "$WT/.autopilot/reports.jsonl")" = "1" ]
  [ "$(jq -r .phase "$WT/.autopilot/state.json")" = "worktree_done" ]
}

@test "verb_step --note: MASTER_NOTE is exported to the step" {
  seed_state worktree_done
  step_research() { printf '%s' "${MASTER_NOTE:-}" > "$TMP/note.txt"; mark_phase research_done; }
  run verb_step 02-research "focus on the darkmode toggle"
  [ "$status" -eq 0 ]
  [ "$(cat "$TMP/note.txt")" = "focus on the darkmode toggle" ]
}

@test "verb_step without --note: ambient MASTER_NOTE is unset, prompt stays note-free" {
  export AUTOPILOT_ROOT="$TMP/root"
  mkdir -p "$AUTOPILOT_ROOT/prompts"
  printf 'Do the work for {{TICKET}}.\n' > "$AUTOPILOT_ROOT/prompts/smoke.md"
  export AUTOPILOT_AGENT_CMD="cat > /dev/null"
  export TICKET=TRA-9
  export MASTER_NOTE="stale note from a previous step"
  seed_state worktree_done
  step_research() { run_phase smoke; mark_phase research_done; }
  run --separate-stderr verb_step 02-research
  [ "$status" -eq 0 ]
  ! grep -q 'Note from the master' "$WT/.autopilot/prompts/smoke.md"
  ! grep -q 'stale note' "$WT/.autopilot/prompts/smoke.md"
}

@test "verb_step 05-review-cycles: report uses the newest 05x subphase log" {
  seed_state commit_review_done
  printf 'old reviewer noise\n' > "$WT/.autopilot/logs/05a-reviewer.log"
  touch -t 202001010000 "$WT/.autopilot/logs/05a-reviewer.log"
  printf '%s\n' \
    '{"type":"system","session_id":"feedface-1111-2222-3333-444455556666"}' \
    'fixer boom' \
    > "$WT/.autopilot/logs/05c-fixer.log"
  step_review_cycles() { exit 1; }
  run --separate-stderr verb_step 05-review-cycles
  [ "$status" -eq 1 ]
  [ "$(echo "$output" | jq -r .session_id)" = "feedface-1111-2222-3333-444455556666" ]
  echo "$output" | jq -r .error_tail | grep -q 'fixer boom'
}

# --- note injection (run_phase level) ----------------------------------------------

@test "run_phase: MASTER_NOTE appends the note section to the rendered prompt" {
  export AUTOPILOT_ROOT="$TMP/root"
  mkdir -p "$AUTOPILOT_ROOT/prompts"
  printf 'Do the work for {{TICKET}}.\n' > "$AUTOPILOT_ROOT/prompts/smoke.md"
  export AUTOPILOT_AGENT_CMD="cat > /dev/null"
  export TICKET=TRA-9
  ( export MASTER_NOTE="check the dark-mode toggle"; run_phase smoke ) > /dev/null
  rendered="$WT/.autopilot/prompts/smoke.md"
  grep -q '^## Note from the master$' "$rendered"
  grep -q 'check the dark-mode toggle' "$rendered"
}

@test "run_phase: unset and empty MASTER_NOTE render byte-identical, no note section" {
  export AUTOPILOT_ROOT="$TMP/root"
  mkdir -p "$AUTOPILOT_ROOT/prompts"
  printf 'Do the work for {{TICKET}}.\n' > "$AUTOPILOT_ROOT/prompts/smoke.md"
  export AUTOPILOT_AGENT_CMD="cat > /dev/null"
  export TICKET=TRA-9
  rendered="$WT/.autopilot/prompts/smoke.md"
  unset MASTER_NOTE
  run_phase smoke > /dev/null
  h_unset=$(cksum < "$rendered")
  ( export MASTER_NOTE=""; run_phase smoke ) > /dev/null
  h_empty=$(cksum < "$rendered")
  [ "$h_unset" = "$h_empty" ]
  ! grep -q 'Note from the master' "$rendered"
}

# --- status -----------------------------------------------------------------------

@test "verb_status: compact JSON with the full key set and correct values" {
  seed_state implement_done 1.25
  echo '{"items":[{"id":"a","status":"open"},{"id":"b","status":"fixed"}]}' \
    > "$WT/.autopilot/feedback.json"
  report_emit 04-implement 0 5 0 > /dev/null
  export AUTOPILOT_VERIFY=light
  run --separate-stderr verb_status
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | wc -l | tr -d ' ')" = "1" ]     # compact: one line
  for k in ticket phase next open_findings total_cost_usd branch worktree verify review_mode_used last_report; do
    echo "$output" | jq -e --arg k "$k" 'has($k)' > /dev/null
  done
  [ "$(echo "$output" | jq -r .ticket)" = "TRA-9" ]
  [ "$(echo "$output" | jq -r .phase)" = "implement_done" ]
  [ "$(echo "$output" | jq -r .next)" = "04b-commit-review" ]
  [ "$(echo "$output" | jq -r .open_findings)" = "1" ]
  [ "$(echo "$output" | jq -r .total_cost_usd)" = "1.25" ]
  [ "$(echo "$output" | jq -r .branch)" = "feature/tra-9" ]
  [ "$(echo "$output" | jq -r .worktree)" = "$WT" ]
  [ "$(echo "$output" | jq -r .verify)" = "light" ]
  [ "$(echo "$output" | jq -r '.review_mode_used | type')" = "null" ]
  [ "$(echo "$output" | jq -r .last_report.phase)" = "04-implement" ]
}

@test "verb_status: null next when merged, review_mode_used surfaced when present" {
  seed_state merged
  jq '.review_mode_used = "inline"' "$WT/.autopilot/state.json" > "$TMP/s" \
    && mv "$TMP/s" "$WT/.autopilot/state.json"
  run --separate-stderr verb_status
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -r '.next | type')" = "null" ]
  [ "$(echo "$output" | jq -r .review_mode_used)" = "inline" ]
  [ "$(echo "$output" | jq -r '.last_report | type')" = "null" ]
}

# --- next -------------------------------------------------------------------------

@test "verb_next walks the whole table as state advances (verify on)" {
  export AUTOPILOT_VERIFY=light AUTOPILOT_REVIEW_CYCLES=2
  while read -r marker want; do
    seed_state "$marker"
    run --separate-stderr verb_next
    [ "$status" -eq 0 ]
    [ "$output" = "$want" ]
  done <<'EOF'
none 01-worktree
worktree_done 02-research
research_done 03-plan
plan_done 03-checkpoint
plan_approved 04-implement
implement_done 04b-commit-review
commit_review_done 05-review-cycles
review_cycle_1_done 05-review-cycles
review_cycle_2_done 07-visual-verify
review_cycle_3_done 07-visual-verify
visual_verify_done 07-checkpoint
review_approved 07a-test-plan
test_plan_done 08-local-merge
local_merge_done 09-env-verify
env_verify_done 06-merged
EOF
}

@test "verb_next skips the verify phases when verify is off" {
  export AUTOPILOT_VERIFY=off
  seed_state review_approved
  run --separate-stderr verb_next
  [ "$status" -eq 0 ]
  [ "$output" = "06-merged" ]
}

@test "verb_next honors AUTOPILOT_REVIEW_CYCLES for the aggregate review phase" {
  export AUTOPILOT_REVIEW_CYCLES=3
  seed_state review_cycle_2_done
  run --separate-stderr verb_next
  [ "$output" = "05-review-cycles" ]
  export AUTOPILOT_REVIEW_CYCLES=1
  seed_state review_cycle_1_done
  run --separate-stderr verb_next
  [ "$output" = "07-visual-verify" ]
}

@test "verb_next: pipeline complete is rc 1 with empty stdout" {
  seed_state merged
  run --separate-stderr verb_next
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

# --- report -----------------------------------------------------------------------

@test "verb_report passes report_last through (rc and stdout)" {
  seed_state worktree_done
  report_emit 02-research 0 10 0 > /dev/null
  report_emit 02-research 1 20 0 > /dev/null
  run --separate-stderr verb_report 02-research
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -r .duration_s)" = "20" ]
  run --separate-stderr verb_report 99-nope
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

# --- set -e safety ------------------------------------------------------------------

@test "verbs survive set -euo pipefail (next, gated step, status)" {
  seed_state implement_done
  run bash -c "set -euo pipefail
    $SRCS
    export WT='$WT' AUTOPILOT_VERIFY=off AUTOPILOT_REVIEW_CYCLES=2
    next=\$(verb_next_phase)
    [ \"\$next\" = '04b-commit-review' ]
    rc=0; verb_step 04-implement > /dev/null || rc=\$?
    [ \"\$rc\" -eq 3 ]
    verb_status > /dev/null
    echo SURVIVED"
  [ "$status" -eq 0 ]
  [[ "$output" == *SURVIVED* ]]
}

# --- 08-local-merge special-casing --------------------------------------------------
# step_local_merge runs in the verb's top-level shell (option (a) — see
# lib/verbs.sh header): a mid-step `exit 1` must still release the verify lock,
# flip our restart announcement to ready, and leave a report line — all via the
# EXIT trap installed by _verb_step_local_merge.

@test "verb_step 08-local-merge failure: lock released, broadcast ready, report emitted, rc 1" {
  SRC=$(make_src_repo)
  seed_state test_plan_done 0 feat
  run --separate-stderr bash -c "set -euo pipefail
    $SRCS
    export WT='$WT' SOURCE_REPO='$SRC' TICKET=TRA-9 AUTOPILOT_VERIFY=light
    verify_merge_to_local_main() { printf 'deadbeef\n'; return 1; }
    verb_step 08-local-merge"
  [ "$status" -eq 1 ]
  [ ! -d "$SRC/.git/autopilot-verify.lock" ]
  [ "$(jq -r .status "$SRC/.autopilot-state/restart.json")" = "ready" ]
  [ "$(wc -l < "$WT/.autopilot/reports.jsonl")" -eq 1 ]
  [ "$(jq -r .phase "$WT/.autopilot/reports.jsonl")" = "08-local-merge" ]
  [ "$(jq -r .rc "$WT/.autopilot/reports.jsonl")" = "1" ]
  # stdout is only the trap-emitted report JSON
  [ "$(echo "$output" | jq -r .rc)" = "1" ]
  # state must not have advanced
  [ "$(jq -r .phase "$WT/.autopilot/state.json")" = "test_plan_done" ]
}

@test "verb_step 08-local-merge success (light): merges, releases lock, exactly one report" {
  SRC=$(make_src_repo)
  seed_state test_plan_done 0 feat
  run --separate-stderr bash -c "set -euo pipefail
    $SRCS
    export WT='$WT' SOURCE_REPO='$SRC' TICKET=TRA-9 AUTOPILOT_VERIFY=light
    verb_step 08-local-merge"
  [ "$status" -eq 0 ]
  [ ! -d "$SRC/.git/autopilot-verify.lock" ]
  git -C "$SRC" merge-base --is-ancestor feat main
  [ "$(jq -r .phase "$WT/.autopilot/state.json")" = "local_merge_done" ]
  # exactly one report line (the EXIT trap must not double-emit on success)
  [ "$(wc -l < "$WT/.autopilot/reports.jsonl")" -eq 1 ]
  [ "$(jq -r .rc "$WT/.autopilot/reports.jsonl")" = "0" ]
  [ "$(echo "$output" | jq -r .phase)" = "08-local-merge" ]
}

@test "verb stdout survives a noisy .autopilotrc (config_load runs on stderr)" {
  SRC=$(make_src_repo)
  printf 'echo POLLUTION\n' > "$SRC/.autopilotrc"
  export AUTOPILOT_WORKTREE_BASE="$TMP/base"
  mkdir -p "$TMP/base/src/tra-9/.autopilot"
  printf '{"ticket":"TRA-9","branch":"feature/tra-9","phase":"worktree_done","total_cost_usd":0}\n' \
    > "$TMP/base/src/tra-9/.autopilot/state.json"
  run --separate-stderr bash -c "cd '$SRC' || exit 9; $SRCS; verb_main status --ticket tra-9"
  [ "$status" -eq 0 ]
  [[ "$output" != *POLLUTION* ]]
  [ "$(echo "$output" | wc -l | tr -d ' ')" = "1" ]
  echo "$output" | jq -e . > /dev/null              # stdout is exactly one JSON object
  [ "$(echo "$output" | jq -r .phase)" = "worktree_done" ]
  [[ "$stderr" == *POLLUTION* ]]                    # the rc noise went to stderr
}

# --- bin/autopilot hand-off ----------------------------------------------------------

@test "bin/autopilot dispatches verbs before the flag loop" {
  SRC=$(make_src_repo)
  export AUTOPILOT_WORKTREE_BASE="$TMP/base"
  mkdir -p "$TMP/base/src/tra-9/.autopilot"
  printf '{"ticket":"TRA-9","branch":"feature/tra-9","phase":"worktree_done","total_cost_usd":0}\n' \
    > "$TMP/base/src/tra-9/.autopilot/state.json"
  run --separate-stderr bash -c "cd '$SRC' && '$LIB_DIR/../bin/autopilot' next --ticket tra-9"
  [ "$status" -eq 0 ]
  [ "$output" = "02-research" ]
}
