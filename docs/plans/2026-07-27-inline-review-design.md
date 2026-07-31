# Inline review — design

Small tasks shouldn't pay for four fresh review sessions that each re-read the
codebase. When the implement agent judges the change small and its context
lean, the review happens *in the implement session* (resumed), with **codex as
the independent finder** — fresh eyes come from the second model, speed and
token savings from the warm context.

## The gate: agent judgment

`AUTOPILOT_REVIEW_MODE = agent | inline | phased` (default `agent`).

In `agent` mode, the implement prompt's final step is to choose and record:

```json
"review": { "mode": "inline" | "phased", "reason": "<mandatory>" }
```

Criteria are judgment, not thresholds: inline when the change is small and
self-contained, the session context is still lean, and the risk class is low;
phased for concurrency, schema/migrations, auth/security, cross-cutting
refactors, or any doubt. The reason is logged and recorded (`review_mode_used`
in state.json) so the judgment is auditable over time.

Two feasibility overrides only (physics, not judgment): codex must resolve on
PATH (inline's independence comes from the second model) and the implement
session id must be recoverable from `.autopilot/logs/04-implement.log`.
Either missing → phased, logged. Missing/malformed `review` block → phased.
`inline`/`phased` values pin the path and skip the agent's choice.

## Inline cycle mechanics

Inline cycle N replaces 05a/05b/05bx/05c with one phase, `05i-inline-review`,
executed by resuming the prior session (`--resume <sid>` appended to the
primary agent command; cycle 1 resumes the implement session, later cycles the
previous 05i session):

1. Run codex yourself (Bash, `AUTOPILOT_CODEX_CMD`) on `BASE_SHA..HEAD_SHA`
   with reviewer instructions; append findings **verbatim** to `feedback.json`
   (`found_by: "codex-inline"`, `status: "open"`) before triaging any.
2. Triage each: fix (commit) and mark `fixed`, or mark `dismissed` with a
   mandatory reason. No silent drops.
3. Re-run codex once on the post-fix diff. Substantive findings remain, or
   dismissals outnumber fixes → set `review.escalate = true` in state.json and
   exit 0.

Driver rules (`bin/autopilot` + `lib/review.sh`):
- escalate, phase failure, corrupt feedback.json, or open items left → **fall
  back to the phased cycle for the same N**. Same `review_cycle_N_done`
  markers, so interrupt/resume semantics are identical to today.
- Codex re-pass clean + nothing open → `REVIEW_CONVERGED`, same early-exit as
  phased.
- The chosen and actually-used path is recorded in state.json and metrics.

## Why this is safe

- Independence preserved: findings originate from codex, which re-reads the
  diff cold; the warm session only triages and fixes.
- Self-justification guard: verbatim findings land in feedback.json before
  triage; dismissals need reasons; dismiss-heavy triage escalates to phased.
- Nothing new to resume: inline is one phase inside the existing cycle
  markers; every failure path degrades to the battle-tested phased pipeline.
