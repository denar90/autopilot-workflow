#!/usr/bin/env bats

load helpers

setup() {
  source "$LIB_DIR/ui.sh"
  source "$LIB_DIR/review.sh"
  TMP="$(mktemp -d)"
}

teardown() {
  rm -rf "$TMP"
}

@test "feedback_restore_if_corrupt leaves valid JSON untouched, returns 0" {
  echo '{"items":[{"id":"c1-r-001"}]}' > "$TMP/fb.json"
  cp "$TMP/fb.json" "$TMP/fb.json.bak"
  run feedback_restore_if_corrupt "$TMP/fb.json" "$TMP/fb.json.bak"
  [ "$status" -eq 0 ]
  run jq -r '.items[0].id' "$TMP/fb.json"
  [ "$output" = "c1-r-001" ]
}

@test "feedback_restore_if_corrupt restores backup on invalid JSON, returns 1" {
  echo '{"items":[{"id":"good"}]}' > "$TMP/fb.json.bak"
  printf '{ this is not valid json' > "$TMP/fb.json"
  run feedback_restore_if_corrupt "$TMP/fb.json" "$TMP/fb.json.bak"
  [ "$status" -eq 1 ]
  run jq -r '.items[0].id' "$TMP/fb.json"
  [ "$output" = "good" ]
}

# --- feedback_open_count: convergence signal for early-exit --------------------

@test "feedback_open_count is 0 for an empty feedback file" {
  echo '{"cycles":[],"items":[]}' > "$TMP/fb.json"
  run feedback_open_count "$TMP/fb.json"
  [ "$output" = "0" ]
}

@test "feedback_open_count counts only items with status open" {
  cat > "$TMP/fb.json" <<'JSON'
{"cycles":[],"items":[
  {"id":"a","status":"open"},
  {"id":"b","status":"fixed"},
  {"id":"c","status":"open"},
  {"id":"d","status":"dropped_by_adversary"},
  {"id":"e","status":"wontfix"}
]}
JSON
  run feedback_open_count "$TMP/fb.json"
  [ "$output" = "2" ]
}

@test "feedback_open_count is 0 when file is missing or malformed" {
  run feedback_open_count "$TMP/nope.json"
  [ "$output" = "0" ]
  printf '{ not json' > "$TMP/bad.json"
  run feedback_open_count "$TMP/bad.json"
  [ "$output" = "0" ]
}

# --- run_review_cycle early-exit ----------------------------------------------
# These drive run_review_cycle with stubbed phases over a minimal git repo, to
# prove the convergence decision (codex stays a finder; the fixer is gated on
# whether the finder pass left any open items).

_setup_review_wt() {
  WT="$TMP/wt"; mkdir -p "$WT/.autopilot"
  ( cd "$WT" && git init -q && git config user.email t@t.t && git config user.name t \
      && echo x > f.txt && git add . && git commit -q -m init \
      && git update-ref refs/remotes/origin/main HEAD )
  echo '{"cycles":[],"items":[]}' > "$WT/.autopilot/feedback.json"
  export WT
  CALLS="$TMP/calls"; : > "$CALLS"; export CALLS
  # Stubs (config.sh / agent.sh are not sourced here):
  default_branch() { echo main; }
  codex_available() { return 1; }   # codex disabled in these tests
}

@test "run_review_cycle converges and skips the fixer when no open findings" {
  _setup_review_wt
  # finders run but add nothing
  run_phase() { printf '%s\n' "$1" >> "$CALLS"; return 0; }
  run run_review_cycle 1
  [ "$status" -eq "$REVIEW_CONVERGED" ] \
    && grep -qx 05a-reviewer "$CALLS" \
    && grep -qx 05b-adversary "$CALLS" \
    && ! grep -qx 05c-fixer "$CALLS"
}

@test "run_review_cycle runs the fixer when the finder pass leaves open items" {
  _setup_review_wt
  # the reviewer finds one open item
  run_phase() {
    printf '%s\n' "$1" >> "$CALLS"
    if [ "$1" = "05a-reviewer" ]; then
      local t; t=$(mktemp)
      jq '.items += [{"id":"c1-r-001","cycle":1,"status":"open","severity":"important"}]' \
        "$WT/.autopilot/feedback.json" > "$t" && mv "$t" "$WT/.autopilot/feedback.json"
    fi
    return 0
  }
  run run_review_cycle 1
  [ "$status" -eq 0 ] && grep -qx 05c-fixer "$CALLS"
}

# --- inline review: mode resolution + escalation --------------------------------

_setup_state_wt() {
  WT="$TMP/wt2"; mkdir -p "$WT/.autopilot"; export WT
}

_state() { printf '%s\n' "$1" > "$WT/.autopilot/state.json"; }

@test "review_mode_choice: pinned env wins over agent choice" {
  _setup_state_wt
  _state '{"review":{"mode":"inline","reason":"x"}}'
  [ "$(AUTOPILOT_REVIEW_MODE=phased review_mode_choice)" = "phased" ]
  _state '{"review":{"mode":"phased","reason":"x"}}'
  [ "$(AUTOPILOT_REVIEW_MODE=inline review_mode_choice)" = "inline" ]
}

@test "review_mode_choice: agent mode reads state.json, defaults to phased" {
  _setup_state_wt
  export AUTOPILOT_REVIEW_MODE=agent
  _state '{"review":{"mode":"inline","reason":"small css change"}}'
  [ "$(review_mode_choice)" = "inline" ]
  _state '{"review":{"mode":"phased","reason":"schema churn"}}'
  [ "$(review_mode_choice)" = "phased" ]
  _state '{}'
  [ "$(review_mode_choice)" = "phased" ]
  _state '{"review":{"mode":"banana"}}'
  [ "$(review_mode_choice)" = "phased" ]
  rm -f "$WT/.autopilot/state.json"
  [ "$(review_mode_choice)" = "phased" ]
}

@test "review_mode_choice: AUTOPILOT_AGENT=codex pins phased even when state/env say inline" {
  _setup_state_wt
  _state '{"review":{"mode":"inline","reason":"small change"}}'
  export AUTOPILOT_AGENT=codex
  # stdout carries only the value (the gate's log line goes to stderr)
  [ "$(AUTOPILOT_REVIEW_MODE=agent  review_mode_choice 2>/dev/null)" = "phased" ]
  [ "$(AUTOPILOT_REVIEW_MODE=inline review_mode_choice 2>/dev/null)" = "phased" ]
}

@test "review_mode_choice: AUTOPILOT_AGENT=claude leaves the inline path available" {
  _setup_state_wt
  _state '{"review":{"mode":"inline","reason":"x"}}'
  export AUTOPILOT_AGENT=claude AUTOPILOT_REVIEW_MODE=agent
  [ "$(review_mode_choice)" = "inline" ]
}

@test "review_escalate_requested reflects state.json .review.escalate" {
  _setup_state_wt
  _state '{"review":{"mode":"inline","escalate":true}}'
  review_escalate_requested
  _state '{"review":{"mode":"inline"}}'
  ! review_escalate_requested
  rm -f "$WT/.autopilot/state.json"
  ! review_escalate_requested
}

@test "review helpers are set -e safe with missing/corrupt state" {
  _setup_state_wt
  run bash -c "set -euo pipefail
    source '$LIB_DIR/ui.sh'; source '$LIB_DIR/review.sh'
    export WT='$WT' AUTOPILOT_REVIEW_MODE=agent
    echo garbage > '$WT/.autopilot/state.json'
    m=\$(review_mode_choice); [ \"\$m\" = phased ]
    review_escalate_requested && exit 1 || true
    echo done"
  [ "$status" -eq 0 ]
  [[ "$output" == *done* ]]
}

@test "run_inline_cycle falls back to phased when no session id is recoverable" {
  _setup_review_wt
  run run_inline_cycle 1
  [ "$status" -eq "$REVIEW_INLINE_FALLBACK" ]
}
