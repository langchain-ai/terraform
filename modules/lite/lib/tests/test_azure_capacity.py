"""Whether a subscription can make the Azure box's VM, read from az's offer and quota."""

import json
import tempfile
import unittest
from pathlib import Path

import azure_capacity


def sku(zones=("1", "2", "3"), restrictions=()) -> dict:
    return {"name": "Standard_E4s_v5", "family": "standardESv5Family", "locationInfo": [{"zones": list(zones)}],
            "capabilities": [{"name": "vCPUs", "value": "4"}], "restrictions": list(restrictions)}


def usage(family_free=(10, 10), cores_free=(100, 100)) -> list:
    return [{"name": {"value": "standardESv5Family"}, "limit": family_free[1], "currentValue": family_free[1] - family_free[0]},
            {"name": {"value": "cores"}, "limit": cores_free[1], "currentValue": cores_free[1] - cores_free[0]}]


def check(skus, quota, zone="1"):
    return azure_capacity.check("Standard_E4s_v5", zone, "eastus", skus, quota)


class Capacity(unittest.TestCase):
    def test_a_size_offered_in_its_zone_within_quota_can_be_made(self) -> None:
        ok, message = check([sku()], usage())
        self.assertTrue(ok, message)
        self.assertIn("4 vCPUs of standardESv5Family", message)

    def test_a_family_with_no_quota_is_refused_before_the_vm(self) -> None:
        ok, message = check([sku()], usage(family_free=(0, 0)))
        self.assertFalse(ok)
        self.assertIn("has 0 of 0 free", message)
        self.assertIn("instance_type", message)

    def test_the_regions_vcpus_bound_it_too(self) -> None:
        ok, message = check([sku()], usage(cores_free=(2, 20)))
        self.assertFalse(ok)
        self.assertIn("the region's vCPU quota", message)

    def test_a_size_not_in_the_disks_zone_names_the_zones_it_is_in(self) -> None:
        ok, message = check([sku(zones=("2", "3"))], usage())
        self.assertFalse(ok)
        self.assertIn("only in zones 2, 3: set azure_zone", message)

    def test_a_zone_the_subscription_may_not_use_is_refused(self) -> None:
        restricted = {"type": "Zone", "reasonCode": "NotAvailableForSubscription", "restrictionInfo": {"zones": ["1"]}}
        ok, message = check([sku(restrictions=[restricted])], usage())
        self.assertFalse(ok)
        self.assertIn("may not use it in zone 1", message)

    def test_a_size_not_offered_in_the_region_is_refused(self) -> None:
        ok, message = check([], usage())
        self.assertFalse(ok)
        self.assertIn("not offered in eastus", message)

    def test_main_reads_az_output_and_exits_on_the_verdict(self) -> None:
        with tempfile.TemporaryDirectory() as work:
            skus, quota = Path(work, "skus.json"), Path(work, "usage.json")
            skus.write_text(json.dumps([sku()]))
            quota.write_text(json.dumps(usage(family_free=(0, 0))))
            self.assertEqual(azure_capacity.main(["Standard_E4s_v5", "1", "eastus", str(skus), str(quota)]), 1)
            quota.write_text(json.dumps(usage()))
            self.assertEqual(azure_capacity.main(["Standard_E4s_v5", "1", "eastus", str(skus), str(quota)]), 0)


if __name__ == "__main__":
    unittest.main()
