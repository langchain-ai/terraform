import io
import json
import os
import subprocess
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

import records


def change(address: str, type_: str, actions: list[str], index: str = "", mode: str = "managed") -> dict:
    return {"address": address, "type": type_, "mode": mode, "index": index, "change": {"actions": actions}}


class Addresses(unittest.TestCase):
    def test_a_waiting_tenant_keeps_its_address_and_a_gone_one_loses_it(self) -> None:
        old = {"acme": "198.51.100.1", "beta": "198.51.100.2", "gamma": "198.51.100.3"}
        seen = [("acme", "198.51.100.9"), ("beta", "-"), ("gamma", "gone"), ("delta", "-")]
        self.assertEqual(records.addresses(old, seen), {"acme": "198.51.100.9", "beta": "198.51.100.2"})

    def test_the_file_is_written_from_what_was_seen(self) -> None:
        with tempfile.TemporaryDirectory() as work:
            path = Path(work, "addresses.auto.tfvars.json")
            path.write_text(json.dumps({"tenant_addresses": {"beta": "lb-old.elb.amazonaws.com"}}))
            out = io.StringIO()
            with mock.patch("sys.stdin", io.StringIO("acme lb-1.elb.amazonaws.com\nbeta -\n")), redirect_stdout(out):
                self.assertEqual(records.main(["records.py", "addresses", str(path)]), 0)
            self.assertEqual(json.loads(out.getvalue()), {"tenant_addresses": {"acme": "lb-1.elb.amazonaws.com", "beta": "lb-old.elb.amazonaws.com"}})

    def test_no_earlier_file_is_an_empty_one(self) -> None:
        out = io.StringIO()
        with mock.patch("sys.stdin", io.StringIO("acme -\n")), redirect_stdout(out):
            records.main(["records.py", "addresses", "/nonexistent/addresses.auto.tfvars.json"])
        self.assertEqual(json.loads(out.getvalue()), {"tenant_addresses": {}})


class Changes(unittest.TestCase):
    def test_made_and_moved_records_are_restarted_and_a_deleted_one_is_applied_alone(self) -> None:
        plan = {"resource_changes": [
            change('aws_route53_record.tenant["acme"]', "aws_route53_record", ["create"], "acme"),
            change('aws_route53_record.tenant["beta"]', "aws_route53_record", ["update"], "beta"),
            change('aws_route53_record.tenant["gone"]', "aws_route53_record", ["delete"], "gone"),
            change("module.eks.aws_eks_cluster.this[0]", "aws_eks_cluster", ["no-op"]),
        ]}
        self.assertEqual(records.changes(plan), (True, ["acme", "beta"], []))
        delete_only = {"resource_changes": [change('aws_route53_record.tenant["gone"]', "aws_route53_record", ["delete"], "gone")]}
        self.assertEqual(records.changes(delete_only), (True, [], []))

    def test_anything_but_a_record_is_refused(self) -> None:
        plan = {"resource_changes": [
            change('google_dns_record_set.tenant["acme"]', "google_dns_record_set", ["create"], "acme"),
            change("google_container_node_pool.shared[0]", "google_container_node_pool", ["update"]),
        ]}
        err = io.StringIO()
        with mock.patch("sys.stdin", io.StringIO(json.dumps(plan))), redirect_stderr(err), redirect_stdout(io.StringIO()):
            self.assertEqual(records.main(["records.py", "changes"]), 1)
        self.assertIn("google_container_node_pool.shared[0]", err.getvalue())

    def test_a_plan_of_records_alone_prints_the_tenants(self) -> None:
        plan = {"resource_changes": [change('azurerm_dns_a_record.tenant["acme"]', "azurerm_dns_a_record", ["delete", "create"], "acme")]}
        out = io.StringIO()
        with mock.patch("sys.stdin", io.StringIO(json.dumps(plan))), redirect_stdout(out):
            self.assertEqual(records.main(["records.py", "changes"]), 0)
        self.assertEqual(out.getvalue().split(), ["apply", "acme"])

    def test_no_verb_prints_the_usage(self) -> None:
        with redirect_stderr(io.StringIO()):
            self.assertEqual(records.main(["records.py"]), 2)


class RecordsPass(unittest.TestCase):
    """make up's second pass of cluster/<cloud>, with every cloud call stubbed."""

    def run_pass(self, work: str, plan: dict) -> subprocess.CompletedProcess:
        script = '''
source ui.sh
source common.sh
BUILD="$1" ROOT="$1" LITE="$PWD/.." CLOUD=aws
source cluster.sh
mkdir -p "$ROOT/aws"
tf_eval() { echo Z0123456789ABCDEFGHIJ; }
tf_output() { case "$1" in
  ingress) echo '{"acme":{"namespace":"acme-ingress","service":"traefik"}}' ;;
  tenants) echo '{"acme":{"url":"https://acme.example.com"}}' ;;
esac; }
kube() { if [[ "$*" == *rollout* ]]; then echo "restarted $*"; else echo lb-1.elb.amazonaws.com; fi; }
dns_points() { return 0; }
run() { shift 2; "$@"; }
provider_tf() { case "$1" in
  plan) : ;;
  show) printf '%s' "$PLAN" ;;
  apply) echo applied ;;
esac; }
tenant_records
cat "$ROOT/aws/addresses.auto.tfvars.json"
'''
        return subprocess.run(
            ["bash", "-u", "-o", "pipefail", "-c", script, "test", work],
            cwd=Path(__file__).resolve().parents[1], env={**os.environ, "PLAN": json.dumps(plan)},
            capture_output=True, text=True, check=False,
        )

    def test_a_new_record_is_written_then_its_traefik_restarted(self) -> None:
        with tempfile.TemporaryDirectory() as work:
            result = self.run_pass(work, {"resource_changes": [change('aws_route53_record.tenant["acme"]', "aws_route53_record", ["create"], "acme")]})
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("applied", result.stdout)
            self.assertIn("restarted -n acme-ingress rollout restart deployment/traefik", result.stdout)
            self.assertIn('"acme": "lb-1.elb.amazonaws.com"', result.stdout)

    def test_a_removed_tenant_s_record_is_deleted_with_no_restart(self) -> None:
        with tempfile.TemporaryDirectory() as work:
            result = self.run_pass(work, {"resource_changes": [change('aws_route53_record.tenant["gone"]', "aws_route53_record", ["delete"], "gone")]})
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("applied", result.stdout)
            self.assertNotIn("restarted", result.stdout)

    def test_a_plan_changing_more_than_records_applies_nothing(self) -> None:
        with tempfile.TemporaryDirectory() as work:
            result = self.run_pass(work, {"resource_changes": [
                change('aws_route53_record.tenant["acme"]', "aws_route53_record", ["create"], "acme"),
                change("module.eks.aws_eks_node_group.this", "aws_eks_node_group", ["update"]),
            ]})
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn("applied", result.stdout)
            self.assertNotIn("restarted", result.stdout)
            self.assertIn("would change more than records", result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
