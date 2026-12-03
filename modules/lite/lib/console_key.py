"""The machine's ssh host key, read from its console: the ed25519 public key cloud-init prints between
"-----BEGIN SSH HOST KEY KEYS-----" and "-----END SSH HOST KEY KEYS-----" at first boot.

A machine Lite makes generates its own host keys. A key made by Terraform and sent in the instance's user data
reached anyone allowed to describe the instance (AmazonEC2ReadOnlyAccess grants ec2:Describe*), who could then
pass for the box to the first ssh, which carries every credential.

python3 console_key.py < console: prints "ssh-ed25519 AAAA..." and exits 0, or exits 1 while the block has not
been printed yet. A console given as one JSON string is decoded first: az vm boot-diagnostics get-boot-log
returns the log that way, its newlines as \n, so no line ended in the block's markers and make up gave up on
an Azure box whose key was there (Dzmitry Dubarau, @ddzmitry, terraform#591).
"""

from __future__ import annotations

import json
import sys

BEGIN, END = "-----BEGIN SSH HOST KEY KEYS-----", "-----END SSH HOST KEY KEYS-----"


def host_key(console: str) -> str | None:
    """The key of the last block that closed. A block still being written is not read: a console fetched part
    way through a line returned a key cut short, which make up pinned and the first ssh then refused (Robin, @robin-agent,
    terraform#615)."""
    inside, pending, found = False, None, None
    for raw in console.splitlines():
        line = raw.strip().replace("\r", "")
        # A serial log can prefix each line with the time or the source ("[  12.3] cloud-init[812]: ...").
        if line.endswith(BEGIN):
            inside, pending = True, None
        elif line.endswith(END):
            if inside and pending:
                found = pending
            inside = False
        elif inside and (start := line.find("ssh-ed25519 ")) >= 0:
            parts = line[start:].split()
            pending = " ".join(parts[:2]) if len(parts) >= 2 else pending
    return found


def console_text(raw: str) -> str:
    """The console as text: decoded when it is one JSON string, as az gives it; else as given."""
    try:
        decoded = json.loads(raw)
    except ValueError:
        return raw
    return decoded if isinstance(decoded, str) else raw


def main() -> int:
    key = host_key(console_text(sys.stdin.read()))
    if key is None:
        return 1
    print(key)
    return 0


if __name__ == "__main__":
    sys.exit(main())
