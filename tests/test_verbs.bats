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
  LEASE_TEST_PID=""
  # One string that re-sources everything inside `bash -c` fixtures.
  SRCS="source '$LIB_DIR/ui.sh'; source '$LIB_DIR/config.sh'; source '$LIB_DIR/phases.sh'; source '$LIB_DIR/state.sh'; source '$LIB_DIR/agent.sh'; source '$LIB_DIR/checkpoint.sh'; source '$LIB_DIR/review.sh'; source '$LIB_DIR/verify.sh'; source '$LIB_DIR/reports.sh'; source '$LIB_DIR/steps.sh'; source '$LIB_DIR/verbs.sh'"
}

teardown() {
  if [[ -n "${LEASE_TEST_PID:-}" ]] && kill -0 "$LEASE_TEST_PID" 2>/dev/null; then
    kill "$LEASE_TEST_PID" 2>/dev/null || true
    wait "$LEASE_TEST_PID" 2>/dev/null || true
  fi
  managed_runtime_stop_all "$WT" >/dev/null 2>&1 || true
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

@test "managed step lease rejects overlap and status exposes the live child" {
  seed_state worktree_done
  bash -c "set -euo pipefail
    $SRCS
    export WT='$WT' AUTOPILOT_VERIFY=off AUTOPILOT_REVIEW_CYCLES=2
    step_research() { sleep 30; mark_phase research_done; }
    verb_step 02-research > '$TMP/first-report.json' 2> '$TMP/first-step.err'
  " &
  LEASE_TEST_PID=$!

  i=0
  while { [[ ! -f "$WT/.autopilot/step.lock/owner.json" ]] \
           || ! jq -e '.child_pid != null' "$WT/.autopilot/step.lock/owner.json" >/dev/null 2>&1; } \
        && [[ "$i" -lt 100 ]]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -f "$WT/.autopilot/step.lock/owner.json" ]
  child=$(jq -r .child_pid "$WT/.autopilot/step.lock/owner.json")
  kill -0 "$child"

  run --separate-stderr verb_status
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -r .in_flight.phase)" = "02-research" ]
  [ "$(echo "$output" | jq -r .in_flight.child_pid)" = "$child" ]

  step_research() { mark_phase research_done; }
  run --separate-stderr verb_step 02-research
  [ "$status" -eq 3 ]
  [ "$(echo "$output" | jq -r .error)" = "step already running" ]
  [ "$(echo "$output" | jq -r .in_flight.child_pid)" = "$child" ]
  [ "$(jq -r .phase "$WT/.autopilot/state.json")" = "worktree_done" ]

  step_lease_stop "$WT"
  wait "$LEASE_TEST_PID" 2>/dev/null || true
  LEASE_TEST_PID=""
  ! kill -0 "$child" 2>/dev/null
  ! step_lease_status_json "$WT" >/dev/null
}

@test "managed step lease reclaims a dead owner before running" {
  seed_state worktree_done
  mkdir -p "$WT/.autopilot/step.lock"
  jq -nc '{phase:"02-research",pid:999999,start_token:"dead",child_pid:null,
           child_start_token:null,started_at:"2020-01-01T00:00:00Z"}' \
    > "$WT/.autopilot/step.lock/owner.json"
  step_research() { mark_phase research_done; }

  run --separate-stderr verb_step 02-research

  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -r .rc)" = "0" ]
  [[ "$stderr" == *"Reclaimed stale managed-step lease"* ]]
  [ ! -d "$WT/.autopilot/step.lock" ]
}

@test "managed step lease does not reclaim an owner during publication" {
  seed_state worktree_done
  mkdir -p "$WT/.autopilot/step.lock"
  token=$(_managed_runtime_start_token "$$")
  (
    sleep 0.1
    jq -nc --argjson pid "$$" --arg token "$token" \
      '{phase:"02-research",pid:$pid,start_token:$token,child_pid:null,
        child_start_token:null,started_at:"now"}' \
      > "$WT/.autopilot/step.lock/owner.json"
  ) &
  writer=$!

  run step_lease_acquire 02-research
  wait "$writer"

  [ "$status" -eq 3 ]
  [ -f "$WT/.autopilot/step.lock/owner.json" ]
  [ "$(jq -r .pid "$WT/.autopilot/step.lock/owner.json")" = "$$" ]
}

@test "managed session lease rejects a duplicate master" {
  seed_state worktree_done
  bash -c "set -euo pipefail
    $SRCS
    export WT='$WT'
    managed_session_lease_acquire
    sleep 30
  " &
  LEASE_TEST_PID=$!
  i=0
  while [[ ! -f "$WT/.autopilot/master.lock/owner.json" && "$i" -lt 100 ]]; do
    sleep 0.05; i=$((i + 1))
  done
  [ -f "$WT/.autopilot/master.lock/owner.json" ]

  run managed_session_lease_acquire
  [ "$status" -eq 3 ]
  kill -0 "$LEASE_TEST_PID"

  kill "$LEASE_TEST_PID"
  wait "$LEASE_TEST_PID" 2>/dev/null || true
  LEASE_TEST_PID=""
}

@test "managed session lease removes its directory when owner publication fails" {
  seed_state worktree_done
  _managed_runtime_start_token() { return 1; }

  run managed_session_lease_acquire
  [ "$status" -eq 1 ]
  [ ! -d "$WT/.autopilot/master.lock" ]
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
  for k in ticket phase next open_findings total_cost_usd branch worktree verify in_flight review_mode_used last_report; do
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
  [ "$(echo "$output" | jq -r '.in_flight | type')" = "null" ]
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
visual_verify_done 07r-prod-replay
prod_replay_done 07-checkpoint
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

# --- runtime context --------------------------------------------------------------

@test "verb_runtime_context reports the review diff and runnable package scripts without executing them" {
  git init -q "$WT"
  git -C "$WT" symbolic-ref HEAD refs/heads/main
  git -C "$WT" config user.email test@test
  git -C "$WT" config user.name test
  mkdir -p "$WT/apps/client/src" "$WT/apps/server/src" "$WT/packages/types"
  printf '{"name":"root","scripts":{"dev":"pnpm -r dev"}}\n' > "$WT/package.json"
  printf '{"name":"client","scripts":{"dev":"touch %s/client-started"}}\n' "$TMP" > "$WT/apps/client/package.json"
  printf '{"name":"server","scripts":{"start":"touch %s/server-started"}}\n' "$TMP" > "$WT/apps/server/package.json"
  printf '{"name":"types","scripts":{"lint":"true"}}\n' > "$WT/packages/types/package.json"
  printf 'old\n' > "$WT/apps/client/src/view.js"
  printf 'server\n' > "$WT/apps/server/src/index.js"
  git -C "$WT" add .
  git -C "$WT" commit -q -m base
  git -C "$WT" checkout -q -b feat
  printf 'new\n' > "$WT/apps/client/src/view.js"
  git -C "$WT" commit -q -am ui-change

  run verb_runtime_context
  [ "$status" -eq 0 ]
  echo "$output" | jq -e --arg wt "$WT" '.worktree == $wt' > /dev/null
  echo "$output" | jq -e '.changed_files == ["apps/client/src/view.js"]' > /dev/null
  echo "$output" | jq -e '
    [.packages[].path] as $p |
    ($p | index("package.json")) != null and
    ($p | index("apps/client/package.json")) != null and
    ($p | index("apps/server/package.json")) != null and
    ($p | index("packages/types/package.json")) == null' > /dev/null
  [ "$(echo "$output" | jq -r '.packages[] | select(.name == "client") | .scripts.dev')" = "touch $TMP/client-started" ]
  [ ! -e "$TMP/client-started" ]
  [ ! -e "$TMP/server-started" ]
}

@test "verb_main accepts runtime-context as a read-only verb" {
  git init -q "$WT"
  git -C "$WT" symbolic-ref HEAD refs/heads/main
  git -C "$WT" config user.email test@test
  git -C "$WT" config user.name test
  printf 'base\n' > "$WT/file.txt"
  git -C "$WT" add file.txt
  git -C "$WT" commit -q -m base
  seed_state worktree_done
  run bash -c "cd '$WT' || exit 9; $SRCS; verb_main runtime-context"
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.changed_files == [] and (.packages | type) == "array"' > /dev/null
}

@test "runtime lifecycle verbs allocate, start, and stop a managed service" {
  git init -q "$WT"
  git -C "$WT" symbolic-ref HEAD refs/heads/main
  git -C "$WT" config user.email test@test
  git -C "$WT" config user.name test
  printf 'base\n' > "$WT/file.txt"
  git -C "$WT" add file.txt
  git -C "$WT" commit -q -m base
  seed_state worktree_done

  run bash -c "cd '$WT' || exit 9; $SRCS; verb_main runtime-port"
  [ "$status" -eq 0 ]
  [[ "$output" =~ ^[0-9]+$ ]]

  run bash -c "cd '$WT' || exit 9; $SRCS; verb_main runtime-start sleeper --command 'sleep 60'"
  [ "$status" -eq 0 ]
  pid=$(echo "$output" | jq -r .pid)
  kill -0 "$pid"
  run bash -c "cd '$WT' || exit 9; $SRCS; verb_main runtime-stop"
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -r .status)" = "stopped" ]
  ! kill -0 "$pid" 2>/dev/null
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
    export WT='$WT' SOURCE_REPO='$SRC' TICKET=TRA-9 AUTOPILOT_VERIFY=full AUTOPILOT_VERIFY_CMD=true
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

@test "verb_step 08-local-merge success (light): marks compatibility phase without touching main" {
  SRC=$(make_src_repo)
  before=$(git -C "$SRC" rev-parse main)
  seed_state test_plan_done 0 feat
  run --separate-stderr bash -c "set -euo pipefail
    $SRCS
    export WT='$WT' SOURCE_REPO='$SRC' TICKET=TRA-9 AUTOPILOT_VERIFY=light
    verb_step 08-local-merge"
  [ "$status" -eq 0 ]
  [ ! -d "$SRC/.git/autopilot-verify.lock" ]
  [ ! -e "$SRC/.autopilot-state/restart.json" ]
  [ "$(git -C "$SRC" rev-parse main)" = "$before" ]
  ! git -C "$SRC" merge-base --is-ancestor feat main
  [ "$(jq -r .phase "$WT/.autopilot/state.json")" = "local_merge_done" ]
  # exactly one report line (the EXIT trap must not double-emit on success)
  [ "$(wc -l < "$WT/.autopilot/reports.jsonl")" -eq 1 ]
  [ "$(jq -r .rc "$WT/.autopilot/reports.jsonl")" = "0" ]
  [ "$(echo "$output" | jq -r .phase)" = "08-local-merge" ]
}

@test "verb_step 08-local-merge success (full): merges and runs the verify gate" {
  SRC=$(make_src_repo)
  seed_state test_plan_done 0 feat
  run --separate-stderr bash -c "set -euo pipefail
    $SRCS
    export WT='$WT' SOURCE_REPO='$SRC' TICKET=TRA-9 AUTOPILOT_VERIFY=full
    export AUTOPILOT_VERIFY_CMD='test -f file.txt'
    verb_step 08-local-merge"
  [ "$status" -eq 0 ]
  [ ! -d "$SRC/.git/autopilot-verify.lock" ]
  git -C "$SRC" merge-base --is-ancestor feat main
  [ "$(jq -r .phase "$WT/.autopilot/state.json")" = "local_merge_done" ]
  [ "$(jq -r .rc "$WT/.autopilot/reports.jsonl")" = "0" ]
}

@test "step_env_verify light runs without app URL, browser binary, health check, or source-env mutation" {
  seed_state local_merge_done 0 feat
  export AUTOPILOT_VERIFY=light AUTOPILOT_APP_URL="" AUTOPILOT_BROWSER_CMD=missing-browser
  export AUTOPILOT_APP_CMD="npm run dev -- --port \$CLIENT_PORT"
  export SOURCE_REPO="$TMP/source-must-stay-unused" TICKET=TRA-9
  env_healthy() { printf called > "$TMP/health-called"; return 1; }
  run_phase() {
    printf '%s|%s|%s|%s\n' "$1" "$VERIFY_MODE" "$APP_URL" "$APP_CMD" > "$TMP/light-runtime"
    mkdir -p "$WT/.autopilot"
    printf 'PASS\n' > "$WT/.autopilot/test-results.md"
  }
  run step_env_verify
  [ "$status" -eq 0 ]
  [ "$(cat "$TMP/light-runtime")" = '09-browser-verify|light||npm run dev -- --port $CLIENT_PORT' ]
  [ ! -e "$TMP/health-called" ]
  [ ! -e "$SOURCE_REPO/.autopilot-state/restart.json" ]
  [ "$(jq -r .phase "$WT/.autopilot/state.json")" = "env_verify_done" ]
}

@test "step_test_plan light uses one focused agent pass" {
  git init -q "$WT"
  git -C "$WT" symbolic-ref HEAD refs/heads/main
  git -C "$WT" config user.email test@test
  git -C "$WT" config user.name test
  printf 'base\n' > "$WT/tracked.txt"
  git -C "$WT" add tracked.txt
  git -C "$WT" commit -q -m base
  git -C "$WT" checkout -q -b feat
  printf 'change\n' >> "$WT/tracked.txt"
  git -C "$WT" commit -q -am change
  seed_state review_approved 0 feat
  export AUTOPILOT_VERIFY=light
  codex_available() { return 0; }
  run_phase() { printf '%s\n' "$1" >> "$TMP/plan-phases"; }
  run step_test_plan
  [ "$status" -eq 0 ]
  [ "$(cat "$TMP/plan-phases")" = "07a-test-plan" ]
  [ "$(jq -r .phase "$WT/.autopilot/state.json")" = "test_plan_done" ]
}

@test "step_test_plan full keeps cross-review and refine passes" {
  git init -q "$WT"
  git -C "$WT" symbolic-ref HEAD refs/heads/main
  git -C "$WT" config user.email test@test
  git -C "$WT" config user.name test
  printf 'base\n' > "$WT/tracked.txt"
  git -C "$WT" add tracked.txt
  git -C "$WT" commit -q -m base
  git -C "$WT" checkout -q -b feat
  printf 'change\n' >> "$WT/tracked.txt"
  git -C "$WT" commit -q -am change
  seed_state review_approved 0 feat
  export AUTOPILOT_VERIFY=full
  codex_available() { return 0; }
  run_phase() { printf '%s\n' "$1" >> "$TMP/plan-phases"; }
  run step_test_plan
  [ "$status" -eq 0 ]
  [ "$(cat "$TMP/plan-phases")" = $'07a-test-plan\n07b-test-plan-review\n07c-test-plan-refine' ]
  [ "$(jq -r .phase "$WT/.autopilot/state.json")" = "test_plan_done" ]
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

@test "bin/autopilot delegates factory commands before ticket parsing" {
  cat > "$TMP/fake-factory" <<'EOF'
#!/bin/sh
printf '%s\n' "$@"
EOF
  chmod +x "$TMP/fake-factory"
  run env AUTOPILOT_FACTORY_BIN="$TMP/fake-factory" \
    "$LIB_DIR/../bin/autopilot" factory status https://linear.app/x/project/demo-abc123def456
  [ "$status" -eq 0 ]
  [ "$output" = $'status\nhttps://linear.app/x/project/demo-abc123def456' ]
}

@test "a failing shell step's output reaches the report instead of a null tail" {
  # 06-merged pushes and opens the PR in shell, so it has no run_phase log. Its
  # failures used to report rc 1 with error_tail null, leaving the master to
  # re-step blind — which is what lost TRA-1949's PR for a whole run.
  seed_state env_verify_done 0 feat
  run --separate-stderr bash -c "set -euo pipefail
    $SRCS
    export WT='$WT' TICKET=TRA-9
    step_merged() { echo 'pushing feature/tra-9'; echo 'remote: no commits between base and head' >&2; exit 1; }
    verb_step 06-merged"
  [ "$status" -eq 1 ]
  [ "$(echo "$output" | jq -r .rc)" = "1" ]
  tail_txt=$(echo "$output" | jq -r .error_tail)
  [ "$tail_txt" != null ]
  [[ "$tail_txt" == *"no commits between base and head"* ]]
  # And the capture is on disk for `tail -100`, which the failure playbook sends
  # the master to next.
  [[ "$(cat "$WT/.autopilot/logs/06-merged.step.log")" == *"pushing feature/tra-9"* ]]
}

@test "capturing a step's output does not swallow its exit code" {
  seed_state env_verify_done 0 feat
  run --separate-stderr bash -c "set -euo pipefail
    $SRCS
    export WT='$WT' TICKET=TRA-9
    step_merged() { echo noise; exit 7; }
    verb_step 06-merged"
  # tee in a pipeline would report tee's rc 0 here; the process substitution
  # keeps the step's own status.
  [ "$status" -eq 7 ]
  [ "$(echo "$output" | jq -r .rc)" = "7" ]
}

@test "an agent phase keeps its own log, which carries the session id" {
  seed_state plan_approved 0 feat
  printf '{"session_id":"11111111-2222-3333-4444-555555555555"}\nboom\n' \
    > "$WT/.autopilot/logs/04-implement.log"
  run --separate-stderr bash -c "set -euo pipefail
    $SRCS
    export WT='$WT' TICKET=TRA-9
    step_implement() { echo 'display only'; exit 1; }
    verb_step 04-implement"
  [ "$status" -eq 1 ]
  # The run_phase log wins over the display capture: only it holds the id a
  # resumed phase needs.
  [ "$(echo "$output" | jq -r .session_id)" = "11111111-2222-3333-4444-555555555555" ]
  [[ "$(echo "$output" | jq -r .error_tail)" == *boom* ]]
}

@test "each attempt's tail describes that attempt, not the previous one" {
  seed_state env_verify_done 0 feat
  printf 'stale failure from an earlier attempt\n' > "$WT/.autopilot/logs/06-merged.step.log"
  run --separate-stderr bash -c "set -euo pipefail
    $SRCS
    export WT='$WT' TICKET=TRA-9
    step_merged() { echo 'fresh failure'; exit 1; }
    verb_step 06-merged"
  [[ "$(echo "$output" | jq -r .error_tail)" == *"fresh failure"* ]]
  [[ "$(echo "$output" | jq -r .error_tail)" != *stale* ]]
}

@test "the aggregate review phase's own capture never shadows a subphase log" {
  # 05-review-cycles.step.log matches the 05*.log glob and is always the newest,
  # so without filtering it would replace the sub-phase log that actually holds
  # the session id and the failure.
  seed_state commit_review_done
  printf '%s\n' '{"type":"system","session_id":"aaaaaaaa-1111-2222-3333-444455556666"}' 'real fixer failure' \
    > "$WT/.autopilot/logs/05c-fixer.log"
  run --separate-stderr bash -c "set -euo pipefail
    $SRCS
    export WT='$WT' TICKET=TRA-9
    step_review_cycles() { echo 'display chatter'; exit 1; }
    verb_step 05-review-cycles"
  [ "$status" -eq 1 ]
  [ "$(echo "$output" | jq -r .session_id)" = "aaaaaaaa-1111-2222-3333-444455556666" ]
  [[ "$(echo "$output" | jq -r .error_tail)" == *"real fixer failure"* ]]
}

# --- rewind ------------------------------------------------------------------------

@test "verb_rewind: 03-plan sets the run back to research_done and records why" {
  seed_state implement_done
  run --separate-stderr verb_rewind 03-plan "the plan masks the symptom; the cause is the 20-row page"
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -r .rewound)" = "03-plan" ]
  [ "$(echo "$output" | jq -r .from)" = "implement_done" ]
  [ "$(echo "$output" | jq -r .next)" = "03-plan" ]
  [ "$(echo "$output" | jq -r .rewinds_left)" = "0" ]
  [ "$(jq -r .phase "$WT/.autopilot/state.json")" = "research_done" ]
  [ "$(jq -r '.rewinds[0].note' "$WT/.autopilot/state.json")" = "the plan masks the symptom; the cause is the 20-row page" ]
  [ ! -d "$WT/.autopilot/step.lock" ]
}

@test "verb_rewind: 04-implement sets the run back to plan_approved" {
  seed_state review_cycle_2_done
  run --separate-stderr verb_rewind 04-implement "implementation worked around the missing embeddings"
  [ "$status" -eq 0 ]
  [ "$(jq -r .phase "$WT/.autopilot/state.json")" = "plan_approved" ]
  [ "$(echo "$output" | jq -r .next)" = "04-implement" ]
}

@test "verb_rewind: refuses a phase the run has not got past yet" {
  seed_state plan_done
  run --separate-stderr verb_rewind 04-implement "x"
  [ "$status" -eq 3 ]
  [ "$(echo "$output" | jq -r .error)" = "nothing to rewind" ]
  [ "$(jq -r .phase "$WT/.autopilot/state.json")" = "plan_done" ]
}

@test "verb_rewind: refuses once the change has reached local main" {
  seed_state local_merge_done
  run --separate-stderr verb_rewind 03-plan "x"
  [ "$status" -eq 3 ]
  [ "$(echo "$output" | jq -r .error)" = "past local merge" ]
}

@test "verb_rewind: the budget defaults to one and is configurable" {
  seed_state implement_done
  run --separate-stderr verb_rewind 03-plan "first"
  [ "$status" -eq 0 ]
  jq '.phase = "implement_done"' "$WT/.autopilot/state.json" > "$TMP/s" && mv "$TMP/s" "$WT/.autopilot/state.json"
  run --separate-stderr verb_rewind 03-plan "second"
  [ "$status" -eq 3 ]
  [ "$(echo "$output" | jq -r .error)" = "rewind budget spent" ]
  AUTOPILOT_REWIND_BUDGET=2 run --separate-stderr verb_rewind 03-plan "second"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.rewinds | length' "$WT/.autopilot/state.json")" = "2" ]
}

@test "verb_rewind: usage errors for other phases and a missing note" {
  seed_state implement_done
  run --separate-stderr verb_rewind 05-review-cycles "x"
  [ "$status" -eq 2 ]
  run --separate-stderr verb_rewind 03-plan ""
  [ "$status" -eq 2 ]
  [ "$(jq -r .phase "$WT/.autopilot/state.json")" = "implement_done" ]
}

@test "verb_rewind: refuses while a step holds the lease" {
  seed_state implement_done
  mkdir -p "$WT/.autopilot/step.lock"
  token=$(_managed_runtime_start_token "$$")
  jq -nc --argjson pid "$$" --arg token "$token" \
    '{phase:"05-review-cycles",pid:$pid,start_token:$token,child_pid:null,
      child_start_token:null,started_at:"now"}' \
    > "$WT/.autopilot/step.lock/owner.json"
  run --separate-stderr verb_rewind 03-plan "x"
  rm -rf "$WT/.autopilot/step.lock"
  [ "$status" -eq 3 ]
  [ "$(echo "$output" | jq -r .error)" = "step already running" ]
  [ "$(jq -r .phase "$WT/.autopilot/state.json")" = "implement_done" ]
}

# --- prod replay gate ------------------------------------------------------------

_replay_repo() {
  git init -q "$WT"
  git -C "$WT" symbolic-ref HEAD refs/heads/main
  git -C "$WT" config user.email test@test
  git -C "$WT" config user.name test
  printf 'base\n' > "$WT/tracked.txt"
  git -C "$WT" add tracked.txt
  git -C "$WT" commit -q -m base
  git -C "$WT" checkout -q -b feat
  printf 'change\n' >> "$WT/tracked.txt"
  git -C "$WT" commit -q -am change
  seed_state visual_verify_done 0 feat
  echo '{"cycles":[],"items":[]}' > "$WT/.autopilot/feedback.json"
}

@test "step_prod_replay off records N/A without running an agent" {
  _replay_repo
  export AUTOPILOT_PROD_REPLAY=off
  run_phase() { printf '%s\n' "$1" >> "$TMP/phases"; }
  run step_prod_replay
  [ "$status" -eq 0 ]
  [ ! -e "$TMP/phases" ]
  grep -q '^Prod replay N/A:' "$WT/.autopilot/prod-replay.md"
  [ "$(jq -r .phase "$WT/.autopilot/state.json")" = "prod_replay_done" ]
}

@test "step_prod_replay clean pass runs the replay once" {
  _replay_repo
  export AUTOPILOT_PROD_REPLAY=auto
  run_phase() {
    printf '%s\n' "$1" >> "$TMP/phases"
    printf '## Prod replay\n\n| case | base | branch |\n' > "$WT/.autopilot/prod-replay.md"
  }
  run step_prod_replay
  [ "$status" -eq 0 ]
  [ "$(cat "$TMP/phases")" = "07r-prod-replay" ]
  [ "$(jq -r .phase "$WT/.autopilot/state.json")" = "prod_replay_done" ]
}

@test "step_prod_replay fails when the agent writes no result" {
  _replay_repo
  export AUTOPILOT_PROD_REPLAY=auto
  run_phase() { :; }
  run step_prod_replay
  [ "$status" -ne 0 ]
  [ "$(jq -r .phase "$WT/.autopilot/state.json")" = "visual_verify_done" ]
}

@test "step_prod_replay does not trust a stale result from an earlier run" {
  _replay_repo
  export AUTOPILOT_PROD_REPLAY=auto
  printf 'Prod replay N/A: stale\n' > "$WT/.autopilot/prod-replay.md"
  run_phase() { :; }
  run step_prod_replay
  [ "$status" -ne 0 ]
}

@test "step_prod_replay sends a regression to the fixer and replays again" {
  _replay_repo
  export AUTOPILOT_PROD_REPLAY=auto
  run_phase() {
    printf '%s\n' "$1" >> "$TMP/phases"
    local fb="$WT/.autopilot/feedback.json"
    case "$1" in
      07r-prod-replay)
        printf '## Prod replay\n' > "$WT/.autopilot/prod-replay.md"
        if [[ ! -e "$TMP/replayed" ]]; then
          touch "$TMP/replayed"
          jq '.items += [{id:"p-001",source:"prod-replay",status:"open"}]' "$fb" > "$fb.t" && mv "$fb.t" "$fb"
        fi ;;
      05c-fixer)
        jq '(.items[] | select(.id=="p-001") | .status) = "fixed"' "$fb" > "$fb.t" && mv "$fb.t" "$fb" ;;
    esac
  }
  run step_prod_replay
  [ "$status" -eq 0 ]
  [ "$(paste -sd, "$TMP/phases")" = "07r-prod-replay,05c-fixer,07r-prod-replay" ]
  [ "$(jq -r .phase "$WT/.autopilot/state.json")" = "prod_replay_done" ]
}

@test "step_prod_replay stops before the PR when a regression survives the fixer" {
  _replay_repo
  export AUTOPILOT_PROD_REPLAY=auto
  run_phase() {
    printf '%s\n' "$1" >> "$TMP/phases"
    local fb="$WT/.autopilot/feedback.json"
    if [[ "$1" == 07r-prod-replay ]]; then
      printf '## Prod replay\n' > "$WT/.autopilot/prod-replay.md"
      jq '.items += [{id:"p-x",source:"prod-replay",status:"open"}]' "$fb" > "$fb.t" && mv "$fb.t" "$fb"
    fi
  }
  run step_prod_replay
  [ "$status" -ne 0 ]
  [ "$(paste -sd, "$TMP/phases")" = "07r-prod-replay,05c-fixer,07r-prod-replay" ]
  [ "$(jq -r .phase "$WT/.autopilot/state.json")" = "visual_verify_done" ]
}

@test "step_prod_replay ignores open items from other sources" {
  _replay_repo
  export AUTOPILOT_PROD_REPLAY=auto
  fb="$WT/.autopilot/feedback.json"
  jq '.items += [{id:"c2-r-001",source:"reviewer",status:"open"}]' "$fb" > "$fb.t" && mv "$fb.t" "$fb"
  run_phase() {
    printf '%s\n' "$1" >> "$TMP/phases"
    printf 'Prod replay N/A: docs only\n' > "$WT/.autopilot/prod-replay.md"
  }
  run step_prod_replay
  [ "$status" -eq 0 ]
  [ "$(cat "$TMP/phases")" = "07r-prod-replay" ]
}

@test "prompts/07r-prod-replay.md renders with no leftover placeholders" {
  export WT TICKET=TRA-9 BASE_SHA=b HEAD_SHA=h CYCLE=1
  render_prompt "$LIB_DIR/../prompts/07r-prod-replay.md" "$TMP/out.md"
  ! grep -q '{{' "$TMP/out.md"
  grep -q 'prod-replay.md' "$TMP/out.md"
}
