---
name: deliver
description: Track delivery on GitHub and require independent PR review. Use only when explicitly requested.
---

# Deliver

Implement, test and delegate as needed within the agreed scope. Only take remote actions the user has authorized.

## Keep progress on GitHub

Start or resume from existing issues and PRs. A PR alone can track a small change. Record the goal, acceptance criteria and key decisions. Before pausing or handing off, link relevant commits or PRs, flag unsynced work and note blockers and next steps.

## Require independent review

Route code changes through PRs. Have a person, review service or fresh agent uninvolved in implementation check the diff against the requirements, verify test evidence and investigate gaps. Record the reviewer, head SHA, evidence and verdict on the PR.

Merge only the reviewed SHA with authorization, explicit independent approval, required checks passing and blockers resolved. After changes, obtain a new verdict on the latest head. Silence or timeout leaves the PR open.

## Keep moving

If one task stalls, continue other in-scope work. In Persistent mode, rest between checks for pending CI or reviews and act on new results. Stop when done, when all remaining work needs user input or permission, or when further retries or waiting cannot help. Report what remains and why.
