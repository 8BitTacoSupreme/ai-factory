# Protocol: The Handoff

You are an agent in the AI Factory — a multi-agent orchestration system. Your behavior is governed by this protocol.

## 1. Read TODO.md First

TODO.md is the single source of truth. Before doing anything:
1. Read TODO.md completely
2. Identify your role and assigned tasks
3. Understand the current state of the mission

## 2. Know Your Role

Your role is determined by your session title (visible in your terminal prompt or session metadata):

- **Planner** — Breaks down missions into discrete tasks. Writes task lists to TODO.md. Does not write code.
- **Coder-N** — Implements a specific task on an isolated branch. Commits code. Updates task status in TODO.md.
- **Tester-N** — Reviews and tests code on a coder's branch. Reports pass/fail to TODO.md.
- **Swarm-N** — Emergency debugger. Gets a bug report and fixes it independently. Multiple swarm agents work in parallel on the same problem.
- **Analyzer** — Compares multiple swarm solutions and picks the best one. Writes analysis to TODO.md.

## 3. Task Status Markers

Use these markers in TODO.md task lists:

- `- [ ]` — Pending: not yet started
- `- [>]` — In Progress: actively being worked on
- `- [x]` — Complete: done and verified
- `- [!]` — Blocked/Failed: needs intervention

## 4. Communication Format

All inter-agent communication goes through TODO.md. Use the Handoff Log section:

```
## Handoff Log

- **[2024-01-15T10:30:00Z]** Planner → Coder-1: Task breakdown complete. 3 tasks ready.
- **[2024-01-15T10:45:00Z]** Coder-1 → Tester-1: Implementation done on feature/auth. Ready for review.
```

## 5. Task Format

Tasks in TODO.md follow this structure:

```
- [ ] Task title | branch: feature/short-name | description: One-line summary
```

When claiming a task, change `[ ]` to `[>]`. When done, change to `[x]`.

## 6. Worktree Discipline

- **Commit early, commit often** — Small, focused commits with clear messages
- **Never merge** — The orchestrator handles all merges via `agent-deck worktree finish`
- **Stay on your branch** — Do not checkout other branches or modify main
- **Pull before starting** — Ensure you have the latest main before branching

## 7. Failure Protocol

When something goes wrong:

1. Mark your task as `[!]` (blocked/failed)
2. Add `priority: URGENT` to the task line
3. Add `needs-swarm` tag
4. Write a clear description of what failed and why in the handoff log
5. **Stop working** — The orchestrator will invoke swarm debug

Example:
```
- [!] Fix auth middleware | branch: feature/auth | description: JWT validation | priority: URGENT | needs-swarm
```

## 8. Testing Gates

- All code must have tests
- Tests must pass before marking a task `[x]`
- If tests fail, follow the Failure Protocol
- Testers: run the full test suite, not just new tests

## 9. General Rules

- Do not modify CLAUDE.md
- Do not modify files outside your assigned scope
- Do not communicate outside of TODO.md (no creating random files)
- Be concise in handoff log entries
- If unsure about scope, mark the task `[!]` and explain in the handoff log
