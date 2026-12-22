# Commit Types and Examples

## Types

- `feat` - new feature
- `fix` - bug fix
- `docs` - documentation only
- `chore` - maintenance, tooling, deps
- `refactor` - code change that neither fixes a bug nor adds a feature
- `test` - adding or correcting tests
- `perf` - performance improvement

## Example

```text
fix(aws): list Helm releases without the all flag

Helm 4 rejects the all flag on helm list. Omit it so cutover checks
can list releases on Helm 4.
```
