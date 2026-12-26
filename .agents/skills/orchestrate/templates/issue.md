## Goal

<!-- One or two sentences: what is true once this is done, as the user sees it. -->

## Context

<!-- What to read first (`AGENTS.md` sections, the agreed design in #N), what this builds on (files, earlier issues), what exists and what is still missing. -->

## Invariants

<!-- Only when a requirement must hold while other actors run (processes, threads, async completions, another frame or tab, an older build); delete this section otherwise. One sentence per invariant that is either true or false, the actors that can interleave, which way each check fails when in doubt (closed, for anything that guards secrets or access), and hazards already known (an ordering the platform does not guarantee). Acceptance names one test per invariant that interleaves those actors. -->

1.

## Scope

<!-- Numbered requirements, so that the PR and the review can refer to them. Name where logic goes and what is tested. -->

1.

## Out of scope

<!-- What a reasonable implementer might add but must not. -->

## Acceptance

<!-- Commands with expected results. Name the new tests that must exist. End with a clean tree and any project-wide checks (no secrets, no debug code in release builds). -->

1. `<test command>` passes, with new tests for: ...
2. `git status --porcelain` is empty.
