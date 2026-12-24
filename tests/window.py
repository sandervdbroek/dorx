"""Use the window of DORX as a person would: click, type and look at what it shows.

usage: python window.py FOLDER_WITH_DORX FOLDER_FOR_THE_SCREENSHOTS

Like end_to_end.py, with an Ubuntu in WSL as the server (see server.sh).
"""
import ctypes
import ctypes.wintypes
import http.server
import os
import pathlib
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import traceback

import win32con
import win32console
import win32file
import win32gui
from PIL import ImageGrab
from pywinauto import Desktop, mouse
from pywinauto.keyboard import send_keys
from pywinauto.uia_defines import IUIA

TESTS = pathlib.Path(__file__).resolve().parent
DORX = pathlib.Path(sys.argv[1]).resolve()
SHOTS = pathlib.Path(sys.argv[2]).resolve()
SHOTS.mkdir(parents=True, exist_ok=True)
DISTRO = "Ubuntu-24.04"
POOL = rf"\\wsl.localhost\{DISTRO}\pool\jdoe\my jobs"
SETTINGS = rf"""[email]
to = me@example.com
smtp_host = 127.0.0.1
smtp_port = 25
smtp_security = none

[defaults]
user = jdoe
threads = 1

[bigserver]
host = 127.0.0.1
port = 2222
linux_dir = /pool/jdoe/my jobs
windows_dir = {POOL}

[offline]
host = 127.0.0.1
port = 2
linux_dir = /pool/jdoe
"""


def run(*command, **options):
    """Run a program without a console window, which would come in front of DORX. Returns its output."""
    if "input" not in options:
        options["stdin"] = subprocess.DEVNULL  # the one of this program is gone after reading a console
    result = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            creationflags=subprocess.CREATE_NO_WINDOW, **options)
    text = result.stdout.decode("utf-8", "replace")
    if result.returncode:
        raise RuntimeError(f"this failed: {command} {options}\n{text}")
    return text


def server(command, user="root"):
    return run("wsl.exe", "-d", DISTRO, "-u", user, "-e", "bash", "-s", input=command.encode())


def check(what, ok):
    print(f"{'ok ' if ok else 'BAD'} {what}", flush=True)
    if not ok:
        check.failed = True


check.failed = False


def wait(what, condition, limit=60):
    """Wait until the condition is true, and return what it gives."""
    end = time.time() + limit
    while True:
        try:
            found = condition()
        except Exception:  # the window can change while we look at it
            found = None
        if found:
            return found
        if time.time() > end:
            raise RuntimeError(f"this did not happen in {limit} s: {what}")
        time.sleep(0.3)


def photograph(name, handle=None):
    """The whole screen, or the visible frame of a window, without its shadow."""
    time.sleep(0.6)
    frame = None
    if handle:
        rect = ctypes.wintypes.RECT()
        ctypes.windll.dwmapi.DwmGetWindowAttribute(ctypes.wintypes.HWND(handle), 9, ctypes.byref(rect), ctypes.sizeof(rect))
        frame = (rect.left, rect.top, rect.right, rect.bottom)
    ImageGrab.grab(frame).save(SHOTS / f"{name}.png")


def windows(kind, title):
    """The windows of this kind of which the title matches, the front one first."""
    found = []

    def look(handle, _):
        if (win32gui.IsWindowVisible(handle) and re.match(kind, win32gui.GetClassName(handle))
                and re.search(title, win32gui.GetWindowText(handle))):
            found.append(handle)

    win32gui.EnumWindows(look, None)
    return found


class Window:
    """The window of DORX, as the parts that you see."""

    def __init__(self, *arguments, program=DORX / "dorx-window.bat", version=None):
        version = version or (program.parent / "version.txt").read_text().strip()
        title = f"^DORX {re.escape(version)}$"
        # Like a double-click, or like dropping something on the file.
        os.startfile(program, arguments=subprocess.list2cmdline(arguments), cwd=program.parent)
        self.handle = wait(f"a window {title}", lambda: windows(r"HwndWrapper", title), 90)[0]
        self.window = Desktop(backend="uia").window(handle=self.handle)
        wait("the window is in front", lambda: win32gui.GetForegroundWindow() == self.handle, 20)

    def part(self, name):
        return self.window.child_window(auto_id=name)

    def sees(self, name):
        part = self.part(name)
        return part.exists() and part.wrapper_object().is_visible()

    def text(self, name):
        """What a part shows, or '' if you do not see it."""
        if not self.sees(name):
            return ""
        part = self.part(name).wrapper_object()
        if name in ("Log", "JobLog"):
            return part.iface_text.DocumentRange.GetText(-1).replace("\r", "\n")
        if part.element_info.control_type == "Edit":
            return part.iface_value.CurrentValue
        if part.element_info.control_type == "ComboBox":
            return part.selected_text()
        return part.window_text()

    def click(self, name):
        wait(f"you can click {name}", lambda: self.part(name).is_enabled())
        self.part(name).wrapper_object().click_input()

    def choose(self, name, item):
        """Click an item of a list that drops down."""
        self.click(name)
        time.sleep(0.5)
        self.part(name).child_window(title=item, control_type="ListItem").wrapper_object().click_input()
        wait(f"{name} is {item}", lambda: self.text(name) == item)

    def box(self, title):
        return self.window.child_window(title=title, control_type="CheckBox").wrapper_object()

    def ticked(self):
        """The check boxes in the list of decks, and which of them are on."""
        return {box.element_info.name: box.get_toggle_state()
                for box in self.window.wrapper_object().descendants(control_type="CheckBox") if ".inp" in box.element_info.name}

    def dialogs(self, title):
        return [handle for handle in windows("HwndWrapper", f"^{title}$") if win32gui.GetWindow(handle, win32con.GW_OWNER) == self.handle]

    def dialog(self, title="DORX", limit=60):
        """The dialog that asks something."""
        return Desktop(backend="uia").window(handle=wait(f"a dialog {title}", lambda: self.dialogs(title), limit)[0])

    def answer(self, text, button, shot=None, limit=60, details=""):
        """Wait for a question with this text and click a button. Returns the text that it is about."""
        dialog = self.dialog(limit=limit)
        handle = dialog.wrapper_object().handle
        shown = dialog.child_window(auto_id="Text").window_text()
        said = dialog.child_window(auto_id="Said")
        said = said.wrapper_object().iface_value.CurrentValue if said.exists() else ""
        print(f"    {shown} [{button}]")
        if shot:
            photograph(shot)
        check(f"it asks: {text}", text in shown and details in said)
        dialog.child_window(title=button, control_type="Button").wrapper_object().click_input()
        wait("the dialog closes", lambda: not win32gui.IsWindow(handle))
        return said

    def rows(self):
        """The list of jobs: a list with the columns of each."""
        return [[cell.window_text() for cell in row.descendants(control_type="Text")]
                for row in self.part("Jobs").descendants(control_type="DataItem")]

    def choose_job(self, number):
        self.part("Jobs").descendants(control_type="DataItem")[number].click_input()

    def shot(self, name):
        photograph(name, self.handle)

    def close(self):
        win32gui.PostMessage(self.handle, win32con.WM_CLOSE, 0, 0)
        wait("the window closes", lambda: not win32gui.IsWindow(self.handle))


class Console:
    """The black window in which ssh asks something."""

    def __init__(self):
        self.window = wait("a black window", lambda: windows("ConsoleWindowClass", "^DORX: log in"))[0]

    def text(self):
        try:
            win32console.FreeConsole()
        except win32console.error:
            pass
        # There can be other ssh programs, which have no window.
        for process in re.findall(r'"ssh.exe","(\d+)"', run("tasklist", "/fo", "csv")):
            try:
                win32console.AttachConsole(int(process))
            except win32console.error:
                continue
            if win32console.GetConsoleWindow() == self.window:
                break
            win32console.FreeConsole()
        else:
            return ""
        try:
            screen = win32console.PyConsoleScreenBufferType(win32file.CreateFile(
                "CONOUT$", win32con.GENERIC_READ | win32con.GENERIC_WRITE,
                win32con.FILE_SHARE_READ | win32con.FILE_SHARE_WRITE, None, win32con.OPEN_EXISTING, 0, None))
            info = screen.GetConsoleScreenBufferInfo()
            size = info["Size"].X * (info["CursorPosition"].Y + 1)
            return screen.ReadConsoleOutputCharacter(size, win32console.PyCOORDType(0, 0))
        finally:
            win32console.FreeConsole()

    def answer(self, question, text, shot=None):
        wait(f"ssh asks {question}", lambda: question in self.text())
        # The keys go to the window that is in front, as with a person.
        check(f"the black window with {question} is in front", win32gui.GetForegroundWindow() == self.window)
        if shot:
            photograph(shot)
        send_keys(text + "{ENTER}")


def explorer_shows(name):
    """Wait for a window of File Explorer with this folder, and close it."""
    found = wait(f"File Explorer shows {name}", lambda: windows("CabinetWClass", re.escape(name)), 30)
    for handle in found:
        win32gui.PostMessage(handle, win32con.WM_CLOSE, 0, 0)
    # It can be in front of DORX, and would then get the next click.
    wait("File Explorer closes", lambda: not any(win32gui.IsWindow(handle) for handle in found))
    return True


def wait_for_mail(subject, limit=180, count=1):
    def arrived():
        mail = server("cat /tmp/mail.txt 2>/dev/null || true")
        return mail if len(re.findall(f"^Subject: .*{subject}", mail, re.M)) >= count else None
    try:
        return wait(f"{count} mails about {subject}", arrived, limit)
    except RuntimeError:
        print(server("cat /tmp/mail.txt; docker ps --all; find /pool/jdoe -name '*.log' -exec tail -n 8 {} +; true"))
        raise


def test_update():
    """An old DORX installs the new release and opens its window again."""
    version = "v9.10"
    folder = pathlib.Path(tempfile.mkdtemp())
    new = folder / "dorx"
    shutil.copytree(DORX, new)
    (new / "version.txt").write_text(version + "\n")
    shutil.make_archive(str(folder / "dorx"), "zip", folder, "dorx")

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path == "/dorx/releases/latest":
                self.send_response(302)
                self.send_header("Location", f"http://127.0.0.1:8000/dorx/releases/tag/{version}")
                self.end_headers()
            elif self.path == f"/dorx/releases/download/{version}/dorx.zip":
                self.send_response(200)
                self.end_headers()
                self.wfile.write((folder / "dorx.zip").read_bytes())
            else:
                self.send_error(404)

        def log_message(self, *_):
            pass

    web = http.server.ThreadingHTTPServer(("127.0.0.1", 8000), Handler)
    threading.Thread(target=web.serve_forever, daemon=True).start()
    old = folder / "my dorx"
    shutil.copytree(DORX, old)
    (old / "version.txt").write_text("v9.9\n")
    script = old / "dorx.ps1"
    script.write_bytes(script.read_bytes().replace(b"https://github.com/sandervdbroek", b"http://127.0.0.1:8000"))
    (old / "servers.ini").write_text("[one]\nhost = my-own-server\nlinux_dir = nothing\n")
    window = Window(str(TESTS / "My study"), program=old / "dorx-window.bat", version=version)
    text = wait("the new window has read the settings", lambda: window.sees("Retry") and window.text("ProblemText"))
    check("it updates itself, and explains a mistake in the settings",
          (old / "version.txt").read_text().strip() == version and "linux_dir in [one] must start with" in text)
    window.shot("update")
    window.close()
    web.shutdown()


def test_login(password):
    """A new server: first change your mind, then answer yes and give the password."""
    window = Window()
    text = wait("the window explains what is wrong", lambda: window.sees("Retry") and window.text("ProblemText"))
    check("missing settings are explained", "Copy servers.ini.example" in text)
    window.shot("no-settings")
    (DORX / "servers.ini").write_text(SETTINGS)
    window.click("Retry")
    text = wait("DORX offers to log in", lambda: window.part("LoginButton").is_enabled() and window.text("LoginText"))
    check("it says that this server is new", "the first time that you connect to bigserver" in text)
    check("you cannot start yet", not window.part("Start").is_enabled())
    window.shot("new-server")

    window.click("LoginButton")
    console = Console()
    wait("ssh asks something", lambda: "(yes/no" in console.text())
    win32gui.PostMessage(console.window, win32con.WM_CLOSE, 0, 0)
    text = wait("DORX notices", lambda: "Could not connect" in window.text("LoginText") and window.text("LoginText"))
    check("closing the black window does not close DORX", "leave the black window open?" in text)
    window.shot("login-closed")

    window.click("LoginButton")
    console = Console()
    console.answer("(yes/no/[fingerprint])?", "yes", "login-1-new-server")
    console.answer("password:", "wrong")
    console.answer("please try again", password, "login-2-password")
    text = wait("DORX shows the server", lambda: "CPUs" in window.text("ServerText") and window.text("ServerText"))
    print(text)
    check("it shows how busy the server is", re.match(r"4 CPUs, about \d free +Memory: \d+ GB free of \d+ GB +Disk: \S+ free +No jobs running", text))
    check("the black window is gone, and the connection is not", not win32gui.IsWindowVisible(console.window)
          and win32gui.IsWindow(console.window) and not window.text("LoginText"))
    return window


def test_submit(window, study):
    """Four decks, two at the same time, with another solver and a 3D view."""
    window.click("Folder")
    send_keys("^a" + re.sub("[+^%~(){}]", r"{\g<0>}", str(study)) + "{ENTER}", with_spaces=True)
    decks = wait("the decks", lambda: len(window.ticked()) == 8 and window.ticked())
    print(decks)
    check("it chooses all decks, and converts those from Abaqus", all(decks[name] for name in decks if name.endswith(".inp"))
          and any(state for name, state in decks.items() if name.startswith("Convert")))
    left_out = window.text("LeftOut")
    print(left_out)
    check("it says which files are left out and why", left_out.count("Left out: ") == 4 and "has no *STEP" in left_out)
    check("the button says how many jobs start", window.text("Start") == "Start 4 jobs")
    window.shot("submit-1-decks")

    # One deck off and on again.
    name = next(iter(decks))
    window.box(name).click_input()
    wait("three decks", lambda: window.text("Start") == "Start 3 jobs")
    window.box(name).click_input()
    wait("four decks", lambda: window.text("Start") == "Start 4 jobs")

    # Too many CPUs, and then what fits.
    window.choose("Parallel", "4")
    window.click("Threads")
    send_keys("^a2")
    text = wait("a warning", lambda: window.text("Warning"))
    check("it warns about too many CPUs", "This takes 8 CPUs, more than the free ones" in text)
    window.shot("submit-2-warning")
    window.click("Start")
    window.answer("Start anyway?", "Cancel", "submit-3-anyway")
    window.click("Threads")
    send_keys("^a")
    send_keys("x")
    wait("the threads are wrong", lambda: "must be a number" in window.text("Activity"))
    check("you cannot start with a mistake", not window.part("Start").is_enabled())
    send_keys("^a1")
    window.choose("Parallel", "2")
    window.choose("Solver", "SPOOLES")

    window.box("a 3D view for your browser").click_input()
    dialog = window.dialog("3D view")
    photograph("submit-4-viewer")
    dialog.child_window(title_re="Non-commercial work of a school", control_type="RadioButton").wrapper_object().click_input()
    dialog.child_window(title="Accept", control_type="Button").wrapper_object().click_input()
    wait("the 3D view is on", lambda: window.box("a 3D view for your browser").get_toggle_state() == 1)
    check("it says that the 3D view is only for non-commercial work", "non-commercial" in window.text("ViewText"))
    check("the answer is kept", "use = 3" in (DORX / "ccxview.txt").read_text())
    window.shot("submit-5-ready")

    window.click("Start")
    if window.sees("Warning"):
        window.answer("Start anyway?", "Start")
    window.answer("Download it (about 70 MB)?", "Yes", "submit-6-image", details="The Docker image is not on the server")
    said = window.answer("Run these decks anyway", "Run anyway", "submit-7-warnings", limit=300, details="gave warnings")
    check("the question shows the warnings", "Warnings (" in said or "Reduced physics" in said)
    wait("the jobs have started", lambda: window.text("Activity").startswith("Started."), 120)
    window.shot("submit-8-started")
    log = window.text("Log")
    print(log)
    check("the progress shows what happened", "Started 4 jobs, at most 2 at the same time on bigserver" in log
          and "see the tab Jobs" in log and "ccxview.html  100%" in log and "Run anyway" in log)
    window.click("Results")
    check("File Explorer shows the results", explorer_shows("My_study_"))

    wait_for_mail(" finished, ", count=4)
    folder = next(pathlib.Path(POOL).glob("My_study_*"))
    check("each deck has results in its own folder", len({file.parent for file in folder.glob("*/*.frd")}) == 4)
    check("it used the chosen solver", "spooles" in server("cat /pool/jdoe/my*/My_study_*/*/*.ccx.log").lower())
    check("each job has a page with its results", len(list(folder.glob("*/*.html"))) == 4)
    window.close()


def test_jobs(study, deck):
    """With a key, and with the keyboard: three jobs that take long, without a deck that gives warnings.
    Stop one, and then the others."""
    ssh = pathlib.Path.home() / ".ssh"
    run("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(ssh / "id_ed25519"))
    key = (ssh / "id_ed25519.pub").read_text().strip()
    server(f"umask 077; mkdir -p ~/.ssh; echo '{key}' >> ~/.ssh/authorized_keys", "jdoe")
    long = study.parent / "long"
    long.mkdir()
    text = deck.replace("nlgeom=NO", "nlgeom=YES, inc=10000000").replace("*Static\n1., 1., 1e-05, 1.", "*Static, direct\n1e-06, 1.")
    for name in "long1", "long2", "long3":
        (long / f"{name}.inp").write_text(text)
    # CalculiX has no Riks step, only an approximation of it.
    (long / "riks.inp").write_text(deck.replace("nlgeom=NO", "nlgeom=YES").replace("*Static", "*Static, riks"))

    window = Window(str(long / "long1.inp"))
    wait("DORX is ready", lambda: window.part("Start").is_enabled())
    check("with a key it asks nothing", not windows("ConsoleWindowClass", "^DORX: log in") and not window.text("LoginText"))
    check("the deck that you drop is chosen", window.text("Start") == "Start 1 job" and len(window.ticked()) == 8)
    check("it suggests what you chose before", window.text("Solver") == "SPOOLES"
          and window.box("a 3D view for your browser").get_toggle_state() == 1)

    send_keys("%l")  # all decks
    wait("four decks", lambda: window.text("Start") == "Start 4 jobs")
    check("also the jobs at the same time", window.text("Parallel") == "2" or window.text("Warning"))
    window.choose("Parallel", "2")
    window.box("a 3D view for your browser").click_input()
    window.part("OneEmail").wrapper_object().click_input()
    send_keys("%e^aothers@example.com%a")
    if window.sees("Warning"):
        window.answer("Start anyway?", "Start")
    window.answer("Run these decks anyway", "Leave out", limit=300, details="The conversion of riks gave warnings")
    wait("the jobs have started", lambda: window.text("Activity").startswith("Started."), 120)
    started = window.text("Log")

    send_keys("%j")
    names = [row[0] for row in wait("the jobs", lambda: len(window.rows()) >= 3 and window.rows())]
    print(names)
    check("the deck with warnings is left out, and the others start", "Started 3 jobs, at most 2" in started
          and names == ["long1_ccx", "long2_ccx", "long3_ccx"])
    # A job of a colleague.
    server("""mkdir -p /pool/other; docker run --detach --rm --name other --label ccx-submit --user 1234 \
              --volume /pool/other:/work --entrypoint sh ccx-mumps -c 'sleep 900' engine""")
    rows = wait("four jobs, two of them with an increment", lambda: len(window.rows()) == 4 and window.rows()
                if sum("increment " in " ".join(row) for row in window.rows()) >= 2 else None, 120)
    for row in rows:
        print(row)
    check("it shows the state, the time, the increment and the folder", [row[:2] for row in rows[:3]] == [
          ["long1_ccx", "running"], ["long2_ccx", "running"], ["long3_ccx", "waiting"]]
          and re.fullmatch(r"\d+ (s|min)", rows[0][2]) and re.match(r"step 1, increment \d+, time ", rows[0][3])
          and re.fullmatch(r"long_[\d-]+\\long1", rows[0][4]) and rows[0][5] == "you")
    check("the line about the server counts the same jobs", window.text("ServerText").endswith("3 jobs running"))
    window.shot("jobs-1-list")
    window.choose_job(3)
    text = wait("a text about this job", lambda: window.text("JobText"))
    check("you cannot stop the job of someone else", rows[3][0] == "engine" and rows[3][5] == "someone else"
          and "someone else" in text and not window.part("StopJob").is_enabled() and not window.sees("StopAll"))
    window.shot("jobs-2-other")
    server("docker rm --force other")

    window.choose_job(0)
    log = wait("the log", lambda: window.text("JobLog"))
    check("it shows the end of the log", len(log.splitlines()) > 5)
    window.shot("jobs-3-log")
    button = window.part("StopJob").wrapper_object()
    button.set_focus()
    wait("the keyboard is on the button", button.has_keyboard_focus)
    before = window.text("JobsText")
    # Not with the button, because that would get the keyboard.
    wait("the jobs are refreshed by themselves", lambda: window.text("JobsText") not in ("", before))
    print("the keyboard is on", IUIA().iuia.GetFocusedElement().CurrentAutomationId)
    check("a refresh leaves the keyboard on the same button", button.has_keyboard_focus())
    window.click("JobFolder")
    check("File Explorer shows the folder of the job", explorer_shows("long1"))
    window.click("StopJob")
    window.answer("Stop long1_ccx? The next job", "Cancel")
    check("cancel stops nothing", window.rows()[0][1] == "running")
    window.click("StopJob")
    window.answer("Stop long1_ccx? The next job", "Stop", "jobs-4-stop")
    rows = wait("the first has stopped and the third runs", lambda: window.rows()
                if [row[1] for row in window.rows()[:3]] == ["stopped", "running", "running"] else None, 90)
    print(rows)
    window.shot("jobs-5-stopped")
    window.choose_job(1)
    window.click("StopAll")
    window.answer("Stop all 2 jobs of this submission?", "Stop", "jobs-6-stop-all", details="long3_ccx, running")
    wait("no jobs", lambda: "No CalculiX jobs are running on bigserver" in window.text("JobsText"), 120)
    check("no jobs in the line about the server either", window.text("ServerText").endswith("No jobs running"))
    window.shot("jobs-7-none")
    ends = server("cd /pool/jdoe/my*/long_*/; grep -ho 'ccx-job: .* after .*' long?/*.ccx.log; true")
    print(ends)
    check("the jobs have stopped on the server", len(re.findall("STOPPED after", ends)) == 3 and "finished" not in ends
          and not server("docker ps --quiet").strip())
    mail = wait_for_mail("0 of 3 jobs finished")
    check("there is one email, to the address that was typed", "\nTo: others@example.com" in mail
          and not re.search("^Subject: .*long[123]_ccx", mail, re.M))
    return window


def test_approximate(window):
    """The deck that was left out, now with an approximation, and with files for ParaView."""
    send_keys("%s")
    wait("the decks", lambda: window.sees("All"))
    send_keys("%l")  # no decks
    wait("no decks", lambda: window.text("Start") == "Start")
    window.box("riks.inp").click_input()
    wait("one deck", lambda: window.text("Start") == "Start 1 job")
    window.box("files for ParaView").click_input()
    window.click("Start")
    window.answer("Run these decks anyway", "Approximate", limit=300, details="The conversion of riks gave warnings")
    check("there is no button for the results of the submission before", not window.sees("Results"))
    window.answer("Run it like this?", "Yes", "approximate", limit=300, details="[APPROX] *STATIC, RIKS")
    wait("the job has started", lambda: window.text("Activity").startswith("Started."), 120)
    check("now there is one for the new results", window.sees("Results"))
    wait_for_mail("riks_ccx finished")
    folder = next(pathlib.Path(POOL).glob("riks_*"))
    print(*sorted(file.name for file in folder.iterdir()))
    check("the job with an approximation has results", (folder / "riks_ccx.frd").stat().st_size > 0)
    check("the results are converted for ParaView", (folder / "riks_ccx.pvd").exists()
          and (folder / "riks_ccx_paraview" / "0001.vtu").exists())
    return window


def test_other_server(window):
    """A server that does not answer, and a connection that breaks."""
    window.choose("Server", "offline")
    text = wait("a message", lambda: window.text("LoginText"))
    print(text)
    check("a failed connection is explained", "Could not connect to jdoe@127.0.0.1" in text and "refused" in text)
    send_keys("%s")
    window.shot("offline")
    window.choose("Server", "bigserver")
    wait("DORX is connected again", lambda: "CPUs" in window.text("ServerText"))
    server("pkill -f 'sshd.*jdoe' || true")
    send_keys("%j")
    wait("DORX connects again by itself", lambda: "No CalculiX jobs" in window.text("JobsText") and not window.text("LoginText"))
    check("it repairs a broken connection", True)
    send_keys("%s")
    return window


def test_drop(window, study):
    """Drag a deck from File Explorer to the window, and choose two others with Browse."""
    subprocess.Popen(["explorer.exe", str(study)])
    handle = wait("File Explorer", lambda: windows("CabinetWClass", study.name))[0]
    screen = ctypes.windll.user32.GetSystemMetrics(0)
    win32gui.SetWindowPos(handle, win32con.HWND_TOP, 0, 0, 760, 700, 0)
    win32gui.SetWindowPos(window.handle, win32con.HWND_TOP, screen - 1000, 0, 0, 0, win32con.SWP_NOSIZE)
    explorer = Desktop(backend="uia").window(handle=handle)
    item = wait("the deck in File Explorer", lambda: explorer.child_window(title_re="^plate(.inp)?$", control_type="ListItem").wrapper_object())
    middle = item.rectangle().mid_point()
    start = (item.rectangle().left + 40, middle.y)
    above = window.part("All").wrapper_object().rectangle()
    end = (above.left + 60, above.bottom + 40)
    mouse.press(coords=start)
    for step in range(1, 21):
        mouse.move(coords=tuple(int(a + (b - a) * step / 20) for a, b in zip(start, end)))
        time.sleep(0.05)
    mouse.release(coords=end)
    win32gui.PostMessage(handle, win32con.WM_CLOSE, 0, 0)
    wait("the decks of that folder", lambda: len(window.ticked()) == 8)
    def chosen():
        return [name for name, state in window.ticked().items() if state and not name.startswith("Convert")]
    check("a deck that you drop is chosen", chosen() == ["plate.inp"])
    window.click("Browse")
    wait("the window to choose decks", lambda: windows("#32770", "Choose one or more decks"))
    time.sleep(2)
    photograph("browse")
    send_keys('"beam.inp" "plate 2.inp"{ENTER}', with_spaces=True)
    wait("two decks", lambda: window.text("Start") == "Start 2 jobs")
    check("the decks from Browse are chosen", chosen() == ["beam.inp", "plate 2.inp"])
    window.close()


def test_scaling(study):
    """The window at 125 and 150 %, as on many laptops."""
    try:
        for step, percent in (1, 125), (2, 150):
            ctypes.windll.user32.SystemParametersInfoW(0x009F, step, None, 1)
            time.sleep(3)
            window = Window(str(study))
            wait("DORX is ready", lambda: window.part("Start").is_enabled())
            photograph(f"scaling-{percent}")
            send_keys("%j")
            time.sleep(2)
            photograph(f"scaling-{percent}-jobs")
            window.close()
    finally:
        ctypes.windll.user32.SystemParametersInfoW(0x009F, 0, None, 1)


def attempt(test, *arguments):
    """Run a part of the test. If it fails, the other parts can still say something."""
    print(f"--- {test.__name__}", flush=True)
    try:
        return test(*arguments)
    except Exception:
        traceback.print_exc()
        check(test.__name__, False)
        photograph(f"failure-{test.__name__}")
        for handle in windows("HwndWrapper", "DORX|3D view"):
            try:
                Desktop(backend="uia").window(handle=handle).print_control_identifiers(depth=9)
            except Exception as error:
                print(error)
        # Start with a clean screen again.
        run("powershell.exe", "-NoProfile", "-Command", "Get-CimInstance Win32_Process | "
            "Where-Object { $_.ProcessId -ne $PID -and ($_.CommandLine -like '*dorx-window.ps1*' -or $_.Name -eq 'ssh.exe') } | "
            "ForEach-Object { Stop-Process -Force -Id $_.ProcessId -ErrorAction SilentlyContinue }; exit 0")
        return None


if __name__ == "__main__":
    for handle in windows("", "Welcome to Windows Subsystem for Linux"):
        win32gui.PostMessage(handle, win32con.WM_CLOSE, 0, 0)
    keep = None
    try:
        attempt(test_update)
        password = secrets.token_hex(8)
        tests = run("wsl.exe", "-d", DISTRO, "--", "wslpath", TESTS.as_posix()).strip()
        print(server(f"bash '{tests}/server.sh' {password}"))
        # WSL stops when nothing from Windows runs in it.
        keep = subprocess.Popen(["wsl.exe", "-d", DISTRO, "--", "sleep", "infinity"], stdin=subprocess.DEVNULL,
                                creationflags=subprocess.CREATE_NO_WINDOW)
        work = pathlib.Path(tempfile.mkdtemp()).resolve()
        study = work / "My study"
        shutil.copytree(TESTS / "My study", study)
        window = attempt(test_login, password)
        if window:
            attempt(test_submit, window, study)
        window = attempt(test_jobs, study, (study / "beam.inp").read_text())
        if window:
            window = attempt(test_approximate, window)
        window = attempt(test_other_server, window or Window())
        window = attempt(test_drop, window or Window(), study)
        attempt(test_scaling, study)
        for _ in range(10):
            left = [line for line in run("powershell.exe", "-NoProfile", "-Command", "(Get-CimInstance Win32_Process).CommandLine").splitlines()
                    if "dorx-window.ps1" in line or "ConnectTimeout" in line]
            if not left:
                break
            time.sleep(2)
        print(*left, sep="\n")
        check("no program is left behind", not left)
    except Exception:
        traceback.print_exc()
        check.failed = True
        photograph("failure")
    finally:
        if keep:
            keep.terminate()
        for name in "servers.ini", "ccxview.html", "ccxview.txt", "last.xml":
            (DORX / name).unlink(missing_ok=True)
    sys.stdout.flush()
    sys.exit(1 if check.failed else 0)
