#!/usr/bin/env bash
# Config loader. Precedence: caller env > .autopilotrc > defaults.

config_load() {
  : "${AUTOPILOT_WORKTREE_BASE:=$HOME/wt}"
  : "${AUTOPILOT_MODEL:=claude-opus-4-8}"
  # Review-cycle phases (reviewer/adversary/fixer) run on a cheaper model than the
  # primary implement/plan model — they critique and patch an existing diff, which
  # doesn't need the frontier tier. This is the main cost lever for the 05x loop.
  : "${AUTOPILOT_MODEL_REVIEW:=claude-opus-4-8}"
  # NOTE: AUTOPILOT_AGENT_CMD / AUTOPILOT_AGENT_CMD_REVIEW are derived *after* the
  # .autopilotrc source below, so a repo setting AUTOPILOT_MODEL actually changes the
  # model the agent runs.
  : "${AUTOPILOT_CODEX_CMD:=codex exec --json --full-auto}"
  : "${AUTOPILOT_SETUP_CMD:=}"
  : "${AUTOPILOT_VERIFY_CMD:=make check test}"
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
  # Command to launch the app for visual verification. Empty → the agent uses the
  # project's run skill / dev script.
  : "${AUTOPILOT_APP_CMD:=}"
  # --verify pipeline: after review, compose+harden a test plan, merge into
  # LOCAL main (guarded, WIP-safe, instance-locked), then drive agent-browser /
  # API calls through the plan against the dev env, then PR.
  #   off   — disabled (default without the flag)
  #   light — skip AUTOPILOT_VERIFY_CMD on the merged main; go straight to the
  #           env/browser run (bare --verify; legacy value "on" behaves as light)
  #   full  — run AUTOPILOT_VERIFY_CMD on the merged main first, rolling the
  #           merge back if it fails (--verify=full)
  : "${AUTOPILOT_VERIFY:=off}"
  : "${AUTOPILOT_HEALTHCHECK:=}"          # command that exits 0 when the env is up
  : "${AUTOPILOT_APP_URL:=}"              # base URL agent-browser drives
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
  fi

  # Derived from the (possibly .autopilotrc-overridden) models, so setting
  # AUTOPILOT_MODEL / AUTOPILOT_MODEL_REVIEW in a repo's .autopilotrc takes effect.
  : "${AUTOPILOT_AGENT_CMD:=claude -p --output-format=stream-json --verbose --permission-mode bypassPermissions --model $AUTOPILOT_MODEL}"
  : "${AUTOPILOT_AGENT_CMD_REVIEW:=claude -p --output-format=stream-json --verbose --permission-mode bypassPermissions --model $AUTOPILOT_MODEL_REVIEW}"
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
  : "${AUTOPILOT_AGENT_CMD_MASTER:=env BASH_DEFAULT_TIMEOUT_MS=7200000 BASH_MAX_TIMEOUT_MS=7200000 claude -p --output-format=stream-json --verbose --permission-mode bypassPermissions --max-turns 100 --model $AUTOPILOT_MASTER_MODEL}"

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
  # Sanitize like AUTOPILOT_LOCK_POLL: garbage/0 falls back to the default.
  case "$AUTOPILOT_ENV_RESTART_WAIT" in (''|*[!0-9]*|0) AUTOPILOT_ENV_RESTART_WAIT=120 ;; esac

  export AUTOPILOT_WORKTREE_BASE AUTOPILOT_MODEL AUTOPILOT_AGENT_CMD \
         AUTOPILOT_MODEL_REVIEW AUTOPILOT_AGENT_CMD_REVIEW \
         AUTOPILOT_MASTER_MODEL AUTOPILOT_AGENT_CMD_MASTER \
         AUTOPILOT_CODEX_CMD \
         AUTOPILOT_SETUP_CMD AUTOPILOT_VERIFY_CMD AUTOPILOT_SYMLINKS \
         AUTOPILOT_MODE AUTOPILOT_DEFAULT_ACTION \
         AUTOPILOT_VISUAL AUTOPILOT_APP_CMD AUTOPILOT_REVIEW_CYCLES \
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
  local repo="${1:-$PWD}" b
  b=$(default_branch "$repo")
  if remote_exists "$repo"; then printf 'origin/%s' "$b"; else printf '%s' "$b"; fi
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

# verify_full — true only for the full pipeline (merge into local main + verify
# cmd before the browser run). Light mode skips every git op in the source repo.
verify_full() {
  [[ "${AUTOPILOT_VERIFY:-off}" == "full" ]]
}
