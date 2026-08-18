# `--verify` Pipeline — Design

> **Historical:** the attached-env/local-main design below is now the explicit
> `--verify=full` path. Bare `--verify` uses the isolated worktree runtime in
> `2026-08-13-isolated-worktree-verify-design.md`.

**Goal:** A gated post-review pipeline that composes + hardens a manual test plan, merges the work into local `main` (with agent conflict-resolution), verifies a running dev env is healthy, drives that env through the test plan with **agent-browser**, then opens the PR.

**Trigger:** new CLI flag `--verify` (sets `AUTOPILOT_VERIFY=on`). Off by default; composes with `--interactive` (it is effectively interactive-only — see Constraints).

**Decisions (from brainstorm):**
- **Env:** *attach* mode. The user runs `/dev-setup` in another terminal; autopilot only **health-checks** known service URLs/ports (it does not own the env lifecycle).
- **Merge:** merge the worktree branch into **LOCAL `main`** (in the source checkout) with conflict resolution; **not pushed**.
- **Visual-verify:** unchanged; this is a **new, separate** set of phases.

---

## Flow & phase-ladder slots

Runs after `review_approved`, before `merged`:

```
review_approved → test_plan_done → local_merge_done → env_verify_done → merged(PR)
```

| Phase | Prompt | What |
|---|---|---|
| `test_plan_done` | `07a-test-plan` → `07b-test-plan-review` (codex/cross) → `07c-test-plan-refine` | Compose a manual test plan from ticket + diff; codex reviews it; refine to `.autopilot/test-plan.md`. |
| `local_merge_done` | `08-merge-resolve` | In the **source repo**, merge the worktree branch into local `main`; agent resolves conflicts; run `AUTOPILOT_VERIFY_CMD`; **never push**. |
| `env_verify_done` | `09-browser-verify` | Health-check the attached env; if healthy, drive **agent-browser** through `.autopilot/test-plan.md`; record pass/fail + screenshots to `.autopilot/test-results.md`. |
| `merged` | `06-pr-body` + push/PR | Existing PR creation. |

All gated on `AUTOPILOT_VERIFY=on`; when off, the loop jumps straight to `merged` (current behavior).

## New config
- `--verify` → `AUTOPILOT_VERIFY` (`off` default).
- `AUTOPILOT_HEALTHCHECK` — command that exits 0 when the env is healthy (e.g. `curl -fsS localhost:3000/health && curl -fsS localhost:4000/health`). Required for `env_verify`.
- `AUTOPILOT_APP_URL` — base URL agent-browser drives (e.g. `http://localhost:3000`).
- `AUTOPILOT_BROWSER_CMD` — agent-browser invocation (default `agent-browser`). Skipped if the binary is absent (advisory), like codex.

## Guardrails (local `main` mutation)
- **Precondition:** source repo working tree clean and on `main` (or safe to checkout); else abort with guidance.
- **Backup:** capture `main`'s SHA (`AUTOPILOT_MAIN_BACKUP` ref) before merging.
- **Abort + reset:** on unresolvable conflict OR failing post-merge `AUTOPILOT_VERIFY_CMD`, `git reset --hard <backup>` local `main` and fail the phase (no half-merged main).
- **Never push** local `main`. The PR still comes from the feature branch.

## Constraints / honesty
- **Interactive-only / single-machine.** Attach mode + local-main mutation + you reloading the env means `--verify` can't run under `--full`/CI unattended. If the health-check fails, interactive mode prompts "start/reload `/dev-setup`, then continue"; `--full` + `--verify` is rejected up front.
- **Env reload timing.** After the local-main merge, *you* must reload the `/dev-setup` env so it serves the merged code before the health-check; autopilot can't control an env it doesn't own.
- **Live-only validation.** Env orchestration, conflict resolution, and browser execution can't be unit-tested; only the pure bits (flag parsing, phase ladder, config, health-check gating helper) get bats coverage. Real validation is a live run.
- **Cost/time.** Adds test-plan compose + codex review + refine + conflict resolution + browser execution — significant. Gated behind the flag; the `runs.jsonl` metrics will show its cost.

## Open decisions (proposed defaults)
1. **`env_verify` when the browser/env isn't available:** advisory (record "not verified", continue to PR) vs. hard-block the PR. *Proposed: advisory + surface prominently at the PR step.*
2. **agent-browser surface:** its CLI (`agent-browser chat "…"`) vs. its MCP mode. *Proposed: MCP mode so the phase agent drives it as a tool.*
3. **Where local `main` lives:** `SOURCE_REPO` (the checkout autopilot was launched from). *Proposed: yes; require it to be the main worktree.*

## Out of scope
- Autopilot owning the env lifecycle (rejected — attach mode chosen).
- Pushing local `main` / landing without a PR.
- Headless/CI operation of `--verify`.
