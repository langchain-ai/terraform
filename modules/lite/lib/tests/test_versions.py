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
