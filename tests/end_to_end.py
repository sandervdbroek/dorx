"""Use DORX on Windows as a person would: start dorx.bat in a console and answer its questions.

usage: python end_to_end.py FOLDER_WITH_DORX

The server is an Ubuntu in WSL (see server.sh). It downloads the real image and runs the jobs.
"""
import http.server
import os
import pathlib
import quopri
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
import threading
import time

import pyte
import winpty

TESTS = pathlib.Path(__file__).resolve().parent
DORX = pathlib.Path(sys.argv[1]).resolve()
DISTRO = "Ubuntu-24.04"
POOL = rf"\\wsl.localhost\{DISTRO}\pool\jdoe\my jobs"
SETTINGS = rf"""[email]
to = me@example.com
smtp_host = 127.0.0.1
smtp_port = 25
smtp_security = none

[defaults]
user = jdoe
port = 2222
threads = 1
unload_image = yes

[wsl]
host = 127.0.0.1
linux_dir = /pool/jdoe/my jobs
windows_dir = {POOL}
"""


def server(command, user="root"):
    result = subprocess.run(["wsl.exe", "-d", DISTRO, "-u", user, "--", "bash", "-c", command],
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    text = result.stdout.decode("utf-8", "replace")
    if result.returncode:
        raise SystemExit(f"server command failed: {command}\n{text}")
    return text


def check(what, ok):
    print(f"{'ok ' if ok else 'BAD'} {what}", flush=True)
    if not ok:
        check.failed = True


check.failed = False


def dorx(arguments, steps, limit=240, program=DORX / "dorx.bat"):
    """Run dorx.bat and give each (question, answer). Returns what is on the screen.

    A question that starts with ? is not always asked."""
    # ConPTY draws a screen, so read the text from a terminal that understands it.
    screen = pyte.Screen(160, 150)
    stream = pyte.Stream(screen)
    # Quotes around several arguments of cmd /c get lost, and so does the exit code of a .bat
    # that ends with exit /b, so use a file for the command.
    start = pathlib.Path(tempfile.gettempdir()) / "start.cmd"
    start.write_text("@call " + " ".join(f'"{part}"' for part in (program, *arguments))
                     + "\n@exit %errorlevel%\n")
    process = winpty.PtyProcess.spawn(["cmd.exe", "/c", str(start)], dimensions=(150, 160))

    def read():
        try:
            while True:
                stream.feed(process.read(4096))
        except EOFError:
            pass

    threading.Thread(target=read, daemon=True).start()

    def text():
        return "\n".join(line.rstrip() for line in screen.display).rstrip()

    position = 0
    steps = [*steps, ("Press any key to continue", " ")]
    for number, (question, answer) in enumerate(steps):
        end = time.time() + limit
        if question.startswith("?"):
            question = question[1:]
            following = steps[number + 1][0]
            while (text().find(question, position) < 0 and text().find(following, position) < 0
                   and time.time() < end and process.isalive()):
                time.sleep(0.2)
            if text().find(question, position) < 0:
                continue
        while text().find(question, position) < 0:
            if time.time() > end or not process.isalive():
                print(text())
                raise SystemExit(f"DORX did not ask: {question}")
            time.sleep(0.2)
        position = text().find(question, position) + len(question)
        time.sleep(0.3)
        process.write(answer if question.startswith("Press any") else answer + "\r")
    process.wait()
    return text(), process.exitstatus


def wait_for_mail(subject, limit=120):
    end = time.time() + limit
    while time.time() < end:
        mail = server("cat /tmp/mail.txt 2>/dev/null || true")
        if re.search(f"^Subject: .*{subject}", mail, re.M):
            return mail
        time.sleep(2)
    print(f"no mail about {subject}:\n{mail}")
    print(server("""docker ps --all; ps -ef | tail -n 25; journalctl --unit=mail --no-pager
                    find /pool/jdoe -name '*.log' -exec tail -n 8 {} +; true"""))
    raise SystemExit(1)


def release(version, folder):
    """Imitate GitHub's releases of dorx and ccxdocker, with this DORX as the given version."""
    new = folder / "dorx"
    shutil.copytree(DORX, new, ignore=shutil.ignore_patterns("servers.ini"))
    (new / "version.txt").write_text(version + "\n")
    with open(new / "dorx.ps1", "a") as script:
        script.write("# the new version\n")
    (new / "added").mkdir()
    (new / "added" / "file.txt").write_text("new")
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


def test_update():
    """An old DORX, in a folder with a space, with settings and the manual open."""
    folder = pathlib.Path(tempfile.mkdtemp())
    release("v9.10", folder)
    old = folder / "my dorx"
    shutil.copytree(DORX, old)
    (old / "version.txt").write_text("v9.9\n")
    script = old / "dorx.ps1"
    script.write_bytes(script.read_bytes().replace(b"https://github.com/sandervdbroek", b"http://127.0.0.1:8000"))
    settings = "[one]\nhost = my-own-server\nlinux_dir = nothing\n"
    (old / "servers.ini").write_text(settings)
    screen, code = dorx([str(TESTS / "My study")], [], program=old / "dorx.bat")
    print(screen)
    check("it updates from v9.9 to v9.10", "Updating DORX from v9.9 to v9.10" in screen
          and (old / "version.txt").read_text().strip() == "v9.10" and "calculiX v9.10" in screen
          and script.read_text().endswith("# the new version\n") and (old / "added" / "file.txt").exists())
    check("the new version runs with the same settings", "linux_dir in [one] must start with" in screen and code == 1)
    check("servers.ini has not changed", (old / "servers.ini").read_text() == settings)
    check("nothing is left behind", not list(old.rglob("*.new")))
    # The next release cannot be downloaded.
    (old / "version.txt").write_text("v9.9\n")
    script.write_bytes((DORX / "dorx.ps1").read_bytes().replace(
        b"https://github.com/sandervdbroek", b"http://127.0.0.1:8000").replace(b"dorx.zip\", $zip", b"no.zip\", $zip"))
    screen, code = dorx([], [], program=old / "dorx.bat")
    check("a failed update is reported and DORX still runs", "so this is still v9.9" in screen
          and "linux_dir in [one] must start with" in screen)


test_update()

# Settings that do not exist yet.
screen, code = dorx([], [])
print(screen[-300:])
check("missing settings are explained", "Copy servers.ini.example" in screen and code == 1)

password = secrets.token_hex(8)
folder = subprocess.run(["wsl.exe", "-d", DISTRO, "--", "wslpath", TESTS.as_posix()],
                        stdout=subprocess.PIPE, check=True).stdout.decode().strip()
print(server(f"bash '{folder}/server.sh' {password}"))
# WSL stops when nothing from Windows runs in it.
keep = subprocess.Popen(["wsl.exe", "-d", DISTRO, "--", "sleep", "infinity"])
(DORX / "servers.ini").write_text(SETTINGS)
work = pathlib.Path(tempfile.mkdtemp())
study = work / "My study"
shutil.copytree(TESTS / "My study", study)

try:
    # A folder with several decks, a new server and a password.
    screen, code = dorx([str(study)], [
        ("Decks to run, such as 2 or 1,3-5 [all]", ""),
        ("Convert them to CalculiX? [Y/n]", ""),
        ("continue connecting (yes/no/[fingerprint])?", "yes"),
        ("password:", password),
        ("Threads per job", ""),
        ("How many at the same time", "2"),
        ("?Do it anyway? [y/N]", "y"),
        ("Solver (mumps, spooles or iterative) [mumps]", ""),
        ("Also convert the results for ParaView? [y/N]", ""),
        ("or N for none", ""),
        ("Download it (about 70 MB)? [Y/n]", ""),
        ("gave warnings, see above. Run anyway? [y/N]", "y"),
    ])
    print(screen)
    check("the jobs have started", "Started 4 jobs, at most 2 at the same time" in screen and code == 0)
    check("Windows can see the results folder", "This PC cannot see" not in screen)
    check("files that are no decks are left out", screen.count("Left out:") == 4)
    mail = wait_for_mail("4 of 4 jobs finished")
    check("the email links to the folder in Windows",
          b'href="file://wsl.localhost/' in quopri.decodestring(mail.encode()))
    results = list(pathlib.Path(POOL).glob("My_study_*/*/*.frd"))
    check("each deck has results in its own folder", len({file.parent for file in results}) == 4)

    # One deck, with an SSH key, and the path typed.
    ssh = pathlib.Path.home() / ".ssh"
    ssh.mkdir(exist_ok=True)
    subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(ssh / "id_ed25519")], check=True)
    key = (ssh / "id_ed25519.pub").read_text().strip()
    server(f"umask 077; mkdir -p ~/.ssh; echo '{key}' >> ~/.ssh/authorized_keys", "jdoe")
    alone = work / "alone"
    alone.mkdir()
    shutil.copy(study / "unused.inp", alone)
    deck = (study / "beam.inp").read_text()
    (alone / "one.inp").write_text(deck.replace(
        "210000., 0.3\n", "210000., 0.3\n*Damage Initiation, criterion=DUCTILE\n0.2, 0., 0.\n"))
    version = server("cat ~jdoe/.ccx-submit/*.version").strip()
    check(f"the server knows the version of its image, {version}", re.fullmatch(r"v\d+\.\d+.*", version))
    server("echo v0.9 > ~jdoe/.ccx-submit/ccx-mumps-amd64.tar.gz.version")
    screen, code = dorx([], [
        ("Deck or folder", f'"{alone / "one.inp"}"'),
        ("Convert it to CalculiX? [Y/n]", ""),
        ("Threads (1-", ""),
        ("Solver (mumps, spooles or iterative) [mumps]", "nothing"),
        ("Solver (mumps, spooles or iterative) [mumps]", "iter"),
        ("Also convert the results for ParaView? [y/N]", "y"),
        ("or N for none", "you@example.com"),
        (f"The server has Docker image v0.9. Download {version}", ""),
        ("gave warnings, see above. Run anyway? [y/N]", "y"),
    ])
    print(screen)
    check("the newer image is on the server",
          server("cat ~jdoe/.ccx-submit/*.version").strip() == version)
    check("one deck has started", "Started one_ccx on wsl" in screen and code == 0)
    check("it shows what the conversion left out", "*DAMAGE INITIATION" in screen)
    mail = wait_for_mail("one_ccx finished")
    check("it used the chosen solver",
          "iterative" in server("cat /pool/jdoe/my*/one_*/*.ccx.log").lower())
    # ccxdocker v1.1 and older cannot do this.
    check("the results are converted for ParaView, or DORX says that the image is too old",
          list(pathlib.Path(POOL).glob("one_*/one_ccx.pvd"))
          or "too old to convert results for ParaView" in screen)
    check("the email goes to the address that was typed", "\nTo: you@example.com" in mail)
    time.sleep(10)
    check("the image is removed after the last job",
          not server("docker images --quiet; docker ps --all --quiet").strip())

    result = subprocess.run(["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
                             str(TESTS / "unit.ps1"), str(DORX / "dorx.ps1")])
    check("the parts work", result.returncode == 0)
finally:
    keep.terminate()
    os.remove(DORX / "servers.ini")
sys.exit(1 if check.failed else 0)
