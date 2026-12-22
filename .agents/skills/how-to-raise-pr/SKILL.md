---
name: how-to-raise-pr
description: Draft, edit, or open a pull request. Use for Conventional Commit titles, concise PR bodies, and checking the base branch and review workflow.
---

# How to raise a PR

## Title

Use `<type>(<scope>): <subject>` and match the repository's recent commit titles.
Put `!` before the colon for a breaking change.
Use US spelling, no em dashes, and no emojis.

## Body

- Explain what changes for users or contributors and why in a short paragraph.
- If the change breaks compatibility, say who is affected and how to keep or migrate their existing configuration.
- Report which applicable checks ran and what passed, failed, or could not run. Do not imply that skipped checks passed.
- Keep customer identifiers, credentials, and private links out of public PRs.

## Workflow

1. Confirm the target branch and read its `AGENTS.md`. Start current Helm chart line work on `main` and stage next-line work on `cutover/<line>`. For a maintenance backport, follow the target branch's backport rules.
2. Run checks for the files you changed. On `main`, use `bash scripts/check.sh modules/<provider>` for Terraform roots, `bash scripts/plan-tests.sh modules/<provider>` for root changes covered by plan tests, and `bash scripts/check.sh --scripts` for shell edits. Check the target branch's CI for other checks and maintainer instructions. These commands are not Markdown linters.
3. Follow the requester's confirmation and draft preferences and the tools' authorization rules. Use the agreed remote and explicit branch refs, and do not force-push by default.
4. Use the PR tool available in your environment. Verify the PR's base, head, and changed files before sharing its URL.
5. Leave draft readiness and merging to the author. Do not request review on a draft.
