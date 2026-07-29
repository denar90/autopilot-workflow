# autopilot_sh

![Linear ticket → research → plan → implement → review → merge, with fresh agent subprocess per phase and on-disk resume state](docs/overview.png)

Resumable, agent-agnostic ralph-loop driver: takes a Linear ticket from worktree creation through merge as a sequence of single-shot agent subprocesses.

## Why

A single long-lived agent context bloats and degrades. Splitting into phases — research / plan / implement / review — with fresh subprocesses keeps each phase lean and lets you resume after any crash.

## Install

```bash
git clone <this-repo>
cd autopilot_sh
./install.sh   # symlinks bin/autopilot into ~/.local/bin
```

**Host tools:** bash 3.2+ (macOS default works), `jq`, `envsubst` (from `gettext`), `git` with worktree support, and a coding-agent CLI on PATH (default: Claude Code's `claude`). Some phases also need agent-side MCPs/skills (Linear, browser) and optional binaries (`codex`, `gh`) — see [Requirements](#requirements) for the full per-phase list.

### Auto-cd into the worktree (optional)

A child process can't change the parent shell's directory, so autopilot can't `cd` you into the worktree directly. Add this shell function to your `~/.zshrc` or `~/.bashrc` to wrap the call and `cd` after success:

```bash
autopilot() {
  command autopilot "$@"
  local rc=$?
  local marker="${XDG_STATE_HOME:-$HOME/.local/state}/autopilot/last-wt"
  if [[ $rc -eq 0 && -f "$marker" ]]; then
    cd "$(cat "$marker")" || return
  fi
  return $rc
}
```

Now `autopilot <linear-url>` leaves you inside the worktree when it finishes. The marker file (`$XDG_STATE_HOME/autopilot/last-wt`, default `~/.local/state/autopilot/last-wt`) is written as soon as the ticket ID is parsed, so even after a mid-run Ctrl-C you can `cd "$(cat ~/.local/state/autopilot/last-wt)"` to jump into the worktree to inspect logs / state.

## Requirements

Autopilot itself is just bash + `jq`; the heavier capabilities live in the **agent** it drives — autopilot doesn't install those, so your agent CLI must already have them.

### Host tools

| Tool | Required | For |
| --- | --- | --- |
| `bash` 3.2+, `git` (worktrees), `jq`, `envsubst` | yes | the driver, JSON state, prompt templating, worktree creation |
| a coding-agent CLI (default `claude`) | yes | every phase (`AUTOPILOT_AGENT_CMD`) |
| `curl` | for REST | Linear REST fetch + downloading ticket images (when `LINEAR_API_KEY` is set) |
| `codex` | optional | cross-review phase `05bx` (skipped if absent; `AUTOPILOT_CODEX_CMD`) |
| `gh` (authenticated) | optional | opening a PR in phase `06` (falls back to push-only) |

### Agent capabilities (MCPs / skills) by phase

Features of the agent CLI, not autopilot. Most are Claude Code specific and degrade gracefully on other agents.

| Phase | Needs | Notes |
| --- | --- | --- |
| `01` fetch | **Linear MCP** *or* `LINEAR_API_KEY` | REST (key) is headless/CI-friendly; the MCP needs interactive OAuth (won't work in `--full`). |
| `02` research | `codebase-*` subagents | Claude Code; other agents just skip the fan-out. |
| all phases | the repo's **`.mcp.json`** | Symlinked into the worktree via `AUTOPILOT_SYMLINKS` so the agent sees the project's own MCP servers. |
| `07` visual-verify | **`webapp-testing`/`dev-browser`** skill (or a Playwright MCP) + a launchable app | UI tasks only; advisory — a missing tool is recorded, not fatal. See [Visual verification](#visual-verification). |

### Per-repo config

Copy the boilerplate and edit it for the repo:

```bash
cp /path/to/autopilot_sh/.autopilotrc.example .autopilotrc
```

Full variable reference: [Configuration](#configuration). Secrets like `LINEAR_API_KEY` go in `.autopilotrc` (git-ignored) or your shell env — never commit them.

## Usage

```bash
cd /path/to/your/repo
cp /path/to/autopilot_sh/.autopilotrc.example .autopilotrc
# edit .autopilotrc — set symlinks, setup, verify commands

# Default: interactive — pauses at plan TLDR and post-review checkpoint.
autopilot https://linear.app/<team>/issue/TEAM-123/some-slug

# Full autopilot: no human in the loop.
autopilot --full https://linear.app/<team>/issue/TEAM-123/some-slug

# Plan-file mode: run an existing plan, no Linear ticket.
autopilot docs/plans/2026-06-04-shared-app-sidebar.md
```

Re-run the same command to resume from the last completed phase. See [Resuming after interruption](#resuming-after-interruption) below for details.

### Plan-file mode

Pass a plan file (an argument ending in `.md`, or any existing file) instead of a
Linear URL to run a plan you already wrote — useful when you've planned by hand, or
in a repo without Linear. Autopilot skips the Linear fetch, research, and plan
phases: it creates a worktree (`<base>/<project>/<slug>`, branch `feature/<slug>`,
slug derived from the filename minus any leading `YYYY-MM-DD-`), copies the plan to
`.autopilot/plan.md`, and resumes at the implement phase. The plan is treated as
pre-approved, so the plan checkpoint is skipped; the post-review checkpoint still
applies. Everything downstream — implement, the reviewer/adversary/codex cycle, and
merge/PR — runs exactly as in ticket mode.

## Modes

| Mode | Plan checkpoint | Review checkpoint |
| --- | --- | --- |
| `interactive` (default) | Shows TLDR. Type `go` to proceed, `changes <feedback>` to re-run the planner with your additions (loops until `go`), or `stop` to halt. | Shows summary. Type `merge` / `pr` / `preview` / `hold`. |
| `full` | Auto-approved. | Takes `AUTOPILOT_DEFAULT_ACTION` (default `pr`). |

Set via `--full` / `--interactive` CLI flag (overrides `AUTOPILOT_MODE` env).

## Configuration

See `.autopilotrc.example`. Per-project config lives in `.autopilotrc` in each repo you want to drive.

| Var | Default | Purpose |
| --- | --- | --- |
| `AUTOPILOT_MODE` | `interactive` | `interactive` or `full` |
| `AUTOPILOT_DEFAULT_ACTION` | `pr` | In `full` mode: what to do after review (`merge`/`pr`/`preview`/`hold`) |
| `AUTOPILOT_WORKTREE_BASE` | `$HOME/wt` | Where worktrees live |
| `AUTOPILOT_AGENT` | `claude` | `claude` \| `codex` — which CLI runs the primary/review/master phases (garbage → `claude`). See [Agents](#agents). |
| `AUTOPILOT_AGENT_CMD` | `claude -p --output-format=stream-json --model $AUTOPILOT_MODEL` | Coding-agent CLI. Reads prompt on stdin. Under `AUTOPILOT_AGENT=codex` the default becomes `codex exec --json --sandbox $AUTOPILOT_CODEX_SANDBOX`. |
| `AUTOPILOT_CODEX_CMD` | `codex exec --json --full-auto` | The **cross-review** command run each cycle between adversary and fixer (name is historical — it's the second-model seam, whatever CLI that is). Under `AUTOPILOT_AGENT=codex` it defaults to a `claude -p --output-format=stream-json …` invocation instead (empty — cross-review disabled — when `claude` isn't on PATH). Skipped if binary absent; empty to disable. |
| `AUTOPILOT_CODEX_MODEL` | (none) | Model for codex-agent commands. Empty → `--model` omitted; codex uses its own default (`~/.codex/config.toml`). Only used while `AUTOPILOT_MODEL*` still hold `claude-*` names; a non-claude `AUTOPILOT_MODEL` passes through directly. |
| `AUTOPILOT_CODEX_PRICE_IN` / `_OUT` | (none) | USD per **million** input/output tokens for codex phases (codex reports tokens, not dollars). Both empty (default) → codex phases add $0 to `total_cost_usd`. `input_tokens` includes cached input — use a blended input rate. |
| `AUTOPILOT_MODEL` | `claude-opus-4-8` | Model for implement/plan/research. Top Opus-tier ($5/$25). Set `claude-fable-5` for the frontier model (2× cost), or `claude-mythos-5` with Project Glasswing access. |
| `AUTOPILOT_MODEL_REVIEW` | `claude-opus-4-8` | Cheaper model for the review cycle (reviewer/adversary/fixer). Try `claude-sonnet-4-6` to cut further. |
| `AUTOPILOT_MASTER_MODEL` | `$AUTOPILOT_MODEL_REVIEW` | Model for the `--managed` master session — a conductor, not a code writer, so it tracks the review tier unless pinned. To change the master's *command*, override `AUTOPILOT_AGENT_CMD_MASTER` — but that replaces the whole command **including** the `env BASH_DEFAULT_TIMEOUT_MS=… BASH_MAX_TIMEOUT_MS=…` prefix and `--max-turns 100`; carry them along or hour-long steps get auto-backgrounded mid-run. |
| `AUTOPILOT_REVIEW_CYCLES` | `2` | Max review cycles (clamped 1–3). Default `2` re-reviews the fixer's output (early-exit stops once fixes are clean, so it's usually ~1 extra finder pass). Set `1` for the leanest run, `3` for migration-heavy changes. |
| `AUTOPILOT_REVIEW_MODE` | `agent` | `agent`: the implement agent picks inline vs phased review per task (writes `.review` to state.json). `inline`: always resume the implement session with codex as the independent finder. `phased`: always the classic reviewer→adversary→codex→fixer phases. Inline needs codex on PATH + a resumable session, else falls back to phased. |
| `AUTOPILOT_COMMIT_REVIEW` | `off` | `on` reviews each new commit individually (on `AUTOPILOT_MODEL_REVIEW`) after implement, before the review cycle. Catches per-commit issues earlier; N extra calls (capped at 20), so it's opt-in. |
| `AUTOPILOT_METRICS` | `on` | Append a per-run JSON record to the metrics file (`off` to disable). |
| `AUTOPILOT_METRICS_FILE` | `$XDG_STATE_HOME/autopilot/runs.jsonl` | Where per-run metrics records are appended. |
| `AUTOPILOT_METRICS_SINK` | (none) | Command the record is piped to (PostHog/Langfuse/webhook exporter). |
| `AUTOPILOT_VERIFY_CMD` | `make check test` | Run at end of implement + after each fixer cycle |
| `AUTOPILOT_VISUAL` | `auto` | Visual verification of UI tasks (after review, before merge). `auto` = run but skip non-UI changes; `on` = always; `off` = never. |
| `AUTOPILOT_APP_CMD` | (none) | How the visual phase launches the app. Empty → agent uses the project's run-skill/dev script. |
| `AUTOPILOT_VERIFY` | `off` | `light` (bare `--verify`): test plan → guarded local-main merge → env health-check → browser/API run → PR. `full` (`--verify=full`): adds the `AUTOPILOT_VERIFY_CMD` gate on merged main (rolls back on failure). Legacy `on` = light. |
| `AUTOPILOT_HEALTHCHECK` | (none) | Command that exits 0 when your attached `/dev-setup` env is up (e.g. `curl -fsS localhost:3000/health`). Required for `--verify`. |
| `AUTOPILOT_ENV_RESTART_CMD` | (none) | Opt-in: command that restarts the dev env when the `--verify` health check fails — run at most once per env-verify attempt, wrapped in the restart broadcast. |
| `AUTOPILOT_ENV_RESTART_WAIT` | `120` | Seconds to poll `AUTOPILOT_HEALTHCHECK` after `AUTOPILOT_ENV_RESTART_CMD` before giving up (non-numeric/0 → 120). |
| `AUTOPILOT_APP_URL` | (none) | Base URL agent-browser drives during `--verify` (e.g. `http://localhost:3000`). |
| `AUTOPILOT_BROWSER_CMD` | `agent-browser` | Browser-automation CLI for `--verify`. Skipped if the binary is absent. |
| `AUTOPILOT_LOCK_POLL` | `5` | Seconds between polls while waiting for the cross-instance verify lock (`.git/autopilot-verify.lock`). |
| `AUTOPILOT_SETUP_CMD` | (none) | Run inside fresh worktree (e.g. `pnpm install`) |
| `AUTOPILOT_SYMLINKS` | (none) | Newline list of paths to symlink from source repo (`.env`, `.mcp.json`) |
| `LINEAR_API_KEY` | (none) | Linear personal key (`lin_api_…`). Enables the headless REST fetch path (recommended for `--full`/CI); without it the fetch needs an authenticated Linear MCP. Keep it out of committed files. |
| `AUTOPILOT_QUEUE_DIR` | (none) | If set, phase 06 writes a `<ticket>.ready.json` completion event here for the autopilot-pipeline daemon to consume. |

## Agents

`AUTOPILOT_AGENT=codex` runs the whole pipeline on the Codex CLI: the primary, review, and master profiles all become `codex exec --json --sandbox $AUTOPILOT_CODEX_SANDBOX` invocations — prompt on stdin, JSONL events rendered by `codex_pretty`. The sandbox defaults to **`danger-full-access`**, matching the claude path's `--permission-mode bypassPermissions` (also unrestricted): the stricter `workspace-write` has **no network**, which breaks browser-verify (can't reach localhost or drive agent-browser), implement (can't install a new dependency), and research (can't fetch docs). Set `AUTOPILOT_CODEX_SANDBOX=workspace-write` to opt into the sandbox and accept those limits. The `claude-*` model defaults never leak into codex commands — set `AUTOPILOT_CODEX_MODEL`, or leave it empty to use codex's own configured default.

**Cross-review inverts.** The independent second-model pass must not share the primary model, so under codex the cross seam (`AUTOPILOT_CODEX_CMD` — historical name) defaults to a `claude -p --output-format=stream-json …` invocation when `claude` is on PATH, and to empty (cross-review skipped with a warning) when it isn't.

Capability matrix — what changes under `AUTOPILOT_AGENT=codex`:

| Capability | claude (default) | codex |
| --- | --- | --- |
| All phases (research→merge) | yes | yes |
| `02` research subagent fan-out | `codebase-*` subagents | no fan-out — single-context research |
| Visual verify / `--verify` browser skills | agent-side skills/MCPs | degraded: codex lacks the Claude-Code skills; phases are advisory and skip |
| Inline review (`05i`) | yes (session resume) | off — always phased (no claude session to resume) |
| Cross-review (`05bx`) | codex | claude (inverted; skipped if `claude` absent) |
| `--managed` master | yes | experimental (Bash timeout guardrails are Claude-specific; warned at launch) |
| Cost tracking | `total_cost_usd` from the CLI | tokens × `AUTOPILOT_CODEX_PRICE_IN`/`_OUT` (unset → $0 recorded) |
| Linear fetch | `LINEAR_API_KEY` REST path or Linear MCP | `LINEAR_API_KEY` REST path recommended (codex has no Linear MCP by default) |

Minimal pure-codex `.autopilotrc`:

```bash
: "${AUTOPILOT_AGENT:=codex}"
# optional: pin a model (empty = codex's own default) and price it for cost tracking
# : "${AUTOPILOT_CODEX_MODEL:=gpt-5.5}"
# : "${AUTOPILOT_CODEX_PRICE_IN:=1.25}"
# : "${AUTOPILOT_CODEX_PRICE_OUT:=10}"
```

## Using with non-Claude agents

Set `AUTOPILOT_AGENT_CMD` to any CLI that reads a prompt on stdin and exits non-zero on failure. Examples:

```bash
# Codex CLI
export AUTOPILOT_AGENT_CMD="codex -p"

# Aider
export AUTOPILOT_AGENT_CMD="aider --message-file /dev/stdin"
```

Whichever agent you choose, it must have a Linear MCP server installed and authenticated. The Linear-fetch prompt explicitly refuses to fall back to direct HTTP — single auth path, intentional.

## Phase order

```
worktree → research → plan → [checkpoint] → implement → [per-commit review] → review (×AUTOPILOT_REVIEW_CYCLES, default 2) → visual-verify → [checkpoint] → [--verify: test-plan → local-main merge (+verify-cmd gate in full) → env-verify] → merge|pr|preview|hold

--managed: [worktree] → master(status→step→report)* → merged|exit 3
```

With `AUTOPILOT_COMMIT_REVIEW=on`, a **per-commit review** runs first (after implement, before the cycle): each new commit is reviewed individually on the cheaper review model, flagging only issues still present at `HEAD`; findings feed the same fixer. It's opt-in (N extra calls, capped at 20) and advisory.

The reviewer/adversary/codex checklists cover correctness, tests, architecture, perf, security, style, plus **code-health** — duplication, complexity, and dead-code.

Each `review` cycle runs a finder pass — reviewer → adversary → **codex cross-review** (if `codex` is on PATH) — then the fixer. By default there are up to **two rounds** (`AUTOPILOT_REVIEW_CYCLES=2`), so cycle 2's finder pass **re-reviews the fixer's output** — otherwise fixes (especially risky migration/data changes) can ship unreviewed. **Early-exit** keeps it cheap: if a finder pass leaves no `open` findings the fixer is skipped and the loop stops, so cycle 2 usually converges after just re-reviewing the fixes. Set `AUTOPILOT_REVIEW_CYCLES=1` for the leanest run, `3` for migration-heavy changes. Codex is part of the finder pass, so it must also come up empty before the loop exits. Review phases run on the cheaper `AUTOPILOT_MODEL_REVIEW`.

**Inline review** (`AUTOPILOT_REVIEW_MODE`, default `agent`): for small tasks, four fresh review sessions re-reading the codebase is waste. In `agent` mode the **implement agent judges per task** — it records `{mode: inline|phased, reason}` in `state.json` (criteria: small + self-contained + lean context + low risk → inline; concurrency/schema/auth/cross-cutting or any doubt → phased). Inline replaces a cycle's four phases with one `05i` phase that **resumes the implement session** (warm context, no re-read) and runs **codex as the independent finder**: findings land in `feedback.json` verbatim before triage, fixes are committed, dismissals need reasons, and a dismiss-heavy or still-dirty result escalates to the phased pipeline for the same cycle. Any inline hiccup (no codex, unrecoverable session, phase failure) falls back to phased automatically — same cycle markers, same resume semantics. `inline`/`phased` values pin the path; `review_mode_used` in state.json records what actually ran. Independence is preserved because findings always originate from the second model reading the diff cold; the warm session only triages and fixes.

[Plan-file mode](#plan-file-mode) enters the pipeline at `implement`, skipping `worktree`'s Linear fetch plus the `research`, `plan`, and plan-`[checkpoint]` steps.

**Local-only repos** (no `origin` remote) work too: the worktree branches from the local default branch (`main`/`master`/current), review diffs against it, and the final `merge`/`pr`/`preview` is skipped — the work is left committed on its branch for you to push or merge manually once a remote exists.

Each phase writes a marker to `<worktree>/.autopilot/state.json`. Re-running the entry script skips completed phases.

### Visual verification

After review converges, the `visual-verify` phase checks UI work against the ticket's acceptance criteria in a real browser (`AUTOPILOT_VISUAL=auto|on|off`):

- **Gate:** in `auto` it runs but exits early when the diff has no user-facing UI; `on` always runs; `off` skips the phase.
- **Baseline:** design mockups/screenshots attached to the Linear ticket (`uploads.linear.app` images + image attachments) are downloaded during the fetch into `.autopilot/criteria/` and used as the comparison reference. Figma links are noted but not rendered.
- **Run:** it launches the app via `AUTOPILOT_APP_CMD` (or the project's run-skill/dev script), drives the acceptance flows with the agent's Playwright tooling, and saves screenshots to `.autopilot/screenshots/`.
- **Findings:** unmet criteria become `open` items (`source:"visual"`) the fixer addresses, then it re-verifies (bounded to 2 passes). A `.autopilot/visual-report.md` and the screenshots are surfaced at the review checkpoint.

Requires the worktree agent to have browser tooling (the `webapp-testing`/`dev-browser` skill or a Playwright MCP) and a launchable app. It's advisory — a phase error warns and continues rather than aborting the run.

### Verify pipeline (`--verify` / `--verify=full`)

`--verify` adds a **single-machine** verification stage between the review checkpoint and the PR (works with `--interactive` or `--full`):

1. **Test plan** — compose a manual test plan from the ticket + diff (each step tagged `[browser]` or `[api]`), have **codex** cross-review it, then refine it to `.autopilot/test-plan.md`.
2. **Local-main merge** — merge the branch into your source checkout's **local `main`** with agent conflict-resolution. Guarded: it backs up `main`, rolls back on an unresolvable conflict, and **never pushes**. Uncommitted WIP in the source repo is fine — the merge runs in-place, and git itself refuses (changing nothing) if your WIP overlaps files the merge would touch. Rollback is WIP-safe (`reset --keep`, with a stash/restore fallback): a failed verify never destroys WIP.
   - **`--verify=full` only:** run `AUTOPILOT_VERIFY_CMD` on the merged main (typecheck/lint/test), rolling the merge back if it fails. Bare `--verify` (light) skips this gate — the worktree already passed its own review/verify cycles — and goes straight to the env run. Legacy `AUTOPILOT_VERIFY=on` behaves as light.
3. **Env verify** — health-check your `/dev-setup` env (`AUTOPILOT_HEALTHCHECK`), then run the plan against the env (now serving merged main): `[browser]` steps driven like a real user via **agent-browser** (`AUTOPILOT_BROWSER_CMD` against `AUTOPILOT_APP_URL`), `[api]` steps as direct HTTP calls. When `AUTOPILOT_ENV_RESTART_CMD` is set, a failed health check triggers **one** broadcast-wrapped restart attempt (announce → restart → poll up to `AUTOPILOT_ENV_RESTART_WAIT`s → ready) before falling back to the advisory skip. Results (`.autopilot/test-results.md` + screenshots) carry an **Environment under test** header (branch@sha, dirty flag).
4. **PR** — the normal PR step.

**Modes:** in `--interactive` it prompts you to reload the env before the health-check; in `--full` run mode it skips the prompt and assumes the env is already running and hot-reloading local `main` (so the browser step tests stale code if it isn't). Set `AUTOPILOT_HEALTHCHECK` + `AUTOPILOT_APP_URL`, and have `agent-browser` on PATH. The env/browser steps are **advisory** (recorded, not a hard gate); the merge is **not** (an unresolvable conflict — or in full, a failing verify gate — fails the run and is rolled back).

**Multiple instances:** several autopilots can target the same local `main` (light or full). Only the **merge itself** is serialized, on a lock at `.git/autopilot-verify.lock` — waiters stand by and start the moment it frees (dead holders reclaimed automatically); each merge stacks on the main the previous instance left. Browser runs are **not** serialized: another instance merging mid-run bumps the restart epoch, and the browser agent re-checks steps that failed under it (wait for `ready`, retry once) instead of reporting false failures. `AUTOPILOT_LOCK_POLL` (default 5s) tunes waiter polling.

**Local-main hygiene:** new worktrees always branch from **`origin/<main>`** (fetched fresh), never local main — so verify-merges can't leak into new work. They do accumulate on local main, though; once their PRs land upstream, refresh when no verify is in flight: `git fetch origin && git reset --keep origin/main` (`--keep` preserves WIP).

Service restarts (yours or another instance's) are broadcast via `<repo>/.autopilot-state/restart.json` — see [docs/restart-protocol.md](docs/restart-protocol.md) for the contract. Dev-setup etiquette: announce before you restart, and if the epoch grew since you last looked, retry your latest failed steps before diagnosing — the browser-verify agent does this automatically.

### Managed mode (`--managed`)

`--managed` creates the worktree, then hands the run to **one headless master agent session** (`prompts/00-master.md`) that drives the same ralph loop through step-level verbs: `status` → `step <next>` → classify the report → repeat. The pipeline itself is unchanged — same phases, prompts, state markers, and locks — what moves into the master is the **judgment**: how to classify a failure (transient / content / structural), whether to spend a retry, what one-sentence `--note` to attach to a re-step, and when to escalate. Composes with `--full` / `--verify` — the master's steps inherit them.

**Degradation guarantee:** kill the master at any time — it can never strand a run. Resume with either driver:

```bash
autopilot --managed <ticket>   # a new master reconstructs from reports.jsonl + state.json
autopilot <ticket>             # the classic loop picks up from the same phase marker
```

Before resuming, confirm the in-flight step's agent process actually ended — killing the master does not kill a phase agent it had already launched, and an orphaned step keeps running (two agents driving one worktree race each other).

**Exit codes:** `0` only when the run reached phase `merged`. `3` when the master session ended short of it (escalated, stalled, out of turns) — the decision trail is `<worktree>/.autopilot/reports.jsonl`, and the master's final message in `<worktree>/.autopilot/logs/00-master.log` is its diagnosis. Any other nonzero is the master session itself failing (the process rc propagates).

**Run it headless with `--full`.** Managed + interactive needs a live tty: the 03/07 checkpoints talk to you on the terminal while the master blocks on the step. The launcher warns about the combination, and a checkpoint without a usable tty fails fast instead of hanging.

**The master may decide** failure classification, retries (at most 2 re-steps per phase, counted across master restarts via `reports.jsonl`), notes, and escalation. **It may not** skip a quality gate (review cycles, checkpoints, verify phases — the verbs' gating refuses out-of-order steps anyway), edit code, or run git mutations — it's a conductor, not a player.

#### Verbs

The master's control surface — equally usable by hand to drive or inspect any run:

| Verb | What it does | Stdout |
| --- | --- | --- |
| `autopilot step <phase> [--ticket X] [--note "…"]` | Runs exactly one phase, gated by the same marker logic as the classic loop; `--note` appends one sentence of context to the phase prompt | One report JSON (`phase`, `rc`, `duration_s`, `ts`, `cost_usd`, `open_findings`, `artifacts`, `error_tail`, `session_id`), also appended to `reports.jsonl`; exit code = the step's rc |
| `autopilot status [--ticket X]` | Where the run is and what comes next | One compact JSON object (`ticket`, `phase`, `next`, `open_findings`, `total_cost_usd`, `branch`, `worktree`, `verify`, `review_mode_used`, `last_report`) |
| `autopilot next [--ticket X]` | Next phase to run | The phase name; nothing + rc 1 when the pipeline is complete |
| `autopilot report <phase> [--ticket X]` | Re-reads a phase's last result | That phase's last `reports.jsonl` line; rc 1 when none |

Contract:

- **Outcomes classify by payload shape, never by rc alone:** `{"error": …}` is a gate refusal (rc 3 — `phase already done`, `prerequisite missing`, or `verify disabled`; no work ran), `{"phase": …}` is a step report whose `.rc` is the step's outcome.
- **One in-flight step per worktree:** re-stepping a phase while its step is still running races the worktree and the phase log — wait for it or kill it first.
- **stdout carries only the answer:** the JSON (or phase name) — progress and logs go to stderr, so verbs pipe cleanly into `jq`.

Phase names are the ones `autopilot next` and the usage text print (`01-worktree` … `06-merged`), with `05-review-cycles` as a single **aggregate** phase — one step runs the whole remaining review loop. `--ticket X` resolves the worktree from anywhere; without it, run from inside a worktree.

## Resuming after interruption

Re-run the exact same command and autopilot continues from the last completed phase:

```bash
cd /path/to/your/repo
autopilot https://linear.app/<team>/issue/TEAM-123/some-slug
```

State lives in `<worktree>/.autopilot/state.json` — that file is the resume protocol. The script reads `.phase` and skips every phase already done.

### Where it picks up

| Interruption point | Behavior on re-run |
| --- | --- |
| Between phases (script exited cleanly) | Continues at the next phase. |
| Mid-phase (Ctrl-C while the agent was running) | That phase never marked done → re-runs from scratch. Prompts are written to be idempotent (`02-research` clobbers `research.md`; `04-implement` reads plan checkboxes and skips done tasks; etc). |
| At a checkpoint waiting for input | You're re-prompted. No work lost. |
| Phase failed non-zero (e.g. `make check test` failed at end of implement) | Phase didn't mark done — re-run picks up there. Fix the underlying issue first if needed. The failed phase's log is at `<worktree>/.autopilot/logs/<phase>.log`. |

### Inspecting current state

```bash
WT=~/wt/<project>/<ticket>
jq -r '"phase=\(.phase)  cost=$\(.total_cost_usd // 0)"' "$WT/.autopilot/state.json"
ls "$WT/.autopilot/logs/"
```

### Forcing a phase to re-run

If you want to redo a specific phase (e.g. regenerate the plan with a fresh context), back the phase pointer up to *before* the marker you want re-run:

```bash
WT=~/wt/<project>/<ticket>
# To regenerate the plan: rewind to research_done
jq '.phase = "research_done"' "$WT/.autopilot/state.json" \
  > "$WT/.autopilot/state.json.tmp" && mv "$WT/.autopilot/state.json"{.tmp,}
autopilot <linear-url>
```

Valid phase markers (in order): `none`, `worktree_done`, `research_done`, `plan_done`, `plan_approved`, `implement_done`, `review_cycle_1_done`, `review_cycle_2_done`, `review_cycle_3_done`, `review_approved`, `merged`.

### Starting completely fresh

```bash
WT=~/wt/<project>/<ticket>
BRANCH=$(jq -r .branch "$WT/.autopilot/state.json")
rm -rf "$WT"
git -C /path/to/source/repo worktree prune
git -C /path/to/source/repo branch -D "$BRANCH"
autopilot <linear-url>
```

### Running multiple tickets

State is per-worktree, so different tickets resume independently. `autopilot URL-A` and `autopilot URL-B` write to different `.autopilot/state.json` files under different worktree directories — you can have one ticket paused at a checkpoint and start another in a fresh terminal without conflict.

## Metrics

Every run appends one JSON line to `AUTOPILOT_METRICS_FILE` (default `~/.local/state/autopilot/runs.jsonl`) — cost, cycles, final action, per-phase cost/turns, and findings grouped by source × status. It's emitted on any exit (success, failure, interrupt), so partial runs are captured too. Disable with `AUTOPILOT_METRICS=off`; export elsewhere by setting `AUTOPILOT_METRICS_SINK` to a command the record is piped to (e.g. a curl poster to PostHog/Langfuse).

This makes tuning evidence-based rather than guesswork. Examples (`F=~/.local/state/autopilot/runs.jsonl`):

```bash
# Is the codex cross-review earning its cost? (findings it surfaced that got fixed)
jq '[.findings_by_source.codex.fixed // 0] | add' "$F" | jq -s add
# Average cost per run, and cost share of each phase
jq -s 'map(.cost_usd) | add/length' "$F"
jq -s 'map(.per_phase|to_entries[]) | group_by(.key) | map({phase:.[0].key, cost:(map(.value.cost)|add)})' "$F"
# How often review converged in one round (early-exit) vs needed cycles
jq -s 'group_by(.cycles) | map({cycles:.[0].cycles, runs:length})' "$F"
# Severity/noise: adversary drops vs. real catches
jq -s 'map(.findings_by_source.adversary // {}) | {dropped:(map(.dropped_by_adversary//0)|add), fixed:(map(.fixed//0)|add)}' "$F"
```

## Layout

```
bin/autopilot       Entry script
lib/                Sourced bash modules
prompts/            Per-phase prompt templates ({{VAR}} substitution)
templates/          Initial state.json, feedback.json, plan template
tests/              bats-core unit tests
```

## Development

```bash
make test    # bats tests
make lint    # shellcheck
```

## Potential improvements

The pipeline (state machine, phases, checkpoints, review cycle) is agent-agnostic, but a few pieces still assume Claude Code. Cleanup ideas for anyone who wants to send a PR:

### Agent-agnostic mode

Add `AUTOPILOT_AGENT=claude|codex|aider` that picks the right defaults so users don't hand-craft every flag.

The agent-profile seam (`lib/agent.sh::agent_cmd_for` / `agent_filter_for`) already
dispatches command + output filter by profile name (`primary`, `cross`). Extending it to
a full `AUTOPILOT_AGENT=claude|codex|aider` selector for the *primary* agent is the
natural next step.

- **Pretty filter** (`lib/agent.sh::agent_pretty`) — currently parses Claude's `stream-json` schema (`{"type":"assistant","message":{"content":[...]}}`). Non-JSON lines already pass through verbatim, so dropping `--output-format=stream-json` from `AUTOPILOT_AGENT_CMD` gives you the agent's native streaming UI for free. A proper fix is per-agent filters dispatched by the new env var.
- **Permission flag** — `--permission-mode bypassPermissions` is Claude-Code syntax. Codex uses `--full-auto`; aider auto-approves by default.

### Prompt portability

`prompts/02-research.md` references Claude Code's `codebase-*` subagents by name. Other agents don't have those. Either:
- Make subagent invocation conditional on agent type, or
- Rewrite the research prompt to be agent-neutral (just "explore the codebase via Read/Grep/Glob and produce research.md").

### Linear fetch

`lib/linear.sh::linear_fetch` prefers the **Linear REST API** (`linear_fetch_via_api`) when **`LINEAR_API_KEY`** is set — workspace-portable, headless, and no agent/MCP dependency for the cheapest phase. Set it (a `lin_api_...` personal key) for `--full`/CI runs; otherwise the fetch falls back to the agent's Linear MCP, which needs interactive OAuth and **won't work headless**. The REST path also captures the ticket's reference images (see [Visual verification](#visual-verification)).

### Worktree placement convention

Default worktree base is `$HOME/wt/<project>/<ticket>/`. Repos with their own worktree tooling (e.g., trayoai's `scripts/worktree-new` puts them in `.worktrees/` with port-offset Docker stacks) won't get that integration. A hook (`AUTOPILOT_WORKTREE_CMD=./scripts/worktree-new`) would let autopilot delegate creation to the repo's own script.

### Per-phase model overrides

The review cycle is split off via `AUTOPILOT_MODEL_REVIEW` (default `claude-opus-4-8`): reviewer/adversary/fixer run on it through the agent-profile `review` seam, while implement/plan/research use `AUTOPILOT_MODEL`. Finer-grained per-phase knobs (`AUTOPILOT_MODEL_ADVERSARY`, etc.) are a natural extension of the same `agent_cmd_for` dispatcher.

### Intra-phase agent fan-out (subagents / workflows)

The bash pipeline is the right *spine* — portable across agent CLIs, resumable across crashes/checkpoints, transparent on-disk state — and the top-level flow (implement → review → merge) is inherently sequential, so it should stay as-is. The leverage is *inside* phases that are naturally multi-perspective or parallel. `research` already fans out (`codebase-*` subagents); `review` is the next candidate. Two ways to add it, both **Claude-only**, so they'd be gated behind a config with the current serial review as the fallback:

- **(a) Prompt-level fan-out (recommended first):** the reviewer prompt spawns N parallel dimension-subagents (correctness / security / perf / tests), dedups, then adversarially verifies each survivor. Improves coverage *and* wall-clock (parallel), and is *more* independent (each dimension a fresh agent, no shared blind spot). No new substrate — it runs inside the existing `claude -p` review phase and degrades to a normal review on non-Claude agents. Fan-out is "what runs inside a review cycle," so it composes with the early-exit loop.
- **(b) Workflow-backed phase:** back a phase (e.g. `05a`) with a deterministic Workflow script (parallel/pipeline primitives, schema'd output, its own journal) by swapping that phase's agent command. More orchestration power, but couples to the Claude Code/Workflow runtime — so it must be opt-in (like the codex tier) with the bash path preserved.

Whole-pipeline rewrites into a single workflow/subagent session are **not** recommended: they trade away agent-agnosticism, cross-session resumability, and human-checkpointing for parallelism the sequential spine can't exploit.

### Testing gaps

`make test` covers config/linear/phases/state/agent_pretty. Not covered: `phase01.sh` (worktree creation), `phase06.sh` (merge/pr/preview/hold), `review.sh` (cycle driver), `checkpoint.sh` (interactive `read` loop). These need fixture-based or pty-driven tests.

### UX

- Setup command output (`pnpm install`, `prisma generate`) is unfiltered raw stdout — fine but loud. Could be silenced behind a "show on failure" toggle.
- No way to skip phases ad-hoc (e.g., "I already have a plan, jump to implement"). A `--from <phase>` flag would help.
- No dry-run of what each phase will do before kicking it off.

## License

MIT
