import pytest

from smithtop.cloud.podlogs import body


class Resp:
    status_code = 200

    def __init__(self, raw: bytes):
        self.content = raw

    @property
    def text(self) -> str:  # what requests does for text/plain without a charset
        return self.content.decode("latin-1")


def test_a_utf8_log_line_is_decoded_as_utf8_not_latin1():
    raw = "2026-12-22T10:00:00Z loading\u2026 done\n".encode()
    assert body(lambda: Resp(raw), "logs", []) == "2026-12-22T10:00:00Z loading\u2026 done\n"
    assert len(body(lambda: Resp(raw), "logs", []).splitlines()) == 1


@pytest.mark.parametrize("raw", [b"\xff\xfe bad"])
def test_invalid_bytes_are_replaced_not_raised(raw):
    assert "bad" in body(lambda: Resp(raw), "logs", [])


def test_escape_sequences_in_a_containers_output_never_reach_the_terminal():
    from smithtop.activity import interpret
    from smithtop.cloud.podlogs import entry_of
    osc52 = "\x1b]52;c;cHduZWQ=\x07"
    plain = entry_of(f"2026-12-22T10:00:00Z boom\x1b[2J{osc52} done", "ls", "p", "c")
    as_json = entry_of('2026-12-22T10:00:00Z {"level": "error", "msg": "boom\\u001b[2J'
                       '\\u001b]52;c;cHduZWQ=\\u0007 done"}', "ls", "p", "c")
    for e in (plain, as_json):
        assert interpret(e).text == "boom done"
