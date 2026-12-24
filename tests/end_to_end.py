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
CCXDOCKER = TESTS.parent / "ccxdocker"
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
paraview = yes

[wsl]
host = 127.0.0.1
linux_dir = /pool/jdoe/my jobs
windows_dir = {POOL}
"""


START = "Submit decks (S), or see and stop your jobs (J)? [S]"
OVERVIEW = "Enter to start, a number to change something, or Q to quit"
# The numbers in the overview, with one server.
DECKS, THREADS, SOLVER, VIEW, PARAVIEW, EMAIL = "123456"


def server(command, user="root"):
    result = subprocess.run(["wsl.exe", "-d", DISTRO, "-u", user, "-e", "bash", "-s"], input=command.encode(),
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    text = result.stdout.decode("utf-8", "replace")
    if result.returncode:
        raise SystemExit(f"server command failed: {command}\n{text}")
    return text


def in_wsl(path):
    return subprocess.run(["wsl.exe", "-d", DISTRO, "--", "wslpath", path.as_posix()],
                          stdout=subprocess.PIPE, check=True).stdout.decode().strip()


def check(what, ok):
    print(f"{'ok ' if ok else 'BAD'} {what}", flush=True)
    if not ok:
        check.failed = True


check.failed = False


def dorx(arguments, steps, limit=240, program=DORX / "dorx.bat"):
    """Run dorx.bat and give each (question, answer). Returns what is on the screen.

    A question that starts with ? is not always asked."""
    # ConPTY draws a screen, so read the text from a terminal that understands it.
    screen = pyte.Screen(160, 250)
    stream = pyte.Stream(screen)
    # Quotes around several arguments of cmd /c get lost, and so does the exit code of a .bat
    # that ends with exit /b, so use a file for the command.
    start = pathlib.Path(tempfile.gettempdir()) / "start.cmd"
    start.write_text("@call " + " ".join(f'"{part}"' for part in (program, *arguments))
                     + "\n@exit %errorlevel%\n")
    process = winpty.PtyProcess.spawn(["cmd.exe", "/c", str(start)], dimensions=(250, 160))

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


def wait_for_mail(subject, limit=120, count=1):
    end = time.time() + limit
    while time.time() < end:
        mail = server("cat /tmp/mail.txt 2>/dev/null || true")
        if len(re.findall(f"^Subject: .*{subject}", mail, re.M)) >= count:
            return mail
        time.sleep(2)
    print(f"no mail about {subject}:\n{mail}")
    print(server("""docker ps --all; ps -ef | tail -n 25; journalctl --unit=mail --no-pager
                    find /pool/jdoe -name '*.log' -exec tail -n 8 {} +; true"""))
    raise SystemExit(1)


def image_is_removed(limit=60):
    """The image goes after the last email, so this can take a moment."""
    end = time.time() + limit
    while server("docker images --all --quiet; docker ps --all --quiet").strip():
        if time.time() > end:
            return False
        time.sleep(1)
    return True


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
        b"https://github.com/sandervdbroek", b"http://127.0.0.1:8000").replace(b"$latest/dorx.zip", b"$latest/no.zip"))
    screen, code = dorx([], [], program=old / "dorx.bat")
    check("a failed update is reported and DORX still runs", "so this is still v9.9" in screen
          and "linux_dir in [one] must start with" in screen)


test_update()

# Settings that do not exist yet.
screen, code = dorx([], [])
print(screen[-300:])
check("missing settings are explained", "Copy servers.ini.example" in screen and code == 1)

password = secrets.token_hex(8)
print(server(f"bash '{in_wsl(TESTS)}/server.sh' {password}"))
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
        ("continue connecting (yes/no/[fingerprint])?", "yes"),
        ("password:", password),
        ("or N for no 3D view? [N]", "3"),
        ("Only for non-commercial work. [y/N]", "y"),
        (OVERVIEW, THREADS),
        ("Threads per job", ""),
        ("How many at the same time", "2"),
        ("?Do it anyway? [y/N]", "y"),
        (OVERVIEW, ""),
        ("Download it (about 70 MB)? [Y/n]", ""),
        ("approximate what CalculiX does not have (A)? [N]", "y"),
    ])
    print(screen)
    check("the jobs have started", "Started 4 jobs, at most 2 at the same time" in screen and code == 0)
    check("the overview shows the choices", re.search(r"^  1  Decks     4 selected, \d to convert from Abaqus$", screen, re.M)
          and "  2  Threads   1 each, one job after another\n" in screen
          and "  2  Threads   1 each, 2 jobs at the same time\n" in screen
          and "  4  3D view   yes, this is non-commercial work\n" in screen and "  5  ParaView  yes\n" in screen
          and "  6  Email     me@example.com, when each job ends\n" in screen)
    check("Windows can see the results folder", "This PC cannot see" not in screen)
    check("the viewer goes to the server", "ccxview.html  100%" in screen and (DORX / "ccxview.html").exists())
    check("files that are no decks are left out", screen.count("Left out:") == 4)
    mail = wait_for_mail(" finished, ", count=4)
    links = re.findall(rb'href="(file://wsl.localhost/[^"]*)"', quopri.decodestring(mail.encode()))
    folders = {link for link in links if not link.endswith(b".html")}
    check("each job has an email with a link to its own folder in Windows", len(folders) == 4
          and len({link.rpartition(b"/")[0] for link in folders}) == 1 and "jobs finished" not in mail
          and "to me@example.com, when each job ends" in screen)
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
    check("the image is removed after several jobs", image_is_removed())
    # Three images that look like older ones: the current one, one with a job, and a forgotten one.
    server("""for name in ccx-mumps ccx-mumps:busy ccx-mumps:v0.8; do
                printf 'FROM scratch\nLABEL org.opencontainers.image.title=ccx-mumps name=%s\n' $name | docker build -q -t $name -
              done
              docker create --name busy ccx-mumps:busy /job""")
    # DORX starts with the decks in its own folder, but another one has to run.
    shutil.copy(study / "beam.inp", DORX / "not this one.inp")
    screen, code = dorx([], [
        (START, ""),
        ("or the path of another deck or folder [all]", f'"{alone / "one.inp"}"'),
        (OVERVIEW, SOLVER),
        ("Solver (mumps, spooles or iterative) [mumps]", "nothing"),
        ("Solver (mumps, spooles or iterative) [mumps]", "iter"),
        (OVERVIEW, VIEW),
        (OVERVIEW, EMAIL),
        ("or N for none", "you@example.com"),
        (OVERVIEW, DECKS),
        ("or the path of another deck or folder [all]", ""),
        ("Convert it to CalculiX? [Y/n]", ""),
        (OVERVIEW, ""),
        (f"The server has Docker image v0.9. Download {version}", ""),
        ("Remove them to save disk space? [Y/n]", ""),
        ("approximate what CalculiX does not have (A)? [N]", "y"),
    ])
    print(screen)
    (DORX / "not this one.inp").unlink()
    check("it lists the decks in its own folder", "1  not this one.inp" in screen)
    check("the newer image is on the server",
          server("cat ~jdoe/.ccx-submit/*.version").strip() == version)
    images = server("docker images --all --format '{{.Repository}}:{{.Tag}}'").split()
    print(images)
    check("it removes the older images that no job uses", "ccx-mumps:v0.8, made on" in screen
          and "no name, made on" in screen and "A job still uses an older image" in screen
          and "ccx-mumps:busy, made on" not in screen and "Not removed" not in screen
          and "ccx-mumps:busy" in images and not {"ccx-mumps:v0.8", "<none>:<none>"} & set(images))
    server("docker rm busy; docker rmi ccx-mumps:busy")
    check("one deck has started", "Started one_ccx on wsl" in screen and code == 0)
    check("it suggests what was changed before", screen.count("  4  3D view   yes, this is non-commercial work\n") == 2
          and "  3  Solver    ITERATIVE\n" in screen)
    check("commercial work has no 3D view", "3D view  *.html" not in screen and "make a page" not in screen)
    check("it shows what the conversion left out", "*DAMAGE INITIATION" in screen)
    mail = wait_for_mail("one_ccx finished")
    check("it used the chosen solver",
          "iterative" in server("cat /pool/jdoe/my*/one_*/*.ccx.log").lower())
    check("the email goes to the address that was typed", "\nTo: you@example.com" in mail)
    check("the image is removed after the last job", image_is_removed())

    # The image with the scripts of this version of ccxdocker, which may not be released yet.
    # Somebody loaded it by hand, so DORX does not know its version.
    # A deck with a Riks step, which needs an approximation, in a default folder.
    server(f"""set -e; file=~jdoe/.ccx-submit/ccx-mumps-amd64.tar.gz; docker load -q -i $file; cd "$(mktemp -d)"
               cp '{in_wsl(CCXDOCKER)}'/docker/* .; sed -i 's/\\r$//' *
               printf 'FROM ccx-mumps:amd64\nUSER root\nCOPY * /usr/local/bin/\nRUN chmod 755 /usr/local/bin/*\nUSER 1000:1000\n' > Dockerfile
               docker build -q -t ccx-mumps:amd64 .; docker save ccx-mumps:amd64 | gzip -1 > new; cat new > $file
               docker images -aq | sort -u | xargs docker rmi -f; docker load -q -i $file
               docker tag ccx-mumps:amd64 ccx-mumps; rm $file.version /tmp/mail.txt""")
    (DORX / "servers.ini").write_text(SETTINGS.replace("[defaults]", f"[defaults]\ndecks_dir = {alone}"))
    (alone / "one.inp").write_text(deck.replace("nlgeom=NO", "nlgeom=YES").replace("*Static", "*Static, riks"))
    screen, code = dorx([], [
        (START, ""),
        ("or the path of another deck or folder [all]", ""),
        (OVERVIEW, VIEW),
        ("Only for non-commercial work. [y/N]", "y"),
        (OVERVIEW, ""),
        (f", which DORX did not download. Download {version} (about 70 MB)? [Y/n]", "n"),
        ("approximate what CalculiX does not have (A)? [N]", "a"),
        ("Run it like this? [y/N]", "y"),
    ])
    print(screen)
    check("it asks about an image that was loaded by hand, and remembers a no",
          re.search(r"has a Docker image from 20\d\d-\d\d-\d\d, which", screen)
          and server("cat ~jdoe/.ccx-submit/*.version").strip() == f"kept {version}")
    # The settings have changed since, so the earlier choices do not count.
    check("a change in servers.ini starts afresh", "  3  Solver    MUMPS\n" in screen and "  4  3D view   no\n" in screen
          and "  6  Email     me@example.com, when it has ended\n" in screen)
    check("it approximates a Riks step", "[APPROX] *STATIC, RIKS" in screen and code == 0)
    check("the server already has the viewer", "ccxview.html  100%" not in screen and "Downloading ccxview" not in screen)
    # The random line between the parts of the email can look like an encoded character.
    mail = quopri.decodestring(wait_for_mail("one_ccx finished").encode()).decode(errors="replace")
    folder = max(pathlib.Path(POOL).glob("one_*"), key=lambda path: path.name)
    page = (folder / "one_ccx.html").read_text(encoding="utf-8") if (folder / "one_ccx.html").exists() else ""
    check("there is a page with the results", '"name": "/one_ccx.frd"' in page and "Basem Rajjoub" in page
          and "3D view  *.html" in screen)
    check("the email links to that page", re.search(r'href="file://wsl.localhost/[^"]*/one_ccx.html"', mail))
    check("the results are converted for ParaView", (folder / "one_ccx.pvd").exists()
          and (folder / "one_ccx_paraview" / "0001.vtu").exists())
    check("the image is removed again", image_is_removed())

    # Three decks that run for a long time, two at a time. See them, stop one, and then the others.
    long = work / "long"
    long.mkdir()
    for name in "long1", "long2", "long3":
        (long / f"{name}.inp").write_text(deck.replace("nlgeom=NO", "nlgeom=YES, inc=10000000").replace(
            "*Static\n1., 1., 1e-05, 1.", "*Static, direct\n1e-06, 1."))
    screen, code = dorx([str(long)], [
        ("Decks to run, such as 2 or 1,3-5 [all]", ""),
        (OVERVIEW, THREADS),
        ("Threads per job", ""),
        ("How many at the same time", "2"),
        ("?Do it anyway? [y/N]", "y"),
        (OVERVIEW, VIEW),
        (OVERVIEW, EMAIL),
        ("or N for none", ""),
        ("or one when all have ended (A)? [E]", "a"),
        (OVERVIEW, ""),
        ("?approximate what CalculiX does not have (A)? [N]", "y"),
    ])
    print(screen)
    check("three long jobs have started", "Started 3 jobs, at most 2 at the same time" in screen and code == 0)
    logs = "cd /pool/jdoe/my*/long_*/; grep -ho 'ccx-job: .* after .*' long?/*.ccx.log; true"
    server("""for i in {1..60}; do [ "$(cat /pool/jdoe/my*/long_*/*/*.sta | grep -c '^ *1 .*E-0')" -gt 9 ] && break; sleep 1; done; true""")
    screen, code = dorx([], [
        (START, "j"),
        ("Enter to refresh, or Q to close", "1"),
        ("its whole submission of 3 jobs (S), or nothing (N)? [N]", "j"),
        ("Enter to refresh, or Q to close", ""),
        ("Enter to refresh, or Q to close", "1"),
        ("its whole submission of 2 jobs (S), or nothing (N)? [N]", "s"),
        ("Enter to refresh, or Q to close", "q"),
    ])
    print(screen)
    ends = server(logs)
    print(ends)
    check("it shows how far the jobs are", code == 0
          and re.search(r"^    1  long1_ccx  \d+ (s|min) .*step 1, increment \d+, time \S+ +long_[\d-]+$", screen, re.M)
          and re.search(r"^    3  long3_ccx  waiting +long_[\d-]+$", screen, re.M))
    check("it shows the folder in Windows and the log", f"Folder  {POOL}\\long_" in screen
          and "The last lines of its log:" in screen)
    check("it stops one job, and then the others", screen.count("Stopped. The results up to now") == 2
          and re.search(r"^       long1_ccx  STOPPED after", screen, re.M) and "No CalculiX jobs are running." in screen
          and len(re.findall("STOPPED after", ends)) >= 2 and "finished" not in ends)
    mail = wait_for_mail("0 of 3 jobs finished")
    check("there is one email about these jobs", not re.search("^Subject: .*long[123]_ccx", mail, re.M))
    check("nothing runs any more, and the image is removed", not server("docker ps --quiet").strip() and image_is_removed())

    result = subprocess.run(["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
                             str(TESTS / "unit.ps1"), str(DORX / "dorx.ps1")])
    check("the parts work", result.returncode == 0)
finally:
    keep.terminate()
    os.remove(DORX / "servers.ini")
    for name in "ccxview.html", "ccxview.txt", "last.xml", "not this one.inp":
        (DORX / name).unlink(missing_ok=True)
sys.exit(1 if check.failed else 0)
