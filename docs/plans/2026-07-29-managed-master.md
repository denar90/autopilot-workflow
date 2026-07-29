# Managed Master Implementation Plan

> **For Claude:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task.

**Goal:** A master agent drives the ralph loop through step-level verbs; phases report back compactly; classic loop unchanged and remains the fallback.

**Architecture:** Extract each `if need <marker>` block in `bin/autopilot` into a `step_<name>` function (behavior-preserving); add `step/status/report/next` verbs that dispatch to those functions with report emission; add `--managed` which launches one headless master session (prompts/00-master.md) that drives the verbs. Design: `docs/plans/2026-07-29-managed-master-design.md`.

**Tech Stack:** bash 3.2, jq, bats. All new code bash-3.2-portable.

---

### Task 1: Extract phase blocks into step functions (behavior-preserving)

**Files:**
- Create: `lib/steps.sh`
- Modify: `bin/autopilot` (the main sequence)
- Test: existing suite (no new tests — this is a pure refactor; 187/187 must stay green)

**Steps:**
1. Create `lib/steps.sh` with one function per pipeline stage, each containing the EXACT body currently inside the corresponding `if need …; then … fi` in `bin/autopilot` (do not change semantics, logging, or exit codes):
   - `step_worktree` (phase01 + setup) — marker `worktree_done` (check actual marker names in bin/autopilot / lib/state.sh phase list; use the real ones throughout)
   - `step_research`, `step_plan`, `step_plan_checkpoint`, `step_implement`, `step_commit_review`
   - `step_review_cycle <n>` (wraps the existing cycle-driver call incl. inline/phased resolution)
   - `step_visual_verify`, `step_review_checkpoint`
   - `step_test_plan`, `step_local_merge`, `step_env_verify` (the verify sub-blocks; keep the lock acquire/release placement exactly as it is today: acquire before local_merge when needed, release after merge)
   - `step_merged` (phase06)
   Functions read the same globals the blocks read today ($WT, $SOURCE_REPO, $TICKET, config). Source `lib/steps.sh` from bin/autopilot after the other libs.
2. Replace each block in `bin/autopilot` with `if need <marker>; then step_x …; mark_phase <marker>; fi` — EXCEPT where the block itself does early exits/marks (review cycles, verify): move the whole `need` check + mark into the function only if the current code does it that way; the rule is: the classic loop's observable behavior must be byte-identical in logs and state transitions.
3. Run: `bash -n bin/autopilot lib/steps.sh` (both bashes) and `bats tests/` → 187/187.
4. Manual smoke: `autopilot --help` unchanged; `git diff` review to confirm blocks moved verbatim.
5. Commit: `refactor(autopilot): extract phase blocks into lib/steps.sh step functions`

### Task 2: Ticket→worktree resolution helper

**Files:**
- Modify: `lib/state.sh` (or `lib/config.sh` — wherever WT is currently derived)
- Test: `tests/test_state.bats`

**Steps:**
1. TDD a `resolve_wt <ticket>` helper: prints the worktree dir for a ticket (`$AUTOPILOT_WORKTREE_BASE/<project>/<lowercased-ticket>` — mirror the exact derivation bin/autopilot uses today; read that code first) and fails (rc 1) when the dir or its `.autopilot/state.json` is missing.
2. Tests: existing worktree with state.json → path; missing → rc 1; case handling matches phase01's naming.
3. Commit: `feat(state): resolve_wt — ticket to worktree resolution for verb commands`

### Task 3: Report emission around a step

**Files:**
- Create: `lib/reports.sh`
- Test: `tests/test_reports.bats`

**Steps (TDD):**
1. `report_emit <phase> <rc> <duration_s>` — assembles the report JSON:
   - `cost_usd`: delta of state.json `.total_cost_usd` captured before/after (pass the before-value as an arg or read from a variable set by the caller — keep it a pure function: `report_emit <phase> <rc> <duration> <cost_before>`)
   - `open_findings`: `feedback_open_count`
   - `artifacts`: fixed per-phase map (feedback.json for 05x, test-plan.md for 07x, test-results.md for 09, plan.md for 03; empty otherwise)
   - `error_tail`: last 3 lines of the phase log stripped to printable text when rc != 0, else null
   - `session_id`: `phase_session_id` of the phase log (null if none)
   Prints the JSON AND appends to `$WT/.autopilot/reports.jsonl`. Always exits 0 (set -e safe); malformed inputs degrade to nulls.
2. Tests: shape (jq schema check: required keys, types), cost delta math, error_tail only on failure, appends one line per call, set -e safety with missing files.
3. Commit: `feat(reports): compact per-step report emission (stdout + reports.jsonl)`

### Task 4: The verbs — step / status / report / next

**Files:**
- Modify: `bin/autopilot` (argument parsing: subcommand detection before flag parsing)
- Create: `lib/verbs.sh`
- Test: `tests/test_verbs.bats`

**Steps:**
1. Parsing: `autopilot step <phase> [--ticket X] [--note "…"]`, `autopilot status [--ticket X]`, `autopilot report <phase> [--ticket X]`, `autopilot next [--ticket X]`. `--ticket` resolves WT via resolve_wt; without it, CWD must be inside a worktree with `.autopilot/state.json`. Verbs run config_load + the same env derivation as the classic path, then dispatch and exit (they never fall through to the loop).
2. `verb_step`: map phase name → step function (a case statement over the same names used in logs: `02-research`, `05-review-cycles`, `09-env-verify`…). Note: review cycles are exposed as a SINGLE `05-review-cycles` phase (not per-cycle `05-review-cycle-N`) — `step_review_cycles` runs the whole remaining cycle loop in one invocation because the inline→phased fallback is sticky in-process state and the monotonic phase pointer makes per-cycle re-stepping impossible anyway (see the contract note on `step_review_cycles` in `lib/steps.sh`); gate with the same `need` logic (out-of-order → rc 3 + JSON error report `{"error":"phase already done|prerequisite missing"}`); time it; wrap with report_emit. `--note` exports `MASTER_NOTE`; `run_phase` appends a `## Note from the master` section to the rendered prompt when `MASTER_NOTE` is non-empty (modify `run_phase` — 3 lines — so ALL phases support notes without touching every template).
3. `verb_status`: JSON — ticket, phase, open_findings, total_cost_usd, branch, worktree, last report line.
4. `verb_next`: prints the marker-ordered next phase name (reuse the same case table; single source of truth: one ordered list consumed by both verb_next and verb_step's gating).
5. Tests (bats, git fixture worktree with seeded state.json): step refuses out-of-order (rc 3, error JSON); status shape; next walks the full order table when state.json is advanced step by step (table test vs the ordered list); note injection lands in the rendered prompt (stub agent cmd: `AUTOPILOT_AGENT_CMD="cat > /dev/null; echo"`-style stub — check how test_agent.bats stubs run_phase and follow that pattern).
6. Commit: `feat(autopilot): step/status/report/next verbs — the master's control surface`

### Task 5: Master prompt + --managed flag

**Files:**
- Create: `prompts/00-master.md`
- Modify: `bin/autopilot` (flag + launch), `lib/config.sh` (AUTOPILOT_MASTER_MODEL default = AUTOPILOT_MODEL_REVIEW)
- Test: `tests/test_verbs.bats` (flag parsing only; the prompt is dogfooded)

**Steps:**
1. `prompts/00-master.md` per the design: loop status→decide→step→read report; rails (never skip gates, never edit code/git directly, conductor not player); failure playbook (transient/content/structural + --note retries); escalation is headless and state-based — diagnosis as the final message, end the session, and the launcher flags any end short of `merged` (the model cannot control the CLI's exit code); on start, read `reports.jsonl` tail + status to reconstruct (resume-safe). Include the exact verb cheat-sheet with {{TICKET}}.
2. `--managed`: after input parsing + config, instead of the classic sequence, render 00-master and launch ONE session via run_phase-style plumbing (log `.autopilot/logs/00-master.log`, model AUTOPILOT_MASTER_MODEL, cwd = SOURCE_REPO before worktree exists / WT after). The master authenticates nothing new — it just runs `autopilot …` verbs via Bash.
3. Exit code: a nonzero master rc propagates; a master that exits 0 without the state reaching `merged` (escalated/stalled/out of turns) is exit 3 — both with a pointer to reports.jsonl.
4. Commit: `feat(autopilot): --managed — headless master session drives the loop via verbs`

### Task 6: Docs

**Files:** `README.md`, design doc cross-link.
1. README: managed mode section (what the master may decide, rails, degradation guarantee: kill the master → resume with either driver), verb reference table, AUTOPILOT_MASTER_MODEL row.
2. Run full suite; commit: `docs: managed master mode + verb reference`

### Task 7: Dogfood gate (manual, cheap ticket)

Run `autopilot --managed --full --verify <small ticket>` end-to-end; verify reports.jsonl completeness, master decisions audit trail, and that killing the master mid-run + resuming classic works. Fix-forward anything found (each fix its own commit).

## Known follow-ups (post-dogfood)

- **Inner phase agents inherit the master's 2h Bash timeout env.** The `env BASH_DEFAULT_TIMEOUT_MS=7200000 BASH_MAX_TIMEOUT_MS=7200000` prefix on `AUTOPILOT_AGENT_CMD_MASTER` is meant to keep the master's blocking `autopilot step` calls alive, but the phase agents a step launches are children of the master process and inherit both vars — so hang detection *inside* phases weakens from the 2-minute default to 2 hours. Signature: a long inner-agent stall (a hung command in a phase agent sits for up to 2h instead of being killed promptly). Clean fix sketch (~4 lines): set a sentinel var alongside the prefix (e.g. `AUTOPILOT_MASTER_ENV=1`) and have `run_phase` unset `BASH_DEFAULT_TIMEOUT_MS`/`BASH_MAX_TIMEOUT_MS` for non-`master` profiles when the sentinel is present.
- **Managed + interactive tty flow untested.** The launcher warns and `_ask` fails fast without a usable tty, but the full flow — master steps 03/07-checkpoint, the checkpoint converses on `/dev/tty` while the master session blocks — has not been exercised; pending dogfood.
- **`log_info "Phase 00-master → env"` cosmetic.** `run_phase` logs `${cmd%% *}` as the agent name; the master command starts with the `env` prefix, so the launch line reads `Phase 00-master → env` instead of `→ claude`.
- **rc 3 is shared** between the launcher's blocked-exit (master ended short of `merged`) and verb gate refusals (`{"error":…}` + rc 3). Different processes today, so no ambiguity — but keep the two meanings from drifting, and disambiguate if they ever meet in one caller.
- **Interactive checkpoint `stop` surfaces as an rc-0 report without advancing state.** `checkpoint_plan`'s `stop` answer exits 0 mid-step, so a managed+interactive master sees a clean report while the phase marker is unchanged — and re-steps the checkpoint until max-turns ends the session. Needs a distinct outcome payload for "human said stop"; deferred together with the untested managed+interactive tty flow above.
- **rc-file plain assignments can clobber CLI flags.** The flag loop sets e.g. `AUTOPILOT_MODE` before `config_load`, and a plain `AUTOPILOT_MODE=…` line in `.autopilotrc` (sourced inside `config_load`) silently overrides the flag. Pre-existing config-precedence bug (documented precedence says caller env > rc > defaults); backlog.
