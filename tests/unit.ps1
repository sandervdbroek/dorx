# Test parts of dorx.ps1 against the server that end_to_end.py has set up.
param([string]$Script)
Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
"PowerShell $($PSVersionTable.PSVersion)"
$ast = [Management.Automation.Language.Parser]::ParseFile($Script, [ref]$null, [ref]$null)
foreach ($function in $ast.FindAll({ $args[0] -is [Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    . ([scriptblock]::Create($function.Extent.Text))
}
# The version of ccxview that dorx.ps1 downloads.
. ([scriptblock]::Create($ast.Find({ $args[0] -is [Management.Automation.Language.AssignmentStatementAst] -and
    $args[0].Left.Extent.Text -eq '$Ccxview' }, $false).Extent.Text))
$Solvers = @{ mumps = 'MUMPS'; spooles = 'SPOOLES'; iterative = 'ITERATIVE SCALING' }
$Utf8 = New-Object Text.UTF8Encoding $false
$FileFacts = @{}
$script:failed = 0
function Check($Name, $Ok) {
    if ($Ok) { "ok  $Name" } else { "BAD $Name"; $script:failed++ }
}
$folder = Join-Path ([IO.Path]::GetTempPath()) ([Guid]::NewGuid())
$null = New-Item -ItemType Directory $folder

$session = Connect-Server @{ name = 'test'; host = '127.0.0.1'; user = 'jdoe'; port = '2222' }
$result = Invoke-Remote $session "echo 'a b'; printf 'caf\303\251'; exit 7"
Check 'output and exit code' ($result.Code -eq 7 -and $result.Lines.Count -eq 2 -and $result.Lines[1] -eq "caf$([char]233)")
Check 'no output' ((Invoke-Remote $session 'true').Lines.Count -eq 0)
$text = 'it''s $HOME "x" \ `date` *'
Check 'quotes' ((Invoke-Remote $session "printf %s $(Quote $text)").Text -ceq $text)

$file = Join-Path $folder 'big.bin'
$data = New-Object byte[] 52428801
(New-Object Random 1).NextBytes($data)
[IO.File]::WriteAllBytes($file, $data)
Send-File $session $file '/tmp/big.bin'
$sum = (Invoke-Remote $session 'sha256sum < /tmp/big.bin').Text.Split(' ')[0]
Check 'a large binary file arrives unchanged' ($sum -eq (Get-FileHash $file).Hash.ToLower())

$file = Join-Path $folder 'evil.inp'
[IO.File]::WriteAllText($file, "touch /tmp/ran-from-deck`n" * 200000)
foreach ($target in '/dev/full', '/no/such/folder/x', '/root/x') {
    try { Send-File $session $file $target; $message = '' } catch { $message = $_.Exception.Message }
    $result = Invoke-Remote $session 'ls /tmp/ran-from-deck 2>/dev/null; echo alive'
    Check "failure to write $target is reported and the deck is not run as a script" (
        $message -like 'Could not write*' -and $result.Text -eq 'alive')
}

[IO.File]::WriteAllText((Join-Path $folder 'empty.inp'), '')
$file = Join-Path $folder 'deck.inp'
[IO.File]::WriteAllText($file, "*Heading`r`n** *INCLUDE, INPUT=comment.inp`r`n*Include,`r`n input = `"empty.inp`"`r`n")
$deck = Get-Deck $file
Check 'include on the next line, and one in a comment' (
    $deck.inputs.Count -eq 1 -and $deck.inputs[0] -eq 'empty.inp' -and -not $deck.problem)

# The same cards as people write them, and one that only looks like a step.
$cards = "*STATIC`r`n*Static, solver = Pardiso, Direct`r`n*HEAT TRANSFER,STEADY STATE`n*DYNAMIC, EXPLICIT`n** *STATIC`n*STATICS OF A BEAM, X`n1, 2`n*FREQUENCY , SOLVER=MUMPS`n"
$expected = "*STATIC, SOLVER=SPOOLES`r`n*Static, SOLVER=SPOOLES, Direct`r`n*HEAT TRANSFER, SOLVER=SPOOLES,STEADY STATE`n*DYNAMIC, SOLVER=SPOOLES, EXPLICIT`n** *STATIC`n*STATICS OF A BEAM, X`n1, 2`n*FREQUENCY, SOLVER=SPOOLES`n"
$file = Join-Path $folder 'steps.inp'
[IO.File]::WriteAllText($file, $cards)
$null = Invoke-Remote $session 'rm -rf "/tmp/a b"; mkdir "/tmp/a b"'
foreach ($name in 'x.inp', 'mesh.inp') { Send-File $session $file "/tmp/a b/$name" }
$decks = @(@{ prefix = ''; job = 'x'; abaqus = $false; inputs = @('mesh.inp') })
$shown = Set-Solver $session $decks '/tmp/a b' 'SPOOLES' 6>&1 | Out-String
foreach ($name in 'x.inp', 'mesh.inp') {
    $result = Invoke-Remote $session "base64 -w0 '/tmp/a b/$name'"
    $now = $Utf8.GetString([Convert]::FromBase64String($result.Text.Trim()))
    Check "the solver is set in every step of $name" ($now -ceq $expected)
    Check "the solvers that were in $name are shown" ($shown -like "*${name}: SPOOLES instead of MUMPS PARDISO*")
}
[IO.File]::WriteAllText($file, "*STATIC`r`n*STATIC, SOLVER=MUMPS`r`n")
Send-File $session $file '/tmp/a b/x.inp'
$decks[0].inputs = @()
$null = Set-Solver $session $decks '/tmp/a b' 'MUMPS' 6>&1
Check 'a deck that already uses MUMPS does not change' (
    (Invoke-Remote $session "sha256sum < '/tmp/a b/x.inp'").Text.Split(' ')[0] -eq (Get-FileHash $file).Hash.ToLower())

foreach ($case in @('all', '1 2 3 4 5'), @('2', '2'), @('1,3-5', '1 3 4 5'), @('3 1', '3 1'), @('2,2-3', '2 3'),
                  @('0', ''), @('6', ''), @('4-2', ''), @('1,x', ''), @('1-99999999', ''), @('', '')) {
    Check "choice '$($case[0])'" ("$(ConvertTo-Numbers $case[0] 5)" -eq $case[1])
}
$Config = Join-Path $folder 'servers.ini'
$null = New-Item $Config
[IO.File]::WriteAllText((Join-Path $folder 'other.html'), '<title>something else</title>')
$place = Send-Viewer $session 'other.html' '/tmp/a b' 6>&1
Check 'a page that is not ccxview is refused' ("$place" -like '*other.html is not the web version of ccxview*')
$place = Send-Viewer $session 'none.html' '/tmp/a b' 6>&1
Check 'a viewer that does not exist is reported' ("$place" -like '*none.html does not exist*')
foreach ($text in 'ccxview 1', 'ccxview 2') {
    [IO.File]::WriteAllText((Join-Path $folder 'my viewer.html'), $text)
    $place = @(Send-Viewer $session 'my viewer.html' '/tmp/a b' 6>$null)[-1]
    Check "the server gets $text" ((Invoke-Remote $session "cat $(Quote $place)").Text -ceq $text)
}

# The question about ccxview, with the answers from a list instead of the keyboard.
$script:answers = @()
function Read-Host([string]$Question) {
    if (-not $script:answers.Count) { throw "not expected: $Question" }
    $script:question = $Question
    $script:answers[0]
    $script:answers = @($script:answers | Select-Object -Skip 1)
}
function Choose([string]$Setting, [string[]]$Answers) {
    $script:answers = @($Answers)
    $script:lines = @(Select-Viewer $Setting 6>&1)
    if ($script:answers.Count) { "too few questions"; return }
    "$($script:lines[-1])"
}
$page = Join-Path $folder 'ccxview.html'
$notes = Join-Path $folder 'ccxview.txt'
$today = Get-Date -Format 'yyyy-MM-dd'
Check 'viewer = no asks nothing' ((Choose 'no' @()) -eq '')
Check 'a viewer in the settings asks nothing' ((Choose 'my viewer.html' @()) -eq 'my viewer.html')
Check 'Enter means no 3D view' ((Choose '' @('')) -eq '' -and -not (Test-Path $page))
Check 'N is remembered' ((Choose '' @()) -eq '' -and (Get-Content $notes) -contains 'use = n')
Remove-Item $notes
Check 'commercial work gets no 3D view and no download' ((Choose '' @('5', '3', '')) -eq '' -and -not (Test-Path $page))
$good = $Ccxview.zip_sha256
$Ccxview.zip_sha256 = '0' * 64
Check 'another file than expected is refused' ((Choose '' @('y')) -eq '' -and -not (Test-Path $page) -and
    "$script:lines" -like '*not the file that DORX expects*The jobs run without a 3D view*')
$Ccxview.zip_sha256 = $good
Check 'ccxview is downloaded' ((Choose '' @('y')) -eq $page -and (Get-FileHash $page).Hash -eq $Ccxview.page_sha256)
Check 'the answer and the date are kept' ("$((Get-Content $notes) -match '^\w+ =')" -eq "use = 3 date = $today")
Check 'it is not downloaded again' ((Choose '' @('y')) -eq $page -and "$script:lines" -notlike '*Downloading*')
$Ccxview.page_sha256 = 'of the next version'
$Ccxview.url = 'http://127.0.0.1:1/ccxview-web.zip'
Check 'without a connection, the old version is used' ((Choose '' @('y')) -eq $page -and
    "$script:lines" -like '*This did not work*uses the ccxview that is there*' -and (Test-Path $page))
foreach ($use in 1, 2, 4) {
    Remove-Item $notes
    Check "answer $use does not ask about each project" ((Choose '' @("$use")) -eq $page -and (Choose '' @()) -eq $page)
}
Check 'nothing is left behind' (-not (Get-ChildItem $folder -Filter *.new) -and
    -not (Get-ChildItem ([IO.Path]::GetTempPath()) -Filter 'dorx-*'))

# Which decks DORX starts with.
foreach ($name in 'decks/a.inp', 'decks/b.inp', 'other/one.inp', 'none/readme.txt') {
    $file = Join-Path $folder $name
    $null = New-Item -ItemType Directory -Force (Split-Path -Parent $file)
    [IO.File]::WriteAllText($file, "*STEP`n*STATIC`n*END STEP`n")
}
$decksDir = Join-Path $folder 'decks'
$other = Join-Path $folder 'other'
function Pick([string]$Path, [string]$Default, [string[]]$Answers) {
    $script:answers = @($Answers)
    $picked = Select-Decks $Path $Default 6>$null
    if ($script:answers.Count) { 'too few questions'; return }
    @($picked | ForEach-Object { $_.name }) -join ','
}
Check 'Enter runs all decks in the default folder' ((Pick '' $decksDir @('')) -eq 'a,b')
Check 'some decks in the default folder' ((Pick '' $decksDir @('nonsense', '9', '2')) -eq 'b')
Check 'another folder than the default' ((Pick '' $decksDir @("`"$other`"")) -eq 'one')
Check 'another folder that does not exist' ((Pick '' $decksDir @('C:\no', $other)) -eq 'one')
Check 'it asks before it runs the only deck in the default folder' ((Pick '' $other @('')) -eq 'one')
Check 'a default folder without decks' ((Pick '' (Join-Path $folder 'none') @($other)) -eq 'one')
Check 'a default folder that does not exist' ((Pick '' 'C:\no such folder' @($other)) -eq 'one')
Check 'a deck that you drop does not ask' ((Pick (Join-Path $other 'one.inp') $decksDir @()) -eq 'one')

# When DORX asks about a newer image.
$status = Get-ServerStatus $session @{ linux_dir = '/tmp'; image_file = '/tmp/big.bin' }
Check 'the date of an image that is only a file' (
    $status['has_file'] -and -not $status['has_image'] -and $status['image_date'] -match '^20\d\d-\d\d-\d\d$')
$newest = 'v1.10'
function Get-LatestRelease { $newest }
function Update-Image { $script:updated = $true }
function Remove-OldImages { }
function Offer([string]$Version, [string[]]$Answers) {
    $script:answers = @($Answers)
    $script:question = ''
    $script:updated = $false
    $null = Initialize-Image $session @{ has_image = 'yes'; image_version = $Version; image_date = '2026-01-02'
                                         image_file = '/tmp/a b/image.tar.gz' } 6>&1
    if ($script:answers.Count) { 'too few questions' } else { "$script:updated" }
}
Check 'an image of an unknown version can be replaced' ((Offer '' @('')) -eq 'True' -and $script:question -like
    '*a Docker image from 2026-01-02, which DORX did not download. Download v1.10 *')
Check 'or kept' ((Offer '' @('n')) -eq 'False' -and
    (Invoke-Remote $session "cat '/tmp/a b/image.tar.gz.version'").Text -ceq 'kept v1.10')
Check 'then it does not ask again' ((Offer 'kept v1.10' @()) -eq 'False' -and -not $script:question)
Check 'until there is a newer one' ((Offer 'kept v1.9' @('y')) -eq 'True')
Check 'an image that DORX downloaded' ((Offer 'v1.9' @('')) -eq 'True' -and $script:question -like '*has Docker image v1.9. *')
Check 'the newest image asks nothing' ((Offer 'v1.10' @()) -eq 'False' -and -not $script:question)
$newest = ''
Check 'without a connection it asks nothing' ((Offer '' @()) -eq 'False' -and -not $script:question)
Disconnect-Server $session
Remove-Item -Recurse $folder
exit $script:failed
