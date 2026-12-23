import io

from rich.console import Console

from smithtop import menu, theme
from smithtop.cli import main
from smithtop.connections import Store

from .test_connections import conn_env, home, kube, quiet_net  # noqa: F401 (home is an autouse fixture)


def text(renderable) -> str:
    c = Console(file=io.StringIO(), width=160, record=True)
    c.print(renderable)
    return c.export_text()


def screen(keys):
    frames = []
    return menu.Screen(keys=iter(keys), show=frames.append), frames


def two(tmp_path, monkeypatch, current="b"):
    """Connections a and b, each in its own kubeconfig; kubectl points at current."""
    files = {}
    for name, host in (("a", "192.0.2.1"), ("b", "192.0.2.2")):
        files[name] = kube(tmp_path, context=name, server=f"https://{host}:6443",
                           name=f"langsmith-{name}")
        conn_env(tmp_path, name, f"KUBECONFIG={files[name]}\nCONTEXT={name}\n")
    monkeypatch.setenv("KUBECONFIG", str(files[current]))
    return files


def config(tmp_path, keys, monkeypatch, answers=(), dashboard="back", argv=("config",)):
    """Runs smithtop config with scripted keys; returns code, frames, output and the
    connections each dashboard was opened on."""
    watched = []

    def fake_dashboard(runtimes, **kw):
        watched.append(([rt.name for rt in runtimes], kw.get("back", False)))
        return dashboard
    monkeypatch.setattr("smithtop.cli.build_panels", lambda cfg: ([], object()))
    monkeypatch.setattr("smithtop.cli.run_dashboard", fake_dashboard)
    replies = iter(answers)

    def ask(question):
        answer = next(replies, None)
        if answer is None:
            raise EOFError
        return answer
    out = io.StringIO()
    scr, frames = screen(keys)
    code = main(list(argv), store=Store(tmp_path), ask=ask, interactive=True,
                console=Console(file=out, width=160), net=quiet_net(), screen=scr)
    return code, frames, out.getvalue(), watched


# Choosable items in config with two connections: a, b, Open the fleet view,
# Add a connection…, Go to the connections folder, Quit.
# A connection's actions: Open the dashboard, Check, Show its settings, Edit
# settings (the key is one), Remove, Back.


def test_plain_smithtop_opens_the_current_context_without_a_menu(tmp_path, monkeypatch):
    two(tmp_path, monkeypatch)
    code, frames, _, watched = config(tmp_path, ["q"], monkeypatch, argv=())
    assert code == 0 and frames == [] and watched == [(["b"], False)]


def test_config_starts_on_the_connection_for_the_current_context_and_opens_its_actions(tmp_path, monkeypatch):
    two(tmp_path, monkeypatch)
    code, frames, _, watched = config(tmp_path, ["enter", "enter", "q"], monkeypatch)
    assert code == 0 and watched == [(["b"], True)]
    first = text(frames[0])
    assert "smithtop config" in first and "❯ ● b" in first
    assert "Open the fleet view" in first and "Watch all" not in first
    assert "Show its settings" in text(frames[1])


def test_q_in_a_dashboard_comes_back_and_ctrl_c_quits(tmp_path, monkeypatch):
    two(tmp_path, monkeypatch)
    code, _, _, watched = config(tmp_path, ["enter", "enter", "enter"], monkeypatch,
                                 dashboard="quit")
    assert code == 0 and watched == [(["b"], True)]          # the third Enter never ran


def test_a_connections_actions_remove_it(tmp_path, monkeypatch):
    two(tmp_path, monkeypatch)
    _, frames, _, _ = config(tmp_path, ["2", "enter", "5", "enter", "down", "enter", "q"],
                             monkeypatch)
    assert any("Remove b?" in text(f) for f in frames)
    assert list(Store(tmp_path).connections) == ["a"]


def test_removing_can_be_backed_out_of(tmp_path, monkeypatch):
    two(tmp_path, monkeypatch)
    config(tmp_path, ["1", "enter", "5", "enter", "enter", "esc", "q"], monkeypatch)
    assert set(Store(tmp_path).connections) == {"a", "b"}


def test_show_lists_the_settings_without_the_key(tmp_path, monkeypatch):
    files = two(tmp_path, monkeypatch)
    conn_env(tmp_path, "b", f"KUBECONFIG={files['b']}\nCONTEXT=b\n"
             "LANGSMITH_API_KEY=lsv2_pt_hidden\n")
    _, frames, _, _ = config(tmp_path, ["enter", "3", "enter", "esc", "q"], monkeypatch)
    page = next(text(f) for f in frames if "CONTEXT" in text(f))
    assert "KUBECONFIG" in page and "set (lsv2_pt_…)" in page and "hidden" not in page


def test_the_key_is_set_in_edit_settings_on_the_normal_screen(tmp_path, monkeypatch):
    two(tmp_path, monkeypatch)
    # Enter on b, Edit settings…; in edit's list (11 settings, the API key at 12,
    # Save at 13): the key, in the file (the first choice), typed unseen, then Save,
    # then Enter for the menu.
    _, _, out, _ = config(tmp_path, ["enter", "4", "enter", "esc", "q"], monkeypatch,
                          answers=["12", "", "lsv2_pt_abc", "13", ""])
    assert "LANGSMITH_API_KEY: set" in out and "lsv2_pt_abc" not in out
    assert Store(tmp_path).get("b").api_key.get() == "lsv2_pt_abc"


def test_a_file_edited_by_hand_while_the_menu_is_open_is_never_overwritten(
        tmp_path, monkeypatch):
    two(tmp_path, monkeypatch)
    f = tmp_path / "b.env"

    def hand_edit_on_first_frame(frames=[]):  # noqa: B006 (the list is the call count)
        if not frames:
            f.write_text(f.read_text() + "LANGSMITH_API_KEY=lsv2_pt_byhand\n")
            f.chmod(0o600)
        frames.append(1)
    monkeypatch.setattr("smithtop.cli.ConfigMenu._title",
                        lambda self, names: (hand_edit_on_first_frame(), "t")[1])
    # Enter on b, Edit settings…, change REDIS (the 8th), Save, Enter for the menu.
    config(tmp_path, ["enter", "4", "enter", "esc", "q"], monkeypatch,
           answers=["8", "10.0.0.5", "13", ""])
    c = Store(tmp_path).get("b")
    assert c.redis == "10.0.0.5" and c.api_key.get() == "lsv2_pt_byhand"


def test_the_home_screen_shows_no_key_and_dots_say_whether_each_answers(
        tmp_path, monkeypatch):
    import time
    files = two(tmp_path, monkeypatch)
    conn_env(tmp_path, "b", f"KUBECONFIG={files['b']}\nCONTEXT=b\nTUNNEL=make t\n"
             "LANGSMITH_API_KEY=lsv2_pt_secret\n")
    monkeypatch.setattr("smithtop.cli.build_panels", lambda cfg: ([], object()))

    def ticks():
        for _ in range(40):
            time.sleep(0.01)
            yield "tick"
        yield "q"
    frames = []
    net = quiet_net(probe=lambda h, p: "timed out" if h == "192.0.2.2" else None)
    main(["config"], store=Store(tmp_path), interactive=True, console=Console(file=io.StringIO()),
         net=net, screen=menu.Screen(keys=ticks(), show=frames.append))
    first, last = text(frames[0]), text(frames[-1])
    assert "b" in first
    assert "can't reach it (opens its tunnel)" in last
    assert "key" not in last.split("Open the fleet")[0]           # no key info up top


def test_a_step_cancelled_with_ctrl_c_returns_to_the_menu(tmp_path, monkeypatch):
    two(tmp_path, monkeypatch)
    code, frames, out, _ = config(tmp_path, ["4", "enter", "q"], monkeypatch)  # Add…
    assert code == 0 and "canceled; nothing changed" in out and len(frames) >= 2


def test_with_no_connections_the_menu_offers_to_add_one(tmp_path, monkeypatch):
    _, frames, _, _ = config(tmp_path, ["q"], monkeypatch)
    first = text(frames[0])
    assert "no connections saved" in first and "❯ Add a connection" in first
    assert "fleet" not in first


def test_config_needs_a_terminal_and_commands_skip_the_menu(tmp_path, monkeypatch):
    two(tmp_path, monkeypatch)
    out = io.StringIO()
    scr, frames = screen(["q"])
    assert main(["config"], store=Store(tmp_path), interactive=False,
                console=Console(file=out), net=quiet_net()) == 2
    assert "in a terminal" in out.getvalue()
    main(["ls"], store=Store(tmp_path), interactive=True, console=Console(file=out, width=200),
         net=quiet_net(), screen=scr)
    assert frames == [] and "context" in out.getvalue()


def test_the_fleet_view_opens_from_config_and_comes_back(tmp_path, monkeypatch):
    two(tmp_path, monkeypatch)
    calls = []

    def fake_fleet(names, build, hidden, save, **kw):
        calls.append((names, kw["back"]))
        return "back"
    monkeypatch.setattr("smithtop.fleet.run_fleet", fake_fleet)
    code, _, _, _ = config(tmp_path, ["3", "enter", "q"], monkeypatch)
    assert code == 0 and calls == [(["a", "b"], True)]


def test_the_menu_keys():
    assert [menu.key_name(k) for k in ("\x1b[A", "j", "\r", " ", "\x1b", "\x1b[C", "3", "z")] \
        == ["up", "down", "enter", "space", "esc", "right", "3", ""]


def test_several_keys_in_one_read_are_each_a_key():
    assert menu.key_names("\x1b[B\x1b[Cjq\x1b[3~ ") == ["down", "right", "down", "q", "space"]
    assert menu.key_names("\x1b") == ["esc"]


def test_the_folder_item_opens_a_shell_there_and_rereads_the_files(tmp_path, monkeypatch):
    two(tmp_path, monkeypatch)
    went = []

    def shell(path):
        went.append(path)
        conn_env(path, "c", "CONTEXT=c\n")  # a hand edit
    monkeypatch.setattr("smithtop.cli._shell", shell)
    _, frames, _, _ = config(tmp_path, ["5", "enter", "q"], monkeypatch)
    assert went == [tmp_path]
    assert "● c" in text(frames[-1]) and "3 connections" in text(frames[-1])


def test_the_menu_marks_the_connection_for_the_current_context(tmp_path, monkeypatch):
    from argparse import Namespace

    from smithtop.cli import ConfigMenu
    two(tmp_path, monkeypatch)
    scr, _ = screen([])
    cm = ConfigMenu(Namespace(kubeconfig="", context=""), Store(tmp_path),
                    Console(file=io.StringIO()), quiet_net(), input, menu.numbered_pick(
                        input, print), input, scr)
    cm.status.found = {"a": (theme.OK, ""), "b": (theme.OK, "")}
    items = cm._items(["a", "b"], "b")
    assert [i.hint for i in items[:2]] == ["", "the current context"]
