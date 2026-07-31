# Managed master — design

Put a master agent on top of the ralph loop. The bash state machine stays the
source of truth; the master drives it through step-level verbs, subagent
phases report back compactly, and judgment (modes, retries, escalation) moves
into the master. This is the stepping stone to a multi-ticket factory.

## Decisions (from brainstorm)

- **Authority:** bash stays truth. Phases, markers, locks, broadcasts, resume
  — all unchanged. The master adds judgment *between* steps and physically
  cannot corrupt a run (`step` refuses out-of-order requests via `need`).
- **Powers:** adaptive within rails. The master classifies failures, retries
  with a `--note` diagnosis, remediates transient failures, and escalates
  when stuck. Review mode and verify flavor are NOT its calls — config and
  CLI flags fix those before it starts. It never skips a quality gate, never
  edits code, never touches git directly — conductor, not player.
- **Runtime:** one headless claude session per ticket
  (`autopilot --managed <ticket>`), foreground, same stream-json plumbing as
  phases, logged to `.autopilot/logs/00-master.log`, model
  `AUTOPILOT_MODEL_REVIEW` by default.

## Verb interface (bash)

```
autopilot step <phase> [--ticket TRA-X] [--note "<context>"]  # one loop iteration
autopilot status  [--ticket TRA-X]      # phase, open findings, costs — JSON
autopilot report  <phase>               # compact JSON report of a completed phase
autopilot next    [--ticket TRA-X]      # what the classic loop would run next (hint)
```

`step` wraps the existing run_phase / run_review_cycle / verify blocks
verbatim. Every step prints a report to stdout and appends it to
`.autopilot/reports.jsonl`:

```json
{ "phase": "05-review-cycles", "rc": 0, "cost_usd": 1.42, "duration_s": 210,
  "ts": "2026-07-29T12:00:00Z", "open_findings": 3,
  "artifacts": [".autopilot/feedback.json"],
  "error_tail": null, "session_id": "9c3b…" }
```

Reports are the subagent→master channel: ~15 lines per step, never the raw
logs (master greps a log only when diagnosing). `--note` injects extra
context into the phase prompt render (used for informed retries).

## Master session

`prompts/00-master.md`: loop `status → decide → step → read report`, until
merged or escalation. Failure playbook on rc != 0: classify from error_tail
(+ log grep) — transient (env down, lock wait, API hiccup) → remediate/wait,
re-step; content → re-step the right phase with `--note`; structural →
escalate. Escalation is headless and state-based (the model cannot control
`claude -p`'s exit code): the master writes its diagnosis as its final
message and ends the session; the launcher treats any master end short of
phase `merged` as blocked — exit 3 with a pointer to reports.jsonl and the
master log. Interactive checkpoints inside phases still reach the tty
through the step's own plumbing (with a fail-fast when no tty is attached).

A resumed master reconstructs context from `reports.jsonl` + `state.json`,
never from its dead session.

## Degradation guarantees

- Classic `autopilot <ticket>` unchanged and remains the default.
- Both drivers use the same phase markers: kill a master mid-run and resume
  with either `--managed` (new master) or the classic loop.
- A master crash can never strand a ticket outside the bash loop's reach.

## Testing

- Verbs are bats-testable: step runs exactly one phase and refuses
  out-of-order; report JSON is schema-stable (jq); `next` must equal what the
  classic loop would run for any state (table test).
- Master prompt is validated by dogfooding on a small ticket; every judgment
  is auditable in reports.jsonl.

## Factory (next step, not this one)

Factory daemon = ticket queue → spawn one `autopilot --managed --full` per
ticket → watch each `reports.jsonl` for blocked/merged → dashboard/notify.
Masters don't know the factory exists; it only reads files and spawns
processes. Coexistence safety (verify lock, restart broadcast, origin/main
worktrees) is already shipped.
