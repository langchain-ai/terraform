---
name: how-to-commit
description: Write Conventional Commit messages or prepare changes for a commit. Use when staging changes, drafting a commit message, or creating a commit.
---

# How to Commit

Follow the [Conventional Commits specification](https://www.conventionalcommits.org/) and the repository conventions.

## Format

```
<type>(<scope>)[!]: <subject>

<body>
```

## Workflow

1. Check the repo's existing commit history (`git log --oneline -10`) and match the types and scopes already in use.
2. Pick a type and scope from the repo's conventions. See [types-and-examples.md](references/types-and-examples.md) for the standard type list and a full example.
3. Write the subject: lowercase, no trailing period, imperative mood, concise.
4. Write the body: blank line after subject, explain what changed and why (not how), wrap at 72 characters. Use bullet points only for 2+ distinct changes. Plain paragraph for a single change.
5. Add `!` before the colon for a breaking change and explain how to migrate. Do not use em dashes or emojis. Preserve any attribution and trailers required by the repository or tooling.
