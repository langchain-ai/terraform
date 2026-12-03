"""The sender's login file and its run script: what lib/sender.sh hands a sender, and how the sender reads it."""

import json
import subprocess
import unittest
from pathlib import Path

LIB = Path(__file__).resolve().parents[1]


def creds(login: dict) -> str:
    script = 'source ui.sh; source common.sh; source sender.sh; sender_creds "$1"'
    return subprocess.run(["bash", "-c", script, "test", json.dumps(login)], cwd=LIB, capture_output=True, text=True, check=True).stdout


class Creds(unittest.TestCase):
    def test_a_password_of_any_characters_reads_back_whole(self) -> None:
        # A generated password can hold quotes, spaces and $; the sender sources the file, so each must survive.
        login = {"user": "admin@example.com", "password": "a'b \"c\" $HOME `x` ;rm -rf ~"}
        out = subprocess.run(["bash", "-c", 'set -a; eval "$1"; set +a; printf "%s\\n%s" "$LITE_ADMIN_EMAIL" "$LITE_ADMIN_PASSWORD"', "test", creds(login)],
                             capture_output=True, text=True, check=True).stdout
        self.assertEqual(out.split("\n", 1), [login["user"], login["password"]])


class RunScript(unittest.TestCase):
    def test_its_header_says_how_it_is_called(self) -> None:
        out = subprocess.run(["bash", str(LIB / "sender_run.sh"), "-h"], capture_output=True, text=True, check=True).stdout
        self.assertIn("UV_VERSION KUBECTL_VERSION MODE ENDPOINT", out)


if __name__ == "__main__":
    unittest.main()
