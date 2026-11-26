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
   - ## Prod replay — the contents of `.autopilot/prod-replay.md` verbatim
     (its table, or its `Prod replay N/A:` / `Prod replay BLOCKED:` line). If
     it says BLOCKED, say plainly that the replay is still owed. If the file is
     missing, write `Prod replay: not run`.
   - ## Notes — anything reviewers should pay attention to (any wontfix items from feedback.json)
4. **Check every claim before you keep it.** Each Summary bullet and each
   statement about behaviour ("X is checked before Y", "nothing a user sees
   has changed", "refuses Z") must be true on every path in the code at
   HEAD — open the code and confirm it. If a claim holds on one path only,
   say which; if it is false, drop it. New user-facing messages or newly
   refused inputs are user-visible changes: never write that nothing a user
   sees has changed when there are any.
5. If the ticket title describes more or other work than this PR does (for
   example the ticket is split into parts and this is one of them), write a
   title for what the PR does to `.autopilot/pr-title.txt` (one line, under
   72 characters). Otherwise do not create that file.

Exit after writing the file.
