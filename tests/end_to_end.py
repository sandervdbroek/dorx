"""Use DORX on Windows as a person would: start dorx.bat in a console and answer its questions.

usage: python end_to_end.py FOLDER_WITH_DORX

The server is an Ubuntu in WSL (see server.sh). It downloads the real image and runs the jobs.
"""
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


def dorx(arguments, steps, limit=240):
    """Run dorx.bat and give each (question, answer). Returns what is on the screen."""
    # ConPTY draws a screen, so read the text from a terminal that understands it.
    screen = pyte.Screen(160, 150)
    stream = pyte.Stream(screen)
    process = winpty.PtyProcess.spawn(["cmd.exe", "/c", str(DORX / "dorx.bat"), *arguments],
                                      dimensions=(150, 160))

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
    for question, answer in [*steps, ("Press any key to continue", " ")]:
        end = time.time() + limit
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
    raise SystemExit(f"no mail about {subject}:\n{mail}\n{server('tail -n 5 /pool/jdoe/*/*/*.log')}")


# Settings that do not exist yet.
screen, code = dorx([], [])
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
        ("or N for none", ""),
        ("The Docker image is not on the server.", ""),
        ("gave warnings, see above. Run anyway? [y/N]", "y"),
    ])
    print(screen)
    check("the jobs have started", "Started 4 jobs, at most 2 at the same time" in screen and code == 0)
    check("Windows can see the results folder", "This PC cannot see" not in screen)
    check("files that are no decks are left out", screen.count("Left out:") == 4)
    mail = wait_for_mail("4 of 4 jobs finished")
    check("the email links to the folder in Windows", 'href="file://wsl.localhost/' in mail)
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
    screen, code = dorx([], [
        ("Deck or folder", f'"{alone / "one.inp"}"'),
        ("Convert it to CalculiX? [Y/n]", ""),
        ("Threads (1-", ""),
        ("or N for none", "you@example.com"),
        ("gave warnings, see above. Run anyway? [y/N]", "y"),
    ])
    print(screen)
    check("one deck has started", "Started one_ccx on wsl" in screen and code == 0)
    check("it shows what the conversion left out", "*DAMAGE INITIATION" in screen)
    mail = wait_for_mail("one_ccx finished")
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
