import io

from smithtop import appearance
from smithtop.theme import PALETTES


def test_smithtop_theme_wins_over_everything():
    never = lambda: (_ for _ in ()).throw(AssertionError("asked"))  # noqa: E731
    assert appearance.mode({"SMITHTOP_THEME": "light"}, terminal=True,
                           ask_terminal=never, ask_system=never) == "light"
    assert appearance.mode({"SMITHTOP_THEME": "Dark"}, terminal=True,
                           ask_terminal=never, ask_system=never) == "dark"


def test_the_colours_setting_beats_detection_on_a_terminal_only():
    never = lambda: (_ for _ in ()).throw(AssertionError("asked"))  # noqa: E731
    assert appearance.mode({}, terminal=True, ask_terminal=never, ask_system=never,
                           setting=lambda: "light") == "light"
    assert appearance.mode({"SMITHTOP_THEME": "dark"}, terminal=True, setting=lambda: "light") == "dark"
    assert appearance.mode({}, terminal=False, setting=lambda: "light") == "dark"  # piped output
    assert appearance.mode({}, terminal=True, ask_terminal=lambda: "light", ask_system=never,
                           setting=lambda: "auto") == "light"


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
    never = lambda cmd: (_ for _ in ()).throw(AssertionError("ran a command"))  # noqa: E731
    assert appearance._ask_system("win32", never, no_ssh, windows=lambda: 1) == "light"
    assert appearance._ask_system("win32", never, no_ssh, windows=lambda: 0) == "dark"
    assert appearance._ask_system("win32", never, no_ssh, windows=lambda: None) is None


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


def test_only_a_choice_paints_the_ground():
    assert appearance.chosen({"SMITHTOP_THEME": "light"}, terminal=False) == "light"
    assert appearance.chosen({}, terminal=True, setting=lambda: "dark") == "dark"
    assert appearance.chosen({}, terminal=True, setting=lambda: "auto") is None
    assert appearance.chosen({}, terminal=False, setting=lambda: "dark") is None


class _Tty(io.StringIO):
    def isatty(self) -> bool:
        return True


def test_a_chosen_ground_colours_the_whole_window_then_gives_the_terminal_its_own_back(monkeypatch):
    monkeypatch.setattr(appearance, "_OWN", [])
    monkeypatch.setattr(appearance, "_SET", [])
    out = _Tty()
    with appearance.window_ground("#F2FAFF", out, {}, own=lambda: "\x1b]11;rgb:2b2b/2f2f/3a3a\x1b\\"):
        assert out.getvalue() == "\x1b]11;#F2FAFF\x1b\\"
    assert out.getvalue().endswith("\x1b]11;rgb:2b2b/2f2f/3a3a\x1b\\")


def test_a_terminal_that_keeps_its_colour_secret_is_reset_to_its_profile(monkeypatch):
    monkeypatch.setattr(appearance, "_OWN", [])
    monkeypatch.setattr(appearance, "_SET", [])
    out = _Tty()
    try:
        with appearance.window_ground("#030710", out, {}, own=lambda: None):
            raise KeyboardInterrupt
    except KeyboardInterrupt:
        pass
    assert out.getvalue().endswith("\x1b]111\x1b\\")  # put back even when interrupted


def test_inside_tmux_the_sequences_pass_through_and_nothing_is_sent_without_a_choice(monkeypatch):
    monkeypatch.setattr(appearance, "_OWN", [None])
    out = _Tty()
    with appearance.window_ground("#030710", out, {"TMUX": "/tmp/tmux-1/default,1,0"}):
        pass
    assert out.getvalue().startswith("\x1bPtmux;\x1b\x1b]11;#030710\x1b\x1b\\\x1b\\")
    quiet = _Tty()
    with appearance.window_ground(None, quiet, {}):
        pass
    piped = io.StringIO()
    with appearance.window_ground("#030710", piped, {}):
        pass
    assert quiet.getvalue() == "" and piped.getvalue() == ""


def test_a_scheme_can_be_chosen_by_name():
    assert appearance.chosen({"SMITHTOP_THEME": "theme-6"}, terminal=False) == "theme-6"
    assert appearance.chosen({}, terminal=True, setting=lambda: "theme-27") == "theme-27"
    assert appearance.chosen({"SMITHTOP_THEME": "no-such"}, terminal=False) is None


def test_one_colour_for_the_whole_run_without_a_flash_between_screens(monkeypatch):
    monkeypatch.setattr(appearance, "_OWN", [None])
    monkeypatch.setattr(appearance, "_SET", [])
    out = _Tty()
    with appearance.window_ground("#030710", out, {}):
        for _ in range(3):  # menus opening and closing inside the run
            with appearance.window_ground("#030710", out, {}):
                pass
        assert out.getvalue() == "\x1b]11;#030710\x1b\\"
    assert out.getvalue().count("\x1b]111\x1b\\") == 1
    appearance.give_back()  # nothing set: nothing sent
    assert out.getvalue().count("\x1b]111\x1b\\") == 1
