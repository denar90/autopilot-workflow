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

@test "config_load defaults AUTOPILOT_MODEL to claude-opus-4-8" {
  config_load
  [ "${AUTOPILOT_MODEL}" = "claude-opus-4-8" ]
}

@test "config_load threads AUTOPILOT_MODEL into AUTOPILOT_AGENT_CMD" {
  config_load
  [[ "${AUTOPILOT_AGENT_CMD}" == *"claude-opus-4-8"* ]]
}

@test "config_load: AUTOPILOT_MODEL set in .autopilotrc reaches AUTOPILOT_AGENT_CMD" {
  echo 'AUTOPILOT_MODEL="claude-opus-5"' > .autopilotrc
  config_load
  [ "${AUTOPILOT_MODEL}" = "claude-opus-5" ]
  [[ "${AUTOPILOT_AGENT_CMD}" == *"--model claude-opus-5"* ]]
}

@test "config_load defaults AUTOPILOT_MODEL_REVIEW to claude-opus-4-8" {
  config_load
  [ "${AUTOPILOT_MODEL_REVIEW}" = "claude-opus-4-8" ]
}

@test "config_load threads AUTOPILOT_MODEL_REVIEW into AUTOPILOT_AGENT_CMD_REVIEW" {
  config_load
  [[ "${AUTOPILOT_AGENT_CMD_REVIEW}" == *"claude-opus-4-8"* ]]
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
  [ "${AUTOPILOT_CODEX_CMD}" = "codex exec --json --full-auto" ]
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
  [ "$AUTOPILOT_AGENT_CMD" = "claude -p --output-format=stream-json --verbose --permission-mode bypassPermissions --model claude-opus-4-8" ]
  [ "$AUTOPILOT_CODEX_CMD" = "codex exec --json --full-auto" ]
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
}

@test "AUTOPILOT_CODEX_SANDBOX override threads into every codex command" {
  export AUTOPILOT_AGENT=codex AUTOPILOT_CODEX_SANDBOX=workspace-write
  config_load
  [[ "$AUTOPILOT_AGENT_CMD" == "codex exec --json --sandbox workspace-write"* ]]
  [[ "$AUTOPILOT_AGENT_CMD_REVIEW" == "codex exec --json --sandbox workspace-write"* ]]
  [[ "$AUTOPILOT_AGENT_CMD_MASTER" == "codex exec --json --sandbox workspace-write"* ]]
}

@test "AUTOPILOT_AGENT=codex: claude-default model names do not leak into codex commands" {
  export AUTOPILOT_AGENT=codex
  config_load
  [[ "$AUTOPILOT_AGENT_CMD" != *claude-* ]]
  [[ "$AUTOPILOT_AGENT_CMD_REVIEW" != *claude-* ]]
  [[ "$AUTOPILOT_AGENT_CMD_MASTER" != *claude-* ]]
  # AUTOPILOT_CODEX_MODEL defaults empty → --model omitted, codex uses its own default
  [[ "$AUTOPILOT_AGENT_CMD" != *"--model"* ]]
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

@test "AUTOPILOT_AGENT=codex inverts the cross seam to claude when claude is on PATH" {
  mkdir -p "$TMP/stub"
  printf '#!/bin/sh\nexit 0\n' > "$TMP/stub/claude"
  chmod +x "$TMP/stub/claude"
  export AUTOPILOT_AGENT=codex
  PATH="$TMP/stub:$PATH" config_load
  [[ "$AUTOPILOT_CODEX_CMD" == "claude -p --output-format=stream-json"* ]]
  # default review model is a claude-* name → threaded into the cross command
  [[ "$AUTOPILOT_CODEX_CMD" == *"--model claude-opus-4-8"* ]]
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
  ( unset AUTOPILOT_CODEX_CMD; config_load; [ "$AUTOPILOT_CODEX_CMD" = "codex exec --json --full-auto" ] )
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
