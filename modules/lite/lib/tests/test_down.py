"""What make down runs as root on a bare-metal box (deploy.sh, uninstall_script), run here against a scratch
folder: the privileged commands become their unprivileged selves, the uninstaller and Lite's system files are
stood in for, and every path it touches is under the scratch folder."""

import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

LIB = Path(__file__).resolve().parents[1]


def script(data_path: str) -> str:
    out = subprocess.run(["bash", "-c", 'source ui.sh; source common.sh; source deploy.sh; uninstall_script "$1"', "test", data_path],
                         cwd=LIB, capture_output=True, text=True, check=True)
    return out.stdout


def run_on(root: Path, data_path: str, marker: bool) -> None:
    text = script(data_path)
    # Lite's own system files: their removal is not what this checks, and it must never reach this machine's.
    text, gone = re.subn(r"&& sudo rm -rf /var/lib/langsmith-lite \S+ \S+ \S+$", "&& true", text)
    assert gone == 1, text
    marker_path, service_path = root / "installed-by-langsmith-lite", root / "k3s.service"
    if marker:
        marker_path.touch()
    text = (text.replace("/etc/rancher/k3s/installed-by-langsmith-lite", str(marker_path))
                .replace("/etc/systemd/system/k3s.service", str(service_path))
                .replace("sudo /usr/local/bin/k3s-uninstall.sh", "true")
                .replace("sudo rm", "rm"))
    assert "sudo" not in text and "/etc/" not in text, text
    subprocess.run(["sh", "-c", text], env={**os.environ, "HOME": str(root)}, capture_output=True, text=True)


class BareMetalDown(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.data = self.root / "data"
        (self.data / "langsmith-lite" / "pvc-1_langsmith_postgres").mkdir(parents=True)
        (self.data / "pvc-2_someone_else").mkdir()

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_only_lites_own_volume_folder_goes(self) -> None:
        # A pvc-* folder at data_path's top that Lite did not make survives, marker present.
        run_on(self.root, str(self.data), marker=True)
        self.assertFalse((self.data / "langsmith-lite").exists())
        self.assertTrue((self.data / "pvc-2_someone_else").exists())

    def test_nothing_of_data_path_goes_without_lites_marker(self) -> None:
        run_on(self.root, str(self.data), marker=False)
        self.assertTrue((self.data / "langsmith-lite" / "pvc-1_langsmith_postgres").exists())
        self.assertTrue((self.data / "pvc-2_someone_else").exists())


if __name__ == "__main__":
    unittest.main()
