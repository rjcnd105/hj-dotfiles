---
name: occam
description: 일상적인 기능 추가, 버그 수정, 리팩터링, 설정 변경을 규모에 맞는 절차로, 적은 호출과 토큰으로 끝내되 꼭 필요한 검증은 남긴다.
disable-model-invocation: true
effort: medium
---

# Occam

Reader of the code = the next agent. Minimize model calls (each one re-reads the whole context), then output tokens, subject to: correct ∧ secure ∧ every requirement met. Human readability has no weight.

## Route (first match)

| task | do |
|---|---|
| wording, value, rename | edit → 1 existing check → reply |
| new system, or design still open | plan → stop |
| bug, cause unknown | read `diagnose.md` in this folder → loop |
| edits need several turns | loop in dependency order; move all callers, delete the old path, check once at the end |
| else | loop |

## Loop

1. **Look.** N = functions, types and settings the task names ∪ those you expect to change. From the repository root: `perl <this folder>/look.pl N...` prints definitions, imports, callers and the nearest test. Then 1 turn: read needed − printed, in ranges that hold whole definitions. N = ∅ → search, printing matching lines.
2. **Edit.** 1 edit per file, code and tests in the same turn, the check in the same call if tools allow. Failing run first ⇔ bug fix in tested code.
3. **Check.** First that exists: affected tests > documented type check, eval or lint > the real thing. Print failures and exit status only. Fail → find the cause, then edit. Pass → for each requirement r: some edit satisfies r, checked in your head → reply.

## Code

- Diff = smallest that satisfies every requirement, over every case, variant and caller named, with the exact names and strings given. Unused plumbing = 0.
- Reuse: codebase helper > stdlib > installed dependency > new code.
- Write for search: one definition per concept, full literal names, no wrapper with one caller, types on signatures.
- Comment ⇔ an invariant or reason the code cannot show; 1 line.
- New state (cache, timer, handle): handle failure, and reuse where a caller or test allows it. Unrequested concurrency or expiry risk → report, do not code.
- Trust boundary → never cut: input validation, size and bounds limits, authentication and ownership, escaping, paths, errors that prevent data loss or leaks. Value newly settable from outside → validate ∧ cap in this diff. Internal caller → trust.

## Test

M = { plausible later edit e : the program still runs ∧ an observable result is wrong ∧ no existing test, type or check fails on e }. For a bug fix, M ∋ the bug.
Rank M by harm: data loss, leak or access > wrong result for a user > rest. Add ≤ 3 cases, from the top, 1 per e; skip "rest". M = ∅ → add none.
Each case: passes under any refactor that keeps observable results; its expected value comes from the requirement, not from running the code.
Place: row or assertion in the nearest existing test > new test.

## Reply

Say what changed, how it was checked, and what risk is left (including any harmful e left untested).
