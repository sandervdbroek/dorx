# DORX: DOcker Runner for calculiX.
# Submits CalculiX jobs from Windows to a Linux server over SSH, step by step.
# Start it with dorx.bat. The settings are in servers.ini next to it.
# Works with the PowerShell 5.1 and the ssh.exe that come with Windows.
param([string]$Deck, [string]$Config, [switch]$Load)

Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'

# DORX updates itself from the releases of dorx. The Docker image with CalculiX and
# abq2ccx comes from the releases of ccxdocker.
$GitHub = 'https://github.com/sandervdbroek'
# The viewer for the results. It has its own license, so it is not part of DORX: whoever may use
# it gets it from its author. A new version has to be tested with frd2html of ccxdocker first.
$Ccxview = @{
    url = 'https://github.com/BasemRajjoub/ccxview/releases/download/v0.2.11/ccxview-web.zip'
    zip_sha256 = 'acbb4ec94b3992c9a553d87415f41b5db037c3b102125f8e82faeceaaf4ca8f4'
    page_sha256 = 'eb0608eae524cf58f30c2e5c077f12162a405148b8e723dea49d0147884b081a'
    license = 'https://github.com/BasemRajjoub/ccxview/blob/v0.2.11/LICENSE'
    paid = 'https://ccxview.com/commercial/'
}
# What its license allows.
$ViewerUses = [ordered]@{
    '1' = 'Personal, non-commercial study, research or hobby'
    '2' = 'A company with fewer than 100 people and less than about 1 million USD revenue a year'
    '3' = 'Non-commercial work of a school, research institute, non-profit, charity or government'
    '4' = 'Any work, if you have a paid license or permission from the author'
}
# Where you stop jobs, as the text at the end of a submission says it.
$StopHint = 'double-click dorx.bat and type J,'
if (-not $Config) { $Config = Join-Path $PSScriptRoot 'servers.ini' }
$Utf8 = New-Object Text.UTF8Encoding $false

$Splash = @'
       _\\\\|||////_
      /             \
     |  ___     ___  |       ____   ___  ____  __  __
    _|_|   |_#_|   |_|_     |  _ \ / _ \|  _ \ \ \/ /
   (_  | o | # | o |  _)    | | | | | | | |_) | \  /
     | |___|   |___| |      | |_| | |_| |  _ <  /  \
     |       >       |      |____/ \___/|_| \_\/_/\_\
      \   \_____/   /
       '.         .'        DOcker Runner for calculiX
         '-.___.-'          100% nurd approved
        ___/   \___
       /  \ >X< /  \
'@

function Show-Splash {
    Write-Host ''
    $text = $Splash
    if (Get-DorxVersion) { $text = $text -replace 'calculiX', "calculiX $(Get-DorxVersion)" }
    foreach ($line in $text -split "`r?`n") {
        $line = $line.PadRight(28)
        Write-Host $line.Substring(0, 28) -ForegroundColor Cyan -NoNewline
        Write-Host $line.Substring(28) -ForegroundColor White
    }
}

# ------------------------------------------------------------------- updates

# The newest release of a repository, such as v1.2, or '' if this PC cannot reach GitHub.
function Get-LatestRelease([string]$Repository) {
    try {
        [Net.ServicePointManager]::SecurityProtocol =
            [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $request = [Net.WebRequest]::Create("$GitHub/$Repository/releases/latest")
        $request.AllowAutoRedirect = $false
        $request.Timeout = 5000
        if ($request.Proxy) { $request.Proxy.Credentials = [Net.CredentialCache]::DefaultCredentials }
        $response = $request.GetResponse()
        $address = "$($response.Headers['Location'])"
        $response.Close()
        if ($address -match '/releases/tag/(v\d+(\.\d+)+)$') { return $Matches[1] }
    } catch {
        # Without a connection, DORX works with what it has.
        Write-Verbose $_.Exception.Message
    }
    ''
}

function Test-Newer([string]$Latest, [string]$Current) {
    $Latest -and $Current -match '^v\d+(\.\d+)+$' -and
        [version]$Latest.Substring(1) -gt [version]$Current.Substring(1)
}

# The version of this DORX. A git clone has none, and does not update itself.
function Get-DorxVersion {
    $file = Join-Path $PSScriptRoot 'version.txt'
    if (Test-Path -LiteralPath $file) { "$(Get-Content -LiteralPath $file -TotalCount 1)".Trim() }
}

function Get-Sha256([string]$Path) {
    $stream = [IO.File]::OpenRead($Path)
    try { $hash = [Security.Cryptography.SHA256]::Create().ComputeHash($stream) } finally { $stream.Close() }
    [BitConverter]::ToString($hash).Replace('-', '').ToLower()
}

# Download a zip file and unpack it in a folder.
function Get-Zip([string]$Url, [string]$Folder, [string]$Sha256) {
    [Net.ServicePointManager]::SecurityProtocol =
        [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $zip = Join-Path $Folder 'download.zip'
    $client = New-Object Net.WebClient
    if ($client.Proxy) { $client.Proxy.Credentials = [Net.CredentialCache]::DefaultCredentials }
    $client.DownloadFile($Url, $zip)
    if ($Sha256 -and (Get-Sha256 $zip) -ne $Sha256) { throw 'the download is not the file that DORX expects' }
    # Not Expand-Archive: started from PowerShell 7, this one finds a version that fails.
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::ExtractToDirectory($zip, $Folder)
}

# Replace DORX with the newest release. Returns $true if it has to start again.
# Your servers.ini is not part of a release and stays as it is.
function Update-Dorx {
    $current = Get-DorxVersion
    if (-not $current) { return $false }
    $latest = Get-LatestRelease 'dorx'
    if (-not (Test-Newer $latest $current)) { return $false }

    Write-Title "Updating DORX from $current to $latest"
    $ProgressPreference = 'SilentlyContinue'
    $folder = Join-Path ([IO.Path]::GetTempPath()) "dorx-$([Guid]::NewGuid())"
    $files = @()
    try {
        $null = New-Item -ItemType Directory $folder
        Get-Zip "$GitHub/dorx/releases/download/$latest/dorx.zip" $folder
        $new = (Get-Item -LiteralPath (Join-Path $folder 'dorx')).FullName
        if ("$(Get-Content -LiteralPath (Join-Path $new 'version.txt'))".Trim() -ne $latest) {
            throw 'the download is not complete'
        }
        # The version goes last: if something fails halfway, the next start tries again.
        $files = @(Get-ChildItem -LiteralPath $new -Recurse -File |
            ForEach-Object { $_.FullName.Substring($new.Length + 1) } |
            Where-Object { $_ -ne 'servers.ini' } | Sort-Object { $_ -eq 'version.txt' })
        foreach ($file in $files) {
            $target = Join-Path $PSScriptRoot $file
            $null = New-Item -ItemType Directory -Force (Split-Path -Parent $target)
            Copy-Item -LiteralPath (Join-Path $new $file) "$target.new" -Force
        }
        foreach ($file in $files) {
            $target = Join-Path $PSScriptRoot $file
            try { Move-Item -LiteralPath "$target.new" $target -Force }
            catch { if ($file -notlike '*.pdf') { throw } }  # the manual can be open
        }
        return $true
    } catch {
        Write-Note "  The update did not work, so this is still ${current}: $($_.Exception.Message)"
        return $false
    } finally {
        foreach ($file in $files) {
            Remove-Item -LiteralPath (Join-Path $PSScriptRoot "$file.new") -Force -ErrorAction SilentlyContinue
        }
        Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ------------------------------------------------------------------ questions

function Read-Answer([string]$Question, [string]$Default) {
    if ($Default) { $Question += " [$Default]" }
    $answer = "$(Read-Host $Question)".Trim()
    if ($answer) { $answer } else { $Default }
}

function Read-YesNo([string]$Question, [bool]$Default) {
    if ($Default) { $choices = '[Y/n]' } else { $choices = '[y/N]' }
    while ($true) {
        switch -Regex ("$(Read-Host "$Question $choices")".Trim()) {
            '^$'         { return $Default }
            '^(y|yes)$'  { return $true }
            '^(n|no)$'   { return $false }
        }
    }
}

function Write-Title([string]$Text) { Write-Host "`n$Text" -ForegroundColor Cyan }
function Write-Note([string]$Text) { Write-Host $Text -ForegroundColor Yellow }

# ------------------------------------------------------------------- settings

function Read-Settings([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "There are no settings yet. Copy servers.ini.example to $Path and fill it in."
    }
    $emailKeys = 'to', 'from', 'smtp_host', 'smtp_port', 'smtp_security'
    $serverKeys = 'host', 'user', 'port', 'linux_dir', 'windows_dir', 'threads', 'memory',
                  'image_file', 'unload_image', 'solver', 'viewer', 'paraview'
    $sections = [ordered]@{ email = @{}; defaults = @{} }
    $name = $null
    $number = 0
    foreach ($line in [IO.File]::ReadAllLines($Path)) {
        $number++
        $line = $line.Trim()
        if ($line -match '^([;#]|$)') { continue }
        if ($line -match '^\[(.+)\]$') {
            $name = $Matches[1].Trim()
            if (-not $sections.Contains($name)) { $sections[$name] = @{} }
            continue
        }
        $key, $value = $line -split '\s*=\s*', 2
        if ($name -eq 'email') { $known = $emailKeys }
        elseif ($name -eq 'defaults') { $known = $serverKeys + 'decks_dir' }
        else { $known = $serverKeys }
        if ($null -eq $value -or -not $name -or $known -notcontains $key) {
            throw "${Path}, line ${number}: unknown setting '$line'"
        }
        if ($value) { $sections[$name][$key] = $value }
    }

    $servers = @()
    foreach ($name in $sections.Keys) {
        if ($name -eq 'email' -or $name -eq 'defaults') { continue }
        $server = @{ name = $name; host = $name; threads = '8'; unload_image = 'no'; solver = 'mumps'; paraview = 'no'
                     image_file = '~/.ccx-submit/ccx-mumps-amd64.tar.gz' }
        foreach ($from in $sections['defaults'], $sections[$name]) {
            foreach ($key in $from.Keys) { $server[$key] = $from[$key] }
        }
        if (-not $server['linux_dir']) { throw "${Path}: linux_dir is missing in [$name]" }
        if ($server['linux_dir'] -notmatch '^(/|~/)') {
            throw "${Path}: linux_dir in [$name] must start with / or ~/"
        }
        if ($server['threads'] -notmatch '^[1-9]\d*$') {
            throw "${Path}: threads in [$name] must be a number"
        }
        foreach ($key in 'unload_image', 'paraview') {
            if ($server[$key] -notmatch '^(yes|no)$') { throw "${Path}: $key in [$name] must be yes or no" }
        }
        if ($server['solver'] -notmatch '^(mumps|spooles|iterative)$') {
            throw "${Path}: solver in [$name] must be mumps, spooles or iterative"
        }
        $servers += $server
    }
    if (-not $servers) { throw "${Path}: there is no server in it" }
    $decksDir = $sections['defaults']['decks_dir']
    if (-not $decksDir) { $decksDir = $PSScriptRoot }
    @{ email = $sections['email']; servers = $servers; decks_dir = $decksDir }
}

# DORX keeps its own files next to servers.ini.
function Get-OwnFile([string]$Name) {
    Join-Path (Split-Path -Parent (Resolve-Path -LiteralPath $Config).ProviderPath) $Name
}

# What you changed at earlier submissions, per server. It counts until servers.ini changes.
function Read-Last {
    $none = @{ server = ''; servers = @{} }
    try {
        $file = Get-Item -LiteralPath (Get-OwnFile 'last.xml')
        if ($file.LastWriteTime -lt (Get-Item -LiteralPath $Config).LastWriteTime) { return $none }
        $last = Import-Clixml -LiteralPath $file.FullName
        if ($last['servers'] -is [hashtable] -and $last.ContainsKey('server')) { return $last }
    } catch { }
    $none
}

function Save-Last($Last, [string]$Server, $Changed) {
    $Last.server = $Server
    if (-not $Last.servers.ContainsKey($Server)) { $Last.servers[$Server] = @{} }
    foreach ($key in $Changed.Keys) { $Last.servers[$Server][$key] = $Changed[$key] }
    try { $Last | Export-Clixml -LiteralPath (Get-OwnFile 'last.xml') -Depth 5 }
    catch { Write-Note "  Your choices could not be saved: $($_.Exception.Message)" }
}

# The choices for a submission: from servers.ini, then from earlier submissions, then from this one.
function Get-Choices($Server, $Status, $Email, $Last, $Changed) {
    $viewer = "$($Server['viewer'])"
    $choices = @{
        threads = [int]$Server['threads']
        parallel = 1
        solver = $Server['solver']
        view = ($viewer -and $viewer -ne 'no') -or (-not $viewer -and (Get-ViewerUse) -match '^[124]$')
        paraview = $Server['paraview'] -eq 'yes'
        to = "$($Email['to'])"
        one_email = $false
    }
    foreach ($from in $Last.servers[$Server.name], $Changed) {
        if (-not $from) { continue }
        foreach ($key in $from.Keys) { $choices[$key] = $from[$key] }
    }
    if ((-not $viewer -or $viewer -eq 'no') -and (Get-ViewerUse) -notmatch '^[1-4]$') { $choices.view = $false }
    # Fewer if the server is busy.
    $free = [Math]::Max(1, [int]$Status['free'])
    $choices.threads = [Math]::Min($choices.threads, $free)
    $choices.parallel = [Math]::Min($choices.parallel, [int][Math]::Floor($free / $choices.threads))
    $choices
}

# ----------------------------------------------------------------- connection
# Everything goes through one SSH connection, so you enter a password only once.
# It runs bash on the server, which reads commands and files from its input.

function Quote([string]$Text) { "'" + $Text.Replace("'", "'\''") + "'" }

function Send-Text($Session, [string]$Text) {
    $bytes = $Utf8.GetBytes($Text.Replace("`r", ''))
    $Session.Input.Write($bytes, 0, $bytes.Length)
    $Session.Input.Flush()
}

# Read the output up to the marker line and return it with the exit code.
function Receive-Result($Session, [string]$Mark, [switch]$Show) {
    $lines = New-Object Collections.Generic.List[string]
    while ($true) {
        $line = $Session.Process.StandardOutput.ReadLine()
        if ($null -eq $line) { throw 'The connection to the server was lost.' }
        if ($line.StartsWith("$Mark ")) { break }
        $lines.Add($line)
        if ($Show -and $line) { Write-Host "  $line" }
    }
    # The marker starts on a new line, which leaves one empty line before it.
    if ($lines.Count -and -not $lines[$lines.Count - 1]) { $lines.RemoveAt($lines.Count - 1) }
    @{ Code = [int]$line.Substring($Mark.Length + 1); Lines = $lines.ToArray()
       Text = $lines.ToArray() -join "`n" }
}

# The window replaces this function, because it has no console for the questions of ssh.
function Start-Ssh([Diagnostics.ProcessStartInfo]$Start) { [Diagnostics.Process]::Start($Start) }

function Connect-Server($Server) {
    foreach ($key in 'host', 'user', 'port') {
        if ($Server[$key] -and $Server[$key] -notmatch '^\w[\w.@:-]*$') {
            throw "$key in [$($Server.name)] is not valid: $($Server[$key])"
        }
    }
    $target = $Server.host
    if ($Server['user']) { $target = "$($Server['user'])@$target" }
    $options = '-T -o ConnectTimeout=15 -o ServerAliveInterval=30'
    if ($Server['port']) { $options += " -p $($Server['port'])" }

    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = (Get-Command ssh -CommandType Application | Select-Object -First 1).Path
    # The first line is thrown away, because Windows can put a byte order mark before it.
    $start.Arguments = "$options $target `"bash -c 'read -r _; exec bash -l'`""
    $start.UseShellExecute = $false
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.StandardOutputEncoding = $Utf8
    $process = Start-Ssh $start
    $session = @{ Process = $process; Input = $process.StandardInput.BaseStream }
    $mark = 'ready-' + [Guid]::NewGuid().ToString('N')
    try {
        # In rootless Docker, a shell started over SSH may not know where Docker is.
        Send-Text $session @"

if [ -z "`${DOCKER_HOST:-}" ] && [ -S "/run/user/`$(id -u)/docker.sock" ] &&
   ! docker info >/dev/null 2>&1; then
  export DOCKER_HOST="unix:///run/user/`$(id -u)/docker.sock"
fi </dev/null
printf '\n%s 0\n' $mark

"@
        $null = Receive-Result $session $mark
    } catch {
        Disconnect-Server $session
        throw "Could not connect to $target."
    }
    $session
}

function Disconnect-Server($Session) {
    if (-not $Session) { return }
    try { $Session.Input.Close() } catch { }
    if (-not $Session.Process.WaitForExit(5000)) { $Session.Process.Kill() }
}

function Invoke-Remote($Session, [string]$Script, [switch]$Show) {
    $mark = 'done-' + [Guid]::NewGuid().ToString('N')
    Send-Text $Session "bash -c $(Quote $Script) </dev/null 2>&1; printf '\n%s %s\n' $mark `$?`n"
    Receive-Result $Session $mark -Show:$Show
}

# Like Invoke-Remote, but stop if the command fails.
function Assert-Remote($Session, [string]$Script, [string]$Failure) {
    $result = Invoke-Remote $Session $Script
    if ($result.Code -ne 0) { throw "$Failure`n$($result.Text)" }
    $result
}

function Send-Stream($Session, [IO.Stream]$Stream, [string]$Target, [string]$Label) {
    $size = $Stream.Length
    $mark = 'done-' + [Guid]::NewGuid().ToString('N')
    # The second "cat" reads what is left if writing fails, for example on a full
    # disk. Otherwise bash would take the rest of the file for commands.
    Send-Text $Session ("head -c $size | { cat > $(Quote $Target); code=`$?; cat > /dev/null; " +
                        "exit `$code; }; printf '\n%s %s\n' $mark `$?`n")
    $buffer = New-Object byte[] 262144
    $sent = 0
    $shown = -1
    while (($count = $Stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
        $Session.Input.Write($buffer, 0, $count)
        $sent += $count
        $percent = [int][Math]::Floor(100 * $sent / $size)
        if ($Label -and $percent -ne $shown) {
            Write-Host "`r  $Label  $percent%" -NoNewline
            $shown = $percent
        }
    }
    $Session.Input.Flush()
    if ($Label) { Write-Host "`r  $Label  100%" }
    $result = Receive-Result $Session $mark
    if ($result.Code -ne 0) { throw "Could not write $Target on the server. Is the disk full?" }
}

function Send-File($Session, [string]$Path, [string]$Target) {
    $stream = [IO.File]::OpenRead($Path)
    try { Send-Stream $Session $stream $Target (Split-Path -Leaf $Path) } finally { $stream.Close() }
}

# For scripts: with Linux line endings, whatever Git made of them on Windows.
function Send-Script($Session, [string]$Text, [string]$Target) {
    $bytes = $Utf8.GetBytes($Text.Replace("`r", ''))
    $stream = New-Object IO.MemoryStream (, $bytes)
    Send-Stream $Session $stream "$Target.new" ''
    $null = Assert-Remote $Session "chmod 700 $(Quote "$Target.new") && mv -f $(Quote "$Target.new") $(Quote $Target)" `
        "Could not write $Target on the server."
}

# ---------------------------------------------------------------- server load

function Get-ServerStatus($Session, $Server) {
    $script = @'
dir=$1 image_file=$2
case $dir in "~/"*) dir=$HOME/${dir#"~/"} ;; esac
case $image_file in "~/"*) image_file=$HOME/${image_file#"~/"} ;; esac
echo "home=$HOME"
echo "linux_dir=$dir"
echo "image_file=$image_file"
echo "cpus=$(getconf _NPROCESSORS_ONLN)"
echo "load=$(cut -d' ' -f1 /proc/loadavg)"
awk '/^MemTotal/ {t=$2} /^MemAvailable/ {a=$2}
     END {printf "memory=%.0f GB free of %.0f GB\navailable=%.0f\n", a/1048576, t/1048576, a*1024}' /proc/meminfo
[ ! -d "$dir" ] || echo "disk=$(df -Ph "$dir" | awk 'NR == 2 {print $4}') free"
[ ! -f "$image_file" ] || printf 'has_file=yes\nimage_date=%s\n' "$(date -r "$image_file" +%F)"
[ ! -f "$image_file.version" ] || echo "image_version=$(cat "$image_file.version")"
if error=$(docker info 2>&1 >/dev/null); then
  echo "docker=yes"
  if created=$(docker image inspect --format '{{.Created}}' ccx-mumps 2>/dev/null); then
    echo "has_image=yes"
    echo "image_date=${created%%T*}"
  fi
  docker ps --filter label=ccx-submit --format 'job={{.Names}}  {{.Status}}'
  case $(docker info --format '{{.SecurityOptions}}' 2>/dev/null) in
    *name=rootless*)
      [ "$(loginctl show-user "$(id -un)" --property=Linger --value 2>/dev/null)" != no ] ||
        echo "stops_at_logout=yes" ;;
  esac
else
  echo "docker_error=$(printf %s "$error" | tail -1)"
fi
'@
    $script = "set -- $(Quote $Server['linux_dir']) $(Quote $Server['image_file'])`n$script"
    $status = @{ jobs = @() }
    foreach ($line in (Invoke-Remote $Session $script).Lines) {
        $key, $value = $line -split '=', 2
        if ($key -eq 'job') { $status.jobs += $value } else { $status[$key] = $value }
    }
    $load = [double]::Parse($status['load'], [Globalization.CultureInfo]::InvariantCulture)
    $status['free'] = [Math]::Max(0, [int]$status['cpus'] - [int][Math]::Round($load))
    $status
}

function Show-ServerStatus($Status) {
    Write-Host "  CPUs       $($Status['cpus']), about $($Status['free']) free (load $($Status['load']))"
    Write-Host "  Memory     $($Status['memory'])"
    if ($Status['disk']) { Write-Host "  Disk       $($Status['disk'])" }
    if ($Status.jobs) {
        Write-Host '  CalculiX   running now:'
        foreach ($job in $Status.jobs) { Write-Host "             $job" }
    } else {
        Write-Host '  CalculiX   no jobs running'
    }
}

function Read-Threads($Status, [int]$Default, [int]$Count) {
    $cpus = [int]$Status['cpus']
    $free = $Status['free']
    if ($Count -gt 1) { $question = "Threads per job (1-$cpus)" } else { $question = "Threads (1-$cpus)" }
    while ($true) {
        $answer = Read-Answer $question "$Default"
        $threads = 0
        if (-not [int]::TryParse($answer, [ref]$threads) -or $threads -lt 1 -or $threads -gt $cpus) {
            continue
        }
        if ($threads -le [Math]::Max(1, $free) -or
            (Read-YesNo "That is more than the free CPUs (about $free), so everyone's jobs will slow down. Use $threads anyway?" $false)) {
            return $threads
        }
    }
}

# ---------------------------------------------------------------------- decks

# What the script needs to know about a file. Shared files are read only once.
$FileFacts = @{}
function Get-FileFacts([string]$Path) {
    if ($FileFacts.ContainsKey($Path)) { return $FileFacts[$Path] }
    $size = (Get-Item -LiteralPath $Path).Length
    if ($size -gt 100MB) { Write-Host ("  Reading {0} ({1:N0} MB)" -f (Split-Path -Leaf $Path), ($size / 1MB)) }
    $facts = @{ inputs = @(); step = $false; abaqus = $false; converted = $false; size = $size }
    $number = 0
    $continues = $false
    # A large deck has millions of lines, so skip the numbers as quickly as possible.
    foreach ($line in [IO.File]::ReadLines($Path)) {
        $number++
        if ($line.Length -eq 0 -or ($line[0] -ne '*' -and -not $continues)) { continue }
        if ($line -match '^\*\*') {
            if ($line -match 'Generated by: Abaqus') { $facts.abaqus = $true }
            elseif ($line -match 'Converted from Abaqus to CalculiX') { $facts.converted = $true }
            continue
        }
        if ($line -match '^\*STEP\b') { $facts.step = $true }
        elseif ($line -match '^\*(PART|INSTANCE|ASSEMBLY|PREPRINT|OUTPUT\s*,\s*(FIELD|HISTORY))\b') { $facts.abaqus = $true }
        elseif ($line -match '\bINPUT\s*=\s*"?([^",]+)') { $facts.inputs += @{ name = $Matches[1].Trim(); line = $number } }
        $continues = $line.TrimEnd().EndsWith(',')
    }
    $FileFacts[$Path] = $facts
    $facts
}

# Describe a deck, with all files it reads, also from inside those files.
function Get-Deck([string]$Path) {
    $folder = Split-Path -Parent $Path
    $facts = Get-FileFacts $Path
    $name = [IO.Path]::GetFileNameWithoutExtension($Path)
    # CalculiX does not support spaces in the name of a deck.
    $deck = @{ path = $Path; name = $name; job = $name -replace '[^A-Za-z0-9._-]', '_' -replace '^-', '_'
               inputs = @(); step = $facts.step; abaqus = $facts.abaqus; converted = $facts.converted
               size = $facts.size; problem = '' }
    $queue = New-Object Collections.Generic.Queue[string]
    $queue.Enqueue($Path)
    while ($queue.Count) {
        $current = $queue.Dequeue()
        foreach ($entry in (Get-FileFacts $current).inputs) {
            if ($deck.inputs -contains $entry.name) { continue }
            $where = "$(Split-Path -Leaf $current), line $($entry.line): $($entry.name)"
            if ($entry.name -match '\\|^/|^\w:|(^|/)\.\.(/|$)') {
                $deck.problem = "$where must be in the deck's folder or below it, written like mesh/part.inp"
                return $deck
            }
            $file = Join-Path $folder $entry.name
            if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
                $deck.problem = "$where does not exist"
                return $deck
            }
            $deck.inputs += $entry.name
            $facts = Get-FileFacts $file
            $deck.size += $facts.size
            if ($facts.step) { $deck.step = $true }
            if ($facts.abaqus) { $deck.abaqus = $true }
            $queue.Enqueue($file)
        }
    }
    if ($deck.converted) { $deck.abaqus = $false }
    $deck
}

# Find the decks in a folder. $Given is the deck that you asked for, if any.
function Find-Decks([string]$Folder, [string]$Given) {
    $files = Get-ChildItem -LiteralPath $Folder -File | Where-Object { $_.Extension -eq '.inp' } | Sort-Object Name
    $all = @($files | ForEach-Object { Get-Deck $_.FullName })
    $read = @($all | ForEach-Object { $_.inputs } | ForEach-Object { [IO.Path]::GetFullPath((Join-Path $Folder $_)) })
    $decks = @()
    $jobs = @()
    foreach ($deck in $all) {
        $reason = ''
        if ($deck.path -ne $Given) {
            if ($read -contains $deck.path) { $reason = 'part of another deck' }
            elseif (-not $deck.step -and -not $deck.problem) { $reason = 'has no *STEP' }
            elseif ($deck.converted -and $deck.name -like '*_ccx' -and
                    @($all | Where-Object { "$($_.name)_ccx" -eq $deck.name }).Count) {
                $reason = 'converted from a deck in this list'
            }
        }
        if ($deck.problem) { $reason = $deck.problem }
        if ($reason) {
            Write-Note "  Left out: $($deck.name).inp ($reason)"
            continue
        }
        while ($jobs -contains $deck.job) { $deck.job += '_2' }
        $jobs += $deck.job
        $decks += $deck
    }
    , $decks
}

# Turn "1,3-5" into numbers. Returns nothing if it is not a valid choice.
function ConvertTo-Numbers([string]$Text, [int]$Count) {
    if ($Text -eq 'all') { return 1..$Count }
    $numbers = @()
    foreach ($part in $Text -split '[,\s]+') {
        if ($part -notmatch '^(\d{1,6})(?:-(\d{1,6}))?$') { return }
        $first = [int]$Matches[1]
        if ($Matches[2]) { $last = [int]$Matches[2] } else { $last = $first }
        if ($first -lt 1 -or $last -gt $Count -or $first -gt $last) { return }
        $numbers += $first..$last
    }
    $numbers | Select-Object -Unique
}

# Without a path, start with the decks in the default folder.
function Select-Decks([string]$Path, [string]$Default) {
    Write-Title 'Decks'
    $canSwitch = $false
    if (-not $Path) {
        if (-not (Test-Path -LiteralPath $Default -PathType Container)) {
            Write-Note "  The folder in decks_dir does not exist: $Default"
        } elseif (Get-ChildItem -LiteralPath $Default -File | Where-Object { $_.Extension -eq '.inp' }) {
            $Path = $Default
            $canSwitch = $true
        } else {
            Write-Host "  There are no decks in $Default"
        }
    }
    while ($true) {
        if (-not $Path) { $Path = Read-Answer 'Deck or folder (type the path, or drag it here)' '' }
        # What you drag can have quotes around it.
        $Path = $Path.Trim().Trim('"')
        $given = ''
        $folder = ''
        if ($Path -and (Test-Path -LiteralPath $Path)) {
            $full = (Resolve-Path -LiteralPath $Path).ProviderPath
            if (Test-Path -LiteralPath $full -PathType Container) {
                $folder = $full
            } elseif ($full -like '*.inp') {
                $folder = Split-Path -Parent $full
                $given = $full
            }
        }
        $decks = @()
        if ($folder) {
            $decks = Find-Decks $folder $given
            if (-not $decks.Count) { Write-Note "  There is no deck to run in $folder" }
        } elseif ($Path) {
            Write-Note "  Not an .inp file or a folder: $Path"
        }
        $Path = ''
        if (-not $decks.Count) { continue }
        Show-Decks $folder $decks
        if ($decks.Count -eq 1 -and -not $canSwitch) { return , $decks }

        $question = 'Decks to run, such as 2 or 1,3-5'
        if ($canSwitch) { $question += ', or the path of another deck or folder' }
        do {
            $answer = Read-Answer $question 'all'
            $numbers = @(ConvertTo-Numbers $answer $decks.Count)
            if ($numbers.Count) { return , @($numbers | ForEach-Object { $decks[$_ - 1] }) }
        } until ($canSwitch -and $answer -match '[\\/:.]')
        $Path = $answer
        $canSwitch = $false
    }
}

function Show-Decks([string]$Folder, $Decks) {
    Write-Host "  $Folder"
    $width = ($Decks | ForEach-Object { $_.name.Length } | Measure-Object -Maximum).Maximum + 4
    for ($i = 0; $i -lt $Decks.Count; $i++) {
        if ($Decks[$i].abaqus) { $kind = 'Abaqus' } else { $kind = 'CalculiX' }
        Write-Host ("  {0,3}  {1}  {2}" -f ($i + 1), "$($Decks[$i].name).inp".PadRight($width), $kind)
    }
}

# Mark the decks to convert.
function Set-Conversion($Decks) {
    $abaqus = @($Decks | Where-Object { $_.abaqus })
    if ($Decks.Count -eq 1 -and -not $abaqus) {
        $Decks[0].abaqus = Read-YesNo 'This looks like a CalculiX deck. Convert it from Abaqus anyway?' $false
    } elseif ($abaqus) {
        if ($Decks.Count -eq 1) { $question = 'This looks like an Abaqus deck. Convert it to CalculiX?' }
        else { $question = "$($abaqus.Count) of these $($Decks.Count) look like Abaqus decks. Convert them to CalculiX?" }
        if (-not (Read-YesNo $question $true)) { foreach ($deck in $abaqus) { $deck.abaqus = $false } }
    }
}

# The solvers in the Docker image, as CalculiX calls them. ITERATIVE CHOLESKY is not one of
# them, because it stops early: on a block with a point load it was 2 to 4 % off.
$Solvers = [ordered]@{ mumps = 'MUMPS'; spooles = 'SPOOLES'; iterative = 'ITERATIVE SCALING' }

function Read-Solver([string]$Default) {
    while ($true) {
        $answer = Read-Answer 'Solver (mumps, spooles or iterative)' $Default
        foreach ($name in $Solvers.Keys) {
            if ($name.StartsWith($answer.ToLower())) { return $name }
        }
    }
}

function Read-Parallel([int]$Default, [int]$Count, [int]$Threads, [int]$Free) {
    if ($Count -eq 1) { return 1 }
    while ($true) {
        $answer = Read-Answer "How many at the same time (1 = one after another, $Count = all together)" "$([Math]::Min($Default, $Count))"
        $number = 0
        if (-not [int]::TryParse($answer, [ref]$number) -or $number -lt 1 -or $number -gt $Count) { continue }
        if ($number -eq 1 -or $number * $Threads -le $Free -or
            (Read-YesNo "That takes $($number * $Threads) CPUs, more than the free ones (about $Free). Do it anyway?" $false)) {
            return $number
        }
    }
}

# ----------------------------------------------------------------------- main

function Select-Server($Servers, [string]$Last) {
    if (@($Servers).Count -eq 1) { return @($Servers)[0] }
    Write-Title 'Server'
    $default = 1
    $width = ($Servers | ForEach-Object { $_.name.Length } | Measure-Object -Maximum).Maximum
    for ($i = 0; $i -lt $Servers.Count; $i++) {
        if ($Servers[$i].name -eq $Last) { $default = $i + 1 }
        Write-Host ("  {0}  {1}  {2}" -f ($i + 1), $Servers[$i].name.PadRight($width), $Servers[$i]['linux_dir'])
    }
    while ($true) {
        $answer = Read-Answer 'Number' "$default"
        $number = 0
        if ([int]::TryParse($answer, [ref]$number) -and $number -ge 1 -and $number -le $Servers.Count) {
            return $Servers[$number - 1]
        }
    }
}

# Let the server download the Docker image, and load it if Docker has an older one.
function Update-Image($Session, [string]$File, [string]$Version) {
    $url = "$GitHub/ccxdocker/releases/latest/download/ccx-mumps-amd64.tar.gz"
    if ($Version) { $url = $url -replace 'latest/download', "download/$Version" }
    Write-Host '  Downloading...'
    $script = @'
file=$1 url=$2 version=$3
mkdir -p "$(dirname "$file")" || exit
if command -v curl >/dev/null; then
  curl -fsSL --connect-timeout 20 -o "$file.part" "$url"
else
  wget -nv -T 20 -t 2 -O "$file.part" "$url"
fi && mv -f "$file.part" "$file" || exit
if [ -n "$version" ]; then echo "$version" > "$file.version"; else rm -f "$file.version"; fi
# Jobs that are running keep the old image.
if docker image inspect ccx-mumps >/dev/null 2>&1; then
  docker load --input "$file" >/dev/null && docker tag ccx-mumps:amd64 ccx-mumps
fi
'@
    $null = Assert-Remote $Session "set -- $(Quote $File) $(Quote $url) $(Quote $Version)`n$script" (
        "The server could not download the image. Download it on this PC from`n$url`nand put it at $File on the server.")
}

# After an update: offer to remove the images from earlier versions of ccxdocker.
function Remove-OldImages($Session) {
    $script = @'
current=$(docker image inspect --format '{{.Id}}' ccx-mumps 2>/dev/null)
list() {
  docker images --no-trunc --filter label=org.opencontainers.image.title=ccx-mumps "$@" \
    --format '{{.ID}}|{{.Repository}}:{{.Tag}}|{{.CreatedAt}}|{{.Size}}'
}
# New versions of Docker only list images without a name if you ask for them.
{ list; list --filter dangling=true; } | sort -u |
while IFS='|' read -r id name created size; do
  [ "$id" != "$current" ] || continue
  if [ -n "$(docker ps --all --quiet --filter "ancestor=$id")" ]; then state=used; else state=old; fi
  echo "$state|$id|$name|${created%% *}|$size"
done
'@
    $images = @((Invoke-Remote $Session $script).Lines | Where-Object { $_ -match '^(used|old)\|' } | ForEach-Object {
        $state, $id, $name, $created, $size = $_ -split '\|'
        # An image loses its name when a newer one gets it.
        if ($name -match '<none>') { $name = $id; $shown = 'no name' } else { $shown = $name }
        @{ state = $state; name = $name; shown = "$shown, made on $created, $size" }
    })
    $old = @($images | Where-Object { $_.state -eq 'old' })
    if ($images.Count -gt $old.Count) {
        Write-Host '  A job still uses an older image, so that one stays until after the next update.'
    }
    if (-not $old) { return }
    Write-Host '  Older CalculiX images in Docker on this server, which no job uses:'
    foreach ($image in $old) { Write-Host "    $($image.shown)" }
    if (-not (Read-YesNo 'Remove them to save disk space?' $true)) { return }
    foreach ($image in $old) {
        $result = Invoke-Remote $Session "docker rmi $(Quote $image.name)"
        if ($result.Code -ne 0) { Write-Note "  Not removed: $($result.Lines[-1])" }
    }
}

# Make sure that the image is on the server, and offer a newer one.
function Initialize-Image($Session, $Status) {
    $file = $Status['image_file']
    $latest = Get-LatestRelease 'ccxdocker'
    if (-not $Status['has_image'] -and -not $Status['has_file']) {
        Write-Host "The Docker image is not on the server. Its place is $file"
        if (-not (Read-YesNo 'Download it (about 70 MB)?' $true)) {
            throw "Stopped. Put the image at $file yourself, or change image_file in the settings."
        }
        Update-Image $Session $file $latest
        Remove-OldImages $Session
        return
    }

    # The version of an image that DORX did not download is unknown. "kept v1.2" means that
    # you wanted to keep such an image when v1.2 was the newest.
    $version = "$($Status['image_version'])"
    $own = $version -notmatch '^v'
    $seen = $version -replace '^kept ', ''
    if (-not $latest -or ($seen -and -not (Test-Newer $latest $seen))) { return }
    if ($own) { $image = "a Docker image from $($Status['image_date']), which DORX did not download" }
    else { $image = "Docker image $version" }
    if (Read-YesNo "The server has $image. Download $latest (about 70 MB)?" $true) {
        try {
            Update-Image $Session $file $latest
            Remove-OldImages $Session
        } catch { Write-Note "  $($_.Exception.Message)`n  The jobs use the image that is there." }
    } elseif ($own) {
        $null = Invoke-Remote $Session "mkdir -p `"`$(dirname $(Quote $file))`" && echo $(Quote "kept $latest") > $(Quote "$file.version")"
        Write-Host '  DORX asks again when there is a newer one.'
    }
}

# Make sure that the job can start and that it survives the end of this connection.
# Returns $true if this window has to stay open until the job ends.
function Initialize-Server($Session, $Status) {
    if (-not $Status['disk']) {
        if (-not (Read-YesNo "$($Status['linux_dir']) does not exist on the server. Create it?" $false)) {
            throw 'Stopped. Check linux_dir in the settings.'
        }
        $null = Assert-Remote $Session "mkdir -p $(Quote $Status['linux_dir'])" 'Could not create the folder.'
    }
    Initialize-Image $Session $Status
    if ($Status['stops_at_logout']) {
        Write-Note '  Docker on this server stops when you log out, and your job with it.'
        if (Read-YesNo 'Let your programs keep running after you log out (loginctl enable-linger)?' $true) {
            if ((Invoke-Remote $Session 'loginctl enable-linger').Code -eq 0) { return $false }
            Write-Note '  The server does not allow this. An administrator can turn it on for you.'
        }
        return $true
    }
    $false
}

# Put ccx-submit on the server. Returns the folder it is in.
function Send-Tools($Session, $Email, [string]$Address) {
    $folder = (Assert-Remote $Session 'mkdir -p "$HOME/.ccx-submit/docker" && cd "$HOME/.ccx-submit" && pwd' 'Could not create ~/.ccx-submit.').Lines[-1]
    foreach ($name in 'ccx-submit', 'docker/ccx-job') {
        $path = Join-Path $PSScriptRoot "ccxdocker/$name"
        if (-not (Test-Path -LiteralPath $path)) {
            throw "$path is missing. Unpack the whole DORX zip, or in a git clone run: git submodule update --init"
        }
        Send-Script $Session ([IO.File]::ReadAllText($path)) "$folder/$name"
    }
    if ($Address -and $Email['smtp_host']) {
        $lines = @('# Written by dorx.bat, from servers.ini')
        foreach ($key in 'smtp_host', 'smtp_port', 'smtp_security') {
            if ($Email[$key]) { $lines += "$($key.ToUpper())=$($Email[$key])" }
        }
        if ($Email['from']) { $from = $Email['from'] } else { $from = $Address }
        $lines += "MAIL_FROM=$from", "MAIL_TO=$Address", ''
        Send-Script $Session ($lines -join "`n") "$folder/smtp.env"
    }
    $folder
}

# Download ccxview.html. Returns $false if that did not work.
function Get-Viewer([string]$Target) {
    Write-Host '  Downloading ccxview...'
    $folder = Join-Path ([IO.Path]::GetTempPath()) "dorx-$([Guid]::NewGuid())"
    try {
        $null = New-Item -ItemType Directory $folder
        Get-Zip $Ccxview.url $folder $Ccxview.zip_sha256
        Copy-Item -LiteralPath (Join-Path $folder 'ccxview-web/ccxview.html') "$Target.new" -Force
        Move-Item -LiteralPath "$Target.new" $Target -Force
        $true
    } catch {
        Write-Note "  This did not work: $($_.Exception.Message)"
        $false
    } finally {
        Remove-Item -LiteralPath "$Target.new" -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# What you may use ccxview for: 1-4 as in Read-ViewerUse, n for no 3D view, or '' if DORX has not
# asked yet.
function Get-ViewerUse {
    $file = Get-OwnFile 'ccxview.txt'
    if ((Test-Path -LiteralPath $file) -and [IO.File]::ReadAllText($file) -match '(?m)^use = ([1-4n])\s*$') {
        return $Matches[1]
    }
    ''
}

function Save-ViewerUse([string]$Use) {
    $text = @"
; Your answer about ccxview, the 3D view. Delete this file to answer again.
; 1 = personal, 2 = small company, 3 = non-commercial work of an institution,
; 4 = license or permission, n = no 3D view
use = $Use
date = $(Get-Date -Format 'yyyy-MM-dd')
"@
    try { [IO.File]::WriteAllText((Get-OwnFile 'ccxview.txt'), $text, $Utf8) }
    catch { Write-Note "  Your answer could not be saved: $($_.Exception.Message)" }
}

function Read-ViewerUse {
    Write-Title '3D view'
    Write-Host '  Your browser can show the results in 3D with ccxview, by Basem Rajjoub. You can use it for:'
    foreach ($use in $ViewerUses.Keys) { Write-Host "    $use  $($ViewerUses[$use])" }
    Write-Host "  Paid license: $($Ccxview.paid)"
    Write-Host "  With 1-4 you accept $($Ccxview.license)"
    do {
        $answer = Read-Answer 'Which one applies to you (1-4), or N for no 3D view?' 'N'
    } while ($answer -notmatch '^([1-4]|n|no)$')
    $answer.Substring(0, 1).ToLower()
}

# Switch the 3D view on or off. Returns if there will be one.
function Switch-View([string]$Setting, [bool]$Now) {
    if ($Now) { return $false }
    # Who chooses a viewer in servers.ini takes care of the license.
    if ($Setting -and $Setting -ne 'no') { return $true }
    $use = Get-ViewerUse
    if ($use -notmatch '^[1-4]$') {
        $use = Read-ViewerUse
        Save-ViewerUse $use
    }
    if ($use -eq 'n') { return $false }
    # The same person can also work on commercial projects.
    $use -ne '3' -or (Read-YesNo 'Make a 3D view? Only for non-commercial work.' $false)
}

# Returns the page with the viewer, which it downloads if necessary, or '' if that did not work.
function Get-ViewerPage([string]$Setting) {
    if ($Setting -and $Setting -ne 'no') { return $Setting }
    $page = Get-OwnFile 'ccxview.html'
    $there = Test-Path -LiteralPath $page
    if ($there -and (Get-Sha256 $page) -eq $Ccxview.page_sha256) { return $page }
    if (Get-Viewer $page) { return $page }
    if ($there) {
        Write-Host '  DORX uses the ccxview that is there.'
        return $page
    }
    Write-Host "  The jobs run without a 3D view. You can also download it yourself, from`n  $($Ccxview.url)"
    Write-Host "  and put its ccxview.html in $(Split-Path -Parent $page)"
    ''
}

# Put ccxview.html on the server, for a page with the results of each job. Returns its place,
# or '' if there is nothing to use.
function Send-Viewer($Session, [string]$Path, [string]$Folder) {
    if (-not $Path) { return '' }
    if (-not [IO.Path]::IsPathRooted($Path)) {
        $Path = Get-OwnFile $Path
    }
    $problem = ''
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { $problem = 'does not exist' }
    elseif (-not (Select-String -LiteralPath $Path -Pattern 'ccxview' -SimpleMatch -Quiet)) {
        $problem = 'is not the web version of ccxview'
    }
    if ($problem) {
        Write-Note "  There will be no 3D view: $Path $problem."
        return ''
    }
    $target = "$Folder/ccxview.html"
    if ("$((Invoke-Remote $Session "sha256sum $(Quote $target) 2>/dev/null").Lines)" -notmatch "^$(Get-Sha256 $Path)") {
        Send-File $Session $Path "$target.new"
        $null = Assert-Remote $Session "mv -f $(Quote "$target.new") $(Quote $target)" "Could not write $target on the server."
    }
    $target
}

function Send-Decks($Session, $Decks, [string]$Folder) {
    $sent = @{}
    foreach ($deck in $Decks) {
        $local = Split-Path -Parent $deck.path
        if ($deck.folder) {
            $target = "$Folder/$($deck.folder)"
            $null = Assert-Remote $Session "mkdir $(Quote $target)" 'Could not create a folder.'
        } else {
            $target = $Folder
        }
        Send-File $Session $deck.path "$target/$($deck.job).inp"
        foreach ($name in $deck.inputs) {
            $null = Assert-Remote $Session "mkdir -p `"`$(dirname $(Quote "$target/$name"))`"" 'Could not create a folder.'
            if ($sent[$name]) {
                # Another deck uses this file too, so it is on the server already.
                $null = Assert-Remote $Session "cp $(Quote $sent[$name]) $(Quote "$target/$name")" "Could not copy $name on the server."
            } else {
                Send-File $Session (Join-Path $local $name) "$target/$name"
                $sent[$name] = "$target/$name"
            }
        }
    }
}

# How many decks to convert at the same time. abq2ccx uses one CPU, and about 15 times the
# size of the deck in memory.
function Get-ConversionCount($Decks, $Status) {
    $largest = ($Decks | ForEach-Object { $_.size } | Measure-Object -Maximum).Maximum
    $memory = [Math]::Floor([double]$Status['available'] / (100MB + 20 * $largest))
    [int][Math]::Max(1, [Math]::Min([Math]::Min($Decks.Count, 16), [Math]::Min($Status['free'], $memory)))
}

# Convert decks, several at the same time. Shows what needs attention in the order of the
# list, and returns the result of abq2ccx for each deck.
function Invoke-Conversion($Session, $Decks, [string]$Command, [int]$Parallel, [bool]$ShowAll) {
    # The conversions go on in the background, and stop if DORX is gone.
    $script = @'
dir=$(mktemp -d) || exit
parallel=$1 dorx=$PPID; shift
convert() {
  kill -0 $dorx 2>/dev/null || exit 255
  { COMMAND "$2"; echo $? > "$dir/$1.new"; } > "$dir/$1.out" 2>&1 < /dev/null
  mv "$dir/$1.new" "$dir/$1.code"
}
export dir dorx
export -f convert
number=0
for deck; do printf '%s\0%s\0' $((number++)) "$deck"; done |
  xargs -0 -n 2 -P "$parallel" bash -c 'convert "$@"' - > /dev/null 2>&1 &
echo "$!|$dir"
'@
    $paths = ($Decks | ForEach-Object { Quote "$($_.prefix)$($_.source)" }) -join ' '
    $script = "set -- $Parallel $paths`n" + $script.Replace('COMMAND', $Command)
    $process, $folder = (Assert-Remote $Session $script 'Could not start the conversion.').Lines[-1] -split '\|', 2
    if ($Parallel -gt 1) { Write-Host "  Converting $($Decks.Count) decks, $Parallel at the same time" }
    for ($i = 0; $i -lt $Decks.Count; $i++) {
        $file = Quote "$folder/$i"
        $result = Invoke-Remote $Session ("while [ ! -f $file.code ] && kill -0 $process 2>/dev/null; do sleep 0.2; done; " +
                                          "cat $file.out; exit `$(cat $file.code || echo 1)")
        Show-Conversion $Decks[$i] $result $ShowAll
        $result
    }
    $null = Invoke-Remote $Session "rm -rf $(Quote $folder)"
}

# Show what needs attention.
function Show-Conversion($Deck, $Result, [bool]$ShowAll) {
    $show = $ShowAll -or $Result.Code -ne 0
    if (-not $ShowAll) { Write-Host "  $($Deck.name)" -ForegroundColor White }
    $explained = $Result.Code -ne 3
    foreach ($line in $Result.Lines) {
        if ($line -match '^(Warnings \(|Reduced physics)') { $explained = $true }
        # The notes only matter if they are the only explanation of what was left out.
        if ($line -match '^Notes \(' -and $explained) { break }
        if ($show) { Write-Host "  $line" }
    }
    if ($Result.Code -ne 0 -and $Result.Code -ne 3) {
        Write-Note "  $($Deck.name) could not be converted"
    } elseif (-not $show) { Write-Host '  Converted without warnings.' }
}

# Convert the Abaqus decks. Returns the decks to run.
function Convert-Decks($Session, $Decks, [string]$Submit, $Status) {
    $abaqus = @($Decks | Where-Object { $_.abaqus })
    foreach ($deck in $abaqus) {
        $deck.source = $deck.job
        $deck.job += '_ccx'
    }
    $parallel = Get-ConversionCount $abaqus $Status
    $results = @(Invoke-Conversion $Session $abaqus "$Submit --convert" $parallel ($Decks.Count -eq 1))
    $failed = @()
    $warned = @()
    for ($i = 0; $i -lt $abaqus.Count; $i++) {
        if ($results[$i].Code -eq 3) { $warned += $abaqus[$i] }
        elseif ($results[$i].Code -ne 0) { $failed += $abaqus[$i].name }
    }
    Write-Host '  All messages of the conversion are in *_ccx.log, next to the converted deck.'
    if ($warned) {
        Write-Host "The conversion of $(($warned | ForEach-Object { $_.name }) -join ', ') gave warnings, see above."
        do {
            $answer = Read-Answer 'Run anyway (Y), not (N), or approximate what CalculiX does not have (A)?' 'N'
        } while ($answer -notmatch '^(y|yes|n|no|a)$')
        $run = $answer -match '^y'
        if ($answer -eq 'a') {
            $parallel = Get-ConversionCount $warned $Status
            $results = @(Invoke-Conversion $Session $warned "$Submit --convert --approximate" $parallel ($Decks.Count -eq 1))
            for ($i = 0; $i -lt $warned.Count; $i++) {
                if ($results[$i].Code -ne 0 -and $results[$i].Code -ne 3) { $failed += $warned[$i].name }
            }
            if (@($results | Where-Object { $_.Text.Contains('[APPROX]') })) {
                Write-Host '  What says [APPROX] is a simpler model than yours, so its results differ from Abaqus.'
            } else {
                Write-Host '  There is no approximation for this, so the same things are left out.'
            }
            $run = Read-YesNo 'Run it like this?' $false
        }
        if (-not $run) { $failed += $warned | ForEach-Object { $_.name } }
    }
    , @($Decks | Where-Object { $failed -notcontains $_.name })
}

# Write the solver in the copy of the decks on the server: CalculiX has no other way to
# choose one. A deck without SOLVER= already uses MUMPS.
function Set-Solver($Session, $Decks, [string]$Folder, [string]$Solver) {
    $script = @'
cd "$1" && solver=$2 && shift 2 || exit
steps='STATIC|DYNAMIC|FREQUENCY|BUCKLE|VISCO|HEAT *TRANSFER|MODAL *DYNAMIC|STEADY *STATE *DYNAMICS'
steps="^\*($steps|(UN)?COUPLED *TEMPERATURE-DISPLACEMENT|GREEN|SUBSTRUCTURE *GENERATE|ELECTROMAGNETICS)"
for file; do
  found=$(grep -iE "$steps *(,|.?$)" "$file" | grep -ioE 'SOLVER *= *[^,[:cntrl:]]*' |
          sed 's/.*= *//; s/ *$//' | tr a-z A-Z | sort -u | grep -vxF "$solver")
  [ "$solver" != MUMPS ] || [ -n "$found" ] || continue
  sed -i -E "/$steps *(,|.?$)/I { s/, *SOLVER *=[^,[:cntrl:]]*//I; s/^([^,[:cntrl:]]*[^,[:cntrl:] ]) */\1, SOLVER=$solver/ }" "$file" || exit
  [ -z "$found" ] || echo "$file: $solver instead of" $found
done
exit 0
'@
    $files = @()
    foreach ($deck in $Decks) {
        $files += "$($deck.prefix)$($deck.job).inp"
        # A converted deck has its included files in it.
        if (-not $deck.abaqus) { $files += $deck.inputs | ForEach-Object { "$($deck.prefix)$_" } }
    }
    $names = ($files | ForEach-Object { Quote $_ }) -join ' '
    $result = Assert-Remote $Session "set -- $(Quote $Folder) $(Quote $Solver) $names`n$script" 'Could not set the solver.'
    foreach ($line in $result.Lines) { Write-Host "  $line" }
}

# Returns the address, or '' for no email, and if there is one email for all jobs.
function Read-Email([string]$Default, [bool]$OneEmail, [int]$Count) {
    if ($Count -eq 1) { $question = 'Email address for a message when the job ends, or N for none' }
    else { $question = 'Email address for messages about the jobs, or N for none' }
    do {
        $address = Read-Answer $question $Default
    } while ($address -and $address -ne 'n' -and $address -notmatch '^\S+@\S+$')
    if (-not $address -or $address -eq 'n') { return '', $false }
    if ($Count -eq 1) { return $address, $false }
    if ($OneEmail) { $default = 'A' } else { $default = 'E' }
    do {
        $answer = Read-Answer 'An email when each job ends (E), or one when all have ended (A)?' $default
    } while ($answer -notmatch '^[ea]$')
    $address, ($answer -eq 'a')
}

function Get-EmailText($Choices, [int]$Count) {
    if (-not $Choices.to) { 'none' }
    elseif ($Count -eq 1) { "$($Choices.to), when it has ended" }
    elseif ($Choices.one_email) { "$($Choices.to), when all have ended" }
    else { "$($Choices.to), when each job ends" }
}

# Submit the decks. Choices is what Get-Choices returns, with the changes of the user.
# Returns the folder with the results, as Windows sees it if possible.
function Submit-Jobs($Session, $Server, $Status, $Decks, $Choices, $Email) {
    $address = $Choices.to
    $count = $Decks.Count
    $emailText = Get-EmailText $Choices $count

    $stayOpen = Initialize-Server $Session $Status
    $tools = Send-Tools $Session $Email $address

    Write-Title 'Upload'
    # Several decks get a folder each: CalculiX uses the same name in every job for
    # some files, so jobs that run at the same time must not share a folder.
    if ($Decks.Count -eq 1) {
        $name = $Decks[0].job
    } else {
        $name = (Split-Path -Leaf (Split-Path -Parent $Decks[0].path)) -replace '[^A-Za-z0-9._-]', '_' -replace '^-', '_'
        if ($name -match '^_*$') { $name = 'jobs' }
    }
    foreach ($deck in $Decks) {
        if ($Decks.Count -eq 1) { $deck.folder = ''; $deck.prefix = '' }
        else { $deck.folder = $deck.job; $deck.prefix = "$($deck.job)/" }
    }
    $name += "_$(Get-Date -Format 'yyyyMMdd-HHmmss')"
    $folder = "$($Status['linux_dir'].TrimEnd('/'))/$name"
    $null = Assert-Remote $Session "mkdir $(Quote $folder)" 'Could not create the folder for the job.'
    $shown = $folder
    $windows = ''
    if ($Server['windows_dir']) {
        $windows = "$($Server['windows_dir'].TrimEnd('\'))\$name"
        $shown = $windows
        if (-not (Test-Path -LiteralPath $windows)) {
            Write-Note "  This PC cannot see $windows.`n  The job can still run, but check linux_dir and windows_dir in the settings."
        }
    }
    Send-Decks $Session $Decks $folder
    $viewer = ''
    if ($Choices.view) { $viewer = Send-Viewer $Session (Get-ViewerPage $Server['viewer']) $tools }

    $submit = "cd $(Quote $folder) && $(Quote "$tools/ccx-submit") --image-file $(Quote $Status['image_file'])"
    if ($Server['unload_image'] -eq 'yes') { $unload = ' --unload' } else { $unload = '' }
    $started = $false
    try {
        if (@($Decks | Where-Object { $_.abaqus })) {
            Write-Title 'Convert'
            $Decks = Convert-Decks $Session $Decks $submit $Status
            if (-not $Decks.Count) { throw "Stopped: there is nothing to run. The decks are in $shown" }
        }

        Write-Title 'Start'
        Set-Solver $Session $Decks $folder $Solvers[$Choices.solver]
        $command = "$submit$unload --threads $($Choices.threads) --parallel $([Math]::Min($Choices.parallel, $count))"
        if ($viewer) { $command += " --viewer $(Quote $viewer)" }
        if ($Choices.paraview) { $command += ' --paraview' }
        if ($Server['memory']) { $command += " --memory $(Quote $Server['memory'])" }
        if ($windows) {
            # If the conversion left one of several decks, that one still has its own folder.
            if ($Decks.Count -eq 1 -and $Decks[0].folder) { $linked = "$windows\$($Decks[0].folder)" }
            else { $linked = $windows }
            $command += " --windows-folder $(Quote $linked)"
        }
        if (-not $address) {
            $command += ' --no-email'
        } else {
            $command += " --to $(Quote $address)"
            if ($Choices.one_email -and $count -gt 1) { $command += ' --one-email' }
            if ($Email['smtp_host']) { $command += " --config $(Quote "$tools/smtp.env")" }
        }
        $paths = @($Decks | ForEach-Object { "$($_.prefix)$($_.job)" })
        $result = Invoke-Remote $Session "$command $(($paths | ForEach-Object { Quote $_ }) -join ' ')"
        $summary = ''
        $stop = ''
        foreach ($line in $result.Lines) {
            if ($line -match '^Started (.+)') { $summary = $Matches[1] }
            if ($line -match '^  stop: +(.+)') { $stop = $Matches[1] }
            if ($line -match 'too old to make a page') { $viewer = '' }
            # The advice about logging out was already given by Initialize-Server.
            if ($line -notmatch '^(Started |  (follow|stop|list): |.*this job stops when you log out|To keep jobs running)') {
                Write-Host "  $line"
            }
        }
        if ($result.Code -ne 0 -or -not $stop) { throw "Nothing was started. The decks are in $shown" }
        $started = $true
    } finally {
        if (-not $started -and $unload) {
            try { $null = Invoke-Remote $Session "$(Quote "$tools/ccx-submit") --unload" } catch { }
        }
    }

    if ($Decks.Count -gt 1) { $each = ' each' } else { $each = '' }
    Write-Host "  Started $summary on $($Server.name), with $($Choices.threads) thread(s)$each." -ForegroundColor Green
    Write-Host "  Results  $shown"
    if ($viewer) { Write-Host '  3D view  *.html, next to each deck when it has ended' }
    Write-Host '  Logs     *.ccx.log, next to each deck'
    Write-Host "  Stop     $StopHint"
    Write-Host "           or on the server: $stop"
    if ($address) { Write-Host "  Email    to $emailText" }

    if ($stayOpen) { Wait-Submission $Session $stop $paths[-1] }
    $shown
}

# Docker on some servers stops when you log out, so stay until everything has ended. Stop is the
# command that stops the submission, and Path is its last deck.
function Wait-Submission($Session, [string]$Stop, [string]$Path) {
    Write-Note '  Keep this window open until everything has ended. Closing it stops the jobs.'
    if ($Stop -match '^kill (\d+)$') {
        $wait = "while grep -qsa ccx-submit /proc/$($Matches[1])/cmdline; do sleep 2; done"
    } else {
        $wait = "$($Stop -replace '^docker stop', 'docker wait'); " +
                "while pgrep -u `"`$(id -u)`" -f $(Quote "[.]ccx-submit/ccx-submit .*$Path`$"); do sleep 2; done"
    }
    $null = Invoke-Remote $Session $wait
    Write-Host '  Everything has ended.'
}

# ------------------------------------------------------------- view and stop jobs

# The jobs that run, and the other decks of their submissions.
function Get-Jobs($Session, $Status) {
    $script = @'
dir=$(cd "$1" 2>/dev/null && pwd -P)
echo "dir|$dir"
# In rootless Docker you are user 0 inside the container, and nobody else has jobs there.
user=$(id -u)
case $(docker info --format '{{.SecurityOptions}}' 2>/dev/null) in *name=rootless*) user=0 ;; esac
jobs=$(docker ps --quiet --filter label=ccx-submit) || exit
[ -z "$jobs" ] || docker inspect --format '{{.Name}}|{{.Config.User}}|{{.State.StartedAt}}|{{index .Config.Cmd 2}}|{{range .Mounts}}{{if eq .Destination "/work"}}{{.Source}}{{end}}{{end}}' $jobs 2>/dev/null |
while IFS='|' read -r name owner start job folder; do
  if [ "${owner%%:*}" = "$user" ]; then owner=me; else owner=other; fi
  progress=$(LC_ALL=C awk '$1 ~ /^[0-9]+$/ && NF >= 7 { text = sprintf("step %d, increment %d, time %g", $1, $2, $5) }
                           END { print text }' "$folder/$job.sta" 2>/dev/null)
  echo "running|${name#/}|$owner|$(($(date +%s) - $(date -d "$start" +%s)))|$progress|$folder/$job"
done
# A submission of several decks has a process that starts them in turn. Its command has all decks.
command_of() { tr '\0' '\n' 2>/dev/null < "/proc/$1/cmdline"; }
for pid in $(pgrep -u "$(id -u)" -f ccx-submit); do
  parent=$(awk '/^PPid/ { print $2 }' "/proc/$pid/status" 2>/dev/null) && folder=$(readlink "/proc/$pid/cwd") || continue
  [ "$(command_of "$pid")" != "$(command_of "$parent")" ] || continue
  decks=()
  while IFS= read -r deck; do
    deck=${deck%.inp}
    case $deck in /*) ;; *) deck=$folder/$deck ;; esac
    [ ! -f "$deck.inp" ] || decks+=("$deck")
  done < <(command_of "$pid")
  [ ${#decks[@]} -gt 1 ] || continue
  for deck in "${decks[@]}"; do
    end=$(sed -nE 's/^ccx-job: .* ((finished|FAILED|STOPPED).* after .*)/\1/p' "$deck.ccx.log" 2>/dev/null | tail -1)
    echo "deck|$pid|$end|$deck"
  done
done
exit 0
'@
    $result = Assert-Remote $Session "set -- $(Quote $Status['linux_dir'])`n$script" 'Could not get the list of jobs.'
    $top = ''
    $running = [ordered]@{}
    $jobs = @()
    foreach ($line in $result.Lines) {
        $kind, $rest = $line -split '\|', 2
        if ($kind -eq 'dir') {
            $top = $rest
        } elseif ($kind -eq 'running') {
            $container, $owner, $seconds, $progress, $path = $rest -split '\|', 5
            if (-not $progress) { $progress = 'no increment yet' }
            $time = Format-Duration $seconds
            $running[$path] = @{ path = $path; state = 'running'; container = $container; mine = $owner -eq 'me'; queue = ''
                                 time = $time; progress = $progress; text = "$time  $progress" }
        } elseif ($kind -eq 'deck') {
            $queue, $end, $path = $rest -split '\|', 3
            if ($running.Contains($path)) {
                $job = $running[$path]
                $job.queue = $queue
                $running.Remove($path)
            } elseif ($end) {
                $job = @{ path = $path; state = 'ended'; mine = $true; queue = $queue; time = ''; progress = $end; text = $end }
            } else {
                $job = @{ path = $path; state = 'waiting'; mine = $true; queue = $queue; time = ''; progress = ''; text = 'waiting' }
            }
            $jobs += $job
        }
    }
    $jobs += @($running.Values)
    foreach ($job in $jobs) {
        # The folder below linux_dir, if it is in there.
        $job.name = ($job.path -split '/')[-1]
        $job.folder = $job.path.Substring(0, $job.path.Length - $job.name.Length - 1)
        $job.below = ''
        if ($top -and $job.folder.StartsWith("$top/", [StringComparison]::Ordinal)) { $job.below = $job.folder.Substring($top.Length + 1) }
    }
    , $jobs
}

function Format-Duration([int]$Seconds) {
    if ($Seconds -lt 60) { return "$Seconds s" }
    $minutes = [int][Math]::Floor($Seconds / 60)
    if ($minutes -lt 60) { return "$minutes min" }
    "$([Math]::Floor($minutes / 60)) h $($minutes % 60) min"
}

# Show the jobs, and stop those that you choose. Returns $true to go to another server.
function Watch-Jobs($Session, $Server, $Status, [bool]$CanSwitch) {
    while ($true) {
        $jobs = Get-Jobs $Session $Status
        Write-Title "Jobs on $($Server.name), $(Get-Date -Format 'HH:mm:ss')"
        $choices = @($jobs | Where-Object { $_.state -ne 'ended' })
        if (-not $choices) { Write-Host '  No CalculiX jobs are running.' }
        $question = 'Enter to refresh, '
        if ($choices) { $question = "Number of a job to see more or stop it, $question" }
        if ($CanSwitch) { $question += 'S for another server, ' }
        $question += 'or Q to close'
        if ($jobs) {
            $names = ($jobs | ForEach-Object { $_.name.Length } | Measure-Object -Maximum).Maximum
            $texts = ($jobs | ForEach-Object { $_.text.Length } | Measure-Object -Maximum).Maximum
            $number = 0
            foreach ($job in $jobs) {
                $shown = ''
                if ($job.state -ne 'ended') { $number++; $shown = $number }
                if ($job.below) { $place = $job.below } else { $place = $job.folder }
                # With several decks, each has a folder with its own name in that of the submission.
                $place = $place -replace "/$([regex]::Escape(($job.name -replace '_ccx$', '')))$", ''
                Write-Host ('  {0,3}  {1}  {2}  {3}' -f $shown, $job.name.PadRight($names), $job.text.PadRight($texts), $place)
            }
        }
        $answer = Read-Answer $question ''
        if ($answer -eq 'q') { return $false }
        if ($answer -eq 's' -and $CanSwitch) { return $true }
        $number = @(ConvertTo-Numbers $answer $choices.Count)
        if ($answer -ne 'all' -and $number.Count -eq 1) { Show-Job $Session $Server $choices[$number[0] - 1] $choices }
    }
}

# The folder of a job as Windows sees it, or else as the server sees it.
function Get-JobPlace($Server, $Job) {
    if (-not $Job.below -or -not $Server['windows_dir']) { return $Job.folder }
    "$($Server['windows_dir'].TrimEnd('\'))\$($Job.below.Replace('/', '\'))"
}

# The jobs of the same submission that have not ended.
function Get-Submission($Job, $Jobs) {
    , @($Jobs | Where-Object { $Job.queue -and $_.queue -eq $Job.queue -and $_.state -ne 'ended' })
}

# Stop a job, or its whole submission. Returns $false if that did not work.
function Stop-Jobs($Session, $Job, $Jobs, [bool]$Whole) {
    if (-not $Whole) {
        $script = "docker stop $(Quote $Job.container) >/dev/null"
    } else {
        # The process stops the jobs that run, and starts no others. It ends after its last email;
        # until then, Get-Jobs would still show the others as waiting.
        $waits = @((Get-Submission $Job $Jobs) | Where-Object { $_.state -eq 'running' } |
            ForEach-Object { "docker wait $(Quote $_.container) >/dev/null 2>&1; " })
        $alive = "grep -qs ccx-submit /proc/$($Job.queue)/cmdline"
        $script = "$alive && kill $($Job.queue) || exit; $(-join $waits)" +
                  "for i in {1..40}; do $alive || break; sleep 0.5; done; exit 0"
    }
    (Invoke-Remote $Session $script).Code -eq 0
}

function Show-Job($Session, $Server, $Job, $Jobs) {
    Write-Title $Job.name
    Write-Host "  Folder  $(Get-JobPlace $Server $Job)"
    if ($Job.state -eq 'running') {
        Write-Host '  The last lines of its log:'
        $log = Invoke-Remote $Session "tail -n 12 $(Quote "$($Job.path).ccx.log")"
        foreach ($line in $log.Lines) { Write-Host "    $line" }
    }
    if (-not $Job.mine) {
        Write-Note '  This is a job of someone else, so you cannot stop it here.'
        return
    }
    $all = Get-Submission $Job $Jobs
    $answer = 'n'
    if ($Job.state -eq 'waiting') {
        if (Read-YesNo "This job has not started. Stop its whole submission, $($all.Count) job(s)?" $false) { $answer = 's' }
    } elseif ($all.Count -gt 1) {
        do {
            $answer = Read-Answer "Stop this job (J), its whole submission of $($all.Count) jobs (S), or nothing (N)?" 'N'
        } while ($answer -notmatch '^[jsn]$')
    } elseif (Read-YesNo 'Stop this job?' $false) { $answer = 'j' }
    if ($answer -eq 'n') { return }

    Write-Host '  Stopping. This can take a minute...'
    if (Stop-Jobs $Session $Job $Jobs ($answer -eq 's')) {
        Write-Host '  Stopped. The results up to now are still in the folder.' -ForegroundColor Green
    } else {
        Write-Note '  It could not be stopped. Perhaps it has just ended.'
    }
}

# Connect to the server of your choice. Returns the server and its status.
function Open-Server($Servers, [string]$Last, [bool]$ShowStatus) {
    while ($true) {
        $server = Select-Server $Servers $Last
        Write-Title "Connecting to $($server.name)"
        try {
            $script:session = Connect-Server $server
        } catch {
            Write-Note "  $($_.Exception.Message)"
            if (Read-YesNo 'Try again?' $true) { continue }
            throw 'Stopped.'
        }
        $status = Get-ServerStatus $script:session $server
        if ($ShowStatus) { Show-ServerStatus $status }
        if ($status['docker']) { return $server, $status }
        Write-Note "  Docker does not work on this server: $($status['docker_error'])"
        if (-not (Read-YesNo 'Choose another server?' $true)) { throw 'Stopped.' }
        Close-Server
    }
}

function Close-Server {
    Disconnect-Server $script:session
    $script:session = $null
}

# The lines of the overview: a name and a text.
function Get-Overview($Server, $Status, $Decks, $Choices, [bool]$CanSwitch) {
    $count = $Decks.Count
    $abaqus = @($Decks | Where-Object { $_.abaqus }).Count
    if ($count -eq 1) {
        $text = "$($Decks[0].name).inp"
        if ($abaqus) { $text += ', to convert from Abaqus' }
    } else {
        $text = "$count selected"
        if ($abaqus) { $text += ", $abaqus to convert from Abaqus" }
    }
    , @('Decks', $text)
    if ($CanSwitch) { , @('Server', "$($Server.name), about $($Status['free']) of $($Status['cpus']) CPUs free") }
    $text = "$($Choices.threads)"
    $parallel = [Math]::Min($Choices.parallel, $count)
    if ($count -gt 1) {
        if ($parallel -eq 1) { $text += ' each, one job after another' }
        else { $text += " each, $parallel jobs at the same time" }
    }
    , @('Threads', $text)
    , @('Solver', $Choices.solver.ToUpper())
    $text = 'no'
    if ($Choices.view) {
        $text = 'yes'
        if ("$($Server['viewer'])" -match '^(no)?$' -and (Get-ViewerUse) -eq '3') { $text += ', this is non-commercial work' }
    }
    , @('3D view', $text)
    if ($Choices.paraview) { $text = 'yes' } else { $text = 'no' }
    , @('ParaView', $text)
    , @('Email', (Get-EmailText $Choices $count))
}

# Show the overview. Returns the name of the line to change, or '' to start.
function Read-Overview($Lines) {
    Write-Title 'Overview'
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        Write-Host ('  {0}  {1}  {2}' -f ($i + 1), $Lines[$i][0].PadRight(8), $Lines[$i][1])
    }
    while ($true) {
        $answer = Read-Answer 'Enter to start, a number to change something, or Q to quit' ''
        if (-not $answer) { return '' }
        if ($answer -eq 'q') { throw 'Stopped.' }
        $number = 0
        if ([int]::TryParse($answer, [ref]$number) -and $number -ge 1 -and $number -le $Lines.Count) {
            return $Lines[$number - 1][0]
        }
    }
}

# Another script can use the functions, with: . dorx.ps1 -Load
if ($Load) {
    # These would keep their type, also if that script uses $deck for something else.
    Remove-Variable Deck, Load
    return
}

$session = $null
$exitCode = 0
if (-not $env:DORX_UPDATED -and (Update-Dorx)) {
    $env:DORX_UPDATED = 'yes'
    & $PSCommandPath -Deck $Deck -Config $Config
    exit $LASTEXITCODE
}
Show-Splash
try {
    $settings = Read-Settings $Config
    if (-not (Get-Command ssh -CommandType Application -ErrorAction SilentlyContinue)) {
        throw "ssh was not found. In Windows Settings, add the optional feature 'OpenSSH Client'."
    }
    $several = $settings.servers.Count -gt 1
    $last = Read-Last
    if (-not $Deck) {
        do { $answer = Read-Answer 'Submit decks (S), or see and stop your jobs (J)?' 'S' } while ($answer -notmatch '^[sj]$')
        if ($answer -eq 'j') {
            do {
                Close-Server
                $server, $status = Open-Server $settings.servers $last.server $false
            } while (Watch-Jobs $session $server $status $several)
            exit 0
        }
    }
    $decks = Select-Decks $Deck $settings.decks_dir
    $changed = @{}
    $server, $status = Open-Server $settings.servers $last.server $true
    if (-not $server['viewer'] -and -not (Get-ViewerUse)) { $changed.view = Switch-View '' $false }
    $choices = Get-Choices $server $status $settings.email $last $changed
    while ($change = Read-Overview @(Get-Overview $server $status $decks $choices $several)) {
        switch ($change) {
            'Decks' {
                $decks = Select-Decks '' (Split-Path -Parent $decks[0].path)
                Set-Conversion $decks
            }
            'Server' {
                Close-Server
                $server, $status = Open-Server $settings.servers $server.name $true
                # The threads depend on the server.
                $changed.Remove('threads')
                $changed.Remove('parallel')
                $choices = Get-Choices $server $status $settings.email $last $changed
            }
            'Threads' {
                $changed.threads = Read-Threads $status $choices.threads $decks.Count
                if ($decks.Count -gt 1) {
                    $changed.parallel = Read-Parallel $choices.parallel $decks.Count $changed.threads $status['free']
                } else {
                    # An earlier choice may take too many CPUs with this number of threads.
                    $changed.Remove('parallel')
                    $choices.parallel = 1
                }
            }
            'Solver' { $changed.solver = Read-Solver $choices.solver }
            '3D view' { $changed.view = Switch-View $server['viewer'] $choices.view }
            'ParaView' { $changed.paraview = -not $choices.paraview }
            'Email' {
                $address = $choices.to
                if (-not $address) { $address = "$($settings.email['to'])" }
                $changed.to, $one = Read-Email $address $choices.one_email $decks.Count
                if ($changed.to -and $decks.Count -gt 1) { $changed.one_email = $one }
            }
        }
        foreach ($key in $changed.Keys) { $choices[$key] = $changed[$key] }
    }
    Save-Last $last $server.name $changed
    $null = Submit-Jobs $session $server $status $decks $choices $settings.email
} catch {
    Write-Host "`n$($_.Exception.Message)" -ForegroundColor Red
    $exitCode = 1
} finally {
    Disconnect-Server $session
}
exit $exitCode
