#!/usr/bin/env bats

load helpers

setup() {
  TMP="$(mktemp -d)"
  cd "$TMP"
  source "$LIB_DIR/config.sh"
}

teardown() {
  rm -rf "$TMP"
}

@test "config_load applies defaults when no .autopilotrc present" {
  config_load
  [ "${AUTOPILOT_WORKTREE_BASE}" = "$HOME/wt" ]
  [ -n "${AUTOPILOT_AGENT_CMD}" ]
  # Empty by design: each phase derives the check from the repo (docs/manifests),
  # scoped to the diff. Setting it pins one command instead.
  [ -z "${AUTOPILOT_VERIFY_CMD}" ]
  [ "${AUTOPILOT_MODE}" = "interactive" ]
  [ "${AUTOPILOT_DEFAULT_ACTION}" = "pr" ]
}

@test "config_load sources .autopilotrc from the repo root when run from a subdir" {
  git init -q
  echo 'AUTOPILOT_VERIFY_CMD="from-root"' > .autopilotrc
  mkdir -p sub/deep
  cd sub/deep
  config_load
  [ "${AUTOPILOT_VERIFY_CMD}" = "from-root" ]
}

@test "config_load sources local .autopilotrc when present" {
  cat > .autopilotrc <<EOF
AUTOPILOT_WORKTREE_BASE="/tmp/custom-wt"
AUTOPILOT_VERIFY_CMD="echo custom"
EOF
  config_load
  [ "${AUTOPILOT_WORKTREE_BASE}" = "/tmp/custom-wt" ]
  [ "${AUTOPILOT_VERIFY_CMD}" = "echo custom" ]
}

@test "config_load preserves caller-set env overrides" {
  export AUTOPILOT_WORKTREE_BASE="/override"
  config_load
  [ "${AUTOPILOT_WORKTREE_BASE}" = "/override" ]
}

@test "config_load defaults AUTOPILOT_MODEL to claude-opus-5-5" {
  config_load
  [ "${AUTOPILOT_MODEL}" = "claude-opus-5-5" ]
}

@test "config_load threads AUTOPILOT_MODEL into AUTOPILOT_AGENT_CMD" {
  config_load
  [[ "${AUTOPILOT_AGENT_CMD}" == *"claude-opus-5-5"* ]]
}

@test "config_load: AUTOPILOT_MODEL set in .autopilotrc reaches AUTOPILOT_AGENT_CMD" {
  echo 'AUTOPILOT_MODEL="claude-opus-5"' > .autopilotrc
  config_load
  [ "${AUTOPILOT_MODEL}" = "claude-opus-5" ]
  [[ "${AUTOPILOT_AGENT_CMD}" == *"--model claude-opus-5"* ]]
}

@test "config_load defaults AUTOPILOT_MODEL_REVIEW to claude-opus-5-5" {
  config_load
  [ "${AUTOPILOT_MODEL_REVIEW}" = "claude-opus-5-5" ]
}

@test "config_load threads AUTOPILOT_MODEL_REVIEW into AUTOPILOT_AGENT_CMD_REVIEW" {
  config_load
  [[ "${AUTOPILOT_AGENT_CMD_REVIEW}" == *"claude-opus-5-5"* ]]
}

@test "config_load preserves caller-set AUTOPILOT_MODEL_REVIEW" {
  export AUTOPILOT_MODEL_REVIEW="claude-haiku-4-5"
  config_load
  [ "${AUTOPILOT_MODEL_REVIEW}" = "claude-haiku-4-5" ]
  [[ "${AUTOPILOT_AGENT_CMD_REVIEW}" == *"claude-haiku-4-5"* ]]
}

@test "config_load defaults AUTOPILOT_REVIEW_CYCLES to 2 (re-review the fixer's output)" {
  config_load
  [ "${AUTOPILOT_REVIEW_CYCLES}" = "2" ]
}

@test "config_load clamps AUTOPILOT_REVIEW_CYCLES above 3 to 3" {
  export AUTOPILOT_REVIEW_CYCLES=9
  config_load
  [ "${AUTOPILOT_REVIEW_CYCLES}" = "3" ]
}

@test "config_load clamps non-numeric / below-1 AUTOPILOT_REVIEW_CYCLES to 1" {
  export AUTOPILOT_REVIEW_CYCLES=abc
  config_load
  [ "${AUTOPILOT_REVIEW_CYCLES}" = "1" ]
  export AUTOPILOT_REVIEW_CYCLES=0
  config_load
  [ "${AUTOPILOT_REVIEW_CYCLES}" = "1" ]
}

@test "config_load preserves a valid in-range AUTOPILOT_REVIEW_CYCLES" {
  export AUTOPILOT_REVIEW_CYCLES=3
  config_load
  [ "${AUTOPILOT_REVIEW_CYCLES}" = "3" ]
}

@test "config_load defaults AUTOPILOT_COMMIT_REVIEW to off" {
  config_load
  [ "${AUTOPILOT_COMMIT_REVIEW}" = "off" ]
}

@test "config_load preserves caller-set AUTOPILOT_COMMIT_REVIEW" {
  export AUTOPILOT_COMMIT_REVIEW=on
  config_load
  [ "${AUTOPILOT_COMMIT_REVIEW}" = "on" ]
}

@test "config_load defaults the --verify pipeline vars (off / empty / agent-browser)" {
  config_load
  [ "${AUTOPILOT_VERIFY}" = "off" ]
  [ -z "${AUTOPILOT_HEALTHCHECK}" ]
  [ -z "${AUTOPILOT_APP_URL}" ]
  [ "${AUTOPILOT_BROWSER_CMD}" = "agent-browser" ]
}

@test "verify_enabled true for on/light/full, false for off/unset" {
  ! AUTOPILOT_VERIFY=off verify_enabled
  AUTOPILOT_VERIFY=on    verify_enabled
  AUTOPILOT_VERIFY=light verify_enabled
  AUTOPILOT_VERIFY=full  verify_enabled
  ! AUTOPILOT_VERIFY=garbage verify_enabled
  ( unset AUTOPILOT_VERIFY; ! verify_enabled )
}

@test "verify_full true only for full (legacy on behaves as light)" {
  AUTOPILOT_VERIFY=full   verify_full
  ! AUTOPILOT_VERIFY=light verify_full
  ! AUTOPILOT_VERIFY=on    verify_full
  ! AUTOPILOT_VERIFY=off   verify_full
  ( unset AUTOPILOT_VERIFY; ! verify_full )
}

@test "config_load defaults AUTOPILOT_VISUAL to auto" {
  config_load
  [ "${AUTOPILOT_VISUAL}" = "auto" ]
}

@test "config_load defaults AUTOPILOT_PROD_REPLAY to auto and keeps a caller value" {
  config_load
  [ "${AUTOPILOT_PROD_REPLAY}" = "auto" ]
  export AUTOPILOT_PROD_REPLAY=off
  config_load
  [ "${AUTOPILOT_PROD_REPLAY}" = "off" ]
}

@test "prod_replay_enabled is false only for off" {
  AUTOPILOT_PROD_REPLAY=auto prod_replay_enabled
  ( unset AUTOPILOT_PROD_REPLAY; prod_replay_enabled )
  ! AUTOPILOT_PROD_REPLAY=off prod_replay_enabled
}

@test "config_load defaults AUTOPILOT_APP_CMD to empty" {
  config_load
  [ -z "${AUTOPILOT_APP_CMD}" ]
}

@test "config_load preserves caller-set AUTOPILOT_VISUAL" {
  export AUTOPILOT_VISUAL="off"
  config_load
  [ "${AUTOPILOT_VISUAL}" = "off" ]
}

@test "visual_enabled true for auto and on, false for off" {
  AUTOPILOT_VISUAL=auto visual_enabled
  AUTOPILOT_VISUAL=on   visual_enabled
  ! AUTOPILOT_VISUAL=off visual_enabled
}

@test "config_load defaults AUTOPILOT_CODEX_CMD to a codex invocation" {
  config_load
  [ "${AUTOPILOT_CODEX_CMD}" = "codex exec --json --sandbox danger-full-access" ]
}

@test "config_load preserves caller-set AUTOPILOT_CODEX_CMD" {
  export AUTOPILOT_CODEX_CMD="codex --custom"
  config_load
  [ "${AUTOPILOT_CODEX_CMD}" = "codex --custom" ]
}

@test "config_project_name uses git remote when available" {
  git init -q
  git remote add origin git@github.com:foo/my-cool-repo.git
  run config_project_name
  [ "$output" = "my-cool-repo" ]
}

@test "config_project_name falls back to dir basename without remote" {
  git init -q
  run config_project_name
  [ -n "$output" ]
}

# --- remote_exists / local-repo support ---------------------------------------

@test "remote_exists is false without an origin remote" {
  git init -q
  run remote_exists
  [ "$status" -ne 0 ]
}

@test "remote_exists is true with an origin remote" {
  git init -q
  git remote add origin git@github.com:foo/bar.git
  run remote_exists
  [ "$status" -eq 0 ]
}

# portable git init on an explicit initial branch (git < 2.28 has no `init -b`)
_git_init_on() {
  git init -q
  git symbolic-ref HEAD "refs/heads/$1"
  git config user.email t@t.t; git config user.name t
  git commit -q --allow-empty -m init
}

@test "default_branch falls back to local main without an origin remote" {
  _git_init_on main
  run default_branch
  [ "$output" = "main" ]
}

@test "default_branch uses local master when that is the default and no origin" {
  _git_init_on master
  run default_branch
  [ "$output" = "master" ]
}

@test "default_branch uses the current branch when no origin and no main/master" {
  _git_init_on dev
  run default_branch
  [ "$output" = "dev" ]
}

@test "base_ref is the local default branch without an origin remote" {
  _git_init_on main
  run base_ref
  [ "$output" = "main" ]
}

@test "base_ref is origin-qualified when an origin remote exists" {
  _git_init_on main
  git remote add origin git@github.com:foo/bar.git
  run base_ref
  [ "$output" = "origin/main" ]
}

@test "config_load normalizes AUTOPILOT_REVIEW_MODE (default agent, garbage → agent)" {
  ( unset AUTOPILOT_REVIEW_MODE; config_load; [ "$AUTOPILOT_REVIEW_MODE" = "agent" ] )
  ( export AUTOPILOT_REVIEW_MODE=banana; config_load; [ "$AUTOPILOT_REVIEW_MODE" = "agent" ] )
  ( export AUTOPILOT_REVIEW_MODE=inline; config_load; [ "$AUTOPILOT_REVIEW_MODE" = "inline" ] )
  ( export AUTOPILOT_REVIEW_MODE=phased; config_load; [ "$AUTOPILOT_REVIEW_MODE" = "phased" ] )
}

# --- AUTOPILOT_AGENT: claude|codex seam ----------------------------------------

@test "config_load normalizes AUTOPILOT_AGENT (default claude, garbage → claude)" {
  ( unset AUTOPILOT_AGENT; config_load; [ "$AUTOPILOT_AGENT" = "claude" ] )
  ( export AUTOPILOT_AGENT=banana; config_load; [ "$AUTOPILOT_AGENT" = "claude" ] )
  ( export AUTOPILOT_AGENT=codex;  config_load; [ "$AUTOPILOT_AGENT" = "codex" ] )
  ( export AUTOPILOT_AGENT=claude; config_load; [ "$AUTOPILOT_AGENT" = "claude" ] )
}

@test "AUTOPILOT_AGENT=claude keeps the claude command derivations byte-identical" {
  export AUTOPILOT_AGENT=claude
  config_load
  [ "$AUTOPILOT_AGENT_CMD" = "claude -p --output-format=stream-json --verbose --permission-mode bypassPermissions --model claude-opus-5-5" ]
  [ "$AUTOPILOT_CODEX_CMD" = "codex exec --json --sandbox danger-full-access" ]
}

@test "AUTOPILOT_AGENT=codex derives codex-shaped CMD / CMD_REVIEW / CMD_MASTER" {
  export AUTOPILOT_AGENT=codex
  config_load
  # Default sandbox is danger-full-access: parity with the claude path's
  # bypassPermissions. workspace-write has no network, which breaks the
  # browser-verify agent (localhost), implement (dep installs), and research.
  [ "$AUTOPILOT_CODEX_SANDBOX" = "danger-full-access" ]
  [[ "$AUTOPILOT_AGENT_CMD" == "codex exec --json --sandbox danger-full-access"* ]]
  [[ "$AUTOPILOT_AGENT_CMD_REVIEW" == "codex exec --json --sandbox danger-full-access"* ]]
  [[ "$AUTOPILOT_AGENT_CMD_MASTER" == "codex exec --json --sandbox danger-full-access"* ]]
  [ "$AUTOPILOT_CODEX_PRESET" = "balanced" ]
  [[ "$AUTOPILOT_AGENT_CMD" == *"--model gpt-5.6-sol"* ]]
  [[ "$AUTOPILOT_AGENT_CMD_REVIEW" == *"--model gpt-5.6-terra"* ]]
  [[ "$AUTOPILOT_AGENT_CMD_MASTER" == *"--model gpt-5.6-luna"* ]]
}

@test "AUTOPILOT_CODEX_SANDBOX override threads into every codex command" {
  export AUTOPILOT_AGENT=codex AUTOPILOT_CODEX_SANDBOX=workspace-write
  config_load
  [[ "$AUTOPILOT_AGENT_CMD" == "codex exec --json --sandbox workspace-write"* ]]
  [[ "$AUTOPILOT_AGENT_CMD_REVIEW" == "codex exec --json --sandbox workspace-write"* ]]
  [[ "$AUTOPILOT_AGENT_CMD_MASTER" == "codex exec --json --sandbox workspace-write"* ]]
}

@test "AUTOPILOT_AGENT=codex: balanced preset pins its phase-tier models" {
  export AUTOPILOT_AGENT=codex
  config_load
  [[ "$AUTOPILOT_AGENT_CMD" != *claude-* ]]
  [[ "$AUTOPILOT_AGENT_CMD_REVIEW" != *claude-* ]]
  [[ "$AUTOPILOT_AGENT_CMD_MASTER" != *claude-* ]]
  [[ "$AUTOPILOT_AGENT_CMD" == *"--model gpt-5.6-sol"* ]]
  [[ "$AUTOPILOT_AGENT_CMD_REVIEW" == *"--model gpt-5.6-terra"* ]]
  [[ "$AUTOPILOT_AGENT_CMD_MASTER" == *"--model gpt-5.6-luna"* ]]
}

@test "AUTOPILOT_AGENT=codex threads AUTOPILOT_CODEX_MODEL into all three commands" {
  export AUTOPILOT_AGENT=codex AUTOPILOT_CODEX_MODEL=gpt-5.5
  config_load
  [[ "$AUTOPILOT_AGENT_CMD" == *"--model gpt-5.5"* ]]
  [[ "$AUTOPILOT_AGENT_CMD_REVIEW" == *"--model gpt-5.5"* ]]
  [[ "$AUTOPILOT_AGENT_CMD_MASTER" == *"--model gpt-5.5"* ]]
}

@test "AUTOPILOT_AGENT=codex: a non-claude AUTOPILOT_MODEL passes through as --model" {
  export AUTOPILOT_AGENT=codex AUTOPILOT_MODEL=gpt-6-codex
  config_load
  [[ "$AUTOPILOT_AGENT_CMD" == *"--model gpt-6-codex"* ]]
}

@test "AUTOPILOT_AGENT=codex: user override of AUTOPILOT_AGENT_CMD wins" {
  export AUTOPILOT_AGENT=codex
  export AUTOPILOT_AGENT_CMD="my-custom-agent --flag"
  config_load
  [ "$AUTOPILOT_AGENT_CMD" = "my-custom-agent --flag" ]
}

@test "AUTOPILOT_AGENT=codex set in .autopilotrc takes effect" {
  echo 'AUTOPILOT_AGENT=codex' > .autopilotrc
  config_load
  [ "$AUTOPILOT_AGENT" = "codex" ]
  [[ "$AUTOPILOT_AGENT_CMD" == "codex exec"* ]]
}

@test "AUTOPILOT_AGENT=codex balanced preset never auto-launches claude cross-review" {
  mkdir -p "$TMP/stub"
  printf '#!/bin/sh\nexit 0\n' > "$TMP/stub/claude"
  chmod +x "$TMP/stub/claude"
  export AUTOPILOT_AGENT=codex
  PATH="$TMP/stub:$PATH" config_load
  [ "$AUTOPILOT_CODEX_PRESET" = "balanced" ]
  [ -z "$AUTOPILOT_CODEX_CMD" ]
}

@test "AUTOPILOT_AGENT=codex: non-claude review model does not leak into the claude cross command" {
  mkdir -p "$TMP/stub"
  printf '#!/bin/sh\nexit 0\n' > "$TMP/stub/claude"
  chmod +x "$TMP/stub/claude"
  export AUTOPILOT_AGENT=codex AUTOPILOT_MODEL_REVIEW=gpt-5.5-mini
  PATH="$TMP/stub:$PATH" config_load
  [[ "$AUTOPILOT_CODEX_CMD" == "claude -p"* ]]
  [[ "$AUTOPILOT_CODEX_CMD" != *gpt-5.5-mini* ]]
}

@test "AUTOPILOT_AGENT=codex: cross seam defaults empty (disabled) when claude is absent" {
  # /usr/bin:/bin carries git/sed/jq deps but no claude binary.
  run bash -c "PATH=/usr/bin:/bin; cd '$TMP'; source '$LIB_DIR/config.sh'
    export AUTOPILOT_AGENT=codex; config_load
    printf '%s' \"\$AUTOPILOT_CODEX_CMD\""
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "AUTOPILOT_AGENT=codex: caller-set AUTOPILOT_CODEX_CMD wins over the inversion" {
  export AUTOPILOT_AGENT=codex
  export AUTOPILOT_CODEX_CMD="codex exec --json"
  config_load
  [ "$AUTOPILOT_CODEX_CMD" = "codex exec --json" ]
}

@test "config_load falls back to the primary checkout's .autopilotrc from a linked worktree" {
  git init -q
  git config user.email t@t.t; git config user.name t
  git commit -q --allow-empty -m init
  echo 'AUTOPILOT_VERIFY_CMD="from-primary-rc"' > .autopilotrc   # untracked
  git worktree add "$TMP/wt-feat" -b feat HEAD >/dev/null 2>&1
  cd "$TMP/wt-feat"
  config_load
  [ "${AUTOPILOT_VERIFY_CMD}" = "from-primary-rc" ]
}

@test "explicitly empty AUTOPILOT_CODEX_CMD disables cross-review (not re-derived)" {
  # `:=` would treat empty as unset and silently re-enable the pass (and its
  # spend); the documented contract is "empty disables". Both agent paths.
  export AUTOPILOT_CODEX_CMD=""
  config_load
  [ -z "$AUTOPILOT_CODEX_CMD" ]
  export AUTOPILOT_AGENT=codex AUTOPILOT_CODEX_CMD=""
  config_load
  [ -z "$AUTOPILOT_CODEX_CMD" ]
}

@test "unset AUTOPILOT_CODEX_CMD still derives its per-agent default" {
  ( unset AUTOPILOT_CODEX_CMD; config_load; [ "$AUTOPILOT_CODEX_CMD" = "codex exec --json --sandbox danger-full-access" ] )
}

@test "caller env beats a plain assignment in .autopilotrc (precedence contract)" {
  # An rc is a project default, not an override of an explicit VAR=x invocation.
  cat > .autopilotrc <<'RC'
AUTOPILOT_AGENT=codex
AUTOPILOT_MODEL="claude-opus-5"
AUTOPILOT_VERIFY_CMD="from-rc"
RC
  run bash -c "cd '$TMP'
    export AUTOPILOT_AGENT=claude AUTOPILOT_MODEL=claude-fable-5
    source '$LIB_DIR/config.sh'
    config_load
    echo \"agent=\$AUTOPILOT_AGENT model=\$AUTOPILOT_MODEL verify=\$AUTOPILOT_VERIFY_CMD\""
  [ "$status" -eq 0 ]
  [[ "$output" == *"agent=claude"* ]]         # caller wins
  [[ "$output" == *"model=claude-fable-5"* ]] # caller wins
  [[ "$output" == *"verify=from-rc"* ]]       # untouched rc setting survives
}

@test "caller command values with quotes stay literal and never cross eval" {
  cat > .autopilotrc <<'RC'
AUTOPILOT_AGENT_CMD="from-rc"
RC
  value="codex exec --json --label don't-re-eval \$(touch $TMP/must-not-exist)"
  run env AUTOPILOT_AGENT_CMD="$value" bash -c '
    cd "$1" || exit 9
    source "$2"
    config_load
    printf "%s" "$AUTOPILOT_AGENT_CMD"
  ' _ "$TMP" "$LIB_DIR/config.sh"
  [ "$status" -eq 0 ]
  [ "$output" = "$value" ]
  [ ! -e "$TMP/must-not-exist" ]
}

@test "managed test concurrency defaults to 2 and clamps invalid or excessive values" {
  ( unset AUTOPILOT_TEST_CONCURRENCY; config_load; [ "$AUTOPILOT_TEST_CONCURRENCY" = "2" ] )
  ( export AUTOPILOT_TEST_CONCURRENCY=nope; config_load; [ "$AUTOPILOT_TEST_CONCURRENCY" = "2" ] )
  ( export AUTOPILOT_TEST_CONCURRENCY=99; config_load; [ "$AUTOPILOT_TEST_CONCURRENCY" = "8" ] )
  ( export AUTOPILOT_TEST_CONCURRENCY=3; config_load; [ "$AUTOPILOT_TEST_CONCURRENCY" = "3" ] )
}

@test "research profile: defaults to Fable regardless of the review tier, with effort + pinned subagents" {
  ( unset AUTOPILOT_MODEL_RESEARCH AUTOPILOT_AGENT_CMD_RESEARCH
    export AUTOPILOT_MODEL_REVIEW=claude-sonnet-5
    config_load
    [ "$AUTOPILOT_MODEL_RESEARCH" = "claude-fable-5-2" ]
    [[ "$AUTOPILOT_AGENT_CMD_RESEARCH" == *"--model claude-fable-5-2"* ]]
    [[ "$AUTOPILOT_AGENT_CMD_RESEARCH" == *"--effort medium"* ]]
    [[ "$AUTOPILOT_AGENT_CMD_RESEARCH" == *"--agents "* ]] )
}

@test "research profile: a pinned AUTOPILOT_MODEL_RESEARCH wins over the Fable default" {
  ( unset AUTOPILOT_AGENT_CMD_RESEARCH
    export AUTOPILOT_MODEL_RESEARCH=claude-sonnet-5-5
    config_load
    [[ "$AUTOPILOT_AGENT_CMD_RESEARCH" == *"--model claude-sonnet-5-5"* ]] )
}

@test "research subagent JSON is valid and pins locator/analyst/rootcause models" {
  ( unset AUTOPILOT_RESEARCH_AGENTS
    config_load
    printf '%s' "$AUTOPILOT_RESEARCH_AGENTS" | jq -e '
      (.["ap-locator"].model == "haiku")
      and (.["ap-patterns"].model == "sonnet")
      and (.["ap-analyst"].model == "sonnet")
      and (.["ap-rootcause"].model == "inherit")' >/dev/null )
  ( unset AUTOPILOT_RESEARCH_AGENTS
    export AUTOPILOT_RESEARCH_ROOTCAUSE_MODEL=claude-fable-5-1
    config_load
    printf '%s' "$AUTOPILOT_RESEARCH_AGENTS" \
      | jq -e '.["ap-rootcause"].model == "claude-fable-5-1"' >/dev/null )
}

@test "research subagent models are overridable and an empty AUTOPILOT_RESEARCH_AGENTS drops --agents" {
  ( unset AUTOPILOT_RESEARCH_AGENTS
    export AUTOPILOT_RESEARCH_LOCATOR_MODEL=sonnet AUTOPILOT_RESEARCH_ANALYST_MODEL=claude-opus-5
    config_load
    printf '%s' "$AUTOPILOT_RESEARCH_AGENTS" \
      | jq -e '(.["ap-locator"].model == "sonnet") and (.["ap-analyst"].model == "claude-opus-5")' >/dev/null )
  # Explicitly empty means "no --agents", not "re-derive the default".
  ( export AUTOPILOT_RESEARCH_AGENTS=""
    config_load
    [ -z "$AUTOPILOT_RESEARCH_AGENTS" ]
    [[ "$AUTOPILOT_AGENT_CMD_RESEARCH" != *"--agents"* ]] )
}

@test "the --agents payload survives eval as a single argv word" {
  ( unset AUTOPILOT_RESEARCH_AGENTS AUTOPILOT_AGENT_CMD_RESEARCH
    config_load
    eval "set -- $AUTOPILOT_AGENT_CMD_RESEARCH"
    # Last word is the JSON blob, intact — not split on its spaces.
    printf '%s' "${!#}" | jq -e 'has("ap-locator") and has("ap-analyst")' >/dev/null )
}

@test "effort levels are validated: garbage omits the flag entirely" {
  ( export AUTOPILOT_EFFORT=xhigh; config_load
    [[ "$AUTOPILOT_AGENT_CMD" == *"--effort xhigh"* ]] )
  ( export AUTOPILOT_EFFORT="nope; rm -rf /"; config_load
    [[ "$AUTOPILOT_AGENT_CMD" != *"--effort"* ]] )
  # Primary and review default to the CLI's own effort (no flag).
  ( unset AUTOPILOT_EFFORT AUTOPILOT_EFFORT_REVIEW AUTOPILOT_AGENT_CMD AUTOPILOT_AGENT_CMD_REVIEW
    config_load
    [[ "$AUTOPILOT_AGENT_CMD" != *"--effort"* ]]
    [[ "$AUTOPILOT_AGENT_CMD_REVIEW" != *"--effort"* ]] )
  ( unset AUTOPILOT_AGENT_CMD_MASTER; config_load
    [[ "$AUTOPILOT_AGENT_CMD_MASTER" == *"--effort medium"* ]] )
}

@test "codex research profile stays codex-shaped: no claude --effort or --agents leak" {
  ( export AUTOPILOT_AGENT=codex
    unset AUTOPILOT_AGENT_CMD_RESEARCH
    config_load
    [[ "$AUTOPILOT_AGENT_CMD_RESEARCH" == *"codex"* ]]
    [[ "$AUTOPILOT_AGENT_CMD_RESEARCH" != *"--agents"* ]]
    [[ "$AUTOPILOT_AGENT_CMD_RESEARCH" != *"--effort"* ]] )
}

@test "an apostrophe in the research agents payload cannot break out of the eval'd word" {
  ( export AUTOPILOT_RESEARCH_AGENTS='{"ap-x":{"description":"it'"'"'s fine","model":"haiku","prompt":"p"}}'
    config_load
    eval "set -- $AUTOPILOT_AGENT_CMD_RESEARCH"
    printf '%s' "${!#}" | jq -e '.["ap-x"].description == "it'"'"'s fine"' >/dev/null )
}

@test "AUTOPILOT_BASE_REF pins the branch/diff base, overriding the default branch" {
  git init -q; git commit -q --allow-empty -m init; git branch -M main
  ( unset AUTOPILOT_BASE_REF; config_load; [ "$(base_ref "$PWD")" = main ] )
  ( export AUTOPILOT_BASE_REF="feature/tra-1942-parent"; config_load
    [ "$(base_ref "$PWD")" = "feature/tra-1942-parent" ] )
  # An explicit base wins over an origin remote too — stacked work branches from
  # the parent's branch, not origin/main.
  git remote add origin https://example.invalid/x.git
  ( export AUTOPILOT_BASE_REF="feature/tra-1942-parent"; config_load
    [ "$(base_ref "$PWD")" = "feature/tra-1942-parent" ] )
  ( unset AUTOPILOT_BASE_REF; config_load; [ "$(base_ref "$PWD")" = "origin/main" ] )
}
