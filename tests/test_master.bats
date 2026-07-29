#!/usr/bin/env bats
# --managed launch path (bin/autopilot) + master profile config. Launch-path
# only by design: the master PROMPT's behavior is dogfooded (plan Task 7), so
# here we cover config derivation, agent_cmd_for wiring, flag parsing/gating,
# worktree-before-master ordering, rc propagation, and a clean prompt render.
#
# Seam note: bin/autopilot is a script that executes on source, so the launch
# tests drive the REAL binary in plan-file mode (no Linear/network) with
# AUTOPILOT_AGENT_CMD_MASTER pointing at a stub script — the smallest honest
# seam (the same env override a user would set), no sourcing/stubbing tricks.

bats_require_minimum_version 1.5.0

load helpers

setup() {
  TMP="$(mktemp -d)"
  BIN="$LIB_DIR/../bin/autopilot"
  unset AUTOPILOT_MASTER_MODEL AUTOPILOT_AGENT_CMD_MASTER AUTOPILOT_MODEL_REVIEW
  export AUTOPILOT_METRICS=off
  export XDG_STATE_HOME="$TMP/xdg"     # sandbox the last-wt marker + metrics dir
}

teardown() {
  rm -rf "$TMP"
}

# --- config ------------------------------------------------------------------------

@test "config_load: AUTOPILOT_MASTER_MODEL defaults to AUTOPILOT_MODEL_REVIEW" {
  cd "$TMP"
  source "$LIB_DIR/config.sh"
  export AUTOPILOT_MODEL_REVIEW="claude-haiku-4-5"
  config_load
  [ "$AUTOPILOT_MASTER_MODEL" = "claude-haiku-4-5" ]
  [[ "$AUTOPILOT_AGENT_CMD_MASTER" == *"--model claude-haiku-4-5"* ]]
}

@test "config_load: AUTOPILOT_MODEL_REVIEW from .autopilotrc reaches the master cmd (derived after rc source)" {
  cd "$TMP"
  git init -q .
  echo 'AUTOPILOT_MODEL_REVIEW="model-from-rc"' > .autopilotrc
  source "$LIB_DIR/config.sh"
  config_load
  [ "$AUTOPILOT_MASTER_MODEL" = "model-from-rc" ]
  [[ "$AUTOPILOT_AGENT_CMD_MASTER" == *"--model model-from-rc"* ]]
}

@test "config_load: caller-set AUTOPILOT_MASTER_MODEL overrides the review-tier default" {
  cd "$TMP"
  source "$LIB_DIR/config.sh"
  export AUTOPILOT_MODEL_REVIEW="claude-haiku-4-5"
  export AUTOPILOT_MASTER_MODEL="claude-opus-4-8"
  config_load
  [ "$AUTOPILOT_MASTER_MODEL" = "claude-opus-4-8" ]
  [[ "$AUTOPILOT_AGENT_CMD_MASTER" == *"--model claude-opus-4-8"* ]]
}

@test "agent_cmd_for master returns AUTOPILOT_AGENT_CMD_MASTER" {
  source "$LIB_DIR/ui.sh"
  source "$LIB_DIR/agent.sh"
  AUTOPILOT_AGENT_CMD_MASTER="master-cmd --flag"
  [ "$(agent_cmd_for master)" = "master-cmd --flag" ]
}

# --- prompt render -------------------------------------------------------------------

@test "prompts/00-master.md renders through render_prompt with no leftover {{…}}" {
  source "$LIB_DIR/ui.sh"
  source "$LIB_DIR/agent.sh"
  export TICKET="TRA-9" WT="$TMP/wtree" SOURCE_REPO="$TMP/src" \
         AUTOPILOT_MODE="full" AUTOPILOT_VERIFY="light"
  render_prompt "$LIB_DIR/../prompts/00-master.md" "$TMP/out.md"
  ! grep -q '{{' "$TMP/out.md"
  grep -q 'TRA-9' "$TMP/out.md"
  grep -q "$TMP/wtree" "$TMP/out.md"
  grep -q "$TMP/src" "$TMP/out.md"
}

# --- launch path ---------------------------------------------------------------------

# fake_master <rc> — a stub AUTOPILOT_AGENT_CMD_MASTER: drains stdin (the
# rendered prompt), records the state phase it observed from its cwd (run_phase
# cds to $WT — so this proves the worktree existed BEFORE the master started),
# and exits <rc>. Prints the stub path.
fake_master() {
  cat > "$TMP/fake-master" <<EOF
#!/bin/sh
cat > /dev/null
jq -r .phase .autopilot/state.json >> "$TMP/master-observed" 2>/dev/null \
  || echo NO-STATE >> "$TMP/master-observed"
exit $1
EOF
  chmod +x "$TMP/fake-master"
  printf '%s\n' "$TMP/fake-master"
}

@test "--managed (plan-file): worktree set up first, ONE master session, exit 0" {
  SRC=$(make_src_repo)
  printf '# Plan\n\nDo the thing.\n' > "$TMP/plan-managed.md"
  export AUTOPILOT_WORKTREE_BASE="$TMP/base"
  export AUTOPILOT_AGENT_CMD_MASTER="$(fake_master 0)"
  run --separate-stderr bash -c "cd '$SRC' && '$BIN' --managed --full '$TMP/plan-managed.md'"
  [ "$status" -eq 0 ]
  WT="$TMP/base/src/plan-managed"
  # step_plan_setup ran before the master: the stub saw the seeded state.
  [ "$(cat "$TMP/master-observed")" = "plan_approved" ]
  [ "$(wc -l < "$TMP/master-observed")" -eq 1 ]        # exactly one session
  # run_phase plumbing was used: rendered prompt (clean) + master log exist.
  [ -f "$WT/.autopilot/logs/00-master.log" ]
  ! grep -q '{{' "$WT/.autopilot/prompts/00-master.md"
  grep -q 'plan-managed' "$WT/.autopilot/prompts/00-master.md"
}

@test "--managed: nonzero master rc propagates, launcher points at reports.jsonl, no auto-retry" {
  SRC=$(make_src_repo)
  printf '# Plan\n' > "$TMP/plan-managed.md"
  export AUTOPILOT_WORKTREE_BASE="$TMP/base"
  export AUTOPILOT_AGENT_CMD_MASTER="$(fake_master 7)"
  run --separate-stderr bash -c "cd '$SRC' && '$BIN' --managed --full '$TMP/plan-managed.md'"
  [ "$status" -eq 7 ]
  [[ "$stderr" == *reports.jsonl* ]]
  [ "$(wc -l < "$TMP/master-observed")" -eq 1 ]        # exactly one attempt
}

# --- flag gating ---------------------------------------------------------------------

@test "--managed without an input argument is a usage error (rc 2)" {
  SRC=$(make_src_repo)
  run bash -c "cd '$SRC' && '$BIN' --managed"
  [ "$status" -eq 2 ]
  [[ "$output" == *Usage* ]]
}

@test "verbs reject --managed (verb dispatch precedes the flag loop)" {
  SRC=$(make_src_repo)
  run bash -c "cd '$SRC' && '$BIN' next --managed --ticket tra-9"
  [ "$status" -eq 2 ]
  [[ "$output" == *"--managed"* ]]
}
