#!/usr/bin/env bats

load helpers

setup() {
  TMP="$(mktemp -d)"
  export WT="$TMP/wt"
  mkdir -p "$WT/.autopilot"
  source "$LIB_DIR/ui.sh"
  source "$LIB_DIR/codex.sh"
}

teardown() {
  rm -rf "$TMP"
}

@test "balanced matrix keeps Sol for groundwork and Luna for the master" {
  export AUTOPILOT_AGENT=codex AUTOPILOT_CODEX_PRESET=balanced

  research="$(codex_phase_settings 02-research)"
  implement="$(codex_phase_settings 04-implement)"
  master="$(codex_phase_settings 00-master)"

  [[ "$research" == 'gpt-5.6-sol|high|true|gpt-5.6-terra|medium|2' ]]
  [[ "$implement" == 'gpt-6-astra|high|false|||0' ]]
  [[ "$master" == 'gpt-5.6-luna|medium|false|||0' ]]
}

@test "deep tier covers the context-accumulating phases and nothing else" {
  export AUTOPILOT_AGENT=codex AUTOPILOT_CODEX_PRESET=balanced

  for phase in 03-plan 04-implement 05c-fixer; do
    [[ "$(codex_phase_settings "$phase")" == 'gpt-6-astra|high|false|||0' ]]
  done
  # Bounded input: the premium tier is poor value here.
  for phase in 05a-reviewer 05i-inline-review 08-merge-resolve; do
    [[ "$(codex_phase_settings "$phase")" == 'gpt-5.6-sol|high|false|||0' ]]
  done
}

@test "deep tier is opt-out by pointing it back at sol" {
  export AUTOPILOT_AGENT=codex AUTOPILOT_CODEX_PRESET=balanced
  export AUTOPILOT_CODEX_DEEP_MODEL=gpt-5.6-sol

  [[ "$(codex_phase_settings 04-implement)" == 'gpt-5.6-sol|high|false|||0' ]]
  codex_run_config_ensure
  jq -e '.phases["04-implement"].model == "gpt-5.6-sol"' \
    "$WT/.autopilot/run-config.json" >/dev/null
}

@test "balanced matrix routes bounded review and verification to Terra" {
  export AUTOPILOT_AGENT=codex AUTOPILOT_CODEX_PRESET=balanced

  [[ "$(codex_phase_settings 05a-reviewer)" == 'gpt-5.6-sol|high|false|||0' ]]
  [[ "$(codex_phase_settings 05b-adversary)" == 'gpt-5.6-terra|high|false|||0' ]]
  [[ "$(codex_phase_settings 07a-test-plan)" == 'gpt-5.6-terra|medium|false|||0' ]]
  [[ "$(codex_phase_settings 09-browser-verify)" == 'gpt-5.6-terra|high|false|||0' ]]
}

@test "factory workers trade nested research fanout for ticket-level parallelism" {
  export AUTOPILOT_AGENT=codex AUTOPILOT_CODEX_PRESET=balanced
  export AUTOPILOT_FACTORY_ID=project-1 AUTOPILOT_FACTORY_RESEARCH_SUBAGENTS=1

  [[ "$(codex_phase_settings 02-research)" == 'gpt-5.6-sol|high|true|gpt-5.6-terra|medium|1' ]]
  codex_run_config_ensure
  jq -e '.factory == {enabled:true,project_id:"project-1"}' \
    "$WT/.autopilot/run-config.json" >/dev/null
  jq -e '.phases["02-research"].max_subagents == 1' \
    "$WT/.autopilot/run-config.json" >/dev/null
}

@test "run config freezes the matrix and records MCP as enabled without secrets" {
  export AUTOPILOT_AGENT=codex AUTOPILOT_CODEX_PRESET=balanced
  export AUTOPILOT_CODEX_SOL_MODEL=gpt-5.6-sol
  codex_run_config_ensure
  f="$WT/.autopilot/run-config.json"

  jq -e '.agent == "codex" and .preset == "balanced"' "$f" >/dev/null
  jq -e '.mcp.enabled == true' "$f" >/dev/null
  jq -e '.phases["02-research"].subagent_model == "gpt-5.6-terra"' "$f" >/dev/null
  ! grep -Eqi 'token|secret|api[_-]?key|agent_cmd' "$f"

  jq -e '.phases["04-implement"].model == "gpt-6-astra"' "$f" >/dev/null

  export AUTOPILOT_CODEX_SOL_MODEL=changed-after-start
  export AUTOPILOT_CODEX_DEEP_MODEL=changed-after-start
  [[ "$(codex_phase_settings 04-implement)" == 'gpt-6-astra|high|false|||0' ]]
  [[ "$(codex_phase_settings 05a-reviewer)" == 'gpt-5.6-sol|high|false|||0' ]]
}

@test "Codex executor pins model effort and research fanout while preserving user config" {
  cat > "$TMP/fake-codex" <<'EOF'
#!/bin/sh
printf '%s\n' "$@" > "$CAPTURE"
cat >/dev/null
EOF
  chmod +x "$TMP/fake-codex"
  export CAPTURE="$TMP/args"
  export AUTOPILOT_AGENT=codex AUTOPILOT_CODEX_PRESET=balanced
  export AUTOPILOT_CODEX_BIN="$TMP/fake-codex"

  printf 'prompt\n' | codex_phase_exec 02-research

  grep -Fx -- '--model' "$CAPTURE"
  grep -Fx -- 'gpt-5.6-sol' "$CAPTURE"
  grep -Fx -- 'model_reasoning_effort=high' "$CAPTURE"
  grep -Fx -- 'agents.default_subagent_model=gpt-5.6-terra' "$CAPTURE"
  grep -Fx -- 'agents.max_concurrent_threads_per_session=2' "$CAPTURE"
  ! grep -F -- '--ignore-user-config' "$CAPTURE"
  ! grep -F -- 'mcp_servers.' "$CAPTURE"
}

@test "non-research Codex phases disable subagent fanout" {
  cat > "$TMP/fake-codex" <<'EOF'
#!/bin/sh
printf '%s\n' "$@" > "$CAPTURE"
cat >/dev/null
EOF
  chmod +x "$TMP/fake-codex"
  export CAPTURE="$TMP/args"
  export AUTOPILOT_AGENT=codex AUTOPILOT_CODEX_PRESET=balanced
  export AUTOPILOT_CODEX_BIN="$TMP/fake-codex"

  printf 'prompt\n' | codex_phase_exec 04-implement

  grep -Fx -- 'agents.enabled=false' "$CAPTURE"
  ! grep -F -- 'agents.default_subagent_model=' "$CAPTURE"
}

@test "Codex phase subprocess inherits the laptop validation ceiling" {
  cat > "$TMP/fake-codex" <<'EOF'
#!/bin/sh
printf '%s|%s|%s\n' "$TURBO_CONCURRENCY" "$VITEST_MAX_THREADS" "$TEST_CHANGED_WORKERS" > "$CAPTURE"
cat >/dev/null
EOF
  chmod +x "$TMP/fake-codex"
  export CAPTURE="$TMP/resources"
  export AUTOPILOT_AGENT=codex AUTOPILOT_CODEX_PRESET=balanced
  export AUTOPILOT_CODEX_BIN="$TMP/fake-codex" AUTOPILOT_TEST_CONCURRENCY=2
  unset TURBO_CONCURRENCY VITEST_MAX_THREADS TEST_CHANGED_WORKERS

  printf 'prompt\n' | codex_phase_exec 05c-fixer

  [ "$(cat "$CAPTURE")" = "2|2|2" ]
}

@test "run_phase uses the Codex matrix, persists it, and adds the master wait policy" {
  export AUTOPILOT_ROOT="$TMP/root"
  mkdir -p "$AUTOPILOT_ROOT/prompts"
  cp "$LIB_DIR/../prompts/00-master.md" "$AUTOPILOT_ROOT/prompts/00-master.md"
  cat > "$TMP/fake-codex" <<'EOF'
#!/bin/sh
printf '%s\n' "$@" > "$CAPTURE"
cat > "$PROMPT_CAPTURE"
printf '%s\n' '{"type":"turn.completed","usage":{"input_tokens":1,"output_tokens":1}}'
EOF
  chmod +x "$TMP/fake-codex"
  export CAPTURE="$TMP/args" PROMPT_CAPTURE="$TMP/prompt"
  export AUTOPILOT_AGENT=codex AUTOPILOT_CODEX_PRESET=balanced
  export AUTOPILOT_CODEX_BIN="$TMP/fake-codex"
  export TICKET=TRA-1 SOURCE_REPO="$TMP/src" AUTOPILOT_MODE=full AUTOPILOT_VERIFY=light
  state_add_cost() { :; }
  source "$LIB_DIR/agent.sh"

  run run_phase 00-master master

  [ "$status" -eq 0 ]
  grep -Fx -- 'gpt-5.6-luna' "$CAPTURE"
  grep -Fx -- 'model_reasoning_effort=medium' "$CAPTURE"
  grep -q 'target 300 seconds' "$PROMPT_CAPTURE"
  jq -e '.phases["00-master"].model == "gpt-5.6-luna"' \
    "$WT/.autopilot/run-config.json" >/dev/null
}

@test "Codex worker prompts require bounded broad-test concurrency" {
  export AUTOPILOT_ROOT="$TMP/root"
  mkdir -p "$AUTOPILOT_ROOT/prompts"
  printf 'Fix the findings for {{TICKET}}.\n' > "$AUTOPILOT_ROOT/prompts/05c-fixer.md"
  cat > "$TMP/fake-codex" <<'EOF'
#!/bin/sh
cat > "$PROMPT_CAPTURE"
printf '%s\n' '{"type":"turn.completed","usage":{"input_tokens":1,"output_tokens":1}}'
EOF
  chmod +x "$TMP/fake-codex"
  export PROMPT_CAPTURE="$TMP/prompt"
  export AUTOPILOT_AGENT=codex AUTOPILOT_CODEX_PRESET=balanced
  export AUTOPILOT_CODEX_BIN="$TMP/fake-codex" AUTOPILOT_TEST_CONCURRENCY=3
  export TICKET=TRA-1
  state_add_cost() { :; }
  source "$LIB_DIR/agent.sh"

  run run_phase 05c-fixer review

  [ "$status" -eq 0 ]
  grep -q '^## Host resource budget$' "$PROMPT_CAPTURE"
  grep -q -- '--concurrency=3' "$PROMPT_CAPTURE"
  grep -q -- '--maxWorkers=3' "$PROMPT_CAPTURE"
  grep -q 'one broad validation command at a time' "$PROMPT_CAPTURE"
}

@test "factory project brief is attached to groundwork prompts" {
  export AUTOPILOT_ROOT="$TMP/root"
  mkdir -p "$AUTOPILOT_ROOT/prompts"
  printf 'Research {{TICKET}}.\n' > "$AUTOPILOT_ROOT/prompts/02-research.md"
  printf '# Shared project\n\n- TRA-2 depends on TRA-1\n' > "$TMP/project-brief.md"
  cat > "$TMP/fake-codex" <<'EOF'
#!/bin/sh
cat > "$PROMPT_CAPTURE"
printf '%s\n' '{"type":"turn.completed","usage":{"input_tokens":1,"output_tokens":1}}'
EOF
  chmod +x "$TMP/fake-codex"
  export PROMPT_CAPTURE="$TMP/prompt"
  export AUTOPILOT_AGENT=codex AUTOPILOT_CODEX_PRESET=balanced
  export AUTOPILOT_CODEX_BIN="$TMP/fake-codex" AUTOPILOT_TEST_CONCURRENCY=1
  export AUTOPILOT_FACTORY_PROJECT_BRIEF="$TMP/project-brief.md"
  export TICKET=TRA-2
  state_add_cost() { :; }
  source "$LIB_DIR/agent.sh"

  run run_phase 02-research primary

  [ "$status" -eq 0 ]
  grep -q '^## Factory project context$' "$PROMPT_CAPTURE"
  grep -q 'TRA-2 depends on TRA-1' "$PROMPT_CAPTURE"
}
