"""make access: one ssh session holding the tunnels, opened again when it drops after it was up."""

import subprocess
import unittest
from pathlib import Path


def session(ssh_body: str) -> subprocess.CompletedProcess:
    script = f'''
source ui.sh
source operate.sh
SSH_OPTS=() SSH_TARGET=box
tries=0
ssh() {{ tries=$((tries + 1)); {ssh_body}; }}
sleep() {{ :; }}
access_session "remote script" -L 8080:127.0.0.1:18080
status=$?
echo "tries=$tries status=$status"
'''
    return subprocess.run(["bash", "-c", script], cwd=Path(__file__).resolve().parents[1], capture_output=True, text=True, check=False)


class Session(unittest.TestCase):
    def test_a_session_that_drops_after_it_was_up_is_opened_again(self) -> None:
        # Up 40 s, then dropped (ssh's 255), twice; the third ends normally.
        result = session('SECONDS=$((SECONDS + 40)); ((tries < 3)) && return 255; return 0')
        self.assertIn("tries=3 status=0", result.stdout, result.stderr)
        self.assertIn("opening it again", result.stderr)

    def test_a_session_that_fails_at_once_ends_the_command(self) -> None:
        # A local port in use, or a box not reachable: 255 within seconds, never retried.
        result = session('return 255')
        self.assertIn("tries=1 status=255", result.stdout, result.stderr)

    def test_a_session_that_ends_otherwise_is_not_retried(self) -> None:
        result = session('SECONDS=$((SECONDS + 40)); return 1')
        self.assertIn("tries=1 status=1", result.stdout, result.stderr)


if __name__ == "__main__":
    unittest.main()
