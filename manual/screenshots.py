"""Take the screenshots of the manual, on a Windows machine of GitHub.

usage: python screenshots.py FOLDER_WITH_DORX FOLDER_FOR_THE_SCREENSHOTS console|window

Starts DORX in a real console window, types the answers and photographs the windows. Or does the
same with dorx-window.bat, with the mouse.
The server is the Ubuntu in WSL of the tests. Its /pool is a shared folder of Windows, and drive X:.
"""
import ctypes
import ctypes.wintypes
import os
import pathlib
import shutil
import subprocess
import sys
import time
import winreg

import win32con
import win32console
import win32file
import win32gui
from PIL import ImageGrab

HERE = pathlib.Path(__file__).resolve().parent
DORX = pathlib.Path(sys.argv[1]).resolve()
OUT = pathlib.Path(sys.argv[2]).resolve()
OUT.mkdir(parents=True, exist_ok=True)
PART = sys.argv[3]
DISTRO = "Ubuntu-24.04"
PASSWORD = "manual-only"
COLUMNS, ROWS = 102, 25
OVERVIEW = "or Q to quit"
# The numbers in the overview, with several servers.
THREADS, EMAIL = "3", "7"


def server(command):
    return subprocess.run(["wsl.exe", "-d", DISTRO, "-u", "root", "-e", "bash", "-s"], input=command.encode(),
                          stdout=subprocess.PIPE, check=True).stdout.decode()


def photograph(window, name):
    win32gui.SetWindowPos(window, win32con.HWND_TOPMOST, 10, 10, 0, 0, win32con.SWP_NOSIZE)
    time.sleep(0.5)
    # The visible frame, without the shadow around it.
    frame = ctypes.wintypes.RECT()
    ctypes.windll.dwmapi.DwmGetWindowAttribute(window, 9, ctypes.byref(frame), ctypes.sizeof(frame))
    image = ImageGrab.grab((frame.left, frame.top, frame.right, frame.bottom))
    image.save(OUT / f"{name}.png")
    print(name, image.size, flush=True)


def find_window(kind, title=""):
    found = []

    def look(window, _):
        if (win32gui.IsWindowVisible(window) and win32gui.GetClassName(window) == kind
                and title.lower() in win32gui.GetWindowText(window).lower()):
            found.append(window)

    for _ in range(60):
        win32gui.EnumWindows(look, None)
        if found:
            return found[0]
        time.sleep(0.5)
    raise SystemExit(f"no window {kind} {title}")


def explorer(folder, name, size=(1200, 580)):
    subprocess.Popen(["explorer.exe", str(folder)])
    window = find_window("CabinetWClass", pathlib.PureWindowsPath(folder).name)
    win32gui.SetWindowPos(window, win32con.HWND_TOPMOST, 10, 10, *size, 0)
    time.sleep(4)
    photograph(window, name)
    win32gui.PostMessage(window, win32con.WM_CLOSE, 0, 0)
    time.sleep(1)


class Console:
    """dorx.bat in a console window of its own."""

    def __init__(self, *arguments):
        self.process = subprocess.Popen(["cmd.exe", "/c", str(DORX / "dorx.bat"), *arguments],
                                        cwd=DORX, creationflags=subprocess.CREATE_NEW_CONSOLE)
        time.sleep(2)
        try:
            win32console.FreeConsole()
        except win32console.error:
            pass
        win32console.AttachConsole(self.process.pid)
        access = win32con.GENERIC_READ | win32con.GENERIC_WRITE
        share = win32con.FILE_SHARE_READ | win32con.FILE_SHARE_WRITE
        self.screen, self.keyboard = (
            win32console.PyConsoleScreenBufferType(
                win32file.CreateFile(device, access, share, None, win32con.OPEN_EXISTING, 0, None))
            for device in ("CONOUT$", "CONIN$"))
        self.window = win32console.GetConsoleWindow()
        self.position = 0

    def text(self):
        width = self.screen.GetConsoleScreenBufferInfo()["Size"].X
        bottom = self.screen.GetConsoleScreenBufferInfo()["CursorPosition"].Y + 1
        lines = [self.screen.ReadConsoleOutputCharacter(width, win32console.PyCOORDType(0, y)).rstrip()
                 for y in range(bottom)]
        return "\n".join(lines)

    def press(self, character):
        for down in (True, False):
            key = win32console.PyINPUT_RECORDType(win32console.KEY_EVENT)
            key.KeyDown = down
            key.RepeatCount = 1
            key.Char = character
            key.VirtualKeyCode = win32con.VK_RETURN if character == "\r" else 0
            self.keyboard.WriteConsoleInput([key])

    def answer(self, question, text, shot=None):
        """Wait for the question, type the answer, take a screenshot and press Enter."""
        for _ in range(900):
            found = self.text().find(question, self.position)
            if found >= 0:
                break
            if self.process.poll() is not None:
                raise SystemExit(f"DORX stopped before: {question}")
            time.sleep(0.2)
        else:
            raise SystemExit(f"{self.text()}\nDORX did not ask: {question}")
        self.position = found + len(question)
        time.sleep(0.5)
        for character in text:
            self.press(character)
        if shot:
            photograph(self.window, shot)
        self.press("\r")

    def finish(self, name):
        found = "Press any key to continue"
        for _ in range(900):
            if found in self.text()[self.position:]:
                break
            time.sleep(0.2)
        photograph(self.window, name)
        (OUT / f"{name}.txt").write_text(self.text(), encoding="utf-8")
        self.press(" ")
        self.process.wait(20)


def wait_until_idle():
    """The number of free CPUs on the screenshots should not depend on what ran before."""
    for _ in range(15):
        time.sleep(12)  # not more often: looking also makes the server busy
        if float(server("cut -d' ' -f1 /proc/loadavg")) < 0.3:
            break


def wait_for_mail(subject):
    for _ in range(60):
        if subject in server("cat /tmp/mail.txt 2>/dev/null || true"):
            return
        time.sleep(2)
    print(server("""docker ps --all; ps -ef | tail -n 25; journalctl --unit=mail --no-pager
                    find /pool/jdoe -type f -exec ls -l {} +
                    find /pool/jdoe -name '*.log' -exec tail -n 8 {} +; true"""))
    raise SystemExit(f"no mail about {subject}")


def release_image():
    """Imitate a release of ccxdocker with the scripts in this repository."""
    scripts = subprocess.run(["wsl.exe", "-d", DISTRO, "--", "wslpath", (HERE.parent / "ccxdocker/docker").as_posix()],
                             stdout=subprocess.PIPE, check=True).stdout.decode().strip()
    server(rf"""set -e; mkdir /image /web; cd /image; cp '{scripts}'/* .; sed -i 's/\r$//' *
        curl -fsSL https://github.com/sandervdbroek/ccxdocker/releases/latest/download/ccx-mumps-amd64.tar.gz | docker load -q
        printf 'FROM ccx-mumps:amd64\nUSER root\nCOPY * /usr/local/bin/\nRUN chmod 755 /usr/local/bin/*\nUSER 1000:1000\n' > Dockerfile
        docker build -q -t ccx-mumps:amd64 . ; docker save ccx-mumps:amd64 | gzip -1 > /web/image
        docker images -aq | sort -u | xargs docker rmi -f
        cat > /web.py <<'END'
import http.server
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.endswith("/latest"):
            self.send_response(302)
            self.send_header("Location", "http://127.0.0.1:8000/ccxdocker/releases/tag/v1.2")
            self.end_headers()
        else:
            self.send_response(200)
            self.end_headers()
            self.wfile.write(open("/web/image", "rb").read())
http.server.ThreadingHTTPServer(("", 8000), Handler).serve_forever()
END
        systemd-run --quiet --unit=web python3 /web.py""")


def show_files():
    """The DORX folder and the settings."""
    explorer(DORX, "folder")

    shutil.copy(DORX / "servers.ini.example", DORX / "servers.ini")
    notepad = subprocess.Popen(["notepad.exe", str(DORX / "servers.ini")])
    window = find_window("Notepad", "servers.ini")
    win32gui.SetWindowPos(window, win32con.HWND_TOPMOST, 10, 10, 1100, 960, 0)
    time.sleep(3)
    photograph(window, "settings")
    notepad.terminate()


def use_console():
    # The first job: the example, a new server and no image yet.
    wait_until_idle()
    dorx = Console(str(DORX / "example" / "cantilever.inp"))
    dorx.answer("Number [1]", "1", "first-1-start")
    dorx.answer("(yes/no/[fingerprint])?", "yes", "first-2-new-server")
    dorx.answer("password:", PASSWORD)
    dorx.answer("or N for no 3D view? [N]", "3")
    dorx.answer("Only for non-commercial work. [y/N]", "y", "first-3-viewer")
    dorx.answer(OVERVIEW, THREADS)
    dorx.answer("Threads (1-", "2")
    dorx.answer(OVERVIEW, "", "first-4-overview")
    dorx.answer("Download it (about 70 MB)? [Y/n]", "", "first-5-image")
    dorx.finish("first-6-started")
    wait_for_mail("cantilever finished")
    folder = next(pathlib.Path(r"X:\jdoe\calculix").glob("cantilever_*"))
    explorer(folder, "first-7-results")
    shutil.copytree(folder, OUT / "cantilever")

    # A folder with several decks, some of them from Abaqus.
    explorer(study, "several-1-decks")
    wait_until_idle()
    dorx = Console(str(study))
    dorx.answer("Decks to run, such as 2 or 1,3-5 [all]", "", "several-2-list")
    dorx.answer("Number [1]", "")
    dorx.answer("password:", PASSWORD)
    dorx.answer(OVERVIEW, EMAIL)
    dorx.answer("or N for none", "")
    dorx.answer("or one when all have ended (A)? [E]", "a")
    dorx.answer(OVERVIEW, THREADS)
    dorx.answer("Threads per job", "1")
    dorx.answer("How many at the same time", "2")
    dorx.answer(OVERVIEW, "", "several-3-overview")
    dorx.answer("approximate what CalculiX does not have (A)? [N]", "n", "several-4-warning")
    dorx.finish("several-5-started")
    wait_for_mail("3 of 3 jobs finished")
    folder = next(pathlib.Path(r"X:\jdoe\calculix").glob("My_study_*"))
    explorer(folder, "several-6-results")
    (OUT / "mail.txt").write_text(server("cat /tmp/mail.txt"), encoding="utf-8")

    # Three jobs that run for a long time, two at a time.
    wait_until_idle()
    dorx = Console(str(brackets))
    dorx.answer("Decks to run, such as 2 or 1,3-5 [all]", "")
    dorx.answer("Number [1]", "")
    dorx.answer("password:", PASSWORD)
    dorx.answer(OVERVIEW, "")
    dorx.finish("jobs-0-started")
    time.sleep(45)
    dorx = Console()
    dorx.answer("see and stop your jobs (J)? [S]", "j")
    dorx.answer("Number [1]", "")
    dorx.answer("password:", PASSWORD)
    dorx.answer("or Q to close", "1", "jobs-1-list")
    dorx.answer("or nothing (N)? [N]", "j", "jobs-2-stop")
    dorx.answer("or Q to close", "1")
    dorx.answer("submission of 2 jobs (S)", "s")
    dorx.answer("or Q to close", "q")
    dorx.finish("jobs-3-end")


def use_window():
    """The same with dorx-window.bat, with the classes of its test."""
    sys.path.insert(0, str(HERE.parent / "tests"))
    from window import Console as Login, Window, send_keys, wait

    def start():
        busy = window.sees("Warning")
        window.click("Start")
        if busy:
            window.answer("Start anyway?", "Start")

    wait_until_idle()
    window = Window(str(study), title="^DORX v1.0$")
    wait("DORX offers to log in", lambda: window.part("LoginButton").is_enabled() and window.text("LoginText"))
    wait("the decks", lambda: len(window.ticked()) == 8)
    window.shot("window-1-login")
    window.click("LoginButton")
    login = Login()
    login.answer("(yes/no/[fingerprint])?", "yes")
    wait("ssh asks for the password", lambda: "password:" in login.text())
    window.shot("window-2-password")
    login.answer("password:", PASSWORD)
    wait("DORX shows the server", lambda: "CPUs" in window.text("ServerText"))
    window.click("Threads")
    send_keys("^a1")
    window.choose("Parallel", "2")
    window.box("a 3D view for your browser").click_input()
    dialog = window.dialog("3D view")
    window.shot("window-3-viewer")
    dialog.child_window(title_re="Non-commercial work of a school", control_type="RadioButton").wrapper_object().click_input()
    dialog.child_window(title="Accept", control_type="Button").wrapper_object().click_input()
    wait("the 3D view is on", lambda: window.text("ViewText"))
    window.shot("window-4-ready")
    start()
    window.answer("Download it (about 70 MB)?", "Yes")
    window.dialog(limit=300)
    window.shot("window-5-warning")
    window.answer("Run these decks anyway", "Leave out")
    wait("the jobs have started", lambda: window.text("Activity").startswith("Started."), 120)
    window.shot("window-6-started")

    wait_until_idle()
    window.click("Folder")
    send_keys("^a" + str(brackets) + "{ENTER}", with_spaces=True)
    wait("the brackets", lambda: len(window.ticked()) == 6)
    window.choose("Parallel", "2")
    start()
    wait("the submission begins", lambda: not window.part("Start").is_enabled())
    wait("the jobs have started", lambda: window.text("Activity").startswith("Started."), 300)
    send_keys("%j")
    wait("the jobs run", lambda: sum("increment " in " ".join(row) for row in window.rows()) >= 2, 120)
    window.choose_job(0)
    wait("the log", lambda: window.text("JobLog"))
    time.sleep(20)
    window.shot("window-7-jobs")
    window.click("StopAll")
    window.dialog()
    window.shot("window-8-stop")
    window.answer("Stop all 3 jobs of this submission?", "Stop")
    wait("no jobs", lambda: "No CalculiX jobs are running" in window.text("JobsText"), 120)
    window.close()


if PART == "console":
    # Larger letters in the console, and the classic console window.
    with winreg.CreateKey(winreg.HKEY_CURRENT_USER, "Console") as key:
        winreg.SetValueEx(key, "FaceName", 0, winreg.REG_SZ, "Consolas")
        for name, value in {"FontFamily": 0x36, "FontWeight": 400, "FontSize": 24 << 16,
                            "WindowSize": ROWS << 16 | COLUMNS, "ScreenBufferSize": 2000 << 16 | COLUMNS,
                            "QuickEdit": 0}.items():
            winreg.SetValueEx(key, name, 0, winreg.REG_DWORD, value)
    with winreg.CreateKey(winreg.HKEY_CURRENT_USER, r"Console\%%Startup") as key:
        for name in "DelegationConsole", "DelegationTerminal":
            winreg.SetValueEx(key, name, 0, winreg.REG_SZ, "{B23D10C0-E52E-411E-9D5B-C09FDF709C7D}")
with winreg.CreateKey(winreg.HKEY_CURRENT_USER,
                      r"Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced") as key:
    winreg.SetValueEx(key, "HideFileExt", 0, winreg.REG_DWORD, 0)
with winreg.CreateKey(winreg.HKEY_CURRENT_USER, r"Software\Microsoft\Windows\CurrentVersion\Explorer"
                      r"\MountPoints2\##localhost#pool") as key:
    winreg.SetValueEx(key, "_LabelFromReg", 0, winreg.REG_SZ, "pool")

tests = subprocess.run(["wsl.exe", "-d", DISTRO, "--", "wslpath", (HERE.parent / "tests").as_posix()],
                       stdout=subprocess.PIPE, check=True).stdout.decode().strip()
# WSL stops when nothing from Windows runs in it, and forgets the mount.
keep = subprocess.Popen(["wsl.exe", "-d", DISTRO, "--", "sleep", "infinity"])
pathlib.Path(r"C:\pool").mkdir()
subprocess.run(["net", "share", r"pool=C:\pool", "/grant:everyone,full"], check=True)
subprocess.run(["net", "use", "X:", r"\\localhost\pool"], check=True)
server("mkdir /pool && mount -t drvfs 'C:\\pool' /pool -o metadata,uid=1000,gid=1000")
print(server(f"hostname bigserver; bash '{tests}/server.sh' {PASSWORD}"))
with open(r"C:\Windows\System32\drivers\etc\hosts", "a") as hosts:
    hosts.write("\n127.0.0.1 bigserver.example.com smallserver.example.com\n")

# The version that the manual is about.
(DORX / "version.txt").write_text("v1.0\n")
os.environ["DORX_UPDATED"] = "1"
script = DORX / "dorx.ps1"
script.write_bytes(script.read_bytes().replace(b"https://github.com/sandervdbroek", b"http://127.0.0.1:8000"))

study = DORX.parent / "My study"
shutil.copytree(HERE.parent / "tests" / "My study", study)
# Three jobs that run for a long time.
brackets = DORX.parent / "Brackets"
brackets.mkdir()
deck = (study / "beam.inp").read_text().replace("nlgeom=NO", "nlgeom=YES, inc=10000000").replace(
    "*Static\n1., 1., 1e-05, 1.", "*Static, direct\n1e-05, 1.")
for thickness in 2, 3, 4:
    (brackets / f"bracket_{thickness}mm.inp").write_text(deck)

try:
    if PART == "console":
        show_files()
    settings = (DORX / "servers.ini.example").read_text()
    (DORX / "servers.ini").write_text(settings.replace("smtp.example.com", "127.0.0.1"))
    release_image()
    if PART == "console":
        use_console()
    else:
        use_window()
finally:
    ImageGrab.grab().save(OUT / "last-screen.png")
    keep.terminate()
