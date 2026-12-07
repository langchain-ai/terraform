"""Whether a domain resolves where the box or a tenant's load balancer is (common.sh, dns_points), offline:
localhost, and a name in .invalid, which no resolver answers (RFC 2606)."""

import subprocess
import unittest
from pathlib import Path

LIB = Path(__file__).resolve().parents[1]


def points(domain: str, target: str) -> tuple[int, str]:
    out = subprocess.run(["bash", "-c", 'source ui.sh; source common.sh; dns_points "$1" "$2"', "test", domain, target],
                         cwd=LIB, capture_output=True, text=True)
    return out.returncode, out.stdout.strip()


class DnsPoints(unittest.TestCase):
    def test_a_domain_that_resolves_to_the_target(self) -> None:
        self.assertEqual(points("localhost", "127.0.0.1"), (0, "127.0.0.1"))

    def test_a_domain_that_points_elsewhere(self) -> None:
        self.assertEqual(points("localhost", "192.0.2.1"), (1, "127.0.0.1"))

    def test_a_domain_that_does_not_resolve(self) -> None:
        self.assertEqual(points("lite.invalid", "192.0.2.1"), (2, ""))


if __name__ == "__main__":
    unittest.main()
