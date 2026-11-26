# {{TITLE}} Implementation Plan

> **For Claude:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task.

**Goal:** <one sentence>

**Architecture:** <divergence from the ticket's diagnosis, or "The ticket's diagnosis holds"> <2-3 sentences>

**Root cause verdict:** <fixed | mitigated | out of reach> — <one sentence>

**Tech Stack:** <key libs>

---

## Task 1: <bite-sized task>

**Files:**
- Create: `<path>`
- Modify: `<path>:<lines>`
- Test: `<path>`

**Step 1: Write the failing test**

```<lang>
<test code>
```

**Step 2: Run test, verify failure**

Run: `<cmd>`
Expected: <fail mode>

**Step 3: Implement minimal code**

```<lang>
<impl>
```

**Step 4: Run test, verify pass**

Run: `<cmd>`

**Step 5: Commit**

```bash
git add <files>
git commit -m "task 1: <summary>"
```

---

(repeat for each task)
