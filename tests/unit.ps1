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
    $answer, $script:answers = $script:answers
    $script:answers = @($script:answers)
    $answer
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
$good = $Ccxview.sha256
$Ccxview.sha256 = '0' * 64
Check 'another file than expected is refused' ((Choose '' @('y')) -eq '' -and -not (Test-Path $page) -and
    "$script:lines" -like '*not the file that DORX expects*The jobs run without a 3D view*')
$Ccxview.sha256 = $good
Check 'ccxview is downloaded' ((Choose '' @('y')) -eq $page -and (Get-Item $page).Length -gt 3000000 -and
    (Select-String -LiteralPath $page -Pattern 'ccxview' -SimpleMatch -Quiet))
Check 'the answer, date and version are kept' ("$((Get-Content $notes) -match '^\w+ =')" -eq
    "use = 3 date = $today version = $($Ccxview.version)")
Check 'it is not downloaded again' ((Choose '' @('y')) -eq $page -and "$script:lines" -notlike '*Downloading*')
$Ccxview.version = 'v99.0'
$Ccxview.url = 'http://127.0.0.1:1/ccxview-web.zip'
Check 'without a connection, the old version is used' ((Choose '' @('y')) -eq $page -and
    "$script:lines" -like '*This did not work*uses the ccxview that is there*' -and (Test-Path $page))
foreach ($use in 1, 2, 4) {
    Remove-Item $notes
    Check "answer $use does not ask about each project" ((Choose '' @("$use")) -eq $page -and (Choose '' @()) -eq $page)
}
Check 'nothing is left behind' (-not (Get-ChildItem $folder -Filter *.new) -and
    -not (Get-ChildItem ([IO.Path]::GetTempPath()) -Filter 'dorx-*'))
Disconnect-Server $session
Remove-Item -Recurse $folder
exit $script:failed
