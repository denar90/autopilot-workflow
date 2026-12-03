#!/usr/bin/env bash
# Config loader. Precedence: caller env > .autopilotrc > defaults.

# Captured at SOURCE time — before any flag parsing or default assignment — so
# it holds only what the caller actually exported (`AUTOPILOT_MODEL=x autopilot …`
# or a shell export). config_load re-applies it after sourcing .autopilotrc:
# without this, an rc using plain assignments (`AUTOPILOT_AGENT=codex`) silently
# beats the caller, inverting the precedence this file's header promises.
#
# Keep names and values in parallel arrays instead of serializing shell source
# and eval'ing it. Agent commands and notes legitimately contain nested quotes;
# making them cross an eval boundary caused managed child verbs to fail with
# "unmatched quote" before they could even inspect run state.
_AUTOPILOT_CALLER_NAMES=()
_AUTOPILOT_CALLER_VALUES=()
while IFS= read -r _autopilot_env_name; do
  case "$_autopilot_env_name" in
    AUTOPILOT_*|LINEAR_*)
      _autopilot_env_i=${#_AUTOPILOT_CALLER_NAMES[@]}
      _AUTOPILOT_CALLER_NAMES[_autopilot_env_i]="$_autopilot_env_name"
      _AUTOPILOT_CALLER_VALUES[_autopilot_env_i]="${!_autopilot_env_name}"
      ;;
  esac
done < <(compgen -e 2>/dev/null || true)
unset _autopilot_env_name _autopilot_env_i

# _codex_model_resolve <model> — the model name a codex-agent command should
# use. The claude-* defaults (wrong CLI) and empty resolve to
# AUTOPILOT_CODEX_MODEL — itself empty by default, in which case the caller
# omits --model entirely and codex uses its own configured default (the
# least-config-surprise path). Anything else (gpt-…, o…) passes through.
_codex_model_resolve() {
  case "$1" in
    ''|claude-*) printf '%s' "${AUTOPILOT_CODEX_MODEL:-}" ;;
    *)           printf '%s' "$1" ;;
  esac
}

# _claude_effort_flag <level> — the ` --effort <level>` fragment for a claude
# command, or nothing. Anything outside the CLI's five levels prints nothing
# rather than failing the run: an unknown level would make every phase exit 2.
_claude_effort_flag() {
  case "$1" in
    low|medium|high|xhigh|max) printf ' --effort %s' "$1" ;;
    *) ;;
  esac
}

# _claude_research_agents_json — the `--agents` payload pinning the research
# fan-out to cheap models. Autopilot defines its own agent types rather than
# overriding plugin ones so a run does not silently depend on a marketplace
# plugin being installed, and so the briefs stay narrow (the cost of a subagent
# grows with the square of its turn count — each turn re-reads everything it has
# already gathered). jq builds it so model names cannot break the JSON; the
# prompts deliberately contain no apostrophes because the result is embedded in
# a single-quoted shell word.
_claude_research_agents_json() {
  jq -nc \
    --arg loc "${AUTOPILOT_RESEARCH_LOCATOR_MODEL:-haiku}" \
    --arg ana "${AUTOPILOT_RESEARCH_ANALYST_MODEL:-sonnet}" \
    --arg rc "${AUTOPILOT_RESEARCH_ROOTCAUSE_MODEL:-inherit}" '
    {
      "ap-locator": {
        description: "Locates files, directories, and call sites relevant to a task. Returns paths, not analysis.",
        model: $loc,
        prompt: "You locate code. Use Glob and Grep to find every file relevant to the brief. Return a flat list of path:line entries, each with a short phrase naming what is there. Do not read files end to end, do not quote long blocks, do not analyze, do not recommend. Stop as soon as the list is complete."
      },
      "ap-patterns": {
        description: "Finds prior-art implementations worth imitating and returns short snippets.",
        model: $ana,
        prompt: "You find prior art. Locate the two or three existing implementations the new work should imitate. For each, return the path, the line range, and a snippet of at most 30 lines. Prefer the closest match over exhaustive coverage. Ignore anything outside the brief."
      },
      "ap-analyst": {
        description: "Extracts the conventions and constraints new code must respect.",
        model: $ana,
        prompt: "You extract constraints the new work must respect: type signatures, naming, error handling, lint rules, and test style. Return a short bullet list, every bullet backed by a path:line. Report only what constrains the change described in the brief."
      },
      "ap-rootcause": {
        description: "Traces a reported symptom to its origin in the code and tests the causal claims a ticket makes about it.",
        model: $rc,
        prompt: "You find where a symptom actually comes from. Start at the symptom, not at the code the ticket blames: follow the failing path through the code until you reach the point where behaviour first goes wrong. Then judge each claim in the brief as confirmed, refuted, or unverified, each with the path:line that decides it. A plausible culprit that is not on the failing path is refuted. A fix that would only hide the symptom downstream of its source is refuted. Do not argue for the claims and do not argue against them; report what the code shows, and say plainly when it cannot settle a claim. End with the root cause in one or two sentences."
      }
    }'
}

config_load() {
  : "${AUTOPILOT_WORKTREE_BASE:=$HOME/wt}"
  # Agent seam: which CLI runs the primary/review/master profiles.
  # claude (default) | codex — validated after the .autopilotrc source below
  # (garbage → claude). Under codex: inline review is pinned to phased, the
  # balanced preset stays pure Codex (legacy/custom may configure a cross
  # command), and per-phase dollar tracking needs AUTOPILOT_CODEX_PRICE_*.
  : "${AUTOPILOT_AGENT:=claude}"
  # Model for codex-agent commands when the AUTOPILOT_MODEL* vars still hold
  # their claude-* defaults. Empty (default) → no --model flag; codex uses its
  # own configured default (~/.codex/config.toml or the CLI's builtin).
  : "${AUTOPILOT_CODEX_MODEL:=}"
  # Codex pricing in USD per MILLION tokens (input / output). codex --json
  # reports token usage, not dollars; leave empty (default) and codex phases
  # simply contribute $0 to state total_cost_usd. Note: input_tokens includes
  # cached input, so treat PRICE_IN as a blended rate.
  : "${AUTOPILOT_CODEX_PRICE_IN:=}"
  : "${AUTOPILOT_CODEX_PRICE_OUT:=}"
  : "${AUTOPILOT_MODEL:=claude-opus-5-5}"
  # Review-cycle phases (reviewer/adversary/fixer) run on a cheaper model than the
  # primary implement/plan model — they critique and patch an existing diff, which
  # doesn't need the frontier tier. This is the main cost lever for the 05x loop.
  : "${AUTOPILOT_MODEL_REVIEW:=claude-opus-5-5}"
  # Reasoning effort per profile (claude only; codex has its own per-phase matrix
  # in lib/codex.sh). Empty = omit --effort, i.e. whatever the CLI defaults to.
  # research/master default to medium: both are discovery-and-dispatch work, not
  # code authoring, and the CLI default (xhigh) buys nothing there.
  : "${AUTOPILOT_EFFORT:=}"
  : "${AUTOPILOT_EFFORT_REVIEW:=}"
  : "${AUTOPILOT_EFFORT_RESEARCH:=medium}"
  : "${AUTOPILOT_EFFORT_MASTER:=medium}"
  # Models for the research fan-out subagents (claude only). These do the bulk of
  # a research phase's token spend — measured on TRA-1680, three subagents left on
  # the primary model were 84% of the phase's traffic doing nothing but Grep/Read.
  # Locating files is haiku work; extracting patterns and conventions is sonnet
  # work. Passed via `claude --agents`, which overrides same-named agents from
  # plugins. Set AUTOPILOT_RESEARCH_AGENTS= (empty) to pass no --agents at all.
  : "${AUTOPILOT_RESEARCH_LOCATOR_MODEL:=haiku}"
  : "${AUTOPILOT_RESEARCH_ANALYST_MODEL:=sonnet}"
  # The root-cause check tests the ticket's own diagnosis. It is the one research
  # subagent doing reasoning rather than retrieval, so it runs on the research
  # session's model (inherit) unless pinned.
  : "${AUTOPILOT_RESEARCH_ROOTCAUSE_MODEL:=inherit}"
  # NOTE: AUTOPILOT_AGENT_CMD / AUTOPILOT_AGENT_CMD_REVIEW are derived *after* the
  # .autopilotrc source below, so a repo setting AUTOPILOT_MODEL actually changes the
  # model the agent runs.
  # NOTE: AUTOPILOT_CODEX_CMD (the cross-review command — name is historical,
  # see below) defaults after the .autopilotrc source, because its default
  # depends on AUTOPILOT_AGENT.
  # Branch/diff base for this run. Empty (default) = the repo's default branch.
  # Set to a ref (e.g. a dependency's branch) to stack work on top of it.
  : "${AUTOPILOT_BASE_REF:=}"
  : "${AUTOPILOT_SETUP_CMD:=}"
  # Verification command. EMPTY (default) = the agent discovers it per phase from
  # the repo's own docs and manifests, scoped to the diff — see the discovery
  # block in prompts/04-implement.md. Set it to pin one command verbatim (and to
  # give --verify=full's merged-main gate something to run; that gate is bash,
  # not an agent, so it skips with a warning when this is empty).
  : "${AUTOPILOT_VERIFY_CMD:=}"
  : "${AUTOPILOT_SYMLINKS:=}"
  : "${AUTOPILOT_MODE:=interactive}"
  : "${AUTOPILOT_DEFAULT_ACTION:=pr}"
  # Max review cycles (clamped 1..3). Default 2 so the fixer's output gets re-reviewed
  # by a fresh finder pass — otherwise fixes (esp. risky migration/data changes) ship
  # unreviewed. Early-exit keeps cost bounded: cycle 2 only runs a fixer if it finds
  # something, and converges (stops) when the fixes are clean. Set 1 for the leanest
  # run, 3 for migration-heavy changes.
  : "${AUTOPILOT_REVIEW_CYCLES:=2}"
  # Review path: agent — the implement agent judges per task (writes
  # state.json .review.mode: inline|phased + reason); inline/phased pin the
  # path. Inline = one 05i phase resuming the implement session with codex as
  # the independent finder; needs codex on PATH and a recoverable session id,
  # else falls back to phased.
  : "${AUTOPILOT_REVIEW_MODE:=agent}"
  # Per-commit review after implement (before the review cycle): on reviews each new
  # commit individually on AUTOPILOT_MODEL_REVIEW. Default off — it's N extra calls.
  : "${AUTOPILOT_COMMIT_REVIEW:=off}"
  # Visual verification: auto (run, but the agent skips non-UI work) | on (always) | off.
  : "${AUTOPILOT_VISUAL:=auto}"
  # Prod replay gate (07r) after review: auto lets the agent decide from the
  # diff whether real production cases must be replayed (and find the repo's
  # prod-replay skill); off records "Prod replay N/A" without running it.
  : "${AUTOPILOT_PROD_REPLAY:=auto}"
  # Preferred command for visual verification and light isolated verification.
  # Empty → the agent selects a supported project command from the repo.
  : "${AUTOPILOT_APP_CMD:=}"
  # --verify pipeline: after review, compose+harden a test plan, then verify it
  # either in an isolated, agent-selected runtime rooted at the ticket worktree
  # (light) or against the project's attached integration env after a guarded
  # local-main merge (full), then continue to the configured delivery action.
  #   off   — disabled (default without the flag)
  #   light — never merge; the managed master (or verifier in classic mode)
  #           discovers the smallest topology, binds isolated ports, and owns cleanup
  #           (bare --verify; legacy value "on" behaves as light)
  #   full  — merge into local main, run AUTOPILOT_VERIFY_CMD there when pinned,
  #           then use the attached env; roll the merge back on gate failure
  : "${AUTOPILOT_VERIFY:=off}"
  : "${AUTOPILOT_HEALTHCHECK:=}"          # full: command that exits 0 when attached env is up
  : "${AUTOPILOT_APP_URL:=}"              # full: required target; light: optional runtime hint
  : "${AUTOPILOT_BROWSER_CMD:=agent-browser}"
  # Opt-in command that restarts the dev env; run at most once per env-verify
  # attempt when the health check fails, wrapped in the restart broadcast
  # (announce → restart → poll → ready). Empty disables remediation.
  : "${AUTOPILOT_ENV_RESTART_CMD:=}"
  # Seconds to poll for health after the restart cmd (non-numeric/0 → 120).
  : "${AUTOPILOT_ENV_RESTART_WAIT:=120}"
  # Per-run metrics: append a JSON record to AUTOPILOT_METRICS_FILE (off to disable).
  # AUTOPILOT_METRICS_SINK, if set, is a command the record is piped to (PostHog/
  # Langfuse/webhook exporter).
  : "${AUTOPILOT_METRICS:=on}"
  : "${AUTOPILOT_METRICS_FILE:=${XDG_STATE_HOME:-$HOME/.local/state}/autopilot/runs.jsonl}"
  : "${AUTOPILOT_METRICS_SINK:=}"
  # Managed Codex phases inherit this conservative laptop-wide hint. The phase
  # prompt also requires explicit Turbo/Jest/Vitest flags because not every
  # runner honors an environment variable. Caller values win; clamp accidents.
  : "${AUTOPILOT_TEST_CONCURRENCY:=2}"

  # Load .autopilotrc from the repo root (so running from a subdirectory still
  # picks it up), falling back to the current directory when not in a git repo.
  # Linked worktrees don't carry the rc (it's untracked, lives in the primary
  # checkout only) — when the toplevel has none, fall back to the primary
  # (`git worktree list` prints it first).
  local rc=".autopilotrc" top primary
  top="$(git rev-parse --show-toplevel 2>/dev/null)" || true
  if [[ -n "$top" && ! -f "$top/.autopilotrc" ]]; then
    primary="$(git worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')" || primary=""
    [[ -n "$primary" && -f "$primary/.autopilotrc" ]] && top="$primary"
  fi
  [[ -n "$top" && -f "$top/.autopilotrc" ]] && rc="$top/.autopilotrc"
  if [[ -f "$rc" ]]; then
    # shellcheck disable=SC1090,SC1091
    source "$rc"
    # Restore the caller's own env over the rc: an rc is a project default, not
    # an override of an explicit `VAR=x autopilot …`. Only vars the caller
    # exported are in the snapshot, so rc settings the caller didn't mention
    # survive untouched.
    local _autopilot_restore_i _autopilot_restore_name
    for ((_autopilot_restore_i = 0; _autopilot_restore_i < ${#_AUTOPILOT_CALLER_NAMES[@]}; _autopilot_restore_i++)); do
      _autopilot_restore_name="${_AUTOPILOT_CALLER_NAMES[$_autopilot_restore_i]}"
      printf -v "$_autopilot_restore_name" '%s' "${_AUTOPILOT_CALLER_VALUES[$_autopilot_restore_i]}"
      export "${_autopilot_restore_name?}"
    done
  fi

  # Validate the agent seam like AUTOPILOT_REVIEW_MODE: garbage → claude.
  case "$AUTOPILOT_AGENT" in
    claude|codex) ;;
    *) AUTOPILOT_AGENT=claude ;;
  esac

  if [[ "$AUTOPILOT_AGENT" == "codex" ]]; then
    # Built-in Codex setup. With no legacy model/command override, Codex uses a
    # phase-specific balanced matrix (Sol groundwork/implementation, Terra
    # bounded review+verification, Luna master). Explicit command/model users
    # keep the historical single-command path unless they pin preset=balanced.
    local _codex_custom=0
    if [[ -z "${AUTOPILOT_CODEX_PRESET+set}" ]]; then
      [[ -n "${AUTOPILOT_CODEX_MODEL:-}" ]] && _codex_custom=1
      case "${AUTOPILOT_MODEL:-}" in ''|claude-*) ;; *) _codex_custom=1 ;; esac
      case "${AUTOPILOT_MODEL_REVIEW:-}" in ''|claude-*) ;; *) _codex_custom=1 ;; esac
      case "${AUTOPILOT_MASTER_MODEL:-}" in ''|claude-*) ;; *) _codex_custom=1 ;; esac
      case "${AUTOPILOT_AGENT_CMD:-}" in ''|claude\ -p\ *) ;; *) _codex_custom=1 ;; esac
      case "${AUTOPILOT_AGENT_CMD_REVIEW:-}" in ''|claude\ -p\ *) ;; *) _codex_custom=1 ;; esac
      case "${AUTOPILOT_AGENT_CMD_MASTER:-}" in ''|env\ BASH_*\ claude\ -p\ *) ;; *) _codex_custom=1 ;; esac
      if [[ "$_codex_custom" -eq 1 ]]; then
        AUTOPILOT_CODEX_PRESET=custom
      else
        AUTOPILOT_CODEX_PRESET=balanced
      fi
    fi
    case "$AUTOPILOT_CODEX_PRESET" in
      balanced|custom|legacy) ;;
      *) AUTOPILOT_CODEX_PRESET=balanced ;;
    esac
    : "${AUTOPILOT_CODEX_BIN:=codex}"
    : "${AUTOPILOT_CODEX_DEEP_MODEL:=gpt-6-astra}"
    : "${AUTOPILOT_CODEX_SOL_MODEL:=gpt-5.6-sol}"
    : "${AUTOPILOT_CODEX_TERRA_MODEL:=gpt-5.6-terra}"
    : "${AUTOPILOT_CODEX_LUNA_MODEL:=gpt-5.6-luna}"

    # Codex profiles. The claude-* model defaults must not leak into codex
    # commands: _codex_model_resolve maps them to AUTOPILOT_CODEX_MODEL (empty
    # → --model omitted; codex uses its own default). User overrides of the
    # AUTOPILOT_AGENT_CMD* vars in env/.autopilotrc still win (`:=`).
    # Sandbox: default to danger-full-access for PARITY with the claude path,
    # which runs --permission-mode bypassPermissions (also unrestricted). The
    # stricter workspace-write has NO NETWORK, which breaks real phases: the
    # browser-verify agent can't reach localhost/agent-browser, implement can't
    # install a new dep, research can't fetch docs. Set AUTOPILOT_CODEX_SANDBOX=
    # workspace-write to opt into the sandbox and accept those limits.
    : "${AUTOPILOT_CODEX_SANDBOX:=danger-full-access}"
    local _codex_base="$AUTOPILOT_CODEX_BIN exec --json --sandbox $AUTOPILOT_CODEX_SANDBOX" _cxm
    if [[ "$AUTOPILOT_CODEX_PRESET" == "balanced" ]]; then
      # These generic commands cover non-run_phase fallbacks such as Linear MCP
      # fetch. run_phase itself invokes the frozen per-phase matrix directly,
      # without eval. CLI overrides leave the user's MCP/plugin config enabled.
      AUTOPILOT_AGENT_CMD="${_codex_base} --model $AUTOPILOT_CODEX_SOL_MODEL -c model_reasoning_effort=high"
      AUTOPILOT_AGENT_CMD_REVIEW="${_codex_base} --model $AUTOPILOT_CODEX_TERRA_MODEL -c model_reasoning_effort=high"
      AUTOPILOT_MASTER_MODEL="$AUTOPILOT_CODEX_LUNA_MODEL"
      AUTOPILOT_AGENT_CMD_MASTER="${_codex_base} --model $AUTOPILOT_CODEX_LUNA_MODEL -c model_reasoning_effort=medium"
    else
      _cxm=$(_codex_model_resolve "$AUTOPILOT_MODEL")
      : "${AUTOPILOT_AGENT_CMD:=${_codex_base}${_cxm:+ --model $_cxm}}"
      _cxm=$(_codex_model_resolve "$AUTOPILOT_MODEL_REVIEW")
      : "${AUTOPILOT_AGENT_CMD_REVIEW:=${_codex_base}${_cxm:+ --model $_cxm}}"
      : "${AUTOPILOT_MASTER_MODEL:=$AUTOPILOT_MODEL_REVIEW}"
      _cxm=$(_codex_model_resolve "$AUTOPILOT_MASTER_MODEL")
      # No env BASH_*_TIMEOUT_MS prefix and no --max-turns: both are claude-CLI
      # knobs (bin/autopilot warns that managed-on-codex is experimental).
      : "${AUTOPILOT_AGENT_CMD_MASTER:=${_codex_base}${_cxm:+ --model $_cxm}}"
    fi
    # AUTOPILOT_CODEX_CMD is the CROSS profile's command (historical name).
    # Balanced Codex defaults it off; legacy/custom retains the older
    # second-provider inversion when Claude is installed. Only a claude-* review
    # model is threaded there; a Codex model name must never leak into Claude.
    # `+set` (not `:=`): an explicitly EMPTY AUTOPILOT_CODEX_CMD means "disable
    # cross-review" — the documented contract that codex_available() implements.
    # `:=` would treat that empty value as unset and re-derive the default,
    # silently re-enabling a pass (and its spend) the user turned off.
    if [[ "$AUTOPILOT_CODEX_PRESET" == "balanced" && -z "${AUTOPILOT_CODEX_CMD+set}" ]]; then
      # Pure Codex by default: do not auto-launch Claude as a second model.
      # An explicitly configured cross command is still honored.
      AUTOPILOT_CODEX_CMD=""
    elif [[ -z "${AUTOPILOT_CODEX_CMD+set}" ]]; then
      if command -v claude >/dev/null 2>&1; then
        case "$AUTOPILOT_MODEL_REVIEW" in
          claude-*) AUTOPILOT_CODEX_CMD="claude -p --output-format=stream-json --verbose --permission-mode bypassPermissions --model $AUTOPILOT_MODEL_REVIEW" ;;
          *)        AUTOPILOT_CODEX_CMD="claude -p --output-format=stream-json --verbose --permission-mode bypassPermissions" ;;
        esac
      else
        AUTOPILOT_CODEX_CMD=""
      fi
    fi
  else
    [[ -z "${AUTOPILOT_CODEX_CMD+set}" ]] && AUTOPILOT_CODEX_CMD="codex exec --json --sandbox ${AUTOPILOT_CODEX_SANDBOX:-danger-full-access}"
  fi

  # Research/plan decide what the fix is — root cause and plan — so they get the
  # frontier model; implement and review then execute that plan on Opus. Pin
  # AUTOPILOT_MODEL_RESEARCH to drop research back to a cheaper tier.
  : "${AUTOPILOT_MODEL_RESEARCH:=claude-fable-5-2}"
  # --effort / --agents are claude-CLI flags. Under codex the AGENT_CMD* vars are
  # already set above (`:=` no-ops) and its own matrix owns effort + subagents, so
  # these fragments are computed but never reach a codex command.
  local _eff_p _eff_r _eff_s _eff_m _agents_flag=""
  _eff_p=$(_claude_effort_flag "${AUTOPILOT_EFFORT:-}")
  _eff_r=$(_claude_effort_flag "${AUTOPILOT_EFFORT_REVIEW:-}")
  _eff_s=$(_claude_effort_flag "${AUTOPILOT_EFFORT_RESEARCH:-}")
  _eff_m=$(_claude_effort_flag "${AUTOPILOT_EFFORT_MASTER:-}")
  # `+set` (not `:=`): an explicitly EMPTY AUTOPILOT_RESEARCH_AGENTS means "pass
  # no --agents", the same disable-by-empty contract AUTOPILOT_CODEX_CMD uses.
  [[ -z "${AUTOPILOT_RESEARCH_AGENTS+set}" ]] \
    && AUTOPILOT_RESEARCH_AGENTS="$(_claude_research_agents_json 2>/dev/null || true)"
  if [[ -n "$AUTOPILOT_RESEARCH_AGENTS" ]]; then
    # The command string is eval'd by run_phase, so the payload rides in a
    # single-quoted word. A user-supplied JSON (or an exotic model name) may
    # contain an apostrophe, which would end that word early and scatter the
    # rest of the JSON across argv. Escape it the portable '\'' way — in an
    # unquoted assignment, where the backslashes mean what they look like
    # (inside double quotes bash would eat them and the escaping silently
    # becomes a no-op).
    local _ag="$AUTOPILOT_RESEARCH_AGENTS"
    _ag=${_ag//\'/\'\\\'\'}
    _agents_flag=" --agents '$_ag'"
  fi

  # Derived from the (possibly .autopilotrc-overridden) models, so setting
  # AUTOPILOT_MODEL / AUTOPILOT_MODEL_REVIEW in a repo's .autopilotrc takes effect.
  # (Under AUTOPILOT_AGENT=codex these are already set above and `:=` no-ops.)
  : "${AUTOPILOT_AGENT_CMD:=claude -p --output-format=stream-json --verbose --permission-mode bypassPermissions --model $AUTOPILOT_MODEL$_eff_p}"
  : "${AUTOPILOT_AGENT_CMD_REVIEW:=claude -p --output-format=stream-json --verbose --permission-mode bypassPermissions --model $AUTOPILOT_MODEL_REVIEW$_eff_r}"
  # Research profile (02-research, 03-plan). Under codex it mirrors the primary
  # command so the profile is always resolvable; the codex per-phase matrix in
  # lib/codex.sh still decides what actually runs.
  if [[ "$AUTOPILOT_AGENT" == "codex" ]]; then
    : "${AUTOPILOT_AGENT_CMD_RESEARCH:=$AUTOPILOT_AGENT_CMD}"
  else
    : "${AUTOPILOT_AGENT_CMD_RESEARCH:=claude -p --output-format=stream-json --verbose --permission-mode bypassPermissions --model $AUTOPILOT_MODEL_RESEARCH$_eff_s$_agents_flag}"
  fi
  # --managed master session: a conductor (status → step → classify), not a code
  # writer — so it tracks the cheaper review tier unless pinned. Both derivations
  # sit AFTER the rc source so a repo overriding AUTOPILOT_MODEL_REVIEW (or
  # AUTOPILOT_MASTER_MODEL itself) actually changes the master's model.
  # The env prefix scopes 2h Bash-tool timeouts to the master's own process: its
  # `autopilot step` calls block for a whole phase (implement can run an hour+),
  # and the default 10-min cap would auto-background a step mid-flight — the
  # master would then re-step against a still-running phase, exactly the race
  # the one-in-flight rule forbids. --max-turns 100 is the hard termination
  # backstop (steps are ~one tool call each; 100 is roomy) — combined with the
  # launcher's merged-state check, a looping master ends as exit 3, not forever.
  : "${AUTOPILOT_MASTER_MODEL:=$AUTOPILOT_MODEL_REVIEW}"
  : "${AUTOPILOT_AGENT_CMD_MASTER:=env BASH_DEFAULT_TIMEOUT_MS=7200000 BASH_MAX_TIMEOUT_MS=7200000 claude -p --output-format=stream-json --verbose --permission-mode bypassPermissions --max-turns 100 --model $AUTOPILOT_MASTER_MODEL$_eff_m}"

  # Clamp review cycles to a sane 1..3 (the phase ladder has three cycle slots).
  case "$AUTOPILOT_REVIEW_CYCLES" in
    ''|*[!0-9]*) AUTOPILOT_REVIEW_CYCLES=1 ;;
  esac
  [[ "$AUTOPILOT_REVIEW_CYCLES" -lt 1 ]] && AUTOPILOT_REVIEW_CYCLES=1
  [[ "$AUTOPILOT_REVIEW_CYCLES" -gt 3 ]] && AUTOPILOT_REVIEW_CYCLES=3
  case "$AUTOPILOT_REVIEW_MODE" in
    agent|inline|phased) ;;
    *) AUTOPILOT_REVIEW_MODE=agent ;;
  esac
  case "$AUTOPILOT_TEST_CONCURRENCY" in
    ''|*[!0-9]*|0) AUTOPILOT_TEST_CONCURRENCY=2 ;;
    *) [[ "$AUTOPILOT_TEST_CONCURRENCY" -le 8 ]] || AUTOPILOT_TEST_CONCURRENCY=8 ;;
  esac
  # Sanitize like AUTOPILOT_LOCK_POLL: garbage/0 falls back to the default.
  case "$AUTOPILOT_ENV_RESTART_WAIT" in (''|*[!0-9]*|0) AUTOPILOT_ENV_RESTART_WAIT=120 ;; esac

  export AUTOPILOT_WORKTREE_BASE AUTOPILOT_MODEL AUTOPILOT_AGENT_CMD \
         AUTOPILOT_MODEL_REVIEW AUTOPILOT_AGENT_CMD_REVIEW \
         AUTOPILOT_MODEL_RESEARCH AUTOPILOT_AGENT_CMD_RESEARCH \
         AUTOPILOT_EFFORT AUTOPILOT_EFFORT_REVIEW \
         AUTOPILOT_EFFORT_RESEARCH AUTOPILOT_EFFORT_MASTER \
         AUTOPILOT_RESEARCH_AGENTS \
         AUTOPILOT_RESEARCH_LOCATOR_MODEL AUTOPILOT_RESEARCH_ANALYST_MODEL \
         AUTOPILOT_RESEARCH_ROOTCAUSE_MODEL \
         AUTOPILOT_MASTER_MODEL AUTOPILOT_AGENT_CMD_MASTER \
         AUTOPILOT_AGENT AUTOPILOT_CODEX_CMD AUTOPILOT_CODEX_MODEL \
         AUTOPILOT_CODEX_PRICE_IN AUTOPILOT_CODEX_PRICE_OUT AUTOPILOT_CODEX_SANDBOX \
         AUTOPILOT_CODEX_PRESET AUTOPILOT_CODEX_BIN AUTOPILOT_CODEX_SOL_MODEL \
         AUTOPILOT_CODEX_DEEP_MODEL \
         AUTOPILOT_CODEX_TERRA_MODEL AUTOPILOT_CODEX_LUNA_MODEL \
         AUTOPILOT_TEST_CONCURRENCY \
         AUTOPILOT_BASE_REF \
         AUTOPILOT_SETUP_CMD AUTOPILOT_VERIFY_CMD AUTOPILOT_SYMLINKS \
         AUTOPILOT_MODE AUTOPILOT_DEFAULT_ACTION \
         AUTOPILOT_VISUAL AUTOPILOT_PROD_REPLAY AUTOPILOT_APP_CMD AUTOPILOT_REVIEW_CYCLES \
         AUTOPILOT_REVIEW_MODE AUTOPILOT_COMMIT_REVIEW \
         AUTOPILOT_VERIFY AUTOPILOT_HEALTHCHECK AUTOPILOT_APP_URL AUTOPILOT_BROWSER_CMD \
         AUTOPILOT_ENV_RESTART_CMD AUTOPILOT_ENV_RESTART_WAIT \
         AUTOPILOT_METRICS AUTOPILOT_METRICS_FILE AUTOPILOT_METRICS_SINK
}

# source_repo_resolve — resolve the caller's git context into the globals the
# pipeline needs: CWD (invocation dir, kept so relative plan paths resolve
# against it) and SOURCE_REPO (the PRIMARY checkout — worktrees are created
# from it, the verify-merge checks out main in it, and .autopilot-state/ lives
# there; `git worktree list` prints it first). `git rev-parse` handles
# subdirectories and linked worktrees (where .git is a file, not a directory).
# rc 1 (log_err) outside a git repo. Extracted verbatim from bin/autopilot so
# the verb layer (lib/verbs.sh) shares the exact classic derivation; the
# linked-worktree log_info goes to stdout as before — verb callers redirect it.
source_repo_resolve() {
  CWD="$(pwd)"
  SOURCE_REPO="$(git -C "$CWD" rev-parse --show-toplevel 2>/dev/null || true)"
  [[ -n "$SOURCE_REPO" ]] || { log_err "Run from inside a git repo (cwd: $CWD)"; return 1; }
  local _primary
  _primary="$(git -C "$CWD" worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')"
  if [[ -n "$_primary" && "$_primary" != "$SOURCE_REPO" ]]; then
    log_info "Invoked from linked worktree $SOURCE_REPO — using primary checkout $_primary as the source repo."
    SOURCE_REPO="$_primary"
  fi
}

config_project_name() {
  local url name
  if url=$(git config --get remote.origin.url 2>/dev/null) && [[ -n "$url" ]]; then
    name="${url##*/}"
    name="${name%.git}"
    echo "$name"
  else
    basename "$PWD"
  fi
}

# remote_exists [<repo-dir>] — true when an `origin` remote is configured.
# Autopilot works on local-only repos (no remote): worktrees branch from the
# local default branch and the final push/PR is skipped.
remote_exists() {
  git -C "${1:-$PWD}" remote get-url origin >/dev/null 2>&1
}

# default_branch [<repo-dir>]
# Returns the default branch (main, master, trunk, etc.). With an origin remote
# it uses `git symbolic-ref refs/remotes/origin/HEAD`. For a local-only repo it
# falls back to a local `main`/`master`, then the current branch. Pass a repo dir
# or rely on $PWD.
default_branch() {
  local repo="${1:-$PWD}" b
  b=$(git -C "$repo" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | sed 's@^origin/@@') || true
  if [[ -z "$b" ]] && remote_exists "$repo"; then
    # Try refreshing origin/HEAD from the remote (one-time cost per worktree).
    git -C "$repo" remote set-head origin --auto >/dev/null 2>&1 || true
    b=$(git -C "$repo" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | sed 's@^origin/@@') || true
  fi
  if [[ -z "$b" ]]; then
    # No origin/HEAD (local-only repo): prefer a local main/master, else the
    # current branch.
    if git -C "$repo" show-ref --verify --quiet refs/heads/main; then b=main
    elif git -C "$repo" show-ref --verify --quiet refs/heads/master; then b=master
    else b=$(git -C "$repo" rev-parse --abbrev-ref HEAD 2>/dev/null) || true; fi
  fi
  echo "${b:-main}"
}

# base_ref [<repo-dir>] — the ref new work branches from and review diffs against.
# `origin/<default-branch>` when an origin remote exists, otherwise the local
# `<default-branch>`. Centralizes the remote-vs-local choice for worktree creation,
# review base, and commit counting.
base_ref() {
  # An explicit base pins BOTH what this ticket branches from and what every
  # review diffs against. The factory sets it to a dependency's branch so a
  # stacked ticket can start before its parent's PR merges; because review
  # phases derive BASE_SHA from here, each review then sees only its own
  # ticket's commits instead of re-reviewing every parent in the stack.
  if [[ -n "${AUTOPILOT_BASE_REF:-}" ]]; then
    printf '%s' "$AUTOPILOT_BASE_REF"
    return 0
  fi
  local repo="${1:-$PWD}" b
  b=$(default_branch "$repo")
  if remote_exists "$repo"; then printf 'origin/%s' "$b"; else printf '%s' "$b"; fi
}

# prod_replay_enabled — true unless AUTOPILOT_PROD_REPLAY=off. In `auto` the
# 07r prompt itself decides whether the change reaches real traffic.
prod_replay_enabled() {
  [[ "${AUTOPILOT_PROD_REPLAY:-auto}" != "off" ]]
}

# visual_enabled — true unless AUTOPILOT_VISUAL=off. (`auto` and `on` both run the
# phase; the auto-vs-on self-gate is decided inside the visual-verify prompt.)
visual_enabled() {
  [[ "${AUTOPILOT_VISUAL:-auto}" != "off" ]]
}

# verify_enabled — true when the --verify pipeline is on in any mode.
# Legacy AUTOPILOT_VERIFY=on counts (and behaves as light — verify_full is false).
verify_enabled() {
  case "${AUTOPILOT_VERIFY:-off}" in
    on|light|full) return 0 ;;
    *) return 1 ;;
  esac
}

# verify_full — true only for the integration pipeline (merge into local main +
# verify cmd + attached env). Light mode skips every git op in the source repo.
verify_full() {
  [[ "${AUTOPILOT_VERIFY:-off}" == "full" ]]
}
