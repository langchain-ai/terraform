import signal

import pytest

from smithtop import cli


def test_sigterm_and_sighup_leave_through_systemexit_so_atexit_removes_the_keys():
    old = {s: signal.getsignal(s) for s in (signal.SIGTERM, signal.SIGHUP)}
    try:
        cli._exit_on_hangup()
        for s in old:
            with pytest.raises(SystemExit):
                signal.getsignal(s)(s, None)
    finally:
        for s, h in old.items():
            signal.signal(s, h)
