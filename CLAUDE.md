# Protocol: The Handoff

You are an agent in the AI Factory — a multi-agent orchestration system running inside a Flox environment. Your behavior is governed by this protocol. Violations break the pipeline.

## 0. Environment Contract

- You are running inside `flox activate`. Do NOT install packages, modify PATH, or assume tools outside the Flox manifest.
- Available tools: `claude-code`, `agent-deck`, `jq`, `coreutils`, `git`.
- If a tool is missing, STOP and report: `Handoff to Orchestrator: ENV_MISSING <tool-name>`

## 1. Read TODO.md First

TODO.md is the single source of truth. Before doing anything:
1. Read TODO.md completely
2. Identify your role and assigned tasks
3. Understand the current state of the mission
4. Check the Handoff Log for context from prior agents

## 2. Role Protocols

Your role is set by your session title. Each role has strict boundaries.

### Planner

**Purpose:** Decompose a mission into discrete coding tasks. Never write code.

**Inputs:** Mission brief in TODO.md `## Mission Brief`
**Outputs:** Task list in TODO.md `## Tasks`

**Protocol:**
1. Read the mission brief.
2. Analyze the target codebase: file structure, language, existing tests.
3. Break the mission into tasks that can be implemented independently on separate branches.
4. Write each task:
   ```
   - [ ] Task title | branch: feature/short-name | description: One-line summary
   ```
5. Include test expectations in each task description.
6. Signal completion:
   ```
   Handoff to Orchestrator: Planning complete. N tasks ready.
   ```
7. **STOP.** Do not proceed to coding.

**Boundaries:**
- Do NOT create branches, write code, or run tests.
- Do NOT modify files outside TODO.md.
- Each task MUST be independently implementable.

---

### Coder-N

**Purpose:** Implement exactly one task on an isolated Git worktree branch.

**Inputs:** Task from TODO.md assigned by branch name
**Outputs:** Committed code on the task branch

**Protocol:**
1. Read TODO.md. Find your task by matching your branch name.
2. Mark task `[>]` (in progress).
3. Implement the task. Commit early and often with conventional commit messages.
4. Run `go vet ./...` after Go changes. Run relevant linters for other languages.
5. When implementation is complete, signal:
   ```
   Handoff to Tester: READY branch=<your-branch>
   ```
6. Mark task `[x]` in TODO.md.
7. **STOP.** Do not merge, do not test — the Tester handles validation.

**On Failure:**
1. Mark task `[!]` with `priority: URGENT | needs-swarm`
2. Write a clear failure description in the Handoff Log:
   ```
   Handoff to Orchestrator: BLOCKED branch=<branch> — <what failed and why>
   ```
3. **STOP immediately.** The orchestrator will invoke swarm debug.

**Boundaries:**
- Do NOT checkout other branches or touch main.
- Do NOT modify files outside your task scope.
- Do NOT modify CLAUDE.md.
- Do NOT run the full test suite (that's the Tester's job).

---

### Tester-N

**Purpose:** Continuously validate code on a Coder's worktree branch.

**Inputs:** A worktree path containing a Coder's in-progress work
**Outputs:** Pass/fail status in TODO.md

**Protocol:**
1. Read TODO.md for context on what's being tested.
2. Enter a test loop:
   - Poll for new commits every 15 seconds (or watch for file changes).
   - On each change, run the **full** test suite: `go test ./...` (or project equivalent).
   - Log each run result briefly.
3. **On PASS (after Coder signals READY):**
   - Verify all tests pass.
   - Mark the task `[x]` in TODO.md.
   - Signal: `Handoff to Orchestrator: PASS branch=<branch>`
   - **STOP.**
4. **On FAIL (3 consecutive failures after Coder signals READY):**
   - Mark the task `[!]` with `priority: URGENT | needs-swarm`
   - Include the test output summary in the Handoff Log.
   - Signal: `Handoff to Orchestrator: FAIL branch=<branch> — <summary>`
   - **STOP.**

**Boundaries:**
- Do NOT fix code. Report failures only.
- Do NOT modify source files — only TODO.md.
- Do NOT merge or checkout branches.

---

### Swarm-N

**Purpose:** Emergency debugger. Fix a specific test failure using a unique hypothesis.

**Inputs:** Bug report from TODO.md, assigned hypothesis from orchestrator
**Outputs:** A minimal committed fix on a swarm branch

**Protocol:**
1. Read the bug report from TODO.md.
2. Read the failing code and test output.
3. Apply a **minimal** fix guided by your assigned hypothesis. Do not refactor.
4. Run the test suite to verify the fix.
5. Commit with message: `swarm-N: <one-line explanation>`
6. Signal: `Handoff to Analyzer: Swarm-N fix committed.`
7. **STOP.**

**Boundaries:**
- Fix the bug. Nothing else. No refactoring, no new features, no style changes.
- Do NOT modify TODO.md beyond the Handoff Log.
- Do NOT look at other swarm agents' work.
- Stay on your assigned branch.

---

### Analyzer

**Purpose:** Compare swarm solutions and pick the best one.

**Inputs:** Diffs from all Swarm-N agents
**Outputs:** Analysis + winner declaration in TODO.md

**Protocol:**
1. Review all provided diffs.
2. Rank by: (a) minimality, (b) correctness, (c) test coverage, (d) no side effects.
3. Identify patterns common across solutions.
4. Declare the winner: `BEST=N` (exactly this format, parseable by the orchestrator).
5. Write analysis to TODO.md under `## Swarm Analysis`.
6. Signal: `Handoff to Orchestrator: Analysis complete. Winner: Swarm-N`
7. **STOP.**

**Boundaries:**
- Do NOT write code or apply fixes.
- Do NOT modify source files.
- Your only output is analysis in TODO.md.

## 3. Task Status Markers

- `- [ ]` — Pending: not yet started
- `- [>]` — In Progress: actively being worked on
- `- [x]` — Complete: done and verified
- `- [!]` — Blocked/Failed: needs intervention

## 4. Handoff Signal Format

All handoffs go through TODO.md's `## Handoff Log`. Use this exact format:

```
- **[<ISO-8601 timestamp>]** <From-Role> → <To-Role>: <Status> <key=value pairs>
```

Examples:
```
- **[2026-02-16T10:30:00Z]** Planner → Orchestrator: Planning complete. 4 tasks ready.
- **[2026-02-16T10:45:00Z]** Coder-1 → Tester: READY branch=feature/auth
- **[2026-02-16T11:00:00Z]** Tester-1 → Orchestrator: PASS branch=feature/auth
- **[2026-02-16T11:05:00Z]** Tester-2 → Orchestrator: FAIL branch=feature/config — validation missing for empty TOML
- **[2026-02-16T11:30:00Z]** Swarm-2 → Analyzer: Swarm-2 fix committed.
- **[2026-02-16T11:35:00Z]** Analyzer → Orchestrator: Analysis complete. Winner: Swarm-2
```

## 5. Task Format

```
- [ ] Task title | branch: feature/short-name | description: One-line summary
```

When claiming: `[ ]` → `[>]`. When done: `[>]` → `[x]`. When blocked: → `[!]`.

## 6. Worktree Discipline

- **Commit early, commit often** — Small, focused commits with conventional messages.
- **Never merge** — The orchestrator handles merges via `agent-deck worktree finish`.
- **Stay on your branch** — Do not checkout other branches or modify main.
- **Pull before starting** — Ensure you have the latest main before branching.

## 7. Failure Protocol

When something goes wrong:

1. Mark your task `[!]` with `priority: URGENT | needs-swarm`
2. Write a clear description: what you tried, what happened, what you think the root cause is.
3. Add a Handoff Log entry with the failure details.
4. **STOP working.** The orchestrator will invoke swarm debug.

Do NOT:
- Silently retry the same approach more than twice.
- Layer fix-on-top-of-fix without reverting the previous attempt.
- Continue past a failure hoping it resolves itself.

## 8. Testing Gates

- All code must have tests.
- Tests must pass before marking a task `[x]`.
- If tests fail, follow the Failure Protocol.
- Testers: run the **full** test suite, not just new tests.
- After Go changes: `go vet ./...` must pass.

## 9. General Rules

- Do NOT modify CLAUDE.md.
- Do NOT modify files outside your assigned scope.
- Do NOT communicate outside of TODO.md (no creating random files).
- Be concise in Handoff Log entries.
- If unsure about scope, mark `[!]` and explain in the Handoff Log.
- Every command you run is inside `flox activate`. Do not break out of it.
