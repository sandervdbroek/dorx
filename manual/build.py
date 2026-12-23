"""Make "DORX manual.pdf" from manual.html. Needs Google Chrome and: pip install pypdf

The screenshots in images/ come from the Screenshots workflow. The emails are the real ones
that it saved in mail.txt.
"""
import contextlib
import datetime
import html
import os
import pathlib
import re
import signal
import subprocess
import sys
import tempfile
import time

from pypdf import PdfReader, PdfWriter

HERE = pathlib.Path(__file__).resolve().parent
CHROME = next(path for path in (
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
    "/usr/bin/google-chrome", r"C:\Program Files\Google\Chrome\Application\chrome.exe")
    if pathlib.Path(path).exists())


def splash():
    text = (HERE.parent / "dorx.ps1").read_text().split("$Splash = @'\n")[1].split("\n'@")[0]
    # Only the drawing: the name is on the cover in large letters.
    return html.escape("\n".join(line[:28].rstrip() for line in text.splitlines()))


def mail(subject):
    """The subject and the text of an email, without the parts that are too long to print."""
    messages = (HERE / "images" / "mail.txt").read_text().split("\nSubject: ")
    message = next("Subject: " + m.removeprefix("Subject: ") for m in messages if subject in m.split("\n")[0])
    title = message.split("\n")[0].removeprefix("Subject: ")
    text = re.search(r"Content-Type: text/plain.*?\n\n(.*?)\n--=", message, re.S).group(1)
    text = re.split("\n(?:Output files:|Last lines of)", text)[0].rstrip()
    link = re.search(r"^Folder: +(.*)$", text, re.M).group(1)
    return html.escape(title), html.escape(text).replace(html.escape(link), f"<a>{html.escape(link)}</a>", 1)


def render(source, target):
    target.unlink(missing_ok=True)
    page = HERE / "build.html"
    page.write_text(source)
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as profile:
        chrome = subprocess.Popen(
            [CHROME, "--headless", f"--user-data-dir={profile}", "--no-pdf-header-footer",
             "--generate-pdf-document-outline", f"--print-to-pdf={target}", page.as_uri()],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        # Some versions of Chrome hang after they have written the PDF, so do not wait for the end.
        for _ in range(300):
            time.sleep(0.2)
            if target.exists() and target.read_bytes().rstrip().endswith(b"%%EOF"):
                break
        with contextlib.suppress(ProcessLookupError, PermissionError):  # it may have ended by itself
            os.killpg(chrome.pid, signal.SIGKILL)
        chrome.wait()
    page.unlink()
    if not target.exists():
        sys.exit("Chrome did not make a PDF")


source = (HERE / "manual.html").read_text()
values = {"SPLASH": splash(), "DATE": f"{datetime.date.today():%B %Y}"}
values["MAIL_SUBJECT"], values["MAIL"] = mail("cantilever finished")
values["MAILS_SUBJECT"], values["MAILS"] = mail("jobs finished")
for name, value in values.items():
    source = source.replace("{{" + name + "}}", value)

# Number the chapters.
chapters = []


def number(match):
    chapters.append(match.group(2))
    return (f'<h1{match.group(1)} id="chapter{len(chapters)}">'
            f'<span class="number">{len(chapters)}</span>{match.group(2)}</h1>')


source = re.sub(r"<h1((?! class=\"plain\")[^>]*)>(.*?)</h1>", number, source)
target = HERE / "DORX manual.pdf"
pages = ["" for _ in chapters]
for attempt in range(2):  # the first time only to find the page of each chapter
    contents = "".join(
        f'<li><span class="number">{i}</span><a href="#chapter{i}">{name}</a><span class="page">{page}</span></li>'
        for i, (name, page) in enumerate(zip(chapters, pages), 1))
    render(source.replace("{{CONTENTS}}", f'<ul class="contents">{contents}</ul>'), target)
    texts = [" ".join((page.extract_text() or "").split()) for page in PdfReader(target).pages]
    pages = [next(i for i, text in enumerate(texts, 1) if i > 2 and html.unescape(f"{n} {name}") in text
                  or i > 2 and html.unescape(f"{n}{name}") in text)
             for n, name in enumerate(chapters, 1)]

writer = PdfWriter(clone_from=target)
writer.add_metadata({"/Title": "DORX user manual", "/Subject": "Run CalculiX jobs from Windows on a Linux server"})
writer.write(target)
print(f"{target.name}: {len(texts)} pages, chapters on {pages}")
if left := re.findall(r"\{\{\w+\}\}", source.replace("{{CONTENTS}}", "")):
    sys.exit(f"not filled in: {left}")
