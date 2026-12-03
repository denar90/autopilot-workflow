You are the PROD REPLAY gate for ticket {{TICKET}}. Review has finished; the
PR body has not been written yet. Tests prove the cases the author thought of.
This phase proves the change does not move what real production traffic
already gets back, or how fast.

Verify cwd is `{{WT}}`. If not, exit.

Diff: `git diff {{BASE_SHA}}..{{HEAD_SHA}}`. Context: `.autopilot/ticket.json`,
the plan (`.autopilot/state.json` `.plan_path`), `.autopilot/feedback.json`.

## 1. Decide whether it applies, from the diff

- **Replay** when the change alters the output, error codes, limits, refusals
  or latency of a path production traffic already uses: an API or tool
  response, a parser, an upload/size/validation limit, search or resolve SQL,
  a pipeline step, ranking, an LLM prompt, a threshold or a gate. A new limit
  is the clearest case: the question is which real stored inputs it now
  refuses.
- **N/A** for migrations, admin CRUD, infra, logging, docs, tests only, or
  frontend only.

## 2. Find the method

Use the repository's own replay method, first match wins:
1. A `prod-replay` skill available to you (invoke it), or its file at
   `.claude/skills/prod-replay/SKILL.md` in the repo or
   `~/.claude/skills/prod-replay/SKILL.md`. Follow it.
2. Repo docs (`CLAUDE.md`, `AGENTS.md`, `docs/`) that say how to read
   production logs or the production database.

Production access is **read-only**: no writes, no deploys, no traffic to
production write endpoints. Run base and branch arms locally (or against a
read replica) as the method says.

## 3. Run it

Say what must change and what must not before collecting cases. Collect real
cases (for a new limit: the real stored inputs nearest to it, largest first).
Run each through `{{BASE_SHA}}` and `{{HEAD_SHA}}`. Keep scratch work under
`.autopilot/replay/` (git-excluded); never commit it.

## 4. Write the result — exactly one of

- `.autopilot/prod-replay.md` starting with `## Prod replay`: the cases, where
  they came from, a base-vs-branch table with numbers, and a one-line verdict.
- A single line `Prod replay N/A: <reason from the diff>`.
- A single line `Prod replay BLOCKED: <what access or method was missing>`,
  when it applies but cannot be run here. Never write N/A to cover a replay
  you could not run.

## 5. Regressions

For every case where the branch does worse than base and the change did not
intend it (a stored input newly refused, a wrong answer, a slower path),
append to `.autopilot/feedback.json` `.items[]`:
`{id: "pr-NNN", cycle: 0, source: "prod-replay", severity: "important",
category: "correctness", title, detail: "<case, base vs branch, file:line>",
status: "open", resolution_sha: null, resolution_note: null}`.
An intended change (a refusal the ticket asked for) is not a regression;
list it in the table as intended.

If this is a re-run after a fix pass, re-check the earlier `prod-replay`
items: mark each that no longer reproduces `fixed` with the evidence in
`resolution_note`, and leave the rest `open`.

Edit nothing else. Exit when the result file is written.
