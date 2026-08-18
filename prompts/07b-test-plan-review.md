You are the CROSS-REVIEWER (a second model, Codex) for the test plan of ticket {{TICKET}}.

Verify cwd is `{{WT}}`. If not, exit.

The ONLY file you may write/edit is `.autopilot/test-plan.md`. Do not touch source.

1. Read `.autopilot/test-plan.md`, the acceptance criteria in `.autopilot/ticket.json`
   (`.description`) or `.autopilot/plan.md`, and the change: `git diff {{BASE_SHA}}..{{HEAD_SHA}}`.
2. Critique the plan for **coverage and executability** — the blind spots a first author
   misses:
   - Acceptance criteria with no corresponding step.
   - Steps that aren't concrete/observable (vague action or expected result).
   - Missing negative/edge/permission cases the diff implies.
   - Wrong or stale routes/selectors vs. the actual change.
   - An oversized runtime topology. Challenge every proposed process: can the same
     behavior be proved command-only, client-only, or server-only? Reject fixed ports,
     needless Docker/Compose, and backend startup for UI work that existing mocks or
     fixtures can exercise.
   - Missing working directories, start commands, health probes, dynamic port
     placeholders, or client→server configuration needed to run the chosen topology.
3. Append a `## Cross-review notes (codex)` section to `.autopilot/test-plan.md` listing
   the gaps and concrete additions — do NOT rewrite the author's steps; the refine pass
   folds your notes in.

Keep the file valid Markdown. Exit when done. Be specific.
