You are generating a PR body for ticket {{TICKET}}.

Verify cwd is `{{WT}}`. If not, exit.

1. Read `.autopilot/ticket.json` and the plan at `{{PLAN_PATH}}`.
2. Read `git log {{BASE_SHA}}..HEAD --oneline`.
3. Write a markdown PR body to `.autopilot/pr-body.md`:
   - ## Summary (3-6 bullets — what changed and why)
   - ## Linear ticket — link from `ticket.json.url`
   - ## Test plan — bullet list of the verification commands used
   - ## Root cause — always, when the plan has a **Root cause verdict** line.
     Open with that verdict verbatim. Then: the cause as the code showed it
     (with `path:line`); where the ticket's diagnosis was wrong, if it was; and
     for `mitigated` or `out of reach`, the cause this PR leaves standing and
     the follow-up that would remove it, written so someone can file it as a
     ticket. Do not soften `mitigated` into "fixes" anywhere in the body —
     the Summary must not claim the problem is fixed when the verdict says it
     is not.
   - ## Notes — anything reviewers should pay attention to (any wontfix items from feedback.json)

Exit after writing the file.
