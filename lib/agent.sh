#!/usr/bin/env bash
# Agent invocation wrapper. Requires: $WT, $AUTOPILOT_AGENT_CMD, lib/ui.sh sourced.

# Agent profiles: resolve a command + output filter by profile name — the
# bash-3.2-safe AUTOPILOT_AGENT seam (no associative arrays). primary/review/
# master follow AUTOPILOT_AGENT (claude|codex, see config.sh); "cross" is the
# explicitly configured second-model seam. It is Codex under a Claude primary,
# disabled by balanced Codex, and may retain the legacy inversion under a
# custom Codex setup (AUTOPILOT_CODEX_CMD is the historical variable name).
agent_cmd_for() {
  case "$1" in
    cross)    printf '%s' "$AUTOPILOT_CODEX_CMD" ;;
    review)   printf '%s' "$AUTOPILOT_AGENT_CMD_REVIEW" ;; # cheaper model for the 05x loop
    master)   printf '%s' "$AUTOPILOT_AGENT_CMD_MASTER" ;; # --managed conductor session (00-master)
    research) printf '%s' "$AUTOPILOT_AGENT_CMD_RESEARCH" ;; # 02/03: read+summarize, cheap subagents
    *)        printf '%s' "$AUTOPILOT_AGENT_CMD" ;;
  esac
}

agent_filter_for() {
  case "$1" in
    cross)
      # The cross command's SHAPE picks the filter, not the profile: under a
      # codex primary the cross seam is claude (stream-json), and a user can
      # point AUTOPILOT_CODEX_CMD at either CLI. Cheap detection: first word.
      case "${AUTOPILOT_CODEX_CMD%% *}" in
        claude|*/claude) printf 'agent_pretty' ;; # Claude stream-json → human-readable
        *)               printf 'codex_pretty' ;; # Codex --json JSONL → human-readable
      esac
      ;;
    *)
      case "${AUTOPILOT_AGENT:-claude}" in
        codex) printf 'codex_pretty' ;;
        *)     printf 'agent_pretty' ;;
      esac
      ;;
  esac
}

# codex_available: true when the cross-review command is configured AND its binary
# resolves on PATH. Empty AUTOPILOT_CODEX_CMD disables the pass even if codex exists.
codex_available() {
  [[ -n "${AUTOPILOT_CODEX_CMD:-}" ]] || return 1
  local first="${AUTOPILOT_CODEX_CMD%% *}"
  command -v "$first" >/dev/null 2>&1
}

# agent_pretty: stream Claude stream-json on stdin → human-readable lines on stdout.
# Non-JSON lines pass through verbatim.
agent_pretty() {
  while IFS= read -r line; do
    case "$line" in
      '{'*)
        printf '%s\n' "$line" | jq -rj \
          --arg cyan "$(printf '\033[36m')" \
          --arg cyan_b "$(printf '\033[1;36m')" \
          --arg green "$(printf '\033[32m')" \
          --arg green_b "$(printf '\033[1;32m')" \
          --arg yellow "$(printf '\033[33m')" \
          --arg dim "$(printf '\033[2m')" \
          --arg reset "$(printf '\033[0m')" '
          def tool_args($i):
            if $i == null or ($i|type) != "object" then ""
            else
              ([$i | to_entries[]
                | "\(.key)=" +
                  (if (.value|type) == "string" then .value
                   elif (.value|type) == "object" then "{…}"
                   elif (.value|type) == "array" then "[…]"
                   else (.value|tostring) end)]
               | join(", "))
            end;
          if .type == "assistant" then
            ( .message.content // [] ) as $c
            | ( [$c[] | select(.type=="text") | .text] | join("") ) as $txt
            | ( [$c[] | select(.type=="tool_use")
                      | "  \($cyan_b)→\($reset) \($cyan)\(.name)\($reset)\($dim)(\(tool_args(.input)))\($reset)\n"]
                | join("") ) as $tools
            | (if $txt != "" then $txt + "\n" else "" end) + $tools
          elif .type == "system" and .subtype == "task_progress" then
            "  \($dim)· \(.description // "")\($reset)\n"
          elif .type == "system" and .subtype == "init" then
            "  \($dim)[session \(.session_id[0:8])] model=\(.model)\($reset)\n"
          elif .type == "result" then
            "\n\($green_b)[done]\($reset) \($green)turns=\(.num_turns // "?") cost=$\(.total_cost_usd // 0) duration_ms=\(.duration_ms // 0)\($reset)\n"
          else empty end
        ' 2>/dev/null || true
        ;;
      *)
        printf '%s\n' "$line"
        ;;
    esac
  done
}

# codex_pretty: stream codex `exec --json` JSONL on stdin → human-readable lines.
# Codex's event schema differs from Claude's: thread.started / turn.* envelopes
# and item.started|completed wrapping {agent_message, command_execution,
# reasoning}. Non-JSON status lines (e.g. "Reading prompt from stdin...") pass
# through verbatim.
codex_pretty() {
  while IFS= read -r line; do
    case "$line" in
      '{'*)
        printf '%s\n' "$line" | jq -rj \
          --arg cyan "$(printf '\033[36m')" \
          --arg cyan_b "$(printf '\033[1;36m')" \
          --arg green "$(printf '\033[32m')" \
          --arg green_b "$(printf '\033[1;32m')" \
          --arg red "$(printf '\033[31m')" \
          --arg dim "$(printf '\033[2m')" \
          --arg reset "$(printf '\033[0m')" '
          if (.type == "item.started" or .type == "item.completed") then
            (.item // {}) as $it
            | if $it.type == "command_execution" then
                if .type == "item.started" then
                  "  \($cyan_b)→\($reset) \($cyan)\($it.command // "")\($reset)\n"
                elif ($it.exit_code != null and $it.exit_code != 0) then
                  "  \($red)exit \($it.exit_code)\($reset)\n"
                else "" end
              elif $it.type == "agent_message" then
                if .type == "item.completed" then (($it.text // "") + "\n") else "" end
              elif $it.type == "reasoning" then
                if (.type == "item.completed" and (($it.text // "") != "")) then
                  "  \($dim)\($it.text)\($reset)\n"
                else "" end
              else "" end
          elif .type == "turn.completed" then
            "\n\($green_b)[done]\($reset) \($green)tokens in=\(.usage.input_tokens // "?") out=\(.usage.output_tokens // "?")\($reset)\n"
          elif .type == "thread.started" then
            "  \($dim)[codex thread \((.thread_id // "")[0:8])]\($reset)\n"
          else empty end
        ' 2>/dev/null || true
        ;;
      *)
        printf '%s\n' "$line"
        ;;
    esac
  done
}

# render_prompt <prompt_template> <out_file>
# Substitutes {{VAR}} placeholders from current env into a prompt file.
render_prompt() {
  local tmpl="$1" out="$2"
  [[ -f "$tmpl" ]] || { log_err "Template missing: $tmpl"; return 1; }
  sed -E 's/\{\{([A-Z_][A-Z0-9_]*)\}\}/\$\{\1\}/g' "$tmpl" | envsubst > "$out"
}

# phase_session_id <logfile> — the claude session id recorded in a phase's
# stream-json log (first event carries it). Empty output + rc 1 when the log
# is missing or holds no id — callers treat that as "cannot resume".
phase_session_id() {
  local logf="$1" sid
  [[ -f "$logf" ]] || return 1
  sid=$(grep -m1 -o '"session_id":"[a-f0-9-]*"' "$logf" 2>/dev/null | cut -d'"' -f4) || sid=""
  [[ -n "$sid" ]] || return 1
  printf '%s\n' "$sid"
}

# run_phase <phase_name> [<profile>] [<resume_session_id>]
# With a resume id, the agent command gets `--resume <id>` appended: the phase
# continues that session (warm context) instead of starting cold. Only valid
# for claude-shaped commands; callers gate on phase_session_id succeeding.
run_phase() {
  local name="$1"
  local profile="${2:-primary}"
  local resume="${3:-}"
  local cmd filter codex_managed=0
  if declare -F codex_phase_enabled >/dev/null 2>&1 \
      && codex_phase_enabled "$profile"; then
    codex_run_config_ensure || { log_err "Could not persist Codex run configuration."; return 1; }
    codex_managed=1
    cmd="$(codex_phase_label "$name")"
  else
    cmd="$(agent_cmd_for "$profile")"
    [[ -n "$resume" ]] && cmd="$cmd --resume $resume"
  fi
  filter="$(agent_filter_for "$profile")"
  local repo_root="${AUTOPILOT_ROOT}"
  local tmpl="${repo_root}/prompts/${name}.md"
  local rendered="${WT}/.autopilot/prompts/${name}.md"
  local logf="${WT}/.autopilot/logs/${name}.log"

  mkdir -p "${WT}/.autopilot/prompts" "${WT}/.autopilot/logs"
  render_prompt "$tmpl" "$rendered" || return 1
  # Master note (`autopilot step --note`, lib/verbs.sh): appended after the
  # render so every phase inherits it without touching the templates.
  # Unset/empty leaves the rendering byte-identical.
  if [[ -n "${MASTER_NOTE:-}" ]]; then
    printf '\n## Note from the master\n\n%s\n' "$MASTER_NOTE" >> "$rendered"
  fi
  # Codex's command tool may yield a still-running session for long steps. A
  # five-minute wait avoids waking the managed master every ~30 seconds and
  # replaying its entire context merely to observe unchanged progress.
  if [[ "$codex_managed" -eq 1 && "$name" == "00-master" ]]; then
    cat >> "$rendered" <<'EOF'

## Codex managed-wait policy

When an `autopilot step` command is still running, keep that single command
attached and use the longest available non-blocking wait (target 300 seconds)
before sampling it again. Do not poll every 30 seconds and do not produce
progress commentary merely because the child phase is still healthy.
EOF
  fi
  if [[ "$codex_managed" -eq 1 && "$name" != "00-master" ]]; then
    cat >> "$rendered" <<EOF

## Host resource budget

This managed run is on a developer laptop. Keep validation concurrency at or
below ${AUTOPILOT_TEST_CONCURRENCY:-2}: pass \
\`--concurrency=${AUTOPILOT_TEST_CONCURRENCY:-2}\` to Turbo, \
\`--maxWorkers=${AUTOPILOT_TEST_CONCURRENCY:-2}\` to Jest, and \
\`--maxWorkers=${AUTOPILOT_TEST_CONCURRENCY:-2}\` to Vitest when those runners
are used. Run one broad validation command at a time, prefer focused/affected
checks while iterating, and run a broad required gate once after the fixes
settle. Do not force uncached multi-package suites unless repository policy
explicitly requires them.
EOF
  fi
  if [[ -n "${AUTOPILOT_FACTORY_PROJECT_BRIEF:-}" \
        && -f "${AUTOPILOT_FACTORY_PROJECT_BRIEF}" ]]; then
    case "$name" in
      00-master|02-research|03-plan|04-implement)
        cat >> "$rendered" <<'EOF'

## Factory project context

EOF
        cat "$AUTOPILOT_FACTORY_PROJECT_BRIEF" >> "$rendered"
        ;;
    esac
  fi

  log_info "Phase ${name} → ${cmd}"
  set_term_title "${TICKET:-autopilot} · ${name}"
  # Full raw output goes to log; terminal sees only the profile's filtered view.
  local rc
  if [[ "$codex_managed" -eq 1 ]]; then
    ( cd "$WT" && codex_phase_exec "$name" ) < "$rendered" 2>&1 \
      | tee "$logf" \
      | "$filter"
    rc="${PIPESTATUS[0]}"
  else
    ( cd "$WT" && eval "$cmd" ) < "$rendered" 2>&1 \
      | tee "$logf" \
      | "$filter"
    rc="${PIPESTATUS[0]}"
  fi
  if [[ "$rc" -ne 0 ]]; then
    log_err "Phase ${name} exited ${rc}. Log: ${logf}"
    return "$rc"
  fi
  state_add_cost "$logf"
  log_ok "Phase ${name} done."
}
