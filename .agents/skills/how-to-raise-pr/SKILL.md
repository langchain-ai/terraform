---
name: how-to-raise-pr
description: Write a commit message or draft, edit, or open a pull request. Use for Conventional Commit titles, PR bodies, choosing the base branch, sharing work in progress, and the review workflow.
---

# How to raise a PR

Pull requests are squash merged, so the PR title becomes the commit subject on the target branch and the PR body becomes its message.
Intermediate commit messages on the branch are not kept; the title and body are what readers of the history see.

## Title

Use `<type>(<scope>)[!]: <subject>`, matching the types and scopes in recent history (`git log --oneline -20 origin/main`), for example `feat`, `fix`, `docs`, `test`, `chore`, `refactor`, `ci` or `build`.
Write the subject in lowercase imperative mood with no trailing period.
Put `!` before the colon for a breaking change.

## Body

Use two sections, as recent merges do:

```markdown
## Summary

What changes for users or contributors, and why, in a short paragraph.
Bullets only when there are two or more distinct changes.

## Testing

- `<each check you ran>`, and whether it passed.
```

- If the change breaks compatibility, say in the summary who is affected and how to keep or migrate their configuration.
- List only checks that ran. Name the ones that could not run and why; never imply a skipped check passed.
- Follow `AGENTS.md` for spelling and customer details, keep credentials and private links out, and use no em dashes or emojis.

## Workflow

1. Confirm the target branch and read its `AGENTS.md`. Current Helm chart line work goes to `main`; next-line work is staged on `cutover/<line>`. For a maintenance backport, follow the target branch's backport rules.
2. Run the checks for the files you changed, found from the target branch's CI workflows and scripts. Do not copy check commands into docs or skills; they change with the branch.
3. Share work in progress as a pushed branch with a draft PR, not as a zip or patch in Slack, so others can read the diff, comment on lines and build on it.
4. Follow the requester's confirmation and draft preferences and the tools' authorization rules. Use the agreed remote and explicit branch refs, and do not force-push by default.
5. Verify the PR's base, head and changed files before sharing its URL. Leave draft readiness and merging to the author, and do not request review on a draft.
