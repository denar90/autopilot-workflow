#!/usr/bin/env bash
# Pipeline step functions — the classic loop's stage blocks, one function per
# stage, extracted VERBATIM from bin/autopilot. bin/autopilot calls them in
# sequence; a later `autopilot step <phase>` verb can invoke single stages.
#
# Conventions (deliberate — behavior must stay identical to the old inline code):
#   - Each function contains its FULL original block: the `need <marker>` gate
#     AND the `mark_phase <marker>` live INSIDE the function, so a call is
#     always resume-safe — it no-ops once its phase is already done.
#   - Fatal paths keep the original `exit 1` (NOT `return 1`). Called in
#     sequence position from the classic loop this is byte-identical to the
#     old inline blocks. A verb layer MAY run a step in a subshell to convert
#     exits into reportable return codes — EXCEPT the carve-out below.
#   - Shared variables (REVIEW_PATH, vbase/vhead, VMAIN, vorig, vbackup,
#     PLAN_PATH, …) stay plain/global on purpose — exactly as they were when
#     the blocks ran at the top level. Each function's comment carries a
#     one-line io inventory (reads / sets / exports) of the block itself.
#
# Caller REQUIREMENTS — any entrypoint dispatching these steps must satisfy
# all of these (the classic loop in bin/autopilot does):
#   - Traps first: the exit-1 convention is only safe because bin/autopilot
#     installs the EXIT and INT/TERM traps (verify-lock release via
#     verify_lock_release_if_held + the restart_ready backstop) BEFORE any
#     step runs. A new entrypoint dispatching steps MUST install equivalent
#     traps, or an exit-1 path leaks the verify lock and leaves a stale
#     "restarting" broadcast.
#   - step_local_merge MUST NOT be subshelled. A subshell resets the EXIT/INT
#     traps, and VERIFY_LOCK_REPO set in the child never reaches the parent's
#     traps — so every exit-1 path inside the merge would leak the verify
#     lock, and other instances see the (live) verb pid in owner, so
#     stale-lock reclaim never fires. A verb layer has two sound options:
#       (a) run step_local_merge in the verb's top-level shell with the same
#           EXIT/INT release traps installed; or
#       (b) hoist verify_lock_acquire / restart_announce / verify_lock_release
#           into the verb layer (top-level shell) around a subshelled merge
#           body.
#   - Broadcast pid scoping across processes: restart_announce records $$ and
#     restart_ready flips ONLY our own announcement (pid == $$). Running
#     step_local_merge and step_env_verify as separate verb invocations
#     (different pids) means env_verify can never flip the announcement the
#     merge process made — and a classic EXIT trap in the merge process would
#     flip it to ready AT EXIT, before the env reload, collapsing the very
#     protection window the announce exists for. A per-step verb must either
#     keep announce→ready inside one process or own the announcement
#     lifecycle itself in the dispatching shell.
#
# Requires every other lib/*.sh sourced first, the globals bin/autopilot sets
# before the pipeline starts (WT, TICKET, SOURCE_REPO, INPUT, PLAN_SRC…), and
# the caller-installed traps described above (the exit-1 convention depends
# on them).

# Plan-file mode: create+seed the worktree, then jump straight to implement.
# The supplied plan is pre-approved, so there is no plan checkpoint.
# io: reads PLAN_SRC SOURCE_REPO (plan_setup_worktree exports WT).
step_plan_setup() {                # marker: plan_approved (plan-file mode)
  if need plan_approved; then
    plan_setup_worktree "$PLAN_SRC" "$SOURCE_REPO"
    mark_phase plan_approved
  fi
}

# io: reads INPUT SOURCE_REPO (phase01_worktree exports WT).
step_worktree() {                  # marker: worktree_done
  if need worktree_done; then
    phase01_worktree "$INPUT" "$SOURCE_REPO"
    mark_phase worktree_done
  fi
}

# io: none of its own (run_phase only).
step_research() {                  # marker: research_done
  if need research_done; then
    run_phase 02-research research || { log_err "research phase failed — stopping."; exit 1; }
    mark_phase research_done
  fi
}

# io: none of its own (run_phase only).
step_plan() {                      # marker: plan_done
  if need plan_done; then
    run_phase 03-plan research || { log_err "plan phase failed — stopping."; exit 1; }
    mark_phase plan_done
  fi
}

# io: reads WT; sets+exports PLAN_PATH.
step_plan_approved() {             # marker: plan_approved
  if need plan_approved; then
    PLAN_PATH=$(jq -r .plan_path "$WT/.autopilot/state.json")
    export PLAN_PATH
    checkpoint_plan "$WT/$PLAN_PATH"
    mark_phase plan_approved
  fi
}

# io: reads WT AUTOPILOT_VERIFY_CMD; sets impl_base impl_commits;
# sets+exports PLAN_PATH VERIFY_CMD BASE_SHA.
step_implement() {                 # marker: implement_done
  if need implement_done; then
    PLAN_PATH=$(jq -r .plan_path "$WT/.autopilot/state.json")
    export PLAN_PATH
    export VERIFY_CMD="$AUTOPILOT_VERIFY_CMD"
    # The prompt's pre-existing-failure rule re-runs checks against the base to
    # prove a failure isn't ours, so it needs the base SHA.
    BASE_SHA=$(git -C "$WT" merge-base "$(base_ref "$WT")" HEAD 2>/dev/null || echo "")
    export BASE_SHA
    run_phase 04-implement || { log_err "implement phase failed — stopping."; exit 1; }
    # Guard: implement must produce real work. If it exits 0 but leaves zero commits
    # over the base (e.g. the agent was interrupted and the CLI exited cleanly), do
    # NOT mark it done — otherwise resume skips ahead and review runs an empty diff.
    impl_base=$(base_ref "$WT")
    impl_commits=$(git -C "$WT" rev-list --count "${impl_base}..HEAD" 2>/dev/null || echo 0)
    if [[ "$impl_commits" -lt 1 ]]; then
      log_err "implement finished with 0 commits over ${impl_base} — likely interrupted or incomplete. Not advancing; re-run to retry."
      exit 1
    fi
    mark_phase implement_done
  fi
}

# Per-commit review (opt-in, AUTOPILOT_COMMIT_REVIEW=on): review each new commit
# individually on the cheaper review model, before the whole-diff review cycle.
# Findings accumulate in feedback.json and are fixed by the review cycle's fixer.
# Advisory (a per-commit error warns and continues); capped to bound cost.
# io: reads WT AUTOPILOT_COMMIT_REVIEW; sets cr_base cr_n; sets+exports COMMIT_SHA.
step_commit_review() {             # marker: commit_review_done
  if need commit_review_done; then
    if [[ "${AUTOPILOT_COMMIT_REVIEW:-off}" == "on" ]]; then
      cr_base=$(git -C "$WT" merge-base "$(base_ref "$WT")" HEAD)
      cr_n=0
      while IFS= read -r COMMIT_SHA; do
        [[ -z "$COMMIT_SHA" ]] && continue
        cr_n=$((cr_n + 1))
        if [[ "$cr_n" -gt 20 ]]; then
          log_warn "per-commit review cap (20) reached; skipping remaining commits."
          break
        fi
        export COMMIT_SHA
        log_info "Per-commit review ${cr_n}: ${COMMIT_SHA:0:8}"
        run_phase 04b-commit-review review || log_warn "per-commit review errored on ${COMMIT_SHA:0:8}; continuing."
      done <<< "$(git -C "$WT" rev-list --reverse "${cr_base}..HEAD")"
    fi
    mark_phase commit_review_done
  fi
}

# Review cycles (default 1, configurable up to 3 via AUTOPILOT_REVIEW_CYCLES).
# Path per AUTOPILOT_REVIEW_MODE: the implement agent's judgment (agent, default),
# or pinned inline/phased. Inline = one 05i phase resuming the implement session
# with codex as the independent finder; any inline hiccup (escalation, resume
# failure, codex failure) falls back to the phased cycle for the same N.
# Phased = reviewer + adversary + codex → fixer. Both stop early on convergence.
#
# Verb-step granularity contract: one verb-step = the WHOLE remaining cycle
# loop (a deliberate deviation from a per-cycle `step_review_cycle <n>`).
# Per-cycle stepping is intentionally not offered because (a) the
# inline→phased fallback is sticky IN-PROCESS state (REVIEW_PATH) that would
# silently reset between separate invocations, and (b) the phase pointer is
# monotonic, so a finished cycle can never be re-stepped anyway — resuming
# always continues from the first unfinished cycle, which is exactly what
# this function does.
# io: reads WT AUTOPILOT_REVIEW_CYCLES (+AUTOPILOT_REVIEW_MODE via
# review_mode_choice); sets REVIEW_PATH n marker rc _rmtmp.
step_review_cycles() {             # markers: review_cycle_1..3_done
  REVIEW_PATH=$(review_mode_choice)
  if [[ "$REVIEW_PATH" == "inline" ]] && ! codex_available; then
    log_warn "Inline review chosen but codex is unavailable — using phased (independence needs the second model)."
    REVIEW_PATH="phased"
  fi
  if [[ "$REVIEW_PATH" == "inline" ]] && need review_cycle_1_done; then
    log_info "Review path: inline ($(jq -r '.review.reason // "no reason recorded"' "$WT/.autopilot/state.json" 2>/dev/null || echo '?'))"
  fi
  for ((n = 1; n <= AUTOPILOT_REVIEW_CYCLES; n++)); do
    marker="review_cycle_${n}_done"
    if need "$marker"; then
      rc=0
      if [[ "$REVIEW_PATH" == "inline" ]]; then
        run_inline_cycle "$n" || rc=$?
        if [[ "$rc" -eq "$REVIEW_INLINE_FALLBACK" ]]; then
          REVIEW_PATH="phased"   # sticky: later cycles stay phased too
          rc=0
          run_review_cycle "$n" || rc=$?
        fi
      else
        run_review_cycle "$n" || rc=$?
      fi
      if [[ "$rc" -eq "$REVIEW_CONVERGED" ]]; then
        log_ok "Review converged at cycle $n — skipping remaining cycles."
        mark_phase review_cycle_3_done   # advance past all cycle markers; resume-safe
        break
      elif [[ "$rc" -ne 0 ]]; then
        log_err "review cycle $n failed — stopping."
        exit 1
      fi
      mark_phase "$marker"
    fi
  done
  # Record which path actually ran (for metrics / auditing the agent's judgment).
  if [[ -f "$WT/.autopilot/state.json" ]]; then
    _rmtmp=$(mktemp)
    # shellcheck disable=SC2015  # || branch is cleanup (drop tmp), runs only when jq or mv failed — best-effort record
    jq --arg m "$REVIEW_PATH" '.review_mode_used = $m' "$WT/.autopilot/state.json" > "$_rmtmp" \
      && mv "$_rmtmp" "$WT/.autopilot/state.json" || rm -f "$_rmtmp"
  fi
}

# Visual verification (UI tasks): after code review converges, before the human
# checkpoint. The prompt self-gates (skips non-UI work in `auto`); unmet criteria
# become open items the fixer addresses, then we re-verify (bounded). A phase error
# is advisory — it warns and continues to the checkpoint rather than aborting a
# successful implement+review.
# io: reads WT AUTOPILOT_VISUAL AUTOPILOT_APP_CMD; sets v;
# sets+exports VISUAL_MODE APP_CMD BASE_SHA HEAD_SHA.
step_visual_verify() {             # marker: visual_verify_done
  if need visual_verify_done; then
    if visual_enabled; then
      VISUAL_MODE="$AUTOPILOT_VISUAL"
      APP_CMD="$AUTOPILOT_APP_CMD"
      BASE_SHA=$(git -C "$WT" merge-base "$(base_ref "$WT")" HEAD)
      HEAD_SHA=$(git -C "$WT" rev-parse HEAD)
      export VISUAL_MODE APP_CMD BASE_SHA HEAD_SHA
      for v in 1 2; do
        log_info "Visual verification pass ${v}/2"
        run_phase 07-visual-verify review || { log_warn "visual-verify phase errored; continuing."; break; }
        [[ "$(feedback_open_count "$WT/.autopilot/feedback.json")" -eq 0 ]] && break
        run_phase 05c-fixer review || { log_err "visual fix phase failed — stopping."; exit 1; }
      done
    else
      log_info "Visual verification disabled (AUTOPILOT_VISUAL=off)."
    fi
    mark_phase visual_verify_done
  fi
}

# Prod replay gate: after review (so a review fix is replayed too), before the
# human checkpoint and the PR body. The agent decides from the diff whether
# real production cases must be replayed, runs them read-only, and writes
# .autopilot/prod-replay.md (a `## Prod replay` table, or one line
# `Prod replay N/A: …` / `Prod replay BLOCKED: …`). Regressions come back as
# open feedback items with source "prod-replay": the fixer runs once and the
# replay is repeated; a regression that survives stops the run before a PR.
# A missing or stale result file is a failure, never an implicit pass.
# io: reads WT AUTOPILOT_PROD_REPLAY; sets p _pr_out;
# sets+exports BASE_SHA HEAD_SHA.
step_prod_replay() {               # marker: prod_replay_done
  if need prod_replay_done; then
    _pr_out="$WT/.autopilot/prod-replay.md"
    if prod_replay_enabled; then
      for p in 1 2; do
        BASE_SHA=$(git -C "$WT" merge-base "$(base_ref "$WT")" HEAD)
        HEAD_SHA=$(git -C "$WT" rev-parse HEAD)
        export BASE_SHA HEAD_SHA
        rm -f "$_pr_out"
        log_info "Prod replay pass ${p}/2"
        run_phase 07r-prod-replay review || { log_err "prod-replay phase failed — stopping."; exit 1; }
        if ! grep -qE '^(## Prod replay|Prod replay (N/A|BLOCKED):)' "$_pr_out" 2>/dev/null; then
          log_err "prod-replay wrote no result to $_pr_out — stopping (a replay that did not report is not a pass)."
          exit 1
        fi
        grep -q '^Prod replay BLOCKED:' "$_pr_out" \
          && log_warn "$(grep -m1 '^Prod replay BLOCKED:' "$_pr_out") — the PR body will say the replay is owed."
        [[ "$(feedback_open_count_from "$WT/.autopilot/feedback.json" prod-replay)" -eq 0 ]] && break
        if [[ "$p" -eq 2 ]]; then
          log_err "prod replay still shows regressions after the fix pass — stopping before the PR (see $_pr_out and feedback.json)."
          exit 1
        fi
        run_phase 05c-fixer review || { log_err "prod-replay fix phase failed — stopping."; exit 1; }
      done
    else
      printf 'Prod replay N/A: disabled for this run (AUTOPILOT_PROD_REPLAY=off).\n' > "$_pr_out"
      log_info "Prod replay disabled (AUTOPILOT_PROD_REPLAY=off)."
    fi
    mark_phase prod_replay_done
  fi
}

# io: reads WT; sets branch commits.
step_review_approved() {           # marker: review_approved
  if need review_approved; then
    branch=$(jq -r .branch "$WT/.autopilot/state.json")
    commits=$(git -C "$WT" rev-list --count "$(base_ref "$WT")..HEAD")
    checkpoint_review "$branch" "$commits"
    mark_phase review_approved
  fi
}

# vbase/vhead are computed before the gate (exactly as the inline block did:
# they ran unconditionally whenever verify_enabled); they are kept global only
# for verbatim fidelity — no other step reads them.
# io: reads WT; sets vbase vhead; sets+exports BASE_SHA HEAD_SHA.
step_test_plan() {                 # marker: test_plan_done
  vbase=$(git -C "$WT" merge-base "$(base_ref "$WT")" HEAD)
  vhead=$(git -C "$WT" rev-parse HEAD)

  if need test_plan_done; then
    export BASE_SHA="$vbase" HEAD_SHA="$vhead"
    run_phase 07a-test-plan review || { log_err "test-plan compose failed — stopping."; exit 1; }
    if verify_full; then
      if codex_available; then
        run_phase 07b-test-plan-review cross || log_warn "test-plan codex review errored; continuing."
      fi
      run_phase 07c-test-plan-refine review || { log_err "test-plan refine failed — stopping."; exit 1; }
    else
      log_info "Light verify: using the focused one-pass test/runtime plan (full mode adds cross-review + refine)."
    fi
    log_ok "Test plan ready: $WT/.autopilot/test-plan.md"
    mark_phase test_plan_done
  fi
}

# MUST NOT be subshelled — see the caller REQUIREMENTS in the file header.
# io: reads SOURCE_REPO TICKET WT; sets vbranch VMAIN vorig vmrc vbackup
# (+VERIFY_LOCK_REPO via verify_lock_acquire); exports BRANCH MAIN_BRANCH SOURCE_REPO.
step_local_merge() {               # marker: local_merge_done
  # Light verification runs the ticket branch directly from its worktree. Keep
  # the historical marker/verb so existing state files remain resumable, but do
  # not acquire the shared lock, announce a restart, or touch the source repo.
  if ! verify_full; then
    if need local_merge_done; then
      log_ok "Light verify: using the ticket worktree directly (no checkout, merge, or push)."
      mark_phase local_merge_done
    fi
    return 0
  fi

  # Serialize ONLY the merge into local main (git mutations + the restore point
  # must not interleave). The env/browser phase runs unlocked: another instance
  # merging mid-run bumps the restart epoch, and the browser agent's rule —
  # "epoch grew → wait for ready, retry the failed step once" — absorbs it.
  # Acquire in this top-level shell (sets VERIFY_LOCK_REPO for the traps).
  if need local_merge_done; then
    verify_lock_acquire "$SOURCE_REPO" "$TICKET"
  fi

  if need local_merge_done; then
    vbranch=$(jq -r .branch "$WT/.autopilot/state.json")
    VMAIN=$(default_branch "$SOURCE_REPO")
    vorig=$(git -C "$SOURCE_REPO" symbolic-ref --short HEAD 2>/dev/null || git -C "$SOURCE_REPO" rev-parse HEAD)
    export BRANCH="$vbranch" MAIN_BRANCH="$VMAIN" SOURCE_REPO
    # Tell other sessions sharing the env that main is about to churn. Best-effort:
    # restart_announce may return 1 (jq/mv failure) and must not kill the run.
    restart_announce "$SOURCE_REPO" "autopilot:$TICKET" || log_warn "could not write restart broadcast"
    vmrc=0; vbackup=$(verify_merge_to_local_main "$SOURCE_REPO" "$vbranch") || vmrc=$?
    case "$vmrc" in
      0) log_info "Merged '$vbranch' into local '$VMAIN' (clean)." ;;
      2)
        run_phase 08-merge-resolve review \
          || { log_err "Conflict resolution failed — resetting local '$VMAIN'."; verify_reset_local_main "$SOURCE_REPO" "$vbackup" || log_err "rollback incomplete — inspect $SOURCE_REPO manually."; git -C "$SOURCE_REPO" checkout "$vorig" >/dev/null 2>&1 || true; exit 1; }
        ;;
      *) log_err "Cannot merge into local '$VMAIN' — precondition failed (see above)."; exit 1 ;;
    esac
    # Full integration verification gates the merged local main. A failure
    # restores the pre-merge state before stopping. This runs in bash, not in an
    # agent, so it cannot discover a command: with AUTOPILOT_VERIFY_CMD empty
    # (the default — agents derive their own per phase) there is nothing to run,
    # and silently "passing" an ungated merge would be a lie. Skip loudly.
    if [[ -z "${AUTOPILOT_VERIFY_CMD:-}" ]]; then
      log_warn "No AUTOPILOT_VERIFY_CMD set — skipping the merged-main verify gate (set it in .autopilotrc to gate merges)."
    elif ! ( cd "$SOURCE_REPO" && eval "$AUTOPILOT_VERIFY_CMD" ); then
      log_err "Verification failed on merged local '$VMAIN' — rolling back main to its pre-merge state."
      verify_reset_local_main "$SOURCE_REPO" "$vbackup" || log_err "rollback incomplete — inspect $SOURCE_REPO manually."
      git -C "$SOURCE_REPO" checkout "$vorig" >/dev/null 2>&1 || true
      exit 1
    fi
    log_ok "Local '$VMAIN' now contains '$vbranch' and passes verify (not pushed)."
    mark_phase local_merge_done
  fi

  # Merge is done — free the lock BEFORE the env/browser phase so other instances
  # can merge while we test. Their merge announces a new epoch; our browser agent
  # retries steps that failed under it instead of reporting false failures.
  # Safe no-op when we never acquired (resume past the merge skipped the gate).
  verify_lock_release "$SOURCE_REPO"
}

# _env_verify_agent_run — the verifier body of step_env_verify. Light calls it
# directly so the agent can create an isolated runtime; full reaches it only
# after the attached environment is healthy, from either the originally-healthy
# path or the post-remediation path.
# io: reads SOURCE_REPO WT AUTOPILOT_APP_URL (run_phase reads the exports
# step_env_verify set).
_env_verify_agent_run() {
  # Flip OUR "restarting" announcement to ready BEFORE the browser phase: the
  # merge+reload window it protects is over (env is healthy). Otherwise the
  # phase agent would see our own status:"restarting" for its whole run and
  # either suppress genuine failures or wait for a ready that can't arrive
  # while we're blocked on run_phase. Pid-scoped: a foreign announce is
  # untouched — and a foreign merge DURING our browser run is expected now
  # (the lock frees after our merge); the agent absorbs it via the epoch rule.
  [[ "${VERIFY_MODE:-full}" == "light" ]] || restart_ready "$SOURCE_REPO"
  # Light owns runtime discovery and may need no URL at all (for [command]
  # checks), or may choose its URL after reserving isolated ports. Full still
  # needs the configured attached-env URL. Do not shell-gate on the
  # agent-browser binary: phase agents can have browser skills/MCPs even when
  # the standalone CLI is absent, and API/command-only plans need no browser.
  if [[ "${VERIFY_MODE:-full}" == "light" || -n "$AUTOPILOT_APP_URL" ]]; then
    if run_phase 09-browser-verify review; then
      if [[ -f "$WT/.autopilot/test-results.md" ]]; then
        log_ok "Test results: $WT/.autopilot/test-results.md"
      else
        log_warn "Runtime verifier exited without writing test-results.md (advisory)."
      fi
    else
      log_warn "runtime verification errored (advisory); continuing."
    fi
  else
    log_warn "AUTOPILOT_APP_URL unset for full verification — recorded no runtime results."
  fi
}

# Same-process caveat: restart_ready here only flips an announcement made by
# THIS pid — see "Broadcast pid scoping" in the file header before running
# this step in a different process than step_local_merge.
# io: reads SOURCE_REPO WT TICKET AUTOPILOT_MODE AUTOPILOT_APP_URL
# AUTOPILOT_BROWSER_CMD AUTOPILOT_LOCK_POLL AUTOPILOT_ENV_RESTART_CMD (via
# env_remediate); sets _vreply vpoll; sets+exports VERIFY_MODE APP_URL APP_CMD
# BROWSER_CMD RESTART_EPOCH RESTART_FILE ENV_BRANCH ENV_HEAD ENV_DIRTY.
step_env_verify() {                # marker: env_verify_done
  if need env_verify_done; then
    export APP_URL="$AUTOPILOT_APP_URL" BROWSER_CMD="$AUTOPILOT_BROWSER_CMD" \
           APP_CMD="$AUTOPILOT_APP_CMD"

    # Bare --verify is self-contained: the phase agent inspects the diff and
    # repository, starts only the required client/server processes from WT on
    # isolated ports, tests them, and tears them down. It never waits on or
    # mutates the source checkout's shared integration environment.
    if ! verify_full; then
      VERIFY_MODE=light
      RESTART_EPOCH=0
      RESTART_FILE=""
      ENV_BRANCH=$(git -C "$WT" symbolic-ref --short HEAD 2>/dev/null || git -C "$WT" rev-parse --short HEAD 2>/dev/null || echo "?")
      ENV_HEAD=$(git -C "$WT" rev-parse --short HEAD 2>/dev/null || echo "?")
      ENV_DIRTY=$(if [[ -n "$(git -C "$WT" status --porcelain 2>/dev/null)" ]]; then echo yes; else echo no; fi)
      export VERIFY_MODE RESTART_EPOCH RESTART_FILE ENV_BRANCH ENV_HEAD ENV_DIRTY
      log_info "Light verify: agent is selecting the smallest isolated runtime from the ticket worktree."
      _env_verify_agent_run
      mark_phase env_verify_done
      return 0
    fi

    VERIFY_MODE=full
    export VERIFY_MODE
    # The /dev-setup env must serve the merged main — prompt for a reload in
    # interactive mode, assume hot-reload in full mode.
    _vreply=""
    if [[ "$AUTOPILOT_MODE" != "full" ]]; then
      printf '%s ' "Reload your /dev-setup env for local '$(default_branch "$SOURCE_REPO")', then press Enter to health-check (or type 'skip'): " > /dev/tty 2>/dev/null || true
      IFS= read -r _vreply < /dev/tty 2>/dev/null || _vreply="skip"
    else
      log_info "Full mode: assuming the /dev-setup env is up and serving local main — health-checking."
    fi
    # Stand by while another session's restart is in flight (restart_is_foreign
    # ignores our own announcement, and a dead announcer — see the pid-recycling
    # caveat in lib/verify.sh). Runs even when the reply is 'skip': skipping the
    # health-check is fine, but proceeding mid-foreign-restart is not.
    vpoll="${AUTOPILOT_LOCK_POLL:-5}"
    case "$vpoll" in (''|*[!0-9]*|0) vpoll=5 ;; esac   # garbage poll must not errexit the standby
    while restart_is_foreign "$SOURCE_REPO"; do
      log_info "Env restart in progress (another session) — standing by…"
      sleep "$vpoll"
    done
    # Captured post-standby so the agent's baseline reflects any restart that completed while we waited.
    RESTART_EPOCH=$(restart_epoch "$SOURCE_REPO")
    export RESTART_EPOCH RESTART_FILE="$SOURCE_REPO/.autopilot-state/restart.json"
    # Environment attribution: record exactly what the env serves (post-merge
    # main + any WIP) — the browser-verify agent stamps it into test-results.md.
    ENV_BRANCH=$(git -C "$SOURCE_REPO" symbolic-ref --short HEAD 2>/dev/null || git -C "$SOURCE_REPO" rev-parse --short HEAD 2>/dev/null || echo "?")
    ENV_HEAD=$(git -C "$SOURCE_REPO" rev-parse --short HEAD 2>/dev/null || echo "?")
    ENV_DIRTY=$(if [[ -n "$(git -C "$SOURCE_REPO" status --porcelain 2>/dev/null)" ]]; then echo yes; else echo no; fi)
    export ENV_BRANCH ENV_HEAD ENV_DIRTY
    if [[ "$_vreply" == "skip" ]]; then
      log_warn "Skipping env verification at your request."
    elif env_healthy; then
      _env_verify_agent_run
    elif env_remediate "$SOURCE_REPO" "autopilot:$TICKET"; then
      # Remediation restarted the env (announce → restart cmd → healthy). Our
      # announce bumped the epoch — re-capture so the browser agent's baseline
      # includes it; otherwise the agent would read our own completed restart
      # as a fresh foreign one and retry steps for no reason.
      RESTART_EPOCH=$(restart_epoch "$SOURCE_REPO")
      export RESTART_EPOCH
      _env_verify_agent_run
    else
      # env_remediate is a no-op (rc 1, no broadcast) when AUTOPILOT_ENV_RESTART_CMD
      # is unset, so the classic behavior lands here unchanged.
      log_warn "Dev env not healthy (AUTOPILOT_HEALTHCHECK failed/unset) — skipping browser verification."
    fi
    # Flip OUR "restarting" announcement (if any) to ready on every exit path;
    # scoped to our own pid, so a foreign announcement is left untouched.
    # (The EXIT trap repeats this as a backstop for abnormal exits.)
    restart_ready "$SOURCE_REPO"
    mark_phase env_verify_done
  fi
}

# io: reads WT; sets+exports PLAN_PATH.
step_merged() {                    # marker: merged
  if need merged; then
    PLAN_PATH=$(jq -r .plan_path "$WT/.autopilot/state.json")
    export PLAN_PATH
    phase06_merge_or_pr || { log_err "merge/pr phase failed — stopping."; exit 1; }
    mark_phase merged
  fi
}
