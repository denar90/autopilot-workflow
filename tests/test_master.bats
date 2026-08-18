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

@test "config_load: CMD_MASTER scopes 2h bash timeouts to the master process and caps turns" {
  cd "$TMP"
  source "$LIB_DIR/config.sh"
  config_load
  # env-prefix (master process only — not the launcher, not other profiles)
  [[ "$AUTOPILOT_AGENT_CMD_MASTER" == "env BASH_DEFAULT_TIMEOUT_MS=7200000 BASH_MAX_TIMEOUT_MS=7200000 claude "* ]]
  [[ "$AUTOPILOT_AGENT_CMD_MASTER" == *"--max-turns 100"* ]]
  # the other agent commands stay at normal limits
  [[ "$AUTOPILOT_AGENT_CMD" != *BASH_MAX_TIMEOUT_MS* ]]
  [[ "$AUTOPILOT_AGENT_CMD_REVIEW" != *BASH_MAX_TIMEOUT_MS* ]]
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
  grep -q 'runtime-context --ticket TRA-9' "$TMP/out.md"
  grep -q 'package.json' "$TMP/out.md"
  grep -q 'smallest honest topology' "$TMP/out.md"
  grep -q 'compare it with your hypothesis' "$TMP/out.md"
  grep -q 'runtime-start <name>' "$TMP/out.md"
  grep -q 'runtime-stop --ticket TRA-9' "$TMP/out.md"
  grep -q 'requires no.*AUTOPILOT_APP_CMD' "$TMP/out.md"
  grep -q 'Never wrap an Autopilot verb in `env -i`' "$TMP/out.md"
  grep -q '\.in_flight' "$TMP/out.md"
  grep -q 'SAME handle' "$TMP/out.md"
}

# --- launch path ---------------------------------------------------------------------

# fake_master <rc> [merge] — a stub AUTOPILOT_AGENT_CMD_MASTER: drains stdin
# (the rendered prompt), records the state phase it observed from its cwd
# (run_phase cds to $WT — so this proves the worktree existed BEFORE the master
# started), optionally drives the state to merged (a successful master's net
# effect), and exits <rc>. Prints the stub path.
fake_master() {
  local mark=""
  if [[ "${2:-}" == "merge" ]]; then
    mark="t=\$(mktemp); jq '.phase=\"merged\"' .autopilot/state.json > \"\$t\" && mv \"\$t\" .autopilot/state.json"
  fi
  cat > "$TMP/fake-master" <<EOF
#!/bin/sh
cat > /dev/null
jq -r .phase .autopilot/state.json >> "$TMP/master-observed" 2>/dev/null \
  || echo NO-STATE >> "$TMP/master-observed"
$mark
exit $1
EOF
  chmod +x "$TMP/fake-master"
  printf '%s\n' "$TMP/fake-master"
}

@test "--managed (plan-file): worktree set up first, ONE master session, merged run exits 0" {
  SRC=$(make_src_repo)
  printf '# Plan\n\nDo the thing.\n' > "$TMP/plan-managed.md"
  export AUTOPILOT_WORKTREE_BASE="$TMP/base"
  export AUTOPILOT_AGENT_CMD_MASTER="$(fake_master 0 merge)"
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
  jq -e '.run.mode == "full" and .run.verify == "off" and .run.test_concurrency == 2' \
    "$WT/.autopilot/state.json" >/dev/null
}

@test "--managed: master exits 0 but state short of merged → launcher exits 3 (no false green)" {
  SRC=$(make_src_repo)
  printf '# Plan\n' > "$TMP/plan-managed.md"
  export AUTOPILOT_WORKTREE_BASE="$TMP/base"
  export AUTOPILOT_AGENT_CMD_MASTER="$(fake_master 0)"   # completes, never merges
  run --separate-stderr bash -c "cd '$SRC' && '$BIN' --managed --full '$TMP/plan-managed.md'"
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"without reaching merged"* ]]
  [[ "$stderr" == *reports.jsonl* ]]
  [[ "$stderr" == *plan_approved* ]]                     # names the stuck phase
  [ "$(wc -l < "$TMP/master-observed")" -eq 1 ]          # no auto-retry
}

@test "--managed launcher EXIT stops services provisioned by the master" {
  SRC=$(make_src_repo)
  printf '# Plan\n' > "$TMP/plan-managed.md"
  export AUTOPILOT_WORKTREE_BASE="$TMP/base"
  cat > "$TMP/runtime-master" <<EOF
#!/bin/sh
cat > /dev/null
"$BIN" runtime-start sleeper --command "sleep 60" > "$TMP/runtime-service.json"
t=\$(mktemp)
jq '.phase="merged"' .autopilot/state.json > "\$t" && mv "\$t" .autopilot/state.json
exit 0
EOF
  chmod +x "$TMP/runtime-master"
  export AUTOPILOT_AGENT_CMD_MASTER="$TMP/runtime-master"
  run --separate-stderr bash -c "cd '$SRC' && '$BIN' --managed --full '$TMP/plan-managed.md'"
  [ "$status" -eq 0 ]
  pid=$(jq -r .pid "$TMP/runtime-service.json")
  ! kill -0 "$pid" 2>/dev/null
  WT="$TMP/base/src/plan-managed"
  [ "$(jq -r .status "$WT/.autopilot/runtime/managed-runtime.json")" = "stopped" ]
}

@test "--managed launcher EXIT terminates an orphaned recorded step child" {
  SRC=$(make_src_repo)
  printf '# Plan\n' > "$TMP/plan-managed.md"
  export AUTOPILOT_WORKTREE_BASE="$TMP/base"
  cat > "$TMP/orphan-master" <<EOF
#!/bin/sh
cat > /dev/null
mkdir -p .autopilot/step.lock
sleep 60 >/dev/null 2>&1 &
child=\$!
owner_token=\$(ps -p \$\$ -o lstart= | sed 's/^[[:space:]]*//;s/[[:space:]]*\$//')
child_token=\$(ps -p \$child -o lstart= | sed 's/^[[:space:]]*//;s/[[:space:]]*\$//')
jq -nc --argjson pid \$\$ --arg owner_token "\$owner_token" \
  --argjson child \$child --arg child_token "\$child_token" \
  '{phase:"04-implement",pid:\$pid,start_token:\$owner_token,child_pid:\$child,child_start_token:\$child_token,started_at:"now"}' \
  > .autopilot/step.lock/owner.json
printf '%s\n' \$child > "$TMP/orphan-child.pid"
exit 7
EOF
  chmod +x "$TMP/orphan-master"
  export AUTOPILOT_AGENT_CMD_MASTER="$TMP/orphan-master"

  run --separate-stderr bash -c "cd '$SRC' && '$BIN' --managed --full '$TMP/plan-managed.md'"

  [ "$status" -eq 7 ]
  child=$(cat "$TMP/orphan-child.pid")
  ! kill -0 "$child" 2>/dev/null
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

@test "--managed in interactive mode warns about the checkpoint tty" {
  SRC=$(make_src_repo)
  printf '# Plan\n' > "$TMP/plan-managed.md"
  export AUTOPILOT_WORKTREE_BASE="$TMP/base"
  export AUTOPILOT_AGENT_CMD_MASTER="$(fake_master 0 merge)"
  run --separate-stderr bash -c "cd '$SRC' && '$BIN' --managed '$TMP/plan-managed.md'"
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"live tty"* ]]
}

# --- checkpoint tty guard --------------------------------------------------------------

@test "_ask fails fast (rc 1) when no usable tty is attached" {
  source "$LIB_DIR/ui.sh"
  source "$LIB_DIR/checkpoint.sh"
  # _AUTOPILOT_TTY is the test seam: point it at a device that cannot be opened,
  # exactly like /dev/tty in a headless (no controlling terminal) run.
  export _AUTOPILOT_TTY="$TMP/no-such-tty"
  run _ask "Proceed?"
  [ "$status" -eq 1 ]
  [[ "$output" == *tty* ]]
}

# --- review-decision persistence (cross-process) ---------------------------------------
# In managed mode `step 07-checkpoint` and `step 06-merged` are separate
# processes: the _AUTOPILOT_REVIEW_DECISION export dies with the checkpoint's
# shell, so the decision must round-trip through state.json .review_decision.

# seed_run — a minimal run dir; prints nothing (sets WT).
seed_run() {
  WT="$TMP/wtree"
  mkdir -p "$WT/.autopilot"
  printf '{"ticket":"TRA-9","branch":"feature/tra-9","phase":"review_approved","total_cost_usd":0}\n' \
    > "$WT/.autopilot/state.json"
  printf '{"items":[]}\n' > "$WT/.autopilot/feedback.json"
  export WT
}

@test "checkpoint_review (full) persists the decision; phase06 resolves it in a SEPARATE process" {
  seed_run
  srcs="source '$LIB_DIR/ui.sh'; source '$LIB_DIR/config.sh'; source '$LIB_DIR/phases.sh'; source '$LIB_DIR/state.sh'; source '$LIB_DIR/checkpoint.sh'; source '$LIB_DIR/phase06.sh'"
  # process 1: the checkpoint, as `autopilot step 07-checkpoint` runs it
  run bash -c "set -euo pipefail; $srcs
    export WT='$WT' AUTOPILOT_MODE=full AUTOPILOT_DEFAULT_ACTION=pr
    checkpoint_review feature/tra-9 3"
  [ "$status" -eq 0 ]
  [ "$(jq -r .review_decision "$WT/.autopilot/state.json")" = "pr" ]
  # process 2: phase06's action resolution, as `autopilot step 06-merged` runs it
  run bash -c "set -euo pipefail; $srcs
    export WT='$WT'; unset _AUTOPILOT_REVIEW_DECISION
    phase06_action"
  [ "$status" -eq 0 ]
  [ "$output" = "pr" ]
}

@test "phase06_action precedence: in-process env wins; persisted next; hold when neither" {
  seed_run
  source "$LIB_DIR/ui.sh"
  source "$LIB_DIR/phases.sh"
  source "$LIB_DIR/state.sh"
  source "$LIB_DIR/phase06.sh"
  # neither env nor persisted → hold
  unset _AUTOPILOT_REVIEW_DECISION
  [ "$(phase06_action)" = "hold" ]
  # persisted only → persisted
  state_set review_decision pr
  [ "$(phase06_action)" = "pr" ]
  # env set in-process (classic loop) → env wins over persisted
  _AUTOPILOT_REVIEW_DECISION=merge
  [ "$(phase06_action)" = "merge" ]
}

@test "metrics final_action falls back to the persisted review_decision (managed launcher)" {
  seed_run
  source "$LIB_DIR/ui.sh"
  source "$LIB_DIR/phases.sh"
  source "$LIB_DIR/state.sh"
  source "$LIB_DIR/metrics.sh"
  state_set review_decision pr
  unset _AUTOPILOT_REVIEW_DECISION
  run metrics_build_record "$WT"
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -r .final_action)" = "pr" ]
  # classic in-process env var still wins
  export _AUTOPILOT_REVIEW_DECISION=merge
  run metrics_build_record "$WT"
  [ "$(echo "$output" | jq -r .final_action)" = "merge" ]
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
