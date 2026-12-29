---
name: how-to-write-comments
description: Write or edit code comments, docstrings, variable and output descriptions, or user-facing messages. Use one sentence per source line in multiline prose without wrapping sentences.
---

# Code Comments

## Rule

Add comments only for non-obvious rationale, constraints, or compatibility requirements.
Put each sentence of a comment on exactly one line.
Never put two sentences on one line, and never join a sentence's end with the next sentence's start.
Never wrap a sentence across lines, however long it is: the whole sentence stays on its one line.

## Example

Bad:

```hcl
# Keep this resource address stable so an upgrade does not
# replace the existing disk. The application still uses its volume.
```

Good:

```hcl
# Keep this resource address stable so an upgrade does not replace the existing disk.
# The application still uses its volume.
```

## Also

- Keep the comment marker and indentation the file already uses.
- A bullet in a comment list follows the same rule: each of its sentences sits on one line, and any later sentence of the bullet starts its own line, indented under the bullet. No sentence wraps.
- Apply the rule to the whole paragraph you touch: if you add or edit any line of a comment paragraph, fix every sentence in it. Leave untouched paragraphs elsewhere in the file alone.
- Apply the same rule to docstrings, heredoc `description`s, and multi-line text a program prints for people, such as help notes, warnings and wizard explanations: one sentence per line, never wrapped.
- The rule covers line breaks you type, not line breaks you escape.
  Where a new line in the source is a real line break (a comment, a docstring, a heredoc, a YAML block scalar, one print call per line), put one sentence per line.
  Where the text is a one-line string literal, such as a quoted `description` or `error_message`, write its sentences one after the other, separated by a space.
  Never add `\n` or another escape just to split sentences.
- Keep an escape the output's own format needs, such as the newline that ends a `printf` line or separates the lines of a value a program parses.
- Plain US English, no em dashes, no emojis.
