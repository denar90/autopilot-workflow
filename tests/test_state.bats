#!/usr/bin/env bats

load helpers

setup() {
  source "$LIB_DIR/ui.sh"
  source "$LIB_DIR/config.sh"
  source "$LIB_DIR/phases.sh"
  source "$LIB_DIR/state.sh"
  TMP="$(mktemp -d)"
  export WT="$TMP"
  mkdir -p "$WT/.autopilot"
  cp "$LIB_DIR/../templates/state.json" "$WT/.autopilot/state.json"
}

# make_run <project> <dirname> — create a fake existing run worktree (a dir
# carrying .autopilot/state.json) under the test's worktree base.
make_run() {
  mkdir -p "$AUTOPILOT_WORKTREE_BASE/$1/$2/.autopilot"
  printf '{"phase":"implement_done"}\n' \
    > "$AUTOPILOT_WORKTREE_BASE/$1/$2/.autopilot/state.json"
}

teardown() {
  rm -rf "$TMP"
}

@test "state_phase returns 'none' from fresh template" {
  run state_phase
  [ "$status" -eq 0 ]
  [ "$output" = "none" ]
}

@test "mark_phase updates state.json" {
  mark_phase worktree_done
  run state_phase
  [ "$output" = "worktree_done" ]
}

@test "mark_phase updates updated_at" {
  mark_phase worktree_done
  ts=$(jq -r .updated_at "$WT/.autopilot/state.json")
  [ "$ts" != "null" ]
  [ -n "$ts" ]
}

@test "mark_phase rejects unknown phase" {
  run mark_phase gibberish
  [ "$status" -ne 0 ]
}

@test "need returns success when current phase is behind target" {
  run need worktree_done
  [ "$status" -eq 0 ]
}

@test "need returns failure when current phase has reached target" {
  mark_phase worktree_done
  run need worktree_done
  [ "$status" -ne 0 ]
}

@test "state_set updates a top-level field" {
  state_set ticket "TRA-550"
  val=$(jq -r .ticket "$WT/.autopilot/state.json")
  [ "$val" = "TRA-550" ]
}

@test "managed invocation settings persist and restore from run state" {
  export AUTOPILOT_MODE=full AUTOPILOT_VERIFY=light
  export AUTOPILOT_DEFAULT_ACTION=preview AUTOPILOT_TEST_CONCURRENCY=3
  state_run_settings_persist
  jq -e '.run == {mode:"full",verify:"light",default_action:"preview",test_concurrency:3}' \
    "$WT/.autopilot/state.json" >/dev/null

  export AUTOPILOT_MODE=interactive AUTOPILOT_VERIFY=off
  export AUTOPILOT_DEFAULT_ACTION=hold AUTOPILOT_TEST_CONCURRENCY=1
  state_run_settings_restore
  [ "$AUTOPILOT_MODE" = "full" ]
  [ "$AUTOPILOT_VERIFY" = "light" ]
  [ "$AUTOPILOT_DEFAULT_ACTION" = "preview" ]
  [ "$AUTOPILOT_TEST_CONCURRENCY" = "3" ]
}

@test "factory identity and project brief persist across managed child verbs" {
  export AUTOPILOT_MODE=full AUTOPILOT_VERIFY=light
  export AUTOPILOT_DEFAULT_ACTION=pr AUTOPILOT_TEST_CONCURRENCY=1
  export AUTOPILOT_FACTORY_MODE=1 AUTOPILOT_FACTORY_ID=project-1
  export AUTOPILOT_FACTORY_PROJECT_BRIEF=/tmp/factory/project-brief.md
  state_run_settings_persist
  jq -e '.run.factory_mode == "1" and .run.factory_id == "project-1"
         and .run.factory_project_brief == "/tmp/factory/project-brief.md"' \
    "$WT/.autopilot/state.json" >/dev/null

  unset AUTOPILOT_FACTORY_MODE AUTOPILOT_FACTORY_ID AUTOPILOT_FACTORY_PROJECT_BRIEF
  state_run_settings_restore
  [ "$AUTOPILOT_FACTORY_MODE" = 1 ]
  [ "$AUTOPILOT_FACTORY_ID" = project-1 ]
  [ "$AUTOPILOT_FACTORY_PROJECT_BRIEF" = /tmp/factory/project-brief.md ]
}

@test "state_total_cost starts at 0" {
  run state_total_cost
  [ "$output" = "0" ]
}

@test "state_add_cost accumulates total_cost_usd from result events" {
  local logf="$WT/phase.log"
  printf '%s\n' '{"type":"assistant","message":{"content":[{"type":"text","text":"hi"}]}}' > "$logf"
  printf '%s\n' '{"type":"result","total_cost_usd":0.5,"duration_ms":100}' >> "$logf"
  state_add_cost "$logf"
  run state_total_cost
  [ "$output" = "0.5" ]
}

@test "state_add_cost is additive across multiple phases" {
  local a="$WT/a.log" b="$WT/b.log"
  printf '%s\n' '{"type":"result","total_cost_usd":0.25}' > "$a"
  printf '%s\n' '{"type":"result","total_cost_usd":1.5}' > "$b"
  state_add_cost "$a"
  state_add_cost "$b"
  run state_total_cost
  [ "$output" = "1.75" ]
}

@test "state_add_cost is a no-op when log has no result event" {
  local logf="$WT/noresult.log"
  printf '%s\n' '{"type":"assistant","message":{"content":[]}}' > "$logf"
  state_add_cost "$logf"
  run state_total_cost
  [ "$output" = "0" ]
}

@test "state_add_cost is a no-op when log file does not exist" {
  state_add_cost "$WT/does-not-exist.log"
  run state_total_cost
  [ "$output" = "0" ]
}

@test "state_add_cost picks the last result event when there are multiple" {
  local logf="$WT/multi.log"
  printf '%s\n' '{"type":"result","total_cost_usd":0.1}' > "$logf"
  printf '%s\n' '{"type":"result","total_cost_usd":0.9}' >> "$logf"
  state_add_cost "$logf"
  run state_total_cost
  [ "$output" = "0.9" ]
}

# --- state_add_cost: codex logs (tokens → dollars via AUTOPILOT_CODEX_PRICE_*) --

@test "state_add_cost prices a codex turn.completed log via AUTOPILOT_CODEX_PRICE_*" {
  local logf="$WT/codex.log"
  printf '%s\n' '{"type":"thread.started","thread_id":"019faf39-abc"}' > "$logf"
  printf '%s\n' '{"type":"item.completed","item":{"type":"agent_message","text":"done"}}' >> "$logf"
  printf '%s\n' '{"type":"turn.completed","usage":{"input_tokens":2000000,"cached_input_tokens":100,"output_tokens":1000000,"reasoning_output_tokens":0}}' >> "$logf"
  AUTOPILOT_CODEX_PRICE_IN=2.5 AUTOPILOT_CODEX_PRICE_OUT=10 state_add_cost "$logf"
  run state_total_cost
  # 2M in × $2.5/M + 1M out × $10/M = $15
  [ "$output" = "15" ]
}

@test "state_add_cost sums usage across multiple turn.completed events" {
  local logf="$WT/codex-multi.log"
  printf '%s\n' '{"type":"turn.completed","usage":{"input_tokens":1000000,"output_tokens":500000}}' > "$logf"
  printf '%s\n' '{"type":"turn.completed","usage":{"input_tokens":1000000,"output_tokens":500000}}' >> "$logf"
  AUTOPILOT_CODEX_PRICE_IN=1 AUTOPILOT_CODEX_PRICE_OUT=4 state_add_cost "$logf"
  run state_total_cost
  # (2M × $1 + 1M × $4) / M = $6
  [ "$output" = "6" ]
}

@test "state_add_cost adds nothing for a codex log when prices are unset (default)" {
  local logf="$WT/codex-noprices.log"
  printf '%s\n' '{"type":"turn.completed","usage":{"input_tokens":9999999,"output_tokens":9999999}}' > "$logf"
  ( unset AUTOPILOT_CODEX_PRICE_IN AUTOPILOT_CODEX_PRICE_OUT; state_add_cost "$logf" )
  run state_total_cost
  [ "$output" = "0" ]
}

@test "state_add_cost prefers the claude result event over codex token pricing" {
  local logf="$WT/mixed.log"
  printf '%s\n' '{"type":"result","total_cost_usd":0.5}' > "$logf"
  printf '%s\n' '{"type":"turn.completed","usage":{"input_tokens":1000000,"output_tokens":1000000}}' >> "$logf"
  AUTOPILOT_CODEX_PRICE_IN=100 AUTOPILOT_CODEX_PRICE_OUT=100 state_add_cost "$logf"
  run state_total_cost
  [ "$output" = "0.5" ]
}

@test "state_add_cost is a no-op on a garbage log even with prices set" {
  local logf="$WT/garbage.log"
  printf '%s\n' 'not json at all' '{"type":"item.completed"}' > "$logf"
  AUTOPILOT_CODEX_PRICE_IN=1 AUTOPILOT_CODEX_PRICE_OUT=1 state_add_cost "$logf"
  run state_total_cost
  [ "$output" = "0" ]
}

@test "state_add_cost is set -e safe on codex logs with garbage prices" {
  local logf="$WT/codex-badprice.log"
  printf '%s\n' '{"type":"turn.completed","usage":{"input_tokens":10,"output_tokens":10}}' > "$logf"
  run bash -c "set -euo pipefail
    source '$LIB_DIR/ui.sh'; source '$LIB_DIR/config.sh'
    source '$LIB_DIR/phases.sh'; source '$LIB_DIR/state.sh'
    export WT='$WT' AUTOPILOT_CODEX_PRICE_IN=cheap AUTOPILOT_CODEX_PRICE_OUT=1
    state_add_cost '$logf'
    echo survived"
  [ "$status" -eq 0 ]
  [[ "$output" == *survived* ]]
  run state_total_cost
  [ "$output" = "0" ]
}

@test "state_write_last_wt creates the marker file" {
  export XDG_STATE_HOME="$TMP/xdg-state"
  state_write_last_wt "/some/worktree/path"
  marker="$XDG_STATE_HOME/autopilot/last-wt"
  [ -f "$marker" ]
  [ "$(cat "$marker")" = "/some/worktree/path" ]
}

@test "state_write_last_wt creates parent directory if missing" {
  export XDG_STATE_HOME="$TMP/deeply/nested/missing"
  [ ! -d "$XDG_STATE_HOME" ]
  state_write_last_wt "/wt"
  [ -d "$XDG_STATE_HOME/autopilot" ]
  [ -f "$XDG_STATE_HOME/autopilot/last-wt" ]
}

@test "state_write_last_wt overwrites previous value" {
  export XDG_STATE_HOME="$TMP/xdg-state"
  state_write_last_wt "/first"
  state_write_last_wt "/second"
  marker="$XDG_STATE_HOME/autopilot/last-wt"
  [ "$(cat "$marker")" = "/second" ]
}

@test "state_read_last_wt returns the most recent write" {
  export XDG_STATE_HOME="$TMP/xdg-state"
  state_write_last_wt "/wt/tra-123"
  run state_read_last_wt
  [ "$status" -eq 0 ]
  [ "$output" = "/wt/tra-123" ]
}

@test "state_read_last_wt returns empty when no marker exists" {
  export XDG_STATE_HOME="$TMP/never-written"
  run state_read_last_wt
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "state_write_last_wt round-trips through state_read_last_wt" {
  export XDG_STATE_HOME="$TMP/xdg-state"
  state_write_last_wt "/some/path with spaces/wt"
  run state_read_last_wt
  [ "$output" = "/some/path with spaces/wt" ]
}

@test "state_write_last_wt defaults to ~/.local/state when XDG_STATE_HOME unset" {
  unset XDG_STATE_HOME
  HOME="$TMP/fakehome"
  mkdir -p "$HOME"
  state_write_last_wt "/wt"
  [ -f "$HOME/.local/state/autopilot/last-wt" ]
  [ "$(cat "$HOME/.local/state/autopilot/last-wt")" = "/wt" ]
}

# --- resolve_wt -------------------------------------------------------------

@test "resolve_wt: exact dir match (Linear-mode dir = lowercased ticket)" {
  export AUTOPILOT_WORKTREE_BASE="$TMP/wt"
  make_run proj tra-1431
  run resolve_wt tra-1431 proj
  [ "$status" -eq 0 ]
  [ "$output" = "$TMP/wt/proj/tra-1431" ]
}

@test "resolve_wt: case-insensitive — TRA-1431 finds tra-1431" {
  export AUTOPILOT_WORKTREE_BASE="$TMP/wt"
  make_run proj tra-1431
  run resolve_wt TRA-1431 proj
  [ "$status" -eq 0 ]
  [ "$output" = "$TMP/wt/proj/tra-1431" ]
}

@test "resolve_wt: unique prefix match (plan-mode slug dir)" {
  export AUTOPILOT_WORKTREE_BASE="$TMP/wt"
  make_run proj tra-1431-add-widget
  run resolve_wt TRA-1431 proj
  [ "$status" -eq 0 ]
  [ "$output" = "$TMP/wt/proj/tra-1431-add-widget" ]
}

@test "resolve_wt: ambiguous prefix returns 1 and lists candidates on stderr" {
  export AUTOPILOT_WORKTREE_BASE="$TMP/wt"
  make_run proj tra-1431-add-widget
  make_run proj tra-1431-fix-widget
  run resolve_wt tra-1431 proj
  [ "$status" -eq 1 ]
  [[ "$output" == *ambiguous* ]]
  # Candidates are indented ('  - /path') so no error-path line is a bare
  # path a 2>&1-capturing caller could mistake for the answer.
  [[ "$output" == *"  - $TMP/wt/proj/tra-1431-add-widget"* ]]
  [[ "$output" == *"  - $TMP/wt/proj/tra-1431-fix-widget"* ]]
  while IFS= read -r line; do
    [[ "$line" == /* ]] && return 1
  done <<< "$output"
  true
}

@test "resolve_wt: missing run returns 1 with an error" {
  export AUTOPILOT_WORKTREE_BASE="$TMP/wt"
  mkdir -p "$AUTOPILOT_WORKTREE_BASE/proj"
  run resolve_wt tra-9999 proj
  [ "$status" -eq 1 ]
  [[ "$output" == *tra-9999* ]]
}

@test "resolve_wt: dir without .autopilot/state.json is not a run" {
  export AUTOPILOT_WORKTREE_BASE="$TMP/wt"
  mkdir -p "$AUTOPILOT_WORKTREE_BASE/proj/tra-1431"
  run resolve_wt tra-1431 proj
  [ "$status" -eq 1 ]
}

@test "resolve_wt: prefix candidates without state.json are ignored (no false ambiguity)" {
  export AUTOPILOT_WORKTREE_BASE="$TMP/wt"
  make_run proj tra-1431-add-widget
  mkdir -p "$AUTOPILOT_WORKTREE_BASE/proj/tra-1431-stale-dir"
  run resolve_wt tra-1431 proj
  [ "$status" -eq 0 ]
  [ "$output" = "$TMP/wt/proj/tra-1431-add-widget" ]
}

@test "resolve_wt: does not match an unrelated longer ticket (tra-143 vs tra-1431)" {
  export AUTOPILOT_WORKTREE_BASE="$TMP/wt"
  make_run proj tra-1431
  run resolve_wt tra-143 proj
  [ "$status" -eq 1 ]
}

@test "resolve_wt: honors preset \$PROJECT when no second arg" {
  export AUTOPILOT_WORKTREE_BASE="$TMP/wt"
  make_run presetproj tra-77
  PROJECT=presetproj run resolve_wt tra-77
  [ "$status" -eq 0 ]
  [ "$output" = "$TMP/wt/presetproj/tra-77" ]
}

@test "resolve_wt: explicit project arg overrides preset \$PROJECT" {
  export AUTOPILOT_WORKTREE_BASE="$TMP/wt"
  make_run argproj tra-77
  make_run envproj tra-77
  PROJECT=envproj run resolve_wt tra-77 argproj
  [ "$status" -eq 0 ]
  [ "$output" = "$TMP/wt/argproj/tra-77" ]
}

@test "resolve_wt: stdout carries only the path (errors go to stderr)" {
  export AUTOPILOT_WORKTREE_BASE="$TMP/wt"
  make_run proj tra-1431-add-widget
  out=$(resolve_wt TRA-1431 proj)
  [ "$out" = "$TMP/wt/proj/tra-1431-add-widget" ]
  err_out=$(resolve_wt tra-9999 proj 2>/dev/null) || true
  [ -z "$err_out" ]
}

@test "resolve_wt: set -e safe as a condition and in assignment position" {
  export AUTOPILOT_WORKTREE_BASE="$TMP/wt"
  make_run proj tra-1431
  run bash -c "
    set -e
    source '$LIB_DIR/ui.sh'
    source '$LIB_DIR/config.sh'
    source '$LIB_DIR/phases.sh'
    source '$LIB_DIR/state.sh'
    export AUTOPILOT_WORKTREE_BASE='$TMP/wt'
    if resolve_wt tra-9999 proj 2>/dev/null; then exit 2; fi
    wt=\$(resolve_wt tra-1431 proj)
    [ \"\$wt\" = '$TMP/wt/proj/tra-1431' ]
    echo survived
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *survived* ]]
}

@test "resolve_wt: empty argument returns 1" {
  export AUTOPILOT_WORKTREE_BASE="$TMP/wt"
  run resolve_wt "" proj
  [ "$status" -eq 1 ]
}

@test "resolve_wt: rejects glob metacharacters in the argument" {
  export AUTOPILOT_WORKTREE_BASE="$TMP/wt"
  make_run proj tra-1431
  run resolve_wt 'tra-1*' proj
  [ "$status" -eq 1 ]
  [[ "$output" == *invalid* ]]
}

@test "resolve_wt: returns 1 when AUTOPILOT_WORKTREE_BASE is unset" {
  unset AUTOPILOT_WORKTREE_BASE
  run resolve_wt tra-1431 proj
  [ "$status" -eq 1 ]
  [[ "$output" == *AUTOPILOT_WORKTREE_BASE* ]]
}
