import os
import subprocess
import tempfile
import unittest
from pathlib import Path


class VersionPins(unittest.TestCase):
    def run_script(self, script: str, work: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-eu", "-o", "pipefail", "-c", script, "test", work],
            cwd=Path(__file__).resolve().parents[1],
            env={k: v for k, v in os.environ.items() if k not in {"UPGRADE", "VERSIONS_FROM", "CONFIRM"}},
            capture_output=True, text=True, check=False,
        )

    def test_cached_plan_keeps_remote_pins_and_only_apply_accepts_upgrade(self) -> None:
        with tempfile.TemporaryDirectory() as work:
            result = self.run_script('''
source versions.sh
SHAPE=box
RESOLVED_FILE="$1/resolved.auto.tfvars.json"
PLAN_FILE="$1/plan.out"
run() { shift 2; "$@"; }
package_datastores() { printf 'local-chart-digest' >"$1/name"; }
resolve_chart_versions() {
  printf '%s' '{"resolved":{"charts":{"langsmith":"0.18.3"},"app_versions":{},"scrape_values":""}}' >"$3"
}
pins_json() { echo '{}' ; }
chart() { python3 -c 'import json,sys; print(json.load(sys.stdin)["resolved"]["charts"][sys.argv[1]])' "$2" <"$1"; }
tf() { [[ "$4" == "-var-file=$UPGRADE_FILE" ]]; }
printf '%s' '{"resolved":{"charts":{"langsmith":"0.18.2"},"app_versions":{},"scrape_values":"old"}}' >"$RESOLVED_FILE"
resolve_versions
[[ -z "$UPGRADE_FILE" ]]
[[ "$(chart "$RESOLVED_FILE" langsmith)" == 0.18.2 ]]
[[ "$(chart "$RESOLVED_FILE" datastores)" == local-chart-digest ]]
UPGRADE=1 resolve_versions
plan_install
[[ "$(chart "$UPGRADE_FILE" langsmith)" == 0.18.3 ]]
[[ "$(chart "$RESOLVED_FILE" langsmith)" == 0.18.2 ]]
save_upgraded_versions
[[ "$(chart "$RESOLVED_FILE" langsmith)" == 0.18.3 ]]
''', work)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(sorted(p.name for p in Path(work).iterdir()), ["resolved.auto.tfvars.json"])

    def test_a_moved_pins_line_stops_the_plan_until_upgrade(self) -> None:
        with tempfile.TemporaryDirectory() as work:
            script = '''
source ui.sh
source versions.sh
SHAPE=box
RESOLVED_FILE="$1/resolved.auto.tfvars.json"
run() { shift 2; "$@"; }
package_datastores() { printf 'local-chart-digest' >"$1/name"; }
resolve_chart_versions() { printf '%s' '{"resolved":{"charts":{"langsmith":"0.19.1"},"app_versions":{},"scrape_values":""}}' >"$3"; }
pins_json() { printf '{"charts":{"langsmith":{"version":"%s"}}}' "$LINE"; }
printf '%s' '{"resolved":{"charts":{"langsmith":"0.18.4"},"app_versions":{},"scrape_values":""}}' >"$RESOLVED_FILE"
resolve_versions
'''
            held = self.run_script(script.replace("resolve_versions\n", "LINE='~0.18.0' resolve_versions\n"), work)
            self.assertEqual(held.returncode, 0, held.stderr)
            moved = self.run_script(script.replace("resolve_versions\n", "LINE='~0.19.0' resolve_versions\n"), work)
            self.assertNotEqual(moved.returncode, 0)
            self.assertIn("langsmith ~0.19.0 (this install runs 0.18.4)", moved.stdout + moved.stderr)
            upgraded = self.run_script(script.replace("resolve_versions\n", "LINE='~0.19.0' UPGRADE=1 resolve_versions\n"), work)
            self.assertEqual(upgraded.returncode, 0, upgraded.stderr)
            missing = self.run_script(script.replace(
                "resolve_versions\n", "pins_json() { echo '{\"charts\":{\"traefik\":{\"version\":\"~43.0.0\"}}}'; }\nresolve_versions\n"), work)
            self.assertNotEqual(missing.returncode, 0)
            self.assertIn("traefik ~43.0.0 (this install runs none)", missing.stdout + missing.stderr)

    def test_an_upgrade_that_stopped_part_way_carries_on_and_a_declined_one_is_dropped(self) -> None:
        with tempfile.TemporaryDirectory() as work:
            setup = '''
source ui.sh
source versions.sh
SHAPE=cluster
RESOLVED_FILE="$1/resolved.auto.tfvars.json"
run() { shift 2; "$@"; }
package_datastores() { printf 'local-chart-digest' >"$1/name"; }
resolve_chart_versions() { printf '%s' '{"resolved":{"charts":{"langsmith":"0.18.3"},"app_versions":{},"scrape_values":""}}' >"$3"; }
pins_json() { echo '{"charts":{"langsmith":{"version":"~0.18.0"}}}'; }
chart() { python3 -c 'import json,sys; print(json.load(sys.stdin)["resolved"]["charts"]["langsmith"])' <"$RESOLVED_FILE"; }
'''
            held = '''printf '%s' '{"resolved":{"charts":{"langsmith":"0.18.2"},"app_versions":{},"scrape_values":""}}' >"$RESOLVED_FILE"\n'''
            declined = self.run_script(setup + held + '''
UPGRADE=1 resolve_versions
UPGRADE= resolve_versions
[[ "$(chart)" == 0.18.2 ]]
''', work)
            self.assertEqual(declined.returncode, 0, declined.stdout + declined.stderr)
            self.assertEqual(sorted(p.name for p in Path(work).iterdir()), ["resolved.auto.tfvars.json"])
            stopped = self.run_script(setup + held + '''
UPGRADE=1 resolve_versions
begin_upgrade
false
''', work)
            self.assertNotEqual(stopped.returncode, 0)
            self.assertIn("resolved.pending.json", [p.name for p in Path(work).iterdir()])
            carried = self.run_script(setup + '''
resolve_versions
[[ "$(chart)" == 0.18.3 ]]
''', work)
            self.assertEqual(carried.returncode, 0, carried.stdout + carried.stderr)
            self.assertIn("carries it on", carried.stderr)
            self.assertEqual(sorted(p.name for p in Path(work).iterdir()), ["resolved.auto.tfvars.json"])

    def test_a_summary_that_fails_stops_make_up(self) -> None:
        with tempfile.TemporaryDirectory() as work:
            script = '''
source ui.sh
source common.sh
LITE="$(cd .. && pwd)"
plan_changes N <<<"$PLAN"
echo "changes=$N guarded=$GUARDED"
'''
            failed = self.run_script("PLAN='not json'\n" + script, work)
            self.assertNotEqual(failed.returncode, 0)
            self.assertIn("could not read the plan's changes", failed.stdout + failed.stderr)
            self.assertNotIn("changes=", failed.stdout)
            plan = '{"resource_changes":[{"address":"helm_release.datastores","type":"helm_release","change":{"actions":["delete"]}}]}'
            read = self.run_script(f"PLAN='{plan}'\n" + script, work)
            self.assertEqual(read.returncode, 0, read.stdout + read.stderr)
            self.assertIn("changes=1 guarded=helm_release.datastores", read.stdout)

    def test_a_failed_tenant_replan_summary_stops_cluster_up(self) -> None:
        with tempfile.TemporaryDirectory() as work:
            result = self.run_script('''
source ui.sh
source common.sh
BUILD="$1"
PLAN_FILE="$BUILD/install.plan"
source cluster.sh
cluster_plan() { CLOUD=aws CLUSTER_NAME=demo TENANTS_PLANNED=1 PROVIDER_CHANGES=1 PLAN_CHANGES=1; }
apply_provider() { :; }
plan_install() { :; }
run() { shift 2; "$@"; }
tf() {
  if [[ "$1" == show ]]; then
    printf '%s\n' '{"planned_values":{"outputs":{}},"resource_changes":[{"change":{"actions":["update"]}}]}'
  else
    echo applied
  fi
}
begin_upgrade() { echo started-upgrade; }
save_upgraded_versions() { echo saved-upgrade; }
cluster_dns() { :; }
YES=1 cmd_cluster_up
''', work)
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("the plan has no tenants output", result.stdout + result.stderr)
            self.assertNotIn("started-upgrade", result.stdout)
            self.assertNotIn("applied", result.stdout)
            self.assertNotIn("saved-upgrade", result.stdout)

    def test_yes_is_not_destructive_confirmation(self) -> None:
        with tempfile.TemporaryDirectory() as work:
            script = '''
source ui.sh
source common.sh
PLAN_FILE="$1/install.plan"
provider_plan="$1/provider.plan"
touch "$PLAN_FILE" "$provider_plan"
GUARDED="aws_ebs_volume.data"
YES=1 confirm_destructive demo "$provider_plan" </dev/null
'''
            refused = self.run_script(script, work)
            self.assertNotEqual(refused.returncode, 0)
            self.assertIn("nothing changed", refused.stderr)
            self.assertFalse(list(Path(work).iterdir()))
            approved = self.run_script(script.replace("YES=1", "YES=1 CONFIRM=demo"), work)
            self.assertEqual(approved.returncode, 0, approved.stderr)

    def test_a_replan_asks_again_only_for_what_it_adds(self) -> None:
        with tempfile.TemporaryDirectory() as work:
            result = self.run_script('''
source ui.sh
source common.sh
PLAN_FILE="$1/install.plan"
asked=0
confirm_delete() { asked=$((asked + 1)); }
confirm_destructive demo
guard -
confirm_destructive demo
guard 'module.tenant["acme"].helm_release.datastores'
confirm_destructive demo
guard 'module.tenant["acme"].helm_release.datastores'
confirm_destructive demo
guard 'aws_eks_node_group.this,module.tenant["acme"].helm_release.datastores'
confirm_destructive demo
[[ "$asked" == 2 ]] || { echo "asked $asked times"; exit 1; }
''', work)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


class VersionsFile(unittest.TestCase):
    def test_upgrade_and_pending_files_are_json_terraform_does_not_load_alone(self) -> None:
        # -var-file reads a name by its extension: one not ending in .json was parsed as HCL.
        out = subprocess.run(["bash", "-c", "source ui.sh; source common.sh; source versions.sh; RESOLVED_FILE=/x/resolved.auto.tfvars.json; versions_file upgrade; echo; versions_file pending"],
                             cwd=Path(__file__).resolve().parents[1], capture_output=True, text=True, check=True).stdout.split()
        self.assertEqual(out, ["/x/resolved.upgrade.json", "/x/resolved.pending.json"])
