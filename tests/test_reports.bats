#!/usr/bin/env bats

load helpers

setup() {
  source "$LIB_DIR/ui.sh"
  source "$LIB_DIR/review.sh"   # feedback_open_count
  source "$LIB_DIR/agent.sh"    # phase_session_id
  source "$LIB_DIR/reports.sh"
  TMP="$(mktemp -d)"
  WT="$TMP/wt"
  mkdir -p "$WT/.autopilot/logs"
  export WT
}

teardown() {
  rm -rf "$TMP"
}

_state() {  # _state <total_cost_usd>
  printf '{"phase":"x","total_cost_usd":%s}\n' "$1" > "$WT/.autopilot/state.json"
}

# --- schema ---------------------------------------------------------------------

@test "report_emit success: all keys present with correct types" {
  _state 3.5
  echo '{"items":[{"id":"a","status":"open"},{"id":"b","status":"fixed"}]}' \
    > "$WT/.autopilot/feedback.json"
  run report_emit 05a-reviewer 0 210 2
  [ "$status" -eq 0 ]
  for k in phase rc duration_s ts cost_usd open_findings artifacts error_tail session_id; do
    echo "$output" | jq -e --arg k "$k" 'has($k)'
  done
  [ "$(echo "$output" | jq -r .phase)" = "05a-reviewer" ]
  [ "$(echo "$output" | jq -r '.rc | type')" = "number" ]
  [ "$(echo "$output" | jq -r .rc)" = "0" ]
  [ "$(echo "$output" | jq -r '.duration_s | type')" = "number" ]
  [ "$(echo "$output" | jq -r .duration_s)" = "210" ]
  [ "$(echo "$output" | jq -r '.cost_usd | type')" = "number" ]
  t=$(echo "$output" | jq -r '.open_findings | type')
  [ "$t" = "number" ] || [ "$t" = "null" ]   # schema: number, or null when unknowable
  [ "$(echo "$output" | jq -r .open_findings)" = "1" ]
  [ "$(echo "$output" | jq -r '.artifacts | type')" = "array" ]
  [ "$(echo "$output" | jq -r '.error_tail | type')" = "null" ]
  ts=$(echo "$output" | jq -r .ts)
  [[ "$ts" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]
}

@test "report_emit failure: rc recorded, error_tail is a string" {
  _state 1
  printf 'line one\nline two\nboom: it broke\n' > "$WT/.autopilot/logs/04-implement.log"
  run report_emit 04-implement 1 33 0.25
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -r .rc)" = "1" ]
  [ "$(echo "$output" | jq -r '.error_tail | type')" = "string" ]
  echo "$output" | jq -r .error_tail | grep -q "boom: it broke"
}

# --- cost delta -----------------------------------------------------------------

@test "cost_usd is state total minus cost_before" {
  _state 3.5
  run report_emit 02-research 0 10 2
  [ "$(echo "$output" | jq -r .cost_usd)" = "1.5" ]
}

@test "cost_usd clamps a negative delta to 0" {
  _state 1.0
  run report_emit 02-research 0 10 5
  [ "$(echo "$output" | jq -r .cost_usd)" = "0" ]
}

@test "cost_usd treats garbage cost_before as 0" {
  _state 3.5
  run report_emit 02-research 0 10 garbage
  [ "$(echo "$output" | jq -r .cost_usd)" = "3.5" ]
}

@test "cost_usd is 0 when state.json is missing" {
  run report_emit 02-research 0 10 0
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -r .cost_usd)" = "0" ]
}

@test "open_findings is null when feedback.json exists but is corrupt (not forgeable as converged)" {
  _state 0
  printf '{ this is not json' > "$WT/.autopilot/feedback.json"
  run report_emit 05a-reviewer 0 5 0
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -r '.open_findings | type')" = "null" ]
  # missing file still reads 0 (no findings recorded is a real, known state)
  rm "$WT/.autopilot/feedback.json"
  run report_emit 05a-reviewer 0 5 0
  [ "$(echo "$output" | jq -r .open_findings)" = "0" ]
}

# --- error_tail -----------------------------------------------------------------

@test "error_tail: only the last 3 lines, ANSI and control chars stripped" {
  _state 0
  printf 'old line\n\033[1;36mnoise\033[0m\n\033[1;31mred error\033[0m\x07\nfinal\n' \
    > "$WT/.autopilot/logs/05c-fixer.log"
  run report_emit 05c-fixer 2 5 0
  [ "$status" -eq 0 ]
  tail_txt=$(echo "$output" | jq -r .error_tail)
  [[ "$tail_txt" == *"red error"* ]]
  [[ "$tail_txt" == *"final"* ]]
  [[ "$tail_txt" != *"old line"* ]]      # only last 3 lines
  [[ "$tail_txt" != *$'\033'* ]]         # no escape chars survive
  [[ "$tail_txt" != *$'\007'* ]]
}

@test "error_tail lines are truncated to ~200 chars" {
  _state 0
  long=$(printf 'x%.0s' $(seq 1 500))
  printf '%s\n' "$long" > "$WT/.autopilot/logs/04-implement.log"
  run report_emit 04-implement 1 5 0
  n=$(echo "$output" | jq -r .error_tail | head -n1 | wc -c)
  [ "$n" -le 201 ]
}

@test "error_tail is null on success even when a log exists" {
  _state 0
  printf 'some output\n' > "$WT/.autopilot/logs/02-research.log"
  run report_emit 02-research 0 5 0
  [ "$(echo "$output" | jq -r '.error_tail | type')" = "null" ]
}

@test "error_tail is null on failure when the log is missing" {
  _state 0
  run report_emit 02-research 1 5 0
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -r '.error_tail | type')" = "null" ]
}

# --- artifacts ------------------------------------------------------------------

@test "artifacts: 05a lists feedback.json when it exists" {
  _state 0
  echo '{"items":[]}' > "$WT/.autopilot/feedback.json"
  run report_emit 05a-reviewer 0 5 0
  [ "$(echo "$output" | jq -c .artifacts)" = '[".autopilot/feedback.json"]' ]
}

@test "artifacts: 05a is empty when feedback.json is absent" {
  _state 0
  run report_emit 05a-reviewer 0 5 0
  [ "$(echo "$output" | jq -c .artifacts)" = "[]" ]
}

@test "artifacts: 07a maps to test-plan.md, 09 to test-results.md, 03 to plan.md" {
  _state 0
  touch "$WT/.autopilot/test-plan.md" "$WT/.autopilot/test-results.md" "$WT/.autopilot/plan.md"
  run report_emit 07a-test-plan 0 5 0
  [ "$(echo "$output" | jq -c .artifacts)" = '[".autopilot/test-plan.md"]' ]
  run report_emit 07b-test-plan-review 0 5 0
  [ "$(echo "$output" | jq -c .artifacts)" = '[".autopilot/test-plan.md"]' ]
  run report_emit 09-browser-verify 0 5 0
  [ "$(echo "$output" | jq -c .artifacts)" = '[".autopilot/test-results.md"]' ]
  run report_emit 03-plan 0 5 0
  [ "$(echo "$output" | jq -c .artifacts)" = '[".autopilot/plan.md"]' ]
}

@test "artifacts: unmapped phase gets an empty array" {
  _state 0
  run report_emit 02-research 0 5 0
  [ "$(echo "$output" | jq -c .artifacts)" = "[]" ]
}

# --- session_id -----------------------------------------------------------------

@test "session_id comes from the phase's stream-json log" {
  _state 0
  printf '%s\n' \
    '{"type":"system","subtype":"init","session_id":"9c3bcfa3-1111-2222-3333-444455556666","model":"m"}' \
    '{"type":"assistant","session_id":"9c3bcfa3-1111-2222-3333-444455556666"}' \
    > "$WT/.autopilot/logs/04-implement.log"
  run report_emit 04-implement 0 5 0
  [ "$(echo "$output" | jq -r .session_id)" = "9c3bcfa3-1111-2222-3333-444455556666" ]
}

@test "session_id is null without a log or without an id in it" {
  _state 0
  run report_emit 04-implement 0 5 0
  [ "$(echo "$output" | jq -r '.session_id | type')" = "null" ]
  printf 'plain text, no ids here\n' > "$WT/.autopilot/logs/04-implement.log"
  run report_emit 04-implement 0 5 0
  [ "$(echo "$output" | jq -r '.session_id | type')" = "null" ]
}

# --- logfile override (aggregate phases) ------------------------------------------

@test "5th arg overrides the derived log for error_tail and session_id" {
  _state 0
  printf '%s\n' \
    '{"type":"system","subtype":"init","session_id":"deadbeef-1111-2222-3333-444455556666","model":"m"}' \
    'fixer exploded here' \
    > "$WT/.autopilot/logs/05c-fixer.log"
  # aggregate phase: no 05-review-cycles.log exists — override points at 05c
  run report_emit 05-review-cycles 1 5 0 "$WT/.autopilot/logs/05c-fixer.log"
  [ "$status" -eq 0 ]
  echo "$output" | jq -r .error_tail | grep -q "fixer exploded here"
  [ "$(echo "$output" | jq -r .session_id)" = "deadbeef-1111-2222-3333-444455556666" ]
}

@test "without a 5th arg the derived <phase>.log is used, as before" {
  _state 0
  printf '%s\n' \
    '{"type":"system","session_id":"cafebabe-1111-2222-3333-444455556666"}' \
    'derived log tail' \
    > "$WT/.autopilot/logs/04-implement.log"
  run report_emit 04-implement 1 5 0
  echo "$output" | jq -r .error_tail | grep -q "derived log tail"
  [ "$(echo "$output" | jq -r .session_id)" = "cafebabe-1111-2222-3333-444455556666" ]
  # and an aggregate phase without an override stays null on both
  run report_emit 05-review-cycles 1 5 0
  [ "$(echo "$output" | jq -r '.error_tail | type')" = "null" ]
  [ "$(echo "$output" | jq -r '.session_id | type')" = "null" ]
}

# --- reports.jsonl append + report_last ------------------------------------------

@test "each call appends exactly one compact line; report_last returns the latest" {
  _state 0
  report_emit 02-research 0 10 0 > /dev/null
  [ "$(wc -l < "$WT/.autopilot/reports.jsonl")" -eq 1 ]
  report_emit 02-research 1 20 0 > /dev/null
  [ "$(wc -l < "$WT/.autopilot/reports.jsonl")" -eq 2 ]
  # every line is standalone valid JSON (compact, one object per line)
  while IFS= read -r line; do
    echo "$line" | jq -e . > /dev/null
  done < "$WT/.autopilot/reports.jsonl"
  run report_last 02-research
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -r .duration_s)" = "20" ]
  [ "$(echo "$output" | jq -r .rc)" = "1" ]
}

@test "report_last: rc 1 and empty stdout for an unknown phase" {
  _state 0
  report_emit 02-research 0 10 0 > /dev/null
  run report_last 99-nope
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

@test "report_last: rc 1 when reports.jsonl does not exist" {
  run report_last 02-research
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

# --- set -e safety ----------------------------------------------------------------

@test "report_emit survives set -euo pipefail with an empty WT and garbage inputs" {
  mkdir -p "$TMP/empty"
  run bash -c "set -euo pipefail
    source '$LIB_DIR/ui.sh'
    source '$LIB_DIR/review.sh'
    source '$LIB_DIR/agent.sh'
    source '$LIB_DIR/reports.sh'
    WT='$TMP/empty'
    report_emit x 1 5 garbage
    echo SURVIVED"
  [ "$status" -eq 0 ]
  [[ "$output" == *SURVIVED* ]]
  echo "$output" | sed '$d' | jq -e . > /dev/null   # everything before SURVIVED is valid JSON
  [ "$(echo "$output" | sed '$d' | jq -r .cost_usd)" = "0" ]
  [ "$(echo "$output" | sed '$d' | jq -r '.error_tail | type')" = "null" ]
}

@test "report_emit survives set -euo pipefail even with WT unset" {
  run bash -c "set -euo pipefail
    source '$LIB_DIR/ui.sh'
    source '$LIB_DIR/review.sh'
    source '$LIB_DIR/agent.sh'
    source '$LIB_DIR/reports.sh'
    unset WT
    cd '$TMP'
    report_emit 05a-reviewer 1 5 garbage
    echo SURVIVED"
  [ "$status" -eq 0 ]
  [[ "$output" == *SURVIVED* ]]
  echo "$output" | sed '$d' | jq -e . > /dev/null
}
