# Working in this repo

This repo helps customers deploy LangSmith Self-Hosted on their own infrastructure and set up customer-owned resources for LangSmith Bring Your Own Cloud (BYOC).
Start with the [repo README](README.md) for Self-Hosted or the [BYOC README](modules/byoc/README.md) for BYOC.
Verify defaults and deployment behavior in the relevant Terraform module and, where applicable, the Helm chart version used by the target branch or tag.

## Making changes

- Use US spelling in docs, comments, and pull request descriptions.
- Comment only when the reason or constraint isn’t clear from the code. Write one sentence per line without hard-wrapping.
- Keep internal Terraform modules local to this repo rather than publishing them to a registry.
- Check that the selected Terraform provider version supports any setting you add.
- Treat Terraform inputs, resource addresses, and Helm defaults as part of the upgrade path for existing installs.
  Preserve existing behavior and avoid unintended resource replacement.
  If a change intentionally breaks compatibility, explain who is affected and document how to upgrade.
- When deployment behavior changes, update the affected README and configuration examples in the same change.
- Keep shell scripts compatible with Bash 3.2 and the standard tools on macOS and Linux.
- Keep customer names, identifying details, and secrets out of code, examples, branch names, commits, and pull requests.

## Checking changes

- Use the current branch’s [CI workflows](.github/workflows), check scripts, and Makefiles to find and run the checks for your change.
  Report what passed, failed, or didn’t run.
  `modules/ocp` has no `versions.tf`, so CI only runs `terraform fmt -check` on its HCL; validate it by hand.
- Test the result a user depends on, not the steps the code takes to produce it.
  Use mock Terraform providers to cover both outcomes of a changed flag or condition and show that changed validation rejects invalid input.
  If you change a Helm default, update the test to check the rendered values.

## Working with live infrastructure

- Verify and explicitly select the intended cloud account or cluster without changing shared defaults.
- Get explicit approval before running `terraform plan` against live infrastructure or real state, running `terraform apply`, or otherwise changing live resources.
