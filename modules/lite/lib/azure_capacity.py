"""Whether an Azure subscription can make the box's VM: the size offered in the region and in the zone its
Premium SSD v2 data disk needs, and vCPUs free in its family's quota and the region's.

Read before the machine is made. A subscription new to E-series v5 has none of its vCPUs, and the VM create
failed after the plan was asked and agreed to (Dzmitry Dubarau, @ddzmitry, terraform#591).

python3 azure_capacity.py SIZE ZONE REGION SKUS_JSON USAGE_JSON: the files are `az vm list-skus --size SIZE`
and `az vm list-usage`, both for REGION. Prints what it found; exits 1 with what to do when the VM cannot be
made.
"""

from __future__ import annotations

import json
import sys
from typing import Any


def _restriction(sku: dict[str, Any], zone: str) -> str | None:
    for r in sku.get("restrictions") or []:
        if r.get("reasonCode") != "NotAvailableForSubscription":
            continue
        if r.get("type") == "Location":
            return "the subscription may not use it in this region"
        if r.get("type") == "Zone" and zone in ((r.get("restrictionInfo") or {}).get("zones") or []):
            return f"the subscription may not use it in zone {zone}"
    return None


def _free(usage: list[dict[str, Any]], name: str) -> tuple[int, int] | None:
    """(free, limit) of one quota, by its name, or None when the subscription reports none by that name."""
    for u in usage:
        if (u.get("name") or {}).get("value", "").lower() == name.lower():
            return int(u["limit"]) - int(u["currentValue"]), int(u["limit"])
    return None


def _offer_problem(sku: dict[str, Any] | None, size: str, zone: str, region: str) -> str | None:
    """Why the size cannot be made in the region and zone, or None."""
    if sku is None:
        return f"{size} is not offered in {region}: set instance_type to a size that is, or another region"
    if (why := _restriction(sku, zone)) is not None:
        return f"{size} in {region}: {why}. Ask for access (Portal, Quotas), or set instance_type or azure_zone"
    zones = sorted({z for info in sku.get("locationInfo") or [] for z in info.get("zones") or []})
    if zone not in zones:
        return f"{size} is offered in {region} only in zones {', '.join(zones) or 'none'}: set azure_zone to one of them"
    return None


def _quota_problem(size: str, vcpus: int, family: str, region: str, usage: list[dict[str, Any]]) -> str | None:
    """Which quota cannot hold the size's vCPUs, or None."""
    for name, label in ((family, f"its family's quota ({family})"), ("cores", "the region's vCPU quota")):
        quota = _free(usage, name)
        if quota is not None and quota[0] < vcpus:
            return (f"{size} needs {vcpus} vCPUs, and {label} in {region} has {quota[0]} of {quota[1]} free: request more "
                    "(Portal, Quotas), or set instance_type to a size with quota and hourly_usd to its price")
    return None


def check(size: str, zone: str, region: str, skus: list[dict[str, Any]], usage: list[dict[str, Any]]) -> tuple[bool, str]:
    sku = next((s for s in skus if s.get("name", "").lower() == size.lower()), None)
    if (problem := _offer_problem(sku, size, zone, region)) is not None:
        return False, problem
    assert sku is not None
    vcpus = int(next((c["value"] for c in sku.get("capabilities") or [] if c.get("name") == "vCPUs"), 0))
    family = sku.get("family", "")
    if (problem := _quota_problem(size, vcpus, family, region, usage)) is not None:
        return False, problem
    return True, f"{size} in {region} zone {zone}: {vcpus} vCPUs of {family}, offered and within quota"


def main(argv: list[str]) -> int:
    size, zone, region, skus_path, usage_path = argv
    with open(skus_path) as skus, open(usage_path) as usage:
        ok, message = check(size, zone, region, json.load(skus), json.load(usage))
    print(message)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
