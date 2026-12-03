"""A cluster's tenant records (dns_zone): the addresses the cluster's Terraform writes them at, and what its second
pass may change.

Each tenant's load balancer has an address only once its Traefik Service exists, after the tenants are
installed, so make up applies cluster/<cloud> a second time with tenant_addresses. That pass runs without a
question, so it may change records and nothing else.

python3 records.py addresses OLD < seen: seen is one line a tenant, "<name> <address>", "<name> -" while its
load balancer has none yet, or "<name> gone" when its Service no longer exists; prints the tenant_addresses
file. A tenant still waiting keeps the address it had, so a slow load balancer never deletes a record; a gone
one loses its own.

python3 records.py changes < plan.json: prints "apply" when the plan changes any record, deletes included, then
the tenants whose record is made or moved, whose Traefik is restarted, one a line; exits 1, naming them, when
the plan would change anything but a record. A delete alone was never applied, and a removed tenant's record
stayed at its released load balancer (Robin, @robin-agent, terraform#591).
"""

from __future__ import annotations

import json
import sys
from typing import Any

RECORD_TYPES = {"aws_route53_record", "azurerm_dns_a_record", "google_dns_record_set"}


def addresses(old: dict[str, str], seen: list[tuple[str, str]]) -> dict[str, str]:
    """The addresses to write: each tenant's as seen, a waiting one's as before, a gone one's dropped."""
    out: dict[str, str] = {}
    for name, address in seen:
        if address == "gone":
            continue
        if address == "-":
            if name in old:
                out[name] = old[name]
            continue
        out[name] = address
    return out


def changes(plan: dict[str, Any]) -> tuple[bool, list[str], list[str]]:
    """Whether any record changes, the tenants whose record is made or moved, and every other change the plan
    holds, by address."""
    records, moved, other = False, [], []
    for change in plan.get("resource_changes", []):
        actions = change["change"]["actions"]
        if actions in (["no-op"], ["read"]):
            continue
        if change["type"] not in RECORD_TYPES or change.get("mode") == "data":
            other.append(change["address"])
            continue
        records = True
        if "create" in actions or "update" in actions:
            moved.append(str(change["index"]))
    return records, sorted(moved), sorted(other)


def main(argv: list[str]) -> int:
    if argv[1:2] == ["addresses"]:
        try:
            with open(argv[2]) as f:
                old = json.load(f).get("tenant_addresses", {})
        except FileNotFoundError:
            old = {}
        seen = [(p[0], p[1]) for p in (line.split() for line in sys.stdin) if len(p) >= 2]
        print(json.dumps({"tenant_addresses": addresses(old, seen)}, indent=2, sort_keys=True))
        return 0
    if argv[1:2] == ["changes"]:
        records, moved, other = changes(json.load(sys.stdin))
        if other:
            print("the records' pass would also change: " + ", ".join(other), file=sys.stderr)
            return 1
        print("\n".join((["apply"] if records else []) + moved))
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
