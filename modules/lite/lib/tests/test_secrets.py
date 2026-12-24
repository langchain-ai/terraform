"""save_secrets (deploy.sh) rewrites the install's secrets file whole: a line a person added by hand, the store
credentials, must survive it (Robin, @robin-agent, terraform#658). Placeholder values only."""

import subprocess
import tempfile
import unittest
from pathlib import Path

LIB = Path(__file__).resolve().parents[1]


def save(secrets_file: Path) -> None:
    # The prompts answer with Enter (keep what is saved) and access is not tunnel, as on a first make up.
    body = ('source ui.sh; source common.sh; source deploy.sh; SECRETS_FILE="$1"; '
            'ask_secret() { saved_secret "$1"; }; setting() { echo localhost; }; save_secrets')
    subprocess.run(["bash", "-c", body, "test", str(secrets_file)], cwd=LIB, capture_output=True, text=True, check=True)


class SaveSecrets(unittest.TestCase):
    def test_store_credentials_added_by_hand_are_kept(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "secrets"
            path.write_text('LANGSMITH_LICENSE_KEY=placeholder\nSTORE_CREDENTIALS={"postgres_password":"placeholder"}\n')
            save(path)
            self.assertIn('STORE_CREDENTIALS={"postgres_password":"placeholder"}\n', path.read_text())

    def test_no_store_credentials_line_is_written_when_none_was_saved(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "secrets"
            path.write_text("LANGSMITH_LICENSE_KEY=placeholder\n")
            save(path)
            self.assertEqual(path.read_text(), "LANGSMITH_LICENSE_KEY=placeholder\n")


if __name__ == "__main__":
    unittest.main()
