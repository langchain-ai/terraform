---
name: how-to-write-tests
description: Decide which tests to write, keep, or remove. Use when adding, changing, reviewing, or deleting tests in any language or tool, or when deciding whether a test is worth keeping.
---

# How to Write Tests

## Goal

A test exists to fail when something a user depends on breaks, and to stay green through any change that keeps that promise.
Every test is judged against that goal.
A test that cannot fail for a real regression is noise.
A test that fails on a harmless refactor is a cost.

## The core question

Before writing or keeping a test, finish this sentence:

> "This test fails when a user would see ___."

If the blank names something a user, operator, or caller would notice (wrong output, a lost setting, an outage, a security gap, data deleted, a run that refuses to start), the test guards behavior.
If the blank can only be filled with "when someone edits this line", the test restates the implementation.
Don't write it. Before removing an existing test, follow the removal checks below.

## Behavior vs implementation

Behavior is what the code promises from the outside.
Implementation is how it keeps that promise today.

| Behavior (test it) | Implementation (don't test it) |
|---|---|
| A value the user set is never overwritten | The name of the internal variable that holds it |
| Re-running the tool keeps every earlier choice | The order of statements that write the file |
| An opt-in flag adds only the intended resource to the plan, and leaving it off omits that resource | The name of the local that computes the resource count |
| An invalid combination is refused with a clear message | That a specific helper function is called |
| Two features that interact still work together | A default number repeated back from its declaration |
| A security property holds (no credentials exposed, no open port) | The exact shape of an intermediate data structure |

## Tests that restate the code

These look like coverage but can't catch a real bug.
Don't write them:

- **Echo tests.** Set input X, assert output X, where the code is a direct pass-through with no logic in between.
- **Internal toggles.** Checking that a flag flips an internal value adds little on its own. Test both outcomes when the flag changes what Terraform plans or what the user sees.
- **Default tests.** Assert that a default equals the value written in its declaration.
  Changing a default on purpose breaks the test, and the test adds nothing to the change.
- **Always-true tests.** An assertion that can't fail because the inputs force it.
  Example: a setting that only accepts one value, then asserting that one value.
- **Mocked-away tests.** A test where the part under test is fully stubbed, so only the wiring around the stub runs.

## Tests worth writing

- **Preservation.** A user's earlier choice or hand-set value survives an upgrade, a re-run, or a new default.
- **Interaction.** Two settings that touch the same resource, where one could clobber the other.
- **Refusal.** An invalid or dangerous input stops early with a message, and leaves state unchanged.
- **Regression.** A bug that happened once, written as the user saw it, so it can't come back silently.
- **Safety.** Turning something off deletes no data, and a default doesn't open access.
- **Terraform flag wiring.** Keep tests for both flag values when they check which resources the plan adds or omits.
- **Cross-boundary contracts.** One component writes what another reads, such as a generated config file another tool parses.

## How to add a test with care

1. Name the behavior in one sentence, from the user's side.
2. Check that an existing test doesn't already cover it.
   Extend that test instead of adding a near copy.
3. Write the test against inputs and outputs a user sees: files written, values planned, messages printed, exit codes.
   Avoid reaching into internals when an outside view exists.
4. Make it fail first.
   Break the behavior on purpose (revert the fix, flip the condition) and confirm the test goes red for the right reason.
   A test you never saw fail is unproven.
5. Name it after the behavior: `update_mode_keeps_engine`, not `test_engine_var`.
6. Keep the failure message about the user impact: "update mode dropped enable_engine", not "assertion failed: x == true".
7. Run the affected tests, including neighbors that share fixtures or state.
   For Terraform roots, follow the target branch’s checks for the changed provider. Mock providers for plan tests and verify invalid input reaches the intended validation. For Helm defaults, check rendered values. Do not run against live infrastructure without explicit approval.

## How to remove a test with care

Remove a test only when you can give a specific reason from the list above (echo, internal toggle, default, always-true, mocked-away, or duplicate).
If you can't name the reason, keep the test.

Before deleting, check:

- **Hidden behavior.** A test may look like a toggle check but really guard that a plan or run succeeds in an edge case (for example, that a setting left on while its feature is off doesn't crash).
  That's behavior: keep it, and consider renaming it so its purpose is clear.
- **Only coverage.** If the test is the only thing exercising a code path, keep it or replace it with a behavior test before deleting it.
- **Mixed tests.** If one assertion is meaningful and another restates code, remove only the weak assertion.

Report every removal with its reason in one line, so a reviewer can disagree.

## When a test fails

- If an existing test fails, compare it against the untouched base branch using the same inputs and environment. Check that the failure has the same cause before treating it as pre-existing.
- Look for environment leaks: local config files, environment variables, and cached state that the test runner picks up but CI doesn't.
- Don't weaken an assertion to make a test pass.
  Fix the code, or show why the test's expectation is wrong.

## Examples

Weak:

```hcl
# Repeats the input declaration without checking anything the plan does.
run "check_declared_default" {
  command = plan

  assert {
    condition     = var.max_nodes == 5
    error_message = "Expected the declared max_nodes default to be 5"
  }
}
```

Strong:

```hcl
# A disk the customer set on a node group must survive a feature that adds a default disk.
run "feature_keeps_the_customer_disk" {
  variables {
    enable_feature = true
    node_groups    = { default = { disk_gb = 300 } }
  }
  assert {
    condition     = module.cluster.node_groups["default"].disk_gb == 300
    error_message = "enable_feature replaced the disk the node group sets"
  }
}
```

Weak:

```bash
# The default is 5 because the code says 5.
assert_eq "$(get_default max_nodes)" 5
```

Strong:

```bash
# Re-running the setup wizard must keep a value the user changed by hand.
printf 'max_nodes = 12\n' > config
run_wizard_accepting_defaults
assert_line config "max_nodes = 12"
```
