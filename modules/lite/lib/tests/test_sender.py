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


def box_sender(sender: str) -> subprocess.CompletedProcess[str]:
    # tf stands in for terraform console, which prints jsonencode(...) as an HCL string; host_tf for the cloud root.
    script = f"""source ui.sh; source common.sh; source sender.sh
tf() {{ case "$(cat)" in *var.cloud*) echo '"\\"aws\\""' ;; *var.sender*) echo '"{sender}"' ;; esac; }}
host_tf() {{ echo '{{"address": "198.51.100.7"}}'; }}
box_sender"""
    return subprocess.run(["bash", "-c", script], cwd=LIB, capture_output=True, text=True)


class BoxSender(unittest.TestCase):
    def test_sender_true_reads_as_true(self) -> None:
        # Terraform's true printed as Python's True, and a box asked for a sender never used it.
        out = box_sender("true")
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn("198.51.100.7", out.stdout)

    def test_no_sender_unless_asked_for(self) -> None:
        out = box_sender("false")
        self.assertEqual((out.returncode, out.stdout), (0, ""))


class RunScript(unittest.TestCase):
    def test_its_header_says_how_it_is_called(self) -> None:
        out = subprocess.run(["bash", str(LIB / "sender_run.sh"), "-h"], capture_output=True, text=True, check=True).stdout
        self.assertIn("UV_VERSION KUBECTL_VERSION MODE ENDPOINT", out)


if __name__ == "__main__":
    unittest.main()
