# Test parts of dorx.ps1 against the server that end_to_end.py has set up.
param([string]$Script)
Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
"PowerShell $($PSVersionTable.PSVersion)"
$ast = [Management.Automation.Language.Parser]::ParseFile($Script, [ref]$null, [ref]$null)
foreach ($function in $ast.FindAll({ $args[0] -is [Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    . ([scriptblock]::Create($function.Extent.Text))
}
$Utf8 = New-Object Text.UTF8Encoding $false
$FileFacts = @{}
$script:failed = 0
function Check($Name, $Ok) {
    if ($Ok) { "ok  $Name" } else { "BAD $Name"; $script:failed++ }
}
$folder = Join-Path ([IO.Path]::GetTempPath()) ([Guid]::NewGuid())
$null = New-Item -ItemType Directory $folder

$session = Connect-Server @{ name = 'test'; host = '127.0.0.1'; user = 'alice'; port = '2222' }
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

foreach ($case in @('all', '1 2 3 4 5'), @('2', '2'), @('1,3-5', '1 3 4 5'), @('3 1', '3 1'), @('2,2-3', '2 3'),
                  @('0', ''), @('6', ''), @('4-2', ''), @('1,x', ''), @('1-99999999', ''), @('', '')) {
    Check "choice '$($case[0])'" ("$(ConvertTo-Numbers $case[0] 5)" -eq $case[1])
}
Disconnect-Server $session
Remove-Item -Recurse $folder
exit $script:failed
