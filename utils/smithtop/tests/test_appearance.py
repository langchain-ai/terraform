from smithtop import appearance
from smithtop.theme import PALETTES


def test_smithtop_theme_wins_over_everything():
    never = lambda: (_ for _ in ()).throw(AssertionError("asked"))  # noqa: E731
    assert appearance.mode({"SMITHTOP_THEME": "light"}, terminal=True,
                           ask_terminal=never, ask_system=never) == "light"
    assert appearance.mode({"SMITHTOP_THEME": "Dark"}, terminal=True,
                           ask_terminal=never, ask_system=never) == "dark"


def test_without_a_terminal_nothing_is_asked_and_it_is_dark():
    never = lambda: (_ for _ in ()).throw(AssertionError("asked"))  # noqa: E731
    assert appearance.mode({}, terminal=False, ask_terminal=never, ask_system=never) == "dark"


def test_the_terminal_background_beats_the_system_setting():
    # A dark terminal on a light desktop: the colours are drawn on the terminal.
    assert appearance.mode({}, terminal=True, ask_terminal=lambda: "dark",
                           ask_system=lambda: "light") == "dark"


def test_colorfgbg_then_the_system_then_dark():
    silent = lambda: None  # noqa: E731
    assert appearance.mode({"COLORFGBG": "0;15"}, terminal=True, ask_terminal=silent,
                           ask_system=lambda: "dark") == "light"
    assert appearance.mode({}, terminal=True, ask_terminal=silent,
                           ask_system=lambda: "light") == "light"
    assert appearance.mode({}, terminal=True, ask_terminal=silent, ask_system=silent) == "dark"


def test_osc11_replies_of_any_channel_width():
    assert appearance.parse_osc11("\x1b]11;rgb:ffff/ffff/ffff\x1b\\") == "light"
    assert appearance.parse_osc11("\x1b]11;rgb:1e1e/1e1e/2e2e\x07") == "dark"
    assert appearance.parse_osc11("\x1b]11;rgb:f2/fa/ff\x1b\\") == "light"
    assert appearance.parse_osc11("garbage") is None


def test_colorfgbg_backgrounds():
    assert appearance.from_colorfgbg("15;0") == "dark"
    assert appearance.from_colorfgbg("0;default;15") == "light"
    assert appearance.from_colorfgbg("") is None


def test_system_settings_per_platform():
    no_ssh: dict[str, str] = {}
    assert appearance._ask_system("darwin", lambda cmd: "Dark", no_ssh) == "dark"
    assert appearance._ask_system("darwin", lambda cmd: "", no_ssh) == "light"  # the key exists only in dark mode
    assert appearance._ask_system("darwin", lambda cmd: None, no_ssh) is None   # no defaults command
    assert appearance._ask_system("win32", lambda cmd: "AppsUseLightTheme    REG_DWORD    0x1", no_ssh) == "light"


def test_linux_asks_the_portal_then_gnome_then_kde():
    def answers(by_tool):
        return lambda cmd: by_tool.get(cmd[0], "")
    assert appearance._ask_system("linux", answers({"gdbus": "(<<uint32 1>>,)"}), {}) == "dark"
    assert appearance._ask_system("linux", answers({"gdbus": "(<<uint32 2>>,)"}), {}) == "light"
    # No preference from the portal: GNOME's own setting, then KDE's colour scheme.
    assert appearance._ask_system("linux", answers({"gdbus": "(<<uint32 0>>,)",
                                                    "gsettings": "'prefer-dark'"}), {}) == "dark"
    assert appearance._ask_system("linux", answers({"kreadconfig6": "BreezeDark"}), {}) == "dark"
    assert appearance._ask_system("linux", answers({"kreadconfig5": "BreezeLight"}), {}) == "light"
    assert appearance._ask_system("linux", answers({}), {}) is None


def test_over_ssh_the_remote_desktop_is_not_asked():
    asked = []
    assert appearance._ask_system("darwin", lambda cmd: asked.append(cmd) or "Dark",
                                  {"SSH_CONNECTION": "x"}) is None
    assert not asked


def test_both_palettes_name_every_role():
    assert PALETTES["dark"].keys() == PALETTES["light"].keys()
    # Light mode exists because these wash out on a light background.
    assert PALETTES["light"]["ACCENT"] != "#7FC8FF" and PALETTES["light"]["OK"] != "#8CDB9B"
