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

    def test_yes_is_not_destructive_confirmation(self) -> None:
        with tempfile.TemporaryDirectory() as work:
            script = '''
source ui.sh
source common.sh
PLAN_FILE="$1/install.plan"
provider_plan="$1/provider.plan"
touch "$PLAN_FILE" "$provider_plan"
YES=1 confirm_provider_change demo "$provider_plan" </dev/null
'''
            refused = self.run_script(script, work)
            self.assertNotEqual(refused.returncode, 0)
            self.assertIn("nothing changed", refused.stderr)
            self.assertFalse(list(Path(work).iterdir()))
            approved = self.run_script(script.replace("YES=1", "YES=1 CONFIRM=demo"), work)
            self.assertEqual(approved.returncode, 0, approved.stderr)
