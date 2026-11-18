#!/usr/bin/env bash
# Built-in Codex phase routing. Sourced only by autopilot; the Claude command
# path remains in lib/agent.sh/config.sh unchanged.

_codex_run_config_file() {
  printf '%s\n' "$WT/.autopilot/run-config.json"
}

# codex_balanced_enabled — the built-in phase matrix is the default for Codex
# unless a caller selected the legacy/custom command path explicitly.
codex_balanced_enabled() {
  [[ "${AUTOPILOT_AGENT:-claude}" == "codex" \
    && "${AUTOPILOT_CODEX_PRESET:-balanced}" == "balanced" ]]
}

codex_run_config_is_balanced() {
  local f
  [[ -n "${WT:-}" ]] || return 1
  f=$(_codex_run_config_file)
  [[ -f "$f" ]] || return 1
  jq -e '.version == 1 and .agent == "codex" and .preset == "balanced"' \
    "$f" >/dev/null 2>&1
}

# codex_phase_enabled <profile> — cross remains the explicitly configured
# second-model seam. All primary/review/master phases use the persisted matrix.
codex_phase_enabled() {
  local profile="${1:-primary}"
  [[ "$profile" != "cross" && "${AUTOPILOT_AGENT:-claude}" == "codex" ]] || return 1
  codex_run_config_is_balanced || codex_balanced_enabled
}

# _codex_phase_defaults <phase>
# Prints a pipe-delimited row: model, effort, agents-enabled, subagent-model,
# subagent-effort, max-subagents. Pipe (not whitespace) preserves empty fields.
_codex_phase_defaults() {
  local phase="$1"
  local deep="${AUTOPILOT_CODEX_DEEP_MODEL:-gpt-6-astra}"
  local sol="${AUTOPILOT_CODEX_SOL_MODEL:-gpt-5.6-sol}"
  local terra="${AUTOPILOT_CODEX_TERRA_MODEL:-gpt-5.6-terra}"
  local luna="${AUTOPILOT_CODEX_LUNA_MODEL:-gpt-5.6-luna}"
  local research_max="${AUTOPILOT_FACTORY_RESEARCH_SUBAGENTS:-2}"
  case "$research_max" in 0|1|2) ;; *) research_max=2 ;; esac
  case "$phase" in
    00-master)
      printf '%s|medium|false|||0\n' "$luna"
      ;;
    01-worktree-fetch|06-pr-body)
      printf '%s|medium|false|||0\n' "$terra"
      ;;
    02-research)
      if [[ "$research_max" -eq 0 ]]; then
        printf '%s|high|false|||0\n' "$sol"
      else
        printf '%s|high|true|%s|medium|%s\n' "$sol" "$terra" "$research_max"
      fi
      ;;
    03-plan|04-implement|05c-fixer)
      # Deep tier: the phases that accumulate context across a long run and
      # whose output quality drives how many review cycles follow. Everything
      # else stays on sol, where a bounded input makes the premium poor value.
      printf '%s|high|false|||0\n' "$deep"
      ;;
    05a-reviewer|05i-inline-review|08-merge-resolve)
      printf '%s|high|false|||0\n' "$sol"
      ;;
    04b-commit-review|05b-adversary|07-visual-verify|09-browser-verify)
      printf '%s|high|false|||0\n' "$terra"
      ;;
    07a-test-plan|07b-test-plan-review|07c-test-plan-refine)
      printf '%s|medium|false|||0\n' "$terra"
      ;;
    *)
      printf '%s|high|false|||0\n' "$sol"
      ;;
  esac
}

# codex_run_config_ensure — freeze the resolved model matrix inside the run so
# managed child verbs and resumes do not depend on inherited shell variables.
# The file contains no command strings, credentials, or MCP configuration.
codex_run_config_ensure() {
  codex_balanced_enabled || return 0
  [[ -n "${WT:-}" ]] || return 0
  codex_run_config_is_balanced && return 0

  local f tmp now research_max
  f=$(_codex_run_config_file)
  mkdir -p "$(dirname "$f")"
  tmp=$(mktemp "${f}.tmp.XXXXXX") || return 1
  now=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
  research_max="${AUTOPILOT_FACTORY_RESEARCH_SUBAGENTS:-2}"
  case "$research_max" in 0|1|2) ;; *) research_max=2 ;; esac

  jq -n \
    --arg created "$now" \
    --arg sandbox "${AUTOPILOT_CODEX_SANDBOX:-danger-full-access}" \
    --arg deep "${AUTOPILOT_CODEX_DEEP_MODEL:-gpt-6-astra}" \
    --arg sol "${AUTOPILOT_CODEX_SOL_MODEL:-gpt-5.6-sol}" \
    --arg terra "${AUTOPILOT_CODEX_TERRA_MODEL:-gpt-5.6-terra}" \
    --arg luna "${AUTOPILOT_CODEX_LUNA_MODEL:-gpt-5.6-luna}" \
    --arg factory_id "${AUTOPILOT_FACTORY_ID:-}" \
    --argjson research_max "$research_max" '
      def phase($model; $effort):
        {model: $model, effort: $effort, agents_enabled: false};
      {
        version: 1,
        agent: "codex",
        preset: "balanced",
        created_at: $created,
        sandbox: $sandbox,
        factory: {
          enabled: ($factory_id != ""),
          project_id: (if $factory_id == "" then null else $factory_id end)
        },
        mcp: {enabled: true, source: "existing Codex user/project configuration"},
        phases: {
          "_default":             phase($sol;   "high"),
          "00-master":            phase($luna;  "medium"),
          "01-worktree-fetch":    phase($terra; "medium"),
          "02-research":          (phase($sol; "high") +
                                    if $research_max == 0 then {
                                      agents_enabled: false
                                    } else {
                                      agents_enabled: true,
                                      subagent_model: $terra,
                                      subagent_effort: "medium",
                                      max_subagents: $research_max
                                    } end),
          "03-plan":              phase($deep;  "high"),
          "04-implement":         phase($deep;  "high"),
          "04b-commit-review":    phase($terra; "high"),
          "05a-reviewer":         phase($sol;   "high"),
          "05b-adversary":        phase($terra; "high"),
          "05c-fixer":            phase($deep;  "high"),
          "05i-inline-review":    phase($sol;   "high"),
          "06-pr-body":           phase($terra; "medium"),
          "07-visual-verify":     phase($terra; "high"),
          "07r-prod-replay":      phase($sol;   "high"),
          "07a-test-plan":        phase($terra; "medium"),
          "07b-test-plan-review": phase($terra; "medium"),
          "07c-test-plan-refine": phase($terra; "medium"),
          "08-merge-resolve":     phase($sol;   "high"),
          "09-browser-verify":    phase($terra; "high")
        }
      }
    ' > "$tmp" || { rm -f "$tmp"; return 1; }
  mv "$tmp" "$f"
}

# codex_phase_settings <phase> — prefer the frozen run matrix; fall back to the
# same defaults before a worktree/run-config exists.
codex_phase_settings() {
  local phase="$1" f row
  if codex_run_config_is_balanced; then
    f=$(_codex_run_config_file)
    row=$(jq -r --arg phase "$phase" '
      (.phases[$phase] // .phases._default) as $p
      | [$p.model, $p.effort, ($p.agents_enabled | tostring),
         ($p.subagent_model // ""), ($p.subagent_effort // ""),
         ($p.max_subagents // 0 | tostring)] | join("|")
    ' "$f" 2>/dev/null) || row=""
    [[ -n "$row" ]] && { printf '%s\n' "$row"; return 0; }
  fi
  _codex_phase_defaults "$phase"
}

codex_phase_label() {
  local phase="$1" model effort agents submodel subeffort max
  IFS='|' read -r model effort agents submodel subeffort max \
    <<< "$(codex_phase_settings "$phase")"
  if [[ "$agents" == "true" ]]; then
    printf 'codex (%s/%s; subagents=%s/%s max=%s)' \
      "$model" "$effort" "$submodel" "$subeffort" "$max"
  else
    printf 'codex (%s/%s)' "$model" "$effort"
  fi
}

# codex_phase_exec <phase> — invoke Codex without eval. CLI model/config flags
# outrank ~/.codex defaults. We intentionally do NOT pass --ignore-user-config
# or disable any MCP/plugin: the user's existing Codex integrations stay live.
codex_phase_exec() {
  local phase="$1" model effort agents submodel subeffort max
  local binary="${AUTOPILOT_CODEX_BIN:-codex}"
  local test_concurrency="${AUTOPILOT_TEST_CONCURRENCY:-2}"
  local -a args
  IFS='|' read -r model effort agents submodel subeffort max \
    <<< "$(codex_phase_settings "$phase")"

  args=(exec --json --sandbox "${AUTOPILOT_CODEX_SANDBOX:-danger-full-access}"
        --model "$model" -c "model_reasoning_effort=$effort")
  if [[ "$agents" == "true" ]]; then
    args+=(-c agents.enabled=true
           -c "agents.default_subagent_model=$submodel"
           -c "agents.default_subagent_reasoning_effort=$subeffort"
           -c "agents.max_concurrent_threads_per_session=$max")
  else
    args+=(-c agents.enabled=false)
  fi

  # These hints reach every shell command Codex starts. Turbo and Vitest honor
  # their native variables; TEST_CHANGED_WORKERS is used by repos that expose an
  # affected-test wrapper. The rendered phase prompt additionally requires
  # explicit runner flags (notably Jest, which has no universal env control).
  TURBO_CONCURRENCY="${TURBO_CONCURRENCY:-$test_concurrency}" \
  VITEST_MAX_THREADS="${VITEST_MAX_THREADS:-$test_concurrency}" \
  TEST_CHANGED_WORKERS="${TEST_CHANGED_WORKERS:-$test_concurrency}" \
    "$binary" "${args[@]}"
}
