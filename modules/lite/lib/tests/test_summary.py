"""What make plan prints from a plan."""

import io
import json
import sys
import unittest
from contextlib import redirect_stdout
from unittest import mock

import summary


def plan(cloud: str = "baremetal", set_by_person: bool = True, cost: bool = False) -> dict:
    p = {
        "size": "m", "machine": {"cpu": 8, "memory_gi": 64, "disk_gi": 640}, "runs_per_second": 25, "readers": 5,
        "requested": {"cpu_m": 5367, "mem_mi": 25700}, "allowed": {"cpu_m": 6162, "mem_mi": 53964},
        "disks": {"volumes_gi": 468, "data_separate": cloud != "baremetal", "data_gi": 590, "data_mount": "/data", "used_pct": 79, "snapshot_days": 7 if cloud != "baremetal" else 0},
        "rated": {"runs_per_second": 125, "readers": 5},
        "data": {"runs_a_day": 720000, "payload_kib_per_run": 40, "redis_maxmemory_mi": 2360, "redis_expiry_hours": 6, "redis_stall_hours": 1, "kb_a_run": {"redis": 6.144}, "postgres_max_connections": 200},
        "volumes_gi": {"object_store": 354, "smithdb_cache": 68, "postgres": 20, "redis": 6, "prometheus": 20},
        "retention": {"short_days": 14, "long_days": 30, "extended_pct": 5, "metrics_days": 15, "set_by_person": set_by_person},
        "features": {"observability": True, "mission_control": True, "code_evaluators": False, "tunnel": False, "k3s": True},
        "versions": {"langsmith": "0.18.2", "k3s": "v1.36.6+k3s1", "mission-control": "1.2.10"},
        "releases": ["datastores", "langsmith", "mission-control"],
        "stores": {"own": [], "in_cluster": ["postgres-langsmith", "redis-langsmith", "rustfs"]},
        "cost_usd_a_month": {"total": 464, "instance_type": "r7i.2xlarge", "instance": 386.32, "disks": 50.4, "snapshots": 23.4, "address": 3.65} if cost else None,
    }
    outputs = {"plan": {"value": p}, "instance": {"value": {"cloud": cloud}}, "ssh": {"value": {"host": "box.example.com"}}, "url": {"value": "http://localhost:8080"}}
    changes = [{"change": {"actions": ["create"]}}, {"change": {"actions": ["delete", "create"]}}, {"change": {"actions": ["no-op"]}}]
    output_changes = {"values": {"actions": ["update"]}, "url": {"actions": ["no-op"]}}
    return {"planned_values": {"outputs": outputs}, "resource_changes": changes, "output_changes": output_changes}


def printed(doc: dict) -> tuple[int, str]:
    out = io.StringIO()
    with mock.patch.object(sys, "stdin", io.StringIO(json.dumps(doc))), redirect_stdout(out):
        code = summary.main()
    return code, out.getvalue()


class Cluster(unittest.TestCase):
    def test_each_tenant_is_a_line_with_where_it_runs_and_answers(self) -> None:
        doc = {"planned_values": {"outputs": {"tenants": {"value": {"acme": {
            "size": "xs", "nodes": "dedicated", "url": "https://acme.example.com",
            "requested": {"cpu_m": 1295, "mem_mi": 9320}, "volumes_gi": 60,
            "retention": {"short_days": 7, "long_days": 30, "extended_pct": 5, "metrics_days": 15, "set_by_person": False}}}}}}}
        out = io.StringIO()
        with mock.patch.object(sys, "stdin", io.StringIO(json.dumps(doc))), redirect_stdout(out):
            self.assertEqual(summary.cluster(), 0)
        self.assertIn("size xs, dedicated nodes: 1.3 vCPU, 9.1 GiB requested, 60 GiB of volumes; https://acme.example.com", out.getvalue())
        self.assertIn("7 days, 30 for the 5% on extended retention; metrics 15 days (defaults)", out.getvalue())

    def test_a_plan_without_tenants_fails(self) -> None:
        with mock.patch.object(sys, "stdin", io.StringIO("{}")), redirect_stdout(io.StringIO()):
            self.assertEqual(summary.cluster(), 1)


class Destructive(unittest.TestCase):
    def test_lists_every_removal_and_guards_data_bearing_replacements(self) -> None:
        doc = {"resource_changes": [
            {"address": 'module.eks.aws_eks_node_group.this[0]', "type": "aws_eks_node_group", "change": {"actions": ["create", "delete"]}},
            {"address": 'aws_ebs_volume.data', "type": "aws_ebs_volume", "change": {"actions": ["delete", "create"]}},
            {"address": 'aws_security_group_rule.old', "type": "aws_security_group_rule", "change": {"actions": ["delete"]}},
            {"address": 'aws_instance.keep', "type": "aws_instance", "change": {"actions": ["update"]}},
        ]}
        out, details = io.StringIO(), io.StringIO()
        with mock.patch.object(sys, "stdin", io.StringIO(json.dumps(doc))), mock.patch.object(sys, "stderr", details), redirect_stdout(out):
            self.assertEqual(summary.destructive(), 0)
        self.assertEqual(out.getvalue().strip(), "6 aws_ebs_volume.data,module.eks.aws_eks_node_group.this[0]")
        rows = [line.split()[:2] for line in details.getvalue().splitlines()]
        self.assertEqual(rows, [["replace", "module.eks.aws_eks_node_group.this[0]"], ["replace", "aws_ebs_volume.data"], ["delete", "aws_security_group_rule.old"]])

    def test_in_place_resize_does_not_require_confirmation(self) -> None:
        doc = {"resource_changes": [{"address": "aws_instance.this", "type": "aws_instance", "change": {"actions": ["update"]}}]}
        out = io.StringIO()
        with mock.patch.object(sys, "stdin", io.StringIO(json.dumps(doc))), redirect_stdout(out):
            self.assertEqual(summary.destructive(), 0)
        self.assertEqual(out.getvalue().strip(), "1 -")

    def test_a_removed_tenant_and_a_replaced_password_are_guarded(self) -> None:
        doc = {"resource_changes": [
            {"address": 'module.tenant["acme"].kubernetes_namespace_v1.app', "type": "kubernetes_namespace_v1", "change": {"actions": ["delete"]}},
            {"address": 'module.tenant["acme"].helm_release.datastores', "type": "helm_release", "change": {"actions": ["delete"]}},
            {"address": 'module.tenant["beta"].module.lite.random_password.this["postgres"]', "type": "random_password", "change": {"actions": ["delete", "create"]}},
            {"address": 'module.tenant["beta"].helm_release.langsmith', "type": "helm_release", "change": {"actions": ["update"]}},
        ]}
        out = io.StringIO()
        with mock.patch.object(sys, "stdin", io.StringIO(json.dumps(doc))), mock.patch.object(sys, "stderr", io.StringIO()), redirect_stdout(out):
            self.assertEqual(summary.destructive(), 0)
        total, guarded = out.getvalue().split(maxsplit=1)
        self.assertEqual(guarded.strip().split(","), sorted(c["address"] for c in doc["resource_changes"][:3]))
        self.assertEqual(total, "5")

    def test_an_azure_backup_removed_is_guarded(self) -> None:
        doc = {"resource_changes": [
            {"address": "azurerm_data_protection_backup_instance_disk.data[0]", "type": "azurerm_data_protection_backup_instance_disk", "change": {"actions": ["delete"]}},
            {"address": "azurerm_data_protection_backup_vault.this[0]", "type": "azurerm_data_protection_backup_vault", "change": {"actions": ["delete"]}},
            {"address": 'azurerm_data_protection_backup_instance_kubernetes_cluster.tenant["acme"]', "type": "azurerm_data_protection_backup_instance_kubernetes_cluster", "change": {"actions": ["delete"]}},
        ]}
        out = io.StringIO()
        with mock.patch.object(sys, "stdin", io.StringIO(json.dumps(doc))), mock.patch.object(sys, "stderr", io.StringIO()), redirect_stdout(out):
            self.assertEqual(summary.destructive(), 0)
        _, guarded = out.getvalue().split(maxsplit=1)
        self.assertEqual(guarded.strip().split(","), sorted(c["address"] for c in doc["resource_changes"]))


class Summary(unittest.TestCase):
    def test_a_box_shows_its_fit_its_disk_and_its_changes(self) -> None:
        code, text = printed(plan())
        self.assertEqual(code, 0)
        for line in ("m: 8 vCPU, 64 GiB, on box.example.com", "system's 640 GiB disk, 79% used", "not running", "code evaluators", "2 to add, 0 to change, 1 to destroy; 1 outputs change", "while make access runs",
                     "runs a day of 40 KiB", "125 runs/s of application traffic at peak, 5 readers"):
            self.assertIn(line, text)

    def test_stores_of_your_own_are_named_with_no_volume(self) -> None:
        doc = plan()
        doc["planned_values"]["outputs"]["plan"]["value"]["stores"] = {"own": ["postgres", "object_store"], "in_cluster": ["redis-langsmith"]}
        _, out = printed(doc)
        self.assertIn("postgres, object_store: no volume here", out)
        self.assertIn("expire ttl_s/ after 14 days and ttl_l/ after 30", out)

    def test_blob_expiry_is_not_asked_of_lites_own_object_store(self) -> None:
        _, out = printed(plan())
        self.assertNotIn("blob expiry", out)

    def test_retention_left_at_the_defaults_is_said_loudly(self) -> None:
        _, text = printed(plan(set_by_person=False))
        self.assertIn("the defaults", text)
        self.assertIn("set short_ttl_days and long_ttl_days", text)

    def test_aws_shows_its_data_disk_snapshots_and_cost(self) -> None:
        _, text = printed(plan(cloud="aws", cost=True))
        self.assertIn("a data disk of 590 GiB at /data", text)
        self.assertIn("daily snapshots kept 7 days", text)
        self.assertIn("about $464 a month", text)

    def test_a_machine_with_no_list_price_is_said_unpriced_not_free(self) -> None:
        doc = plan(cloud="azure", cost=True)
        doc["planned_values"]["outputs"]["plan"]["value"]["cost_usd_a_month"].update({"instance": None, "instance_type": "Standard_E4s_v3", "total": 78})
        _, text = printed(doc)
        self.assertIn("about $78 a month without the machine", text)
        self.assertIn("no list price for Standard_E4s_v3", text)
        self.assertIn("hourly_usd", text)

    def test_azure_names_its_own_list_prices(self) -> None:
        _, text = printed(plan(cloud="azure", cost=True))
        self.assertIn("azure's on-demand list prices", text)

    def test_a_plan_without_the_sizing_output_fails(self) -> None:
        code, _ = printed({"planned_values": {"outputs": {}}})
        self.assertEqual(code, 1)

    def test_a_plan_that_changes_only_the_values_has_something_to_apply(self) -> None:
        doc = {"resource_changes": [{"change": {"actions": ["no-op"]}}], "output_changes": {"values": {"actions": ["update"]}}}
        out = io.StringIO()
        with mock.patch.object(sys, "stdin", io.StringIO(json.dumps(doc))), redirect_stdout(out):
            summary.destructive()
        self.assertEqual(out.getvalue().strip(), "1 -")

    def test_share_colours_by_how_full(self) -> None:
        self.assertIn("(50%)", summary.share(1, 2, "vCPU"))
        self.assertIn("(0%)", summary.share(0, 0, "vCPU"))


if __name__ == "__main__":
    unittest.main()
