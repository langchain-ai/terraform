"""A machine's ssh host key, read from its console, and the one make up keeps for a machine it has seen."""

import json
import subprocess
import unittest
from pathlib import Path

import console_key

EC2 = """[   10.1] cloud-init[812]: Generating public/private ed25519 key pair.
ec2:
ec2: #############################################################
-----BEGIN SSH HOST KEY KEYS-----
ecdsa-sha2-nistp256 AAAAE2VjZHNh root@ip-10-200-0-12
ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHostKey root@ip-10-200-0-12
-----END SSH HOST KEY KEYS-----
[   12.4] cloud-init[812]: Cloud-init v. 25.1 finished
"""

AZURE = (
    "2026-12-03T01:02:03.0000000Z [   9.8] cloud-init[701]: -----BEGIN SSH HOST KEY KEYS-----\r\n"
    "2026-12-03T01:02:03.0000000Z [   9.8] cloud-init[701]: ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAzure root@lite\r\n"
    "2026-12-03T01:02:03.0000000Z [   9.8] cloud-init[701]: -----END SSH HOST KEY KEYS-----\r\n"
)


class ConsoleKey(unittest.TestCase):
    def test_the_ed25519_key_is_read_from_ec2_s_console(self) -> None:
        self.assertEqual(console_key.host_key(EC2), "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHostKey")

    def test_the_ed25519_key_is_read_from_azure_s_serial_log(self) -> None:
        self.assertEqual(console_key.host_key(AZURE), "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAzure")

    def test_azure_s_log_as_az_returns_it_one_json_string_is_read(self) -> None:
        self.assertEqual(console_key.host_key(console_key.console_text(json.dumps(AZURE))), "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAzure")
        self.assertEqual(console_key.console_text(EC2), EC2)
        self.assertEqual(console_key.console_text("[1, 2]"), "[1, 2]")

    def test_a_console_before_the_block_has_no_key_yet(self) -> None:
        self.assertIsNone(console_key.host_key("[   3.2] booting\nGenerating public/private ed25519 key pair.\n"))
        self.assertIsNone(console_key.host_key("ssh-ed25519 AAAAoutsidetheblock root@x\n"))

    def test_a_block_still_being_written_is_not_read(self) -> None:
        cut = "-----BEGIN SSH HOST KEY KEYS-----\nssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHo"
        self.assertIsNone(console_key.host_key(cut))
        self.assertEqual(console_key.host_key(EC2 + cut), "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHostKey")


def known(before: dict | None, made: dict) -> str:
    script = 'source ui.sh; source common.sh; source deploy.sh; known_host_key "$1" "$2"'
    result = subprocess.run(["bash", "-c", script, "test", json.dumps(before) if before else "", json.dumps(made)],
                            cwd=Path(__file__).resolve().parents[1], capture_output=True, text=True, check=True)
    return result.stdout.strip()


class KnownKey(unittest.TestCase):
    def test_the_same_machine_keeps_its_pinned_key(self) -> None:
        before = {"host": {"id": "i-1", "address": "198.51.100.4", "host_key": "ssh-ed25519 AAAAkept"}}
        self.assertEqual(known(before, {"id": "i-1", "address": "198.51.100.4"}), "ssh-ed25519 AAAAkept")

    def test_a_replaced_machine_is_read_again(self) -> None:
        before = {"host": {"id": "i-1", "address": "198.51.100.4", "host_key": "ssh-ed25519 AAAAold"}}
        self.assertEqual(known(before, {"id": "i-2", "address": "198.51.100.4"}), "")

    def test_a_machine_made_before_ids_keeps_its_key_at_the_same_address(self) -> None:
        before = {"host": {"address": "198.51.100.4", "host_key": "ssh-ed25519 AAAAterraform"}}
        self.assertEqual(known(before, {"id": "i-1", "address": "198.51.100.4"}), "ssh-ed25519 AAAAterraform")

    def test_a_first_machine_has_no_key_yet(self) -> None:
        self.assertEqual(known(None, {"id": "i-1", "address": "198.51.100.4"}), "")


if __name__ == "__main__":
    unittest.main()
