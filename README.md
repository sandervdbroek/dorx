# DORX

DOcker Runner for calculiX: submit CalculiX jobs from Windows to a Linux server, step
by step.

Drop a folder with decks on `dorx.bat`. DORX asks which decks to run and on which server,
and shows how busy that server is. One overview then has everything it is going to do. Press
Enter to start, or change something first, such as the number of threads. DORX converts
Abaqus decks, uploads everything and starts the jobs. You get an email with a link to the
results when each job ends. If you prefer buttons to typing, [`dorx-window.bat`](#window) does the
same in a window.

New to CalculiX, Docker or DORX? Read the [user manual](manual/DORX%20manual.pdf). It has
screenshots of every step and a list of the Abaqus features that work.

## Install

You need Windows 10 or 11 with its OpenSSH client (normally installed), and a Linux
server with Docker that you can log in to over SSH.

1. Download `dorx.zip` from the [latest release](https://github.com/sandervdbroek/dorx/releases/latest)
   and unpack it. Keep the files together.
2. Copy `servers.ini.example` to `servers.ini` and fill in your servers and email
   settings. The file explains each setting.

You do not have to install anything on the server. DORX puts its scripts there itself,
in `~/.ccx-submit`, and offers to download the Docker image.

## Updates

DORX updates itself: at every start it looks for a newer release on GitHub and installs it.
Your `servers.ini` is not part of a release, so an update never changes it. Without an
internet connection, DORX works with the version you have.

The server downloads the newest [ccxdocker](https://github.com/sandervdbroek/ccxdocker)
image. When there is a newer one, DORX asks whether to replace it, and then whether to remove
the older ones from Docker. Images that a job still uses are never removed. If the server has no
internet connection, put `ccx-mumps-amd64.tar.gz` from the
[ccxdocker releases](https://github.com/sandervdbroek/ccxdocker/releases/latest) there yourself,
at `image_file`. If the server has an image that DORX did not download, it shows the date of that
image and asks the same. If you keep it, for example because you built it yourself, DORX asks
again at the next release.

## Run

Drop a folder or a deck on `dorx.bat`. With a deck, you can also choose the other decks in its
folder. If you double-click `dorx.bat` and press Enter, it lists the decks in the DORX folder, or
in `decks_dir` from the settings, and you can choose from those or type another path. You can close
the window when the jobs have started.

- **Overview.** Type the number of a line to change it. DORX remembers what you change, for each
  server, and suggests it again next time. It suggests fewer threads if the server is busy. The
  choices are in `last.xml`, next to `servers.ini`. They no longer count after a change in
  `servers.ini`.
- **Which decks.** Files without `*STEP`, files that another deck includes, and decks
  that were converted from another deck in the list are left out. DORX says which and why.
- **Included files** are uploaded too. They must be in the deck's folder or below it and
  be written with `/`, as in `*INCLUDE, INPUT=mesh/part.inp`.
- **At the same time.** Every job needs its own memory. DORX compares the threads with
  the free CPUs, but it cannot know how much memory your models need.
- **Solver.** MUMPS is normally the best. If you have problems with it, choose `spooles`, the
  classic CalculiX solver, or `iterative`, which needs much less memory but can crash on contact
  with friction. DORX writes your choice in the copies of the decks on the server, also when a
  deck names another solver.
- **Conversion.** Abaqus decks are converted at the same time, as far as the free CPUs and memory
  of the server allow. The conversion needs about 15 times the size of a deck in memory.
- **Conversion warnings.** If CalculiX lacks something your Abaqus deck uses, DORX shows what is
  left out. You can run the deck anyway, leave it out, or let the converter use the closest
  equivalent, such as a plain static step for a Riks step. Each replacement is marked `[APPROX]`,
  and DORX asks again before it runs the deck.
- **Results in 3D.** Each job can also get a page `*.html` that shows the results in your browser,
  and the email links to it. The viewer is [ccxview](https://github.com/BasemRajjoub/ccxview) by
  Basem Rajjoub, which is not part of DORX and has its own license. The first time, DORX asks which
  use applies to you and then downloads it from its GitHub release. It is free for personal use, for
  small companies and for the non-commercial work of institutions. In that last case the overview
  says that the work is non-commercial. Switch the 3D view off there if it is not. Other work needs a
  [paid license](https://ccxview.com/commercial/). Your answer is in `ccxview.txt`, next to
  `servers.ini`. Delete that file to answer again.
- **ParaView.** With `paraview = yes`, DORX also converts the results for
  [ParaView](https://www.paraview.org). Open the `.pvd` file, and keep the folder
  `*_paraview` next to it.
- **Following and stopping.** Double-click `dorx.bat` and type `J` to see your jobs on a server:
  how long they have been running, their last increment, and which ones are waiting. Type the number
  of a job to see the end of its log, and to stop it or its whole submission. If you stop one job,
  the next one starts. You also see jobs that were started with `ccx-submit`, and those of others,
  which you cannot stop.
- **Password.** You enter it once per submission, because everything uses one connection.
  With an SSH key you do not enter it at all.
- **Email.** With several decks, you get an email when each job ends. Under Email in the overview
  you can choose one email when all have ended.
- **Link in the email.** Some mail programs, such as Outlook on the web, do not open
  links to folders. Copy the path into File Explorer instead.
- **Rootless Docker** stops when you log out. DORX offers to change that. If the server
  does not allow it, keep the window open until everything has ended.

## Window

`dorx-window.bat` is DORX in a window, for people who prefer buttons to typing. It does the same
work as `dorx.bat`, uses the same `servers.ini` and remembers the same choices. Double-click it, or
drop a folder or a deck on it.

- **Submit.** Tick the decks to run. You can also drop a folder or decks on the window, or type
  the path of a folder. DORX fills in the rest and says so if the jobs take more CPUs than are free.
  Click Start and follow the progress below it.
- **Jobs.** The jobs on the server, looked up again every 15 seconds. Choose a job to see the end of
  its log, open its folder, or stop it or its whole submission. You cannot stop the jobs of others.
- **Logging in.** With an SSH key, DORX connects by itself. Otherwise, click Log in: SSH then asks
  for your password in a console window. DORX never sees it. The connection stays open until you
  close DORX or choose another server.
- **3D view.** The first time that you tick it, DORX asks which use of ccxview applies to you.

You can close the window when the jobs have started. If Docker on the server stops when you log
out, DORX warns you first.

## Settings

| Setting in `servers.ini` | Meaning |
|:--|:--|
| `linux_dir` | Folder for your jobs, as the server sees it. Each submission gets its own subfolder, with a folder per deck if there are several. |
| `windows_dir` | The same folder as Windows sees it, such as `X:\jdoe\calculix`. The email links to it. |
| `decks_dir` | Where DORX looks for decks if you start it without one. The default is the DORX folder. This setting goes under `[defaults]`. |
| `threads` | Number of threads per job to suggest. It suggests fewer if the server is busy. |
| `solver` | Solver to suggest: `mumps`, `spooles` or `iterative`. |
| `viewer` | `no` suggests no 3D view, and DORX does not ask which use of ccxview applies to you. You can also give the place of your own `ccxview.html`. DORX then asks nothing, so check its license yourself. |
| `paraview` | `yes` also converts the results for ParaView. The default is `no`. |
| `image_file` | Where the Docker image is kept on the server. |
| `unload_image` | `yes` removes the image from Docker when your last job has ended. It is loaded again when needed. |

## Development

- [ccxdocker](https://github.com/sandervdbroek/ccxdocker) runs the jobs. Its scripts are
  a git submodule and part of every DORX release; its image is downloaded separately.
- [abq2ccx](https://github.com/sandervdbroek/abq2ccx) converts Abaqus decks. It is part of
  the ccxdocker image.

Clone with the submodule:

```bash
git clone --recurse-submodules https://github.com/sandervdbroek/dorx.git
```

To use the scripts of a newer ccxdocker release:

```bash
git submodule update --remote
```

GitHub tests every push on Windows, with a Linux server in WSL that really runs the jobs.
Pushing a tag also publishes `dorx.zip` as a release, which everyone's DORX then installs:

```bash
git tag v1.0 && git push origin v1.0
```

## License

DORX is under the [MIT license](LICENSE). ccxview, which DORX can download for the 3D view, has
its own [license](https://github.com/BasemRajjoub/ccxview/blob/v0.2.11/LICENSE), and so does the
software in the [ccxdocker image](https://github.com/sandervdbroek/ccxdocker#license).
