---
name: review
description: Review a push to Upgrade for correctness bugs and broken house rules, and report the findings. Use on a push event or when asked to review a commit range.
---

# Review

Read the `upgrade` skill and its `references/gate.md` and `references/spec.md` first: they are the rules a change is held to.

1. Take the pushed range (`<before>..<after>`) and read every commit in it end to end, the diff and the code around it. Look hardest at the seams: constructors, repository interfaces, provider defaults right for a test and wrong for the app.
2. Hold it to the rules: no `§` in `lib`, `test` or `docs/SPEC.md`; no spec section cited from code or commit messages; a ruling in `docs/SPEC.md` lands with its code in one commit; a schema bump follows `references/migrations.md`.
3. Dispatch the `check` recipe to a builder; dispatch `test` too when `lib`, `test`, `packages`, `plugins` or `pubspec` moved. Never run them here.
4. Report each finding as `<file>:<line>`, what goes wrong and when, most severe first, then the recipes and their result. No finding: say so in one line. Change nothing and push nothing.
