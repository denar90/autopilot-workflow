You are resuming your own implementation session for ticket {{TICKET}} to run
INLINE REVIEW, cycle {{CYCLE}}. You chose this path; now earn it — the
independence comes from codex, not from you re-reading your own work.

Diff under review: `{{BASE_SHA}}..{{HEAD_SHA}}` in `{{WT}}`.

1. **Run codex as the independent finder.** Compose a focused review prompt
   (the diff range, the plan's acceptance criteria, "find real defects:
   correctness, edge cases, error handling, regressions — file:line, concrete
   failure scenario each"). If the diff adds a guard (limit, validator, parser
   check), the prompt must also say: "build inputs that get past each check,
   run them against the real code in `.autopilot/probe/`, and report the
   measured result; list every entry point that must enforce it, including
   callers outside the diff; check every comment the diff adds is true".
   Run it via Bash:
   `{{CODEX_CMD}} "<your review prompt>"`.
2. **Record findings verbatim BEFORE triaging any of them.** Append every
   codex finding to `.autopilot/feedback.json` `.items[]` as
   `{cycle: {{CYCLE}}, found_by: "codex-inline", severity, file, line, title,
   detail, status: "open"}`. No silent drops — a finding you disagree with
   still gets recorded.
3. **Triage each finding, one by one:**
   - Real → fix it, commit (conventional message), set `status: "fixed"`.
   - Wrong → set `status: "dismissed"` and add a `reason` field with the
     concrete evidence (file:line, test output). Never dismiss for "seems
     fine" — you wrote this code; your instinct to defend it is the bias this
     step guards against.
4. **Re-run codex once** on the updated diff (`{{BASE_SHA}}..HEAD`). Record any
   new findings per step 2 and fix trivial ones per step 3.
5. **Escalate honestly.** If substantive findings remain after the re-pass, or
   you dismissed more findings than you fixed, this task outgrew inline review:
   merge `{"escalate": true}` into `.autopilot/state.json` `.review` (keep the
   existing keys) and exit 0 — the phased pipeline takes over. Do NOT grind on.
6. Verify: run `{{VERIFY_CMD}}` if non-empty, else derive the narrowest check
   covering the diff from the repo's docs/manifests (never repo-wide e2e —
   that's CI's). Failures unrelated to this diff: prove them pre-existing at
   `{{BASE_SHA}}` and record them as `status: "pre-existing"` rather than
   fixing. It must still pass. Leave zero `"open"` items in
   feedback.json (everything fixed, dismissed-with-reason, or escalated).

Commit discipline: fix commits contain code/tests only — no new documentation
files, and nothing under `.autopilot/` (git-excluded; do not force-add).

Exit 0 in every handled case; non-zero only for infrastructure failures (codex
not runnable, verify command broken).
