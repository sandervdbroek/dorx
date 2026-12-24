# DORX in a window: the same as dorx.ps1, with buttons instead of questions.
# Start it with dorx-window.bat. The functions of dorx.ps1 do the work on the server.
# Works with the PowerShell 5.1 and the ssh.exe that come with Windows.
param([string]$Path, [string]$Config)

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml

try {
    # This sets $Config to servers.ini next to it, if it is empty.
    . (Join-Path $PSScriptRoot 'dorx.ps1') -Load -Config $Config

    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

namespace Dorx {
    // The console window in which ssh asks for a password.
    public static class Native {
        [StructLayout(LayoutKind.Sequential)] struct Rect { public int Left, Top, Right, Bottom; }
        [DllImport("kernel32.dll")] static extern bool AllocConsole();
        [DllImport("kernel32.dll")] public static extern bool FreeConsole();
        [DllImport("kernel32.dll")] static extern IntPtr GetConsoleWindow();
        [DllImport("kernel32.dll")] static extern IntPtr GetStdHandle(int which);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool SetConsoleTitle(string title);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
        static extern bool WriteConsole(IntPtr output, string text, int length, out int written, IntPtr reserved);
        [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr window, int command);
        [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr window);
        [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr window, out Rect rect);
        [DllImport("user32.dll")]
        static extern bool SetWindowPos(IntPtr window, IntPtr after, int x, int y, int width, int height, int flags);

        [DllImport("user32.dll")] static extern void mouse_event(int flags, int x, int y, int data, IntPtr extra);

        // Windows only allows this right after input, so give it a mouse event that does nothing.
        // Without that, DORX can open behind the window from which you start it.
        public static void ToFront(IntPtr window) {
            mouse_event(0, 0, 0, 0, IntPtr.Zero);
            SetForegroundWindow(window);
        }

        // DORX itself has no console. A program that starts now gets this one, and keeps it
        // after FreeConsole. So closing it ends that program, and not DORX.
        public static IntPtr OpenConsole(string title, string text) {
            int written;
            FreeConsole();
            AllocConsole();
            SetConsoleTitle(title);
            WriteConsole(GetStdHandle(-11), text, text.Length, out written, IntPtr.Zero);
            return GetConsoleWindow();
        }

        // Show it in the middle of the window of DORX.
        public static void ShowConsole(IntPtr console, IntPtr owner) {
            Rect a, b;
            ShowWindow(console, 9);
            if (GetWindowRect(owner, out a) && GetWindowRect(console, out b)) {
                int x = (a.Left + a.Right - b.Right + b.Left) / 2, y = (a.Top + a.Bottom - b.Bottom + b.Top) / 2;
                SetWindowPos(console, IntPtr.Zero, Math.Max(x, 0), Math.Max(y, 0), 0, 0, 1);
            }
            ToFront(console);
        }

        public static void HideConsole(IntPtr console) { ShowWindow(console, 0); }
    }

    // A line in the list of decks.
    public class DeckRow : INotifyPropertyChanged {
        bool run, convert;
        public event PropertyChangedEventHandler PropertyChanged;
        public object Deck { get; set; }
        public string Path { get; set; }
        public string Name { get; set; }
        public string ConvertName { get { return "Convert " + Name + " from Abaqus"; } }
        public bool Run { get { return run; } set { run = value; Changed("Run"); } }
        public bool Convert { get { return convert; } set { convert = value; Changed("Convert"); } }
        public override string ToString() { return Name; }
        void Changed(string name) {
            if (PropertyChanged != null) PropertyChanged(this, new PropertyChangedEventArgs(name));
        }
    }

    // A line in the list of jobs.
    public class JobRow : INotifyPropertyChanged {
        public event PropertyChangedEventHandler PropertyChanged;
        public object Job { get; set; }
        public string Path { get; set; }
        public string Name { get; set; }
        public string State { get; set; }
        public string Time { get; set; }
        public string Progress { get; set; }
        public string Folder { get; set; }
        public string Owner { get; set; }
        public override string ToString() { return Name; }
        public void Refresh() {
            if (PropertyChanged != null) PropertyChanged(this, new PropertyChangedEventArgs(""));
        }
    }
}
'@
    # The console that Windows made for PowerShell is not needed any more.
    $null = [Dorx.Native]::FreeConsole()
} catch {
    $null = [Windows.MessageBox]::Show("DORX cannot start.`n`n$($_.Exception.Message)", 'DORX')
    [Environment]::Exit(1)
}

# -------------------------------------------------------------------- workers
# What takes time runs in the background, in two workers that do one task at a time: one has the
# connection to the server, and one reads the decks. Each has its own copy of the functions of
# dorx.ps1. They tell the window what happens, and ask it their questions, through $Shared.

$Shared = [hashtable]::Synchronized(@{
    Lines = New-Object 'Collections.Concurrent.ConcurrentQueue[object]'  # for the progress
    Activity = ''        # what it is doing now
    Question = $null     # a question that waits for an answer
    Session = $null      # the connection to the server
    Starting = $null     # the ssh that is logging in
    Console = [IntPtr]::Zero  # and its console window
    Window = [IntPtr]::Zero
    StayOpen = $false    # the jobs stop if this connection ends
})

$WorkerCode = {
    . $ScriptFile -Load -Config $ConfigFile
    $StopHint = 'see the tab Jobs,'
    # What was said since the last title or question. The next question may be about it.
    $Said = New-Object Collections.Generic.List[string]
    # If this is a list, it gets the notes, and the window does not.
    $Notes = $null
    $AskInConsole = $false
    $SshErrors = $null

    function Write-Line([string]$Text, [string]$Kind) {
        foreach ($line in $Text -split "`n") {
            $Said.Add($line)
            $Shared.Lines.Enqueue(@{ text = $line; kind = $Kind })
        }
    }

    function Write-Host($Object = '', $ForegroundColor = '', [switch]$NoNewline) {
        # The percentages of an upload.
        if ($NoNewline) { $Shared.Activity = "$Object".Trim(); return }
        if ("$ForegroundColor" -eq 'Green') { $kind = 'good' } else { $kind = '' }
        Write-Line "$Object".TrimStart("`r") $kind
    }

    function Write-Title([string]$Text) {
        $Said.Clear()
        $Shared.Activity = "$Text..."
        $Shared.Lines.Enqueue(@{ text = $Text; kind = 'title' })
    }

    function Write-Note([string]$Text) {
        if ($null -ne $Notes) { $Notes.Add($Text.Trim()) } else { Write-Line $Text 'note' }
    }

    # Buttons are pairs of a text and its answer. The last one is also for closing the question.
    function Read-Choice([string]$Text, $Buttons, $Default) {
        $question = @{ text = $Text; said = $Said -join "`n"; buttons = $Buttons; default = $Default
                       answer = $null; ready = New-Object Threading.ManualResetEvent $false }
        $Said.Clear()
        $Shared.Question = $question
        $null = $question.ready.WaitOne()
        $question.answer
    }

    function Read-YesNo([string]$Question, [bool]$Default) {
        Read-Choice $Question @(@('Yes', $true), @('No', $false)) $Default
    }

    function Read-Answer([string]$Question, [string]$Default) {
        if ($Question -match '\(Y\).+\(N\).+\(A\)') {
            return Read-Choice ('Run these decks anyway, leave them out, or approximate what CalculiX does not have? ' +
                                'If you approximate, DORX asks again before it runs them.') `
                @(@('Run anyway', 'y'), @('Approximate', 'a'), @('Leave out', 'n')) $Default.ToLower()
        }
        throw "The window cannot ask this. Use dorx.bat instead: $Question"
    }

    # First without questions. If ssh has one, it gets a console window for it.
    function Start-Ssh([Diagnostics.ProcessStartInfo]$Start) {
        if ($AskInConsole) {
            $Shared.Console = [Dorx.Native]::OpenConsole('DORX: log in', (
                "`r`n  Type your password and press Enter. Nothing appears while you type it. That is normal.`r`n" +
                "  Close this window if you do not want to log in.`r`n`r`n"))
            try { $process = [Diagnostics.Process]::Start($Start) } finally { $null = [Dorx.Native]::FreeConsole() }
            [Dorx.Native]::ShowConsole($Shared.Console, $Shared.Window)
        } else {
            $Start.Arguments = "-o BatchMode=yes $($Start.Arguments)"
            $Start.CreateNoWindow = $true
            $Start.RedirectStandardError = $true
            $process = [Diagnostics.Process]::Start($Start)
            $global:SshErrors = $process.StandardError.ReadToEndAsync()
        }
        $Shared.Starting = $process
        $process
    }

    # Runs a function, and returns its result or what went wrong.
    function Invoke-Task([string]$Name, [hashtable]$Arguments) {
        try { @{ result = & $Name @Arguments; problem = '' } }
        catch { @{ result = $null; problem = $_.Exception.Message } }
    }

    function Close-Connection {
        Disconnect-Server $Shared.Session
        $Shared.Session = $null
        $Shared.StayOpen = $false
    }

    # Returns the status of the server, or what ssh wants to ask: 'server' if it does not know the
    # server yet, or 'password'.
    function Open-Connection($Server, [bool]$Ask) {
        Close-Connection
        $global:AskInConsole = $Ask
        $global:SshErrors = $null
        try {
            $Shared.Session = Connect-Server $Server
        } catch {
            $message = $_.Exception.Message
            $said = ''
            if ($SshErrors -and $SshErrors.Wait(3000)) { $said = $SshErrors.Result.Trim() }
            if ($said -match 'IDENTIFICATION HAS CHANGED') {
                throw ("$message The server is not the one that ssh remembers. It may have been reinstalled. " +
                       "Ask your administrator before you go on.`n$said")
            }
            if ($said -match 'Host key verification failed') { return @{ question = 'server' } }
            if ($said -match 'Permission denied') { return @{ question = 'password' } }
            if ($said) { $message += "`n$said" }
            throw $message
        } finally {
            $Shared.Starting = $null
            if ($Ask) { [Dorx.Native]::HideConsole($Shared.Console) }
        }
        @{ question = ''; status = Get-ServerStatus $Shared.Session $Server }
    }

    function Read-Status($Server) { Get-ServerStatus $Shared.Session $Server }

    # The jobs, with their folder as Windows sees it, and the end of the log of one of them.
    function Read-Jobs($Server, $Status, [string]$LogOf) {
        $jobs = Get-Jobs $Shared.Session $Status
        foreach ($job in $jobs) { $job.place = Get-JobPlace $Server $job }
        @{ jobs = $jobs; log = Read-Log $LogOf }
    }

    function Read-Log([string]$LogOf) {
        if (-not $LogOf) { return '' }
        (Invoke-Remote $Shared.Session "tail -n 100 $(Quote "$LogOf.ccx.log") 2>/dev/null").Text
    }

    function Stop-Work($Job, $Jobs, [bool]$Whole) { Stop-Jobs $Shared.Session $Job $Jobs $Whole }

    function Submit-Work($Server, $Decks, $Choices, $Email) {
        # The server can have an image or a folder now that it did not have when you logged in.
        $status = Get-ServerStatus $Shared.Session $Server
        if (-not $status['docker']) { throw "Docker does not work on this server: $($status['docker_error'])" }
        Submit-Jobs $Shared.Session $Server $status $Decks $Choices $Email
    }

    # The window can still show and stop jobs, so do not wait here.
    function Wait-Submission {
        Write-Note '  Keep DORX open until everything has ended. Closing it stops the jobs.'
        $Shared.StayOpen = $true
    }

    # Find the decks in a folder. Path is the folder or a deck. Returns the reasons to leave files out too.
    function Read-Decks([string]$Path) {
        $Path = $Path.Trim().Trim('"')
        if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { throw "This folder or deck does not exist: $Path" }
        $given = ''
        $folder = (Resolve-Path -LiteralPath $Path).ProviderPath
        if (-not (Test-Path -LiteralPath $folder -PathType Container)) {
            if ($folder -notlike '*.inp') { throw "Not an .inp file or a folder: $folder" }
            $given = $folder
            $folder = Split-Path -Parent $folder
        }
        # You can change a file while the window is open. Read it again then.
        foreach ($file in @($FileFacts.Keys)) {
            if ((Get-Stamp $file) -ne $Stamps[$file]) { $FileFacts.Remove($file) }
        }
        $global:Notes = New-Object Collections.Generic.List[string]
        try { $decks = Find-Decks $folder $given } finally { $found = $Notes; $global:Notes = $null }
        foreach ($file in $FileFacts.Keys) { $Stamps[$file] = Get-Stamp $file }
        @{ folder = $folder; given = $given; decks = $decks; notes = $found.ToArray() }
    }

    $Stamps = @{}
    function Get-Stamp([string]$File) {
        $item = Get-Item -LiteralPath $File -ErrorAction SilentlyContinue
        if ($item) { "$($item.LastWriteTimeUtc.Ticks) $($item.Length)" }
    }

    function Open-Folder([string]$Folder) {
        if ($Folder.StartsWith('/')) { throw "This folder is only on the server: $Folder`nCheck windows_dir in servers.ini." }
        if (-not (Test-Path -LiteralPath $Folder)) {
            throw "This PC cannot see $Folder.`nIs the network drive connected? Otherwise, check linux_dir and windows_dir in servers.ini."
        }
        Start-Process explorer.exe "`"$Folder`""
    }
}

function New-Worker {
    $space = [Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
    $space.ThreadOptions = 'ReuseThread'
    $space.Open()
    $space.SessionStateProxy.SetVariable('Shared', $Shared)
    $space.SessionStateProxy.SetVariable('ScriptFile', (Join-Path $PSScriptRoot 'dorx.ps1'))
    $space.SessionStateProxy.SetVariable('ConfigFile', $Config)
    $shell = [PowerShell]::Create()
    $shell.Runspace = $space
    $null = $shell.AddScript($WorkerCode.ToString())
    $setup = @{ name = ''; arguments = @{}; note = $null; done = { param($Result, $Problem) if ($Problem) { throw $Problem } } }
    @{ space = $space; shell = $shell; handle = $shell.BeginInvoke(); task = $setup
       queue = New-Object 'Collections.Generic.Queue[object]' }
}

# Let a worker run one of its functions. Done gets the result, what went wrong, the arguments and Note.
function Add-Task($Worker, [string]$Name, [hashtable]$Arguments, [scriptblock]$Done, $Note) {
    $Worker.queue.Enqueue(@{ name = $Name; arguments = $Arguments; done = $Done; note = $Note })
}

function Test-Idle($Worker) { -not $Worker.task -and -not $Worker.queue.Count }

# Handle the result of the last task, and start the next one.
function Step-Worker($Worker) {
    if ($Worker.task) {
        if (-not $Worker.handle.IsCompleted) { return }
        $task = $Worker.task
        $Worker.task = $null
        $answer = @{ result = $null; problem = '' }
        try {
            foreach ($item in $Worker.shell.EndInvoke($Worker.handle)) { if ($task.name) { $answer = $item } }
        } catch { $answer.problem = $_.Exception.GetBaseException().Message }
        $Worker.shell.Dispose()
        & $task.done $answer.result $answer.problem $task.arguments $task.note
    }
    if (-not $Worker.task -and $Worker.queue.Count) {
        $Worker.task = $Worker.queue.Dequeue()
        $Worker.shell = [PowerShell]::Create()
        $Worker.shell.Runspace = $Worker.space
        $null = $Worker.shell.AddCommand('Invoke-Task').AddParameter('Name', $Worker.task.name).
            AddParameter('Arguments', $Worker.task.arguments)
        $Worker.handle = $Worker.shell.BeginInvoke()
    }
}

# --------------------------------------------------------------------- window

# Make a window or dialog. Returns its parts that have a name, and the window itself as Window.
function New-Window([string]$Xaml) {
    $Xaml = $Xaml -replace '^\s*<Window', ('<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" ' +
        'xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" UseLayoutRounding="True" TextOptions.TextFormattingMode="Display"')
    $parts = @{ Window = [Windows.Markup.XamlReader]::Parse($Xaml) }
    foreach ($match in [regex]::Matches($Xaml, 'x:Name="(\w+)"')) {
        $name = $match.Groups[1].Value
        $parts[$name] = $parts.Window.FindName($name)
    }
    $parts
}

# Ask a question in a dialog. Said is the text that it is about, if any.
function Show-Question([string]$Text, [string]$Said, $Buttons, $Default) {
    $dialog = New-Window @'
<Window Title="DORX" SizeToContent="WidthAndHeight" MinWidth="380" MaxWidth="780" MaxHeight="640"
        ResizeMode="CanResize" WindowStartupLocation="CenterOwner" ShowInTaskbar="False">
  <DockPanel Margin="16">
    <WrapPanel x:Name="Buttons" DockPanel.Dock="Bottom" HorizontalAlignment="Right" Margin="0,16,0,0"/>
    <TextBlock x:Name="Text" DockPanel.Dock="Bottom" TextWrapping="Wrap" MaxWidth="720" HorizontalAlignment="Left"/>
    <TextBox x:Name="Said" IsReadOnly="True" TextWrapping="Wrap" VerticalScrollBarVisibility="Auto" Margin="0,0,0,12"
             FontFamily="Consolas" Padding="6" AutomationProperties.Name="Details"/>
  </DockPanel>
</Window>
'@
    $dialog.Window.Owner = $ui.Window
    $dialog.Window.Icon = $ui.Window.Icon
    $dialog.Text.Text = $Text
    $dialog.Said.Text = (($Said -split "`n" | ForEach-Object { $_ -replace '^  ', '' }) -join "`n").Trim()
    if (-not $dialog.Said.Text) { $dialog.Said.Visibility = 'Collapsed'; $dialog.Window.ResizeMode = 'NoResize' }
    $state.Answer = $Buttons[-1][1]
    for ($i = 0; $i -lt $Buttons.Count; $i++) {
        $button = New-Object Windows.Controls.Button -Property @{
            Content = $Buttons[$i][0]; Tag = $Buttons[$i][1]; MinWidth = 88; Margin = '8,0,0,0'; Padding = '10,4' }
        $button.IsDefault = $Buttons[$i][1] -eq $Default
        $button.IsCancel = $i -eq $Buttons.Count - 1
        $button.add_Click({
            param($sender)
            $state.Answer = $sender.Tag
            [Windows.Window]::GetWindow($sender).Close()
        })
        $null = $dialog.Buttons.Children.Add($button)
        if ($button.IsDefault) { [Windows.Input.FocusManager]::SetFocusedElement($dialog.Window, $button) }
    }
    $state.Dialog = $true
    try { $null = $dialog.Window.ShowDialog() } finally { $state.Dialog = $false }
    $state.Answer
}

function Show-Message([string]$Text) {
    $first, $rest = $Text -split "`n", 2
    $null = Show-Question $first $rest @(, @('OK', $true)) $true
}

# The same question as Read-ViewerUse. Returns 1-4, or n for no 3D view.
function Show-ViewerUse {
    $dialog = New-Window @'
<Window Title="3D view" SizeToContent="WidthAndHeight" MaxWidth="640" ResizeMode="NoResize"
        WindowStartupLocation="CenterOwner" ShowInTaskbar="False">
  <StackPanel Margin="16">
    <TextBlock TextWrapping="Wrap" Margin="0,0,0,10">Your browser can show the results in 3D with ccxview, by
      Basem Rajjoub. It has its own license. Which use applies to you?</TextBlock>
    <StackPanel x:Name="Uses"/>
    <TextBlock Margin="0,10,0,0">With this choice you accept the <Hyperlink x:Name="License">license of ccxview</Hyperlink>.
      You can also buy a <Hyperlink x:Name="Paid">paid license</Hyperlink>.</TextBlock>
    <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,16,0,0">
      <Button x:Name="Accept" Content="_Accept" IsDefault="True" IsEnabled="False" MinWidth="88" Padding="10,4"/>
      <Button x:Name="Refuse" Content="_No 3D view" IsCancel="True" MinWidth="88" Padding="10,4" Margin="8,0,0,0"/>
    </StackPanel>
  </StackPanel>
</Window>
'@
    $dialog.Window.Owner = $ui.Window
    $dialog.Window.Icon = $ui.Window.Icon
    foreach ($use in $ViewerUses.Keys) {
        $text = New-Object Windows.Controls.TextBlock -Property @{ Text = $ViewerUses[$use]; TextWrapping = 'Wrap' }
        $choice = New-Object Windows.Controls.RadioButton -Property @{ Content = $text; Tag = $use; Margin = '0,3' }
        [Windows.Automation.AutomationProperties]::SetName($choice, $ViewerUses[$use])
        $choice.add_Checked({
            param($sender)
            $state.Answer = $sender.Tag
            [Windows.Window]::GetWindow($sender).FindName('Accept').IsEnabled = $true
        })
        $null = $dialog.Uses.Children.Add($choice)
    }
    foreach ($name in 'License', 'Paid') {
        $dialog[$name].ToolTip = $Ccxview[$name.ToLower()]
        $dialog[$name].add_Click({ param($sender) Start-Process $sender.ToolTip })
    }
    $dialog.Accept.add_Click({ param($sender) [Windows.Window]::GetWindow($sender).DialogResult = $true })
    $state.Dialog = $true
    try { $accepted = $dialog.Window.ShowDialog() } finally { $state.Dialog = $false }
    if ($accepted) { $state.Answer } else { 'n' }
}

$ui = New-Window @'
<Window Title="DORX" Width="1000" Height="720" MinWidth="720" MinHeight="460" WindowStartupLocation="CenterScreen" AllowDrop="True">
  <Window.Icon>
    <DrawingImage>
      <DrawingImage.Drawing>
        <DrawingGroup>
          <GeometryDrawing Brush="#0078A8"><GeometryDrawing.Geometry><EllipseGeometry Center="16,16" RadiusX="16" RadiusY="16"/></GeometryDrawing.Geometry></GeometryDrawing>
          <GeometryDrawing Brush="White" Geometry="M4,10 H14 V19 H4 Z M18,10 H28 V19 H18 Z M14,12 H18 V14 H14 Z M9,23 H23 V25 H9 Z"/>
          <GeometryDrawing Brush="#003850" Geometry="M8,13 H11 V16 H8 Z M22,13 H25 V16 H22 Z"/>
        </DrawingGroup>
      </DrawingImage.Drawing>
    </DrawingImage>
  </Window.Icon>
  <Window.Resources>
    <Style TargetType="Button"><Setter Property="Padding" Value="10,3"/><Setter Property="MinHeight" Value="26"/></Style>
    <Style TargetType="Label"><Setter Property="Padding" Value="0"/><Setter Property="VerticalAlignment" Value="Center"/></Style>
    <Style TargetType="TextBox"><Setter Property="Padding" Value="2,3"/><Setter Property="VerticalContentAlignment" Value="Center"/></Style>
    <Style TargetType="CheckBox"><Setter Property="VerticalContentAlignment" Value="Center"/></Style>
  </Window.Resources>
  <Grid Margin="12">
    <DockPanel x:Name="Main" Visibility="Hidden">
      <DockPanel DockPanel.Dock="Top" Margin="0,0,0,8">
        <Label Content="Ser_ver" Target="{Binding ElementName=Server}" Margin="0,0,8,0"/>
        <ComboBox x:Name="Server" MinWidth="160" MinHeight="26" VerticalContentAlignment="Center" Margin="0,0,12,0"/>
        <TextBlock x:Name="ServerText" VerticalAlignment="Center" TextWrapping="Wrap"/>
      </DockPanel>
      <Border x:Name="Login" DockPanel.Dock="Top" Background="#FFF4CE" BorderBrush="#C8A000" BorderThickness="1" Padding="10,8"
              Margin="0,0,0,8" Visibility="Collapsed">
        <DockPanel>
          <Button x:Name="LoginButton" DockPanel.Dock="Right" VerticalAlignment="Center" MinWidth="100" Margin="12,0,0,0"/>
          <TextBlock x:Name="LoginText" TextWrapping="Wrap" VerticalAlignment="Center" Foreground="Black"/>
        </DockPanel>
      </Border>
      <TabControl x:Name="Tabs">
        <TabItem x:Name="SubmitTab" Header="_Submit" Padding="14,4">
          <Grid Margin="8">
            <Grid.RowDefinitions>
              <RowDefinition Height="3*" MinHeight="120"/><RowDefinition Height="Auto"/>
              <RowDefinition Height="Auto"/><RowDefinition Height="2*" MinHeight="60"/>
            </Grid.RowDefinitions>
            <Grid x:Name="Form">
              <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <DockPanel Margin="0,0,16,0">
                <DockPanel DockPanel.Dock="Top" Margin="0,0,0,8">
                  <Label Content="_Folder" Target="{Binding ElementName=Folder}" Margin="0,0,8,0"/>
                  <Button x:Name="Reload" Content="_Refresh" DockPanel.Dock="Right" Margin="6,0,0,0"/>
                  <Button x:Name="Browse" Content="_Browse..." DockPanel.Dock="Right" Margin="6,0,0,0"/>
                  <TextBox x:Name="Folder"/>
                </DockPanel>
                <CheckBox x:Name="All" Content="A_ll decks" DockPanel.Dock="Top" Margin="7,0,0,4" HorizontalAlignment="Left"/>
                <TextBox x:Name="LeftOut" DockPanel.Dock="Bottom" IsReadOnly="True" TextWrapping="Wrap" MaxHeight="84" Margin="0,6,0,0"
                         VerticalContentAlignment="Top" VerticalScrollBarVisibility="Auto" BorderThickness="0" Background="Transparent"
                         AutomationProperties.Name="Files that are left out"/>
                <Border BorderBrush="{DynamicResource {x:Static SystemColors.ActiveBorderBrushKey}}" BorderThickness="1" MinHeight="60">
                  <Grid>
                    <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto" Focusable="False">
                      <ItemsControl x:Name="Decks" Margin="6,4" Focusable="False" Grid.IsSharedSizeScope="True"
                                    KeyboardNavigation.TabNavigation="Once" KeyboardNavigation.DirectionalNavigation="Contained">
                        <ItemsControl.ItemTemplate>
                          <DataTemplate>
                            <Grid Margin="0,2">
                              <Grid.ColumnDefinitions><ColumnDefinition Width="Auto" SharedSizeGroup="Name"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                              <CheckBox IsChecked="{Binding Run}" AutomationProperties.Name="{Binding Name}" Margin="0,0,24,0">
                                <TextBlock Text="{Binding Name}"/>
                              </CheckBox>
                              <CheckBox Grid.Column="1" IsChecked="{Binding Convert}" IsEnabled="{Binding Run}"
                                        AutomationProperties.Name="{Binding ConvertName}">Convert from Abaqus</CheckBox>
                            </Grid>
                          </DataTemplate>
                        </ItemsControl.ItemTemplate>
                      </ItemsControl>
                    </ScrollViewer>
                    <TextBlock x:Name="NoDecks" TextWrapping="Wrap" Margin="12" VerticalAlignment="Center" HorizontalAlignment="Center"
                               TextAlignment="Center"/>
                  </Grid>
                </Border>
              </DockPanel>
              <ScrollViewer Grid.Column="1" VerticalScrollBarVisibility="Auto" Focusable="False">
                <Grid Width="350">
                  <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition/></Grid.ColumnDefinitions>
                  <Grid.RowDefinitions>
                    <RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/>
                    <RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/>
                  </Grid.RowDefinitions>
                  <Label Content="_Threads per job" Target="{Binding ElementName=Threads}" Margin="0,0,12,6"/>
                  <StackPanel Grid.Column="1" Orientation="Horizontal" Margin="0,0,0,6">
                    <TextBox x:Name="Threads" Width="60" MaxLength="4"
                             ToolTip="How many CPUs each job uses. More threads make a large model faster, but a small one hardly."/>
                    <TextBlock x:Name="ThreadsOf" VerticalAlignment="Center" Margin="8,0,0,0"/>
                  </StackPanel>
                  <Label Grid.Row="1" Content="Jobs at the same ti_me" Target="{Binding ElementName=Parallel}" Margin="0,0,12,6"/>
                  <ComboBox Grid.Row="1" Grid.Column="1" x:Name="Parallel" Width="60" HorizontalAlignment="Left" MinHeight="26" Margin="0,0,0,6"
                            VerticalContentAlignment="Center" ToolTip="Every job needs its own memory. With 1, the jobs run one after another."/>
                  <TextBlock Grid.Row="2" Grid.ColumnSpan="2" x:Name="Warning" TextWrapping="Wrap" Foreground="#A04000" Margin="0,0,0,8"/>
                  <Label Grid.Row="3" Content="S_olver" Target="{Binding ElementName=Solver}" Margin="0,0,0,8"/>
                  <ComboBox Grid.Row="3" Grid.Column="1" x:Name="Solver" Width="130" HorizontalAlignment="Left" MinHeight="26" Margin="0,0,0,8"
                            VerticalContentAlignment="Center" ToolTip="MUMPS is normally the best. If a job fails or gives strange results, try another one."/>
                  <TextBlock Grid.Row="4" Text="Also make" Margin="0,1,0,0"/>
                  <StackPanel Grid.Row="4" Grid.Column="1" Margin="0,0,0,8">
                    <CheckBox x:Name="View" Content="a 3D vie_w for your browser"/>
                    <TextBlock x:Name="ViewText" Text="Only for non-commercial work." Foreground="#A04000" TextWrapping="Wrap" Margin="18,1,0,0"/>
                    <CheckBox x:Name="Paraview" Content="files for _ParaView" Margin="0,5,0,0"/>
                  </StackPanel>
                  <Label Grid.Row="5" Content="_Email to" Target="{Binding ElementName=Email}" Margin="0,0,0,4"/>
                  <TextBox Grid.Row="5" Grid.Column="1" x:Name="Email" Margin="0,0,0,4" ToolTip="Leave this empty if you do not want an email."/>
                  <StackPanel Grid.Row="6" Grid.Column="1" x:Name="Emails">
                    <RadioButton x:Name="EachEmail" Content="when each job ends"/>
                    <RadioButton x:Name="OneEmail" Content="once, when all have ended" Margin="0,4,0,0"/>
                  </StackPanel>
                </Grid>
              </ScrollViewer>
            </Grid>
            <DockPanel Grid.Row="1" Margin="0,10,0,6">
              <Button x:Name="Start" MinWidth="120" MinHeight="32" FontWeight="SemiBold"/>
              <Button x:Name="Results" DockPanel.Dock="Right" Content="Ope_n results folder" Visibility="Collapsed" Margin="12,0,0,0"/>
              <ProgressBar x:Name="Busy" DockPanel.Dock="Right" IsIndeterminate="True" Width="100" Height="12" Visibility="Collapsed" Margin="12,0,0,0"/>
              <TextBlock x:Name="Activity" TextWrapping="Wrap" VerticalAlignment="Center" Margin="12,0,0,0"/>
            </DockPanel>
            <GridSplitter Grid.Row="2" Height="6" HorizontalAlignment="Stretch" Background="Transparent" Focusable="False"/>
            <RichTextBox Grid.Row="3" x:Name="Log" IsReadOnly="True" VerticalScrollBarVisibility="Auto" FontFamily="Consolas"
                         AutomationProperties.Name="Progress">
              <FlowDocument PagePadding="4"><Paragraph x:Name="LogText" Margin="0"/></FlowDocument>
            </RichTextBox>
          </Grid>
        </TabItem>
        <TabItem x:Name="JobsTab" Header="_Jobs" Padding="14,4">
          <Grid Margin="8">
            <Grid.RowDefinitions>
              <RowDefinition Height="Auto"/><RowDefinition Height="*" MinHeight="80"/><RowDefinition Height="Auto"/>
              <RowDefinition Height="Auto"/><RowDefinition Height="*" MinHeight="60"/>
            </Grid.RowDefinitions>
            <DockPanel Margin="0,0,0,8">
              <Button x:Name="JobsRefresh" Content="_Refresh" DockPanel.Dock="Right"/>
              <TextBlock x:Name="JobsText" VerticalAlignment="Center" TextWrapping="Wrap"/>
            </DockPanel>
            <ListView Grid.Row="1" x:Name="Jobs" SelectionMode="Single" AutomationProperties.Name="Jobs">
              <ListView.View>
                <GridView AllowsColumnReorder="False">
                  <GridViewColumn Header="Job" Width="160" DisplayMemberBinding="{Binding Name}"/>
                  <GridViewColumn Header="State" Width="75" DisplayMemberBinding="{Binding State}"/>
                  <GridViewColumn Header="Running time" Width="95" DisplayMemberBinding="{Binding Time}"/>
                  <GridViewColumn Header="Last increment" Width="230" DisplayMemberBinding="{Binding Progress}"/>
                  <GridViewColumn Header="Folder" Width="245" DisplayMemberBinding="{Binding Folder}"/>
                  <GridViewColumn Header="Started by" Width="90" DisplayMemberBinding="{Binding Owner}"/>
                </GridView>
              </ListView.View>
            </ListView>
            <WrapPanel Grid.Row="2" Margin="0,8,0,8">
              <Button x:Name="JobFolder" Content="Ope_n results folder" Margin="0,0,8,0"/>
              <Button x:Name="StopJob" Content="Stop this jo_b" Margin="0,0,8,0"/>
              <Button x:Name="StopAll" Margin="0,0,8,0"/>
              <TextBlock x:Name="JobText" VerticalAlignment="Center"/>
            </WrapPanel>
            <TextBlock Grid.Row="3" x:Name="JobLogTitle" Text="The end of the log" Margin="0,0,0,4"/>
            <TextBox Grid.Row="4" x:Name="JobLog" IsReadOnly="True" FontFamily="Consolas" VerticalContentAlignment="Top"
                     VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto" AutomationProperties.Name="Log"/>
          </Grid>
        </TabItem>
      </TabControl>
    </DockPanel>
    <StackPanel x:Name="Problem" Visibility="Hidden" VerticalAlignment="Center" HorizontalAlignment="Center" MaxWidth="620">
      <TextBlock x:Name="ProblemText" TextWrapping="Wrap" FontSize="14"/>
      <StackPanel x:Name="ProblemButtons" Orientation="Horizontal" Margin="0,16,0,0">
        <Button x:Name="OpenDorx" Content="_Open the DORX folder" Margin="0,0,8,0"/>
        <Button x:Name="Retry" Content="_Try again"/>
      </StackPanel>
    </StackPanel>
  </Grid>
</Window>
'@

$state = @{
    Settings = $null; Last = $null
    Changed = @{}        # what you changed in this window, as in dorx.ps1
    Choices = $null      # what the fields show
    BadThreads = $false  # the threads are not a number
    Status = $null       # of the server, if there is a connection
    Connection = 'none'  # none, connecting, question, asking, failed or ready
    Folder = ''          # of the decks
    Asked = ''           # the folder or deck that you asked for
    Rows = New-Object 'Collections.ObjectModel.ObservableCollection[Dorx.DeckRow]'
    Jobs = @()
    JobRows = New-Object 'Collections.ObjectModel.ObservableCollection[Dorx.JobRow]'
    LogOf = ''           # the job of which you see the log
    Stopping = ''        # what it is stopping
    Refreshed = [datetime]::MinValue
    Checked = [datetime]::MinValue
    Results = ''         # folder of the last submission
    Busy = $false        # with a submission
    Updating = $false
    Message = ''         # next to the button
    TooMany = ''         # a warning, if the jobs take more CPUs than are free
    Log = ''             # of the chosen job
    LastError = ''
    Filling = $false     # DORX changes the fields, and not you
    Dialog = $false
    Answer = $null
}

function Get-Server {
    if ($ui.Server.SelectedIndex -ge 0) { @($state.Settings.servers)[$ui.Server.SelectedIndex] }
}

function Add-Log([string]$Text, [string]$Kind) {
    $run = New-Object Windows.Documents.Run $Text
    if ($Kind -eq 'title') {
        $run.FontWeight = 'Bold'
        if ($ui.LogText.Inlines.Count) { $ui.LogText.Inlines.Add((New-Object Windows.Documents.LineBreak)) }
    }
    elseif ($Kind -eq 'note') { $run.Foreground = '#A04000' }
    elseif ($Kind -eq 'error') { $run.Foreground = '#C00000' }
    elseif ($Kind -eq 'good') { $run.Foreground = '#107C10'; $run.FontWeight = 'Bold' }
    $ui.LogText.Inlines.Add($run)
    $ui.LogText.Inlines.Add((New-Object Windows.Documents.LineBreak))
    $ui.Log.ScrollToEnd()
}

# The functions of dorx.ps1 that run here, such as Save-Last, can have something to say.
function Write-Host($Object = '', $ForegroundColor = '', [switch]$NoNewline) { Add-Log "$Object" '' }
function Write-Note([string]$Text) { Add-Log $Text 'note' }

function Show-Error([string]$Text) {
    Add-Log $Text 'error'
    # Something that goes wrong every second needs only one message.
    if ($Text -ne $state.LastError) { $state.LastError = $Text; Show-Message $Text }
}

function Set-Visible($Part, $Visible) {
    if ($Visible) { $Part.Visibility = 'Visible' } else { $Part.Visibility = 'Collapsed' }
}

# ----------------------------------------------------------------- connection

# Text and Button are for the yellow bar, if there is something to do or to know.
function Set-Connection([string]$Kind, [string]$Text, [string]$Button) {
    $state.Connection = $Kind
    if ($Kind -ne 'ready') { $state.Status = $null }
    $ui.LoginText.Text = $Text
    $ui.LoginButton.Content = $Button
    Set-Visible $ui.LoginButton $Button
    Set-Visible $ui.Login $Text
    Show-Status
}

# Connect to the chosen server. Without Ask, ssh cannot ask anything.
function Connect-Chosen([bool]$Ask) {
    # Do not wait for a login that you do not want any more.
    $starting = $Shared.Starting
    if ($starting) { try { $starting.Kill() } catch { } }
    if ($Ask) { Set-Connection 'asking' 'Answer the questions in the black window.' 'S_how it' }
    else { Set-Connection 'connecting' '' '' }
    Add-Task $Remote 'Open-Connection' @{ Server = Get-Server; Ask = $Ask } {
        param($Result, $Problem, $Arguments)
        $name = $Arguments.Server.name
        if ($name -ne (Get-Server).name) { return }  # you chose another one
        if ($Arguments.Ask) { [Dorx.Native]::ToFront($Shared.Window) }
        if ($Problem -and $Arguments.Ask) {
            Set-Connection 'question' "$Problem Was your password right, and did you leave the black window open?" 'Lo_g in...'
        } elseif ($Problem) {
            Set-Connection 'failed' $Problem 'Try a_gain'
        } elseif ($Result.question -eq 'server') {
            Set-Connection 'question' ("This is the first time that you connect to $name from this PC. A black window asks if you " +
                'want to go on: type yes. Then type your password, if it asks for that. Nothing appears while you type it.') 'Lo_g in...'
        } elseif ($Result.question) {
            Set-Connection 'question' "$name needs your password. A black window asks for it. Nothing appears while you type it." 'Lo_g in...'
        } else {
            Set-Status $Result.status
        }
    }
}

function Set-Status($Status) {
    $state.Status = $Status
    $state.Checked = Get-Date
    if ($Status['docker']) { Set-Connection 'ready' '' '' }
    else { Set-Connection 'ready' "Docker does not work on this server: $($Status['docker_error'])" 'Try a_gain' }
    Update-Choices
    if ($ui.JobsTab.IsSelected) { Update-Jobs }
}

function Update-Status {
    $state.Checked = Get-Date
    Add-Task $Remote 'Read-Status' @{ Server = Get-Server } {
        param($Result, $Problem, $Arguments)
        if ($Arguments.Server.name -ne (Get-Server).name) { return }
        if (-not $Problem) { Set-Status $Result } elseif (Test-Connection) { Show-Error $Problem }
    }
}

function Show-Status {
    $status = $state.Status
    if ($status) {
        $parts = @("$($status['cpus']) CPUs, about $($status['free']) free", "Memory: $($status['memory'])")
        if ($status['disk']) { $parts += "Disk: $($status['disk'])" }
        $count = @($status.jobs).Count
        if ($count -eq 1) { $parts += '1 job running' }
        elseif ($count) { $parts += "$count jobs running" }
        else { $parts += 'No jobs running' }
        $ui.ServerText.Text = $parts -join '    '
    } elseif ($state.Connection -eq 'connecting') { $ui.ServerText.Text = 'Connecting...' }
    else { $ui.ServerText.Text = 'Not connected' }
    Update-Start
    Show-JobsText
}

# After a task that failed: is there still a connection? If not, make a new one.
function Test-Connection {
    $session = $Shared.Session
    if ($session -and -not $session.Process.WaitForExit(500)) { return $true }
    if ($state.Connection -eq 'ready') { Connect-Chosen $false }
    $false
}

function Test-Ready { $state.Connection -eq 'ready' -and $state.Status['docker'] }

# Returns $false if you want to stay, because the jobs would stop.
function Confirm-Leaving {
    if (-not $Shared.StayOpen) { return $true }
    Show-Question 'Docker on this server stops when DORX closes the connection, and your jobs with it. Stop them?' '' `
        @(@('Stop the jobs', $true), @('Cancel', $false)) $false
}

# ---------------------------------------------------------------------- decks

# Path is a folder or a deck. Given are the decks to choose. Without them, what you chose stays.
function Open-Decks([string]$Path, $Given) {
    $state.Asked = $Path
    if (-not $state.Rows.Count) { $ui.NoDecks.Text = 'Reading the decks...' }
    Add-Task $Local 'Read-Decks' @{ Path = $Path } {
        param($Result, $Problem, $Arguments, $Note)
        Show-DeckList $Result $Problem $Note
    } $Given
}

function Show-DeckList($Result, [string]$Problem, $Given) {
    $rows = @{}
    $all = $true
    if ($Result -and $Result.folder -eq $state.Folder) {
        foreach ($row in $state.Rows) {
            $rows[$row.Path] = $row
            if (-not $row.Run) { $all = $false }
        }
    }
    $state.Rows.Clear()
    $state.Folder = ''
    $ui.LeftOut.Text = ''
    $ui.NoDecks.Text = ''
    if ($Result) {
        $state.Folder = $Result.folder
        $state.Asked = $Result.folder
        $ui.Folder.Text = $Result.folder
        $ui.LeftOut.Text = $Result.notes -join "`n"
        $chosen = @(@($Given) + $Result.given | Where-Object { $_ })
        foreach ($deck in $Result.decks) {
            $row = New-Object Dorx.DeckRow
            $row.Deck = $deck
            $row.Path = $deck.path
            $row.Name = "$($deck.name).inp"
            $row.Convert = $deck.abaqus
            $old = $rows[$deck.path]
            if ($old -and $old.Deck.abaqus -eq $deck.abaqus) { $row.Convert = $old.Convert }
            if ($chosen) { $row.Run = $chosen -contains $deck.path }
            elseif ($old) { $row.Run = $old.Run }
            else { $row.Run = $all }
            $row.add_PropertyChanged({ if (-not $state.Filling) { Update-Choices } })
            $state.Rows.Add($row)
        }
        if (-not $state.Rows.Count) { $Problem = "There is no deck to run in this folder." }
    }
    if ($Problem) { $ui.NoDecks.Text = "$Problem`n`nDrop a folder or a deck here, or click Browse." }
    Set-Visible $ui.LeftOut $ui.LeftOut.Text
    Update-Choices
}

function Get-Chosen { , @($state.Rows | Where-Object { $_.Run }) }

# What you drop on the window: a folder, or one or more decks.
function Open-Dropped([string[]]$Files) {
    $ui.SubmitTab.IsSelected = $true
    Open-Decks $Files[0] @($Files | Where-Object { $_ -like '*.inp' })
}

# -------------------------------------------------------------------- choices

# Fill the fields with what DORX suggests and what you changed.
function Update-Choices {
    $server = Get-Server
    if (-not $server) { return }
    $status = $state.Status
    # Without a connection, only the settings and your earlier choices count.
    if (-not $status) { $status = @{ free = 100000; cpus = '' } }
    $choices = Get-Choices $server $status $state.Settings.email $state.Last $state.Changed
    foreach ($key in $state.Changed.Keys) { $choices[$key] = $state.Changed[$key] }
    $state.Choices = $choices
    $count = (Get-Chosen).Count
    $several = [Math]::Max(1, $count)
    $parallel = [Math]::Min($choices.parallel, $several)

    $state.Filling = $true
    try {
        if ($count -eq 0) { $ui.All.IsChecked = $false }
        elseif ($count -eq $state.Rows.Count) { $ui.All.IsChecked = $true }
        else { $ui.All.IsChecked = $null }
        $ui.All.IsEnabled = $state.Rows.Count -gt 0

        if (-not $state.BadThreads -and $ui.Threads.Text -ne "$($choices.threads)") { $ui.Threads.Text = "$($choices.threads)" }
        if ($status['cpus']) { $ui.ThreadsOf.Text = "of $($status['cpus']) CPUs" } else { $ui.ThreadsOf.Text = '' }
        if ($ui.Parallel.Items.Count -ne $several) {
            $ui.Parallel.Items.Clear()
            foreach ($number in 1..$several) { $null = $ui.Parallel.Items.Add("$number") }
        }
        $ui.Parallel.SelectedIndex = $parallel - 1
        $ui.Parallel.IsEnabled = $several -gt 1
        $ui.Solver.SelectedIndex = [array]::IndexOf(@($Solvers.Keys), $choices.solver.ToLower())
        $ui.View.IsChecked = $choices.view
        Set-Visible $ui.ViewText ("$($server['viewer'])" -match '^(no)?$' -and (Get-ViewerUse) -eq '3')
        $ui.Paraview.IsChecked = $choices.paraview
        if ($ui.Email.Text.Trim() -ne $choices.to) { $ui.Email.Text = $choices.to }
        $ui.Emails.IsEnabled = $several -gt 1 -and $choices.to
        $ui.OneEmail.IsChecked = $choices.one_email -and $several -gt 1
        $ui.EachEmail.IsChecked = -not $ui.OneEmail.IsChecked
    } finally { $state.Filling = $false }

    $state.TooMany = ''
    $cpus = $parallel * $choices.threads
    if ($status['cpus'] -and $cpus -gt [Math]::Max(1, $status['free'])) {
        $state.TooMany = "This takes $cpus CPUs, more than the free ones (about $($status['free'])), so everyone's jobs will slow down."
    }
    $ui.Warning.Text = $state.TooMany
    Set-Visible $ui.Warning $state.TooMany
    Update-Start
}

function Set-Choice([string]$Name, $Value) {
    if ($state.Filling) { return }
    $state.Changed[$Name] = $Value
    Update-Choices
}

# The number of jobs on the button, and why you cannot start them yet.
function Update-Start {
    $count = (Get-Chosen).Count
    if ($count -eq 1) { $ui.Start.Content = 'St_art 1 job' }
    elseif ($count) { $ui.Start.Content = "St_art $count jobs" }
    else { $ui.Start.Content = 'St_art' }
    $why = ''
    $cpus = 0
    if ($state.Status) { $cpus = [int]$state.Status['cpus'] }
    if (-not $count) { $why = 'Choose at least one deck.' }
    elseif ($state.BadThreads) { $why = 'Threads per job must be a number.' }
    elseif ($cpus -and $state.Choices.threads -gt $cpus) { $why = "The server has $cpus CPUs, so threads per job cannot be more." }
    elseif ($state.Choices.to -and $state.Choices.to -notmatch '^\S+@\S+$') { $why = 'The email address is not right.' }
    elseif ($state.Connection -eq 'connecting') { $why = 'Connecting to the server...' }
    elseif ($state.Connection -ne 'ready') { $why = 'Not connected to the server.' }
    elseif (-not (Test-Ready)) { $why = 'Docker does not work on this server.' }
    $ui.Start.IsEnabled = -not $why -and -not $state.Busy
    if ($state.Busy) { $ui.Activity.Text = $Shared.Activity }
    elseif ($why) { $ui.Activity.Text = $why }
    else { $ui.Activity.Text = $state.Message }
}

# The first time, this asks which use of ccxview applies to you.
function Enable-View {
    if ($state.Filling) { return }
    $view = $true
    if ("$((Get-Server)['viewer'])" -match '^(no)?$' -and (Get-ViewerUse) -notmatch '^[1-4]$') {
        $use = Show-ViewerUse
        Save-ViewerUse $use
        $view = $use -ne 'n'
    }
    Set-Choice 'view' $view
}

# ----------------------------------------------------------------- submission

function Start-Submission {
    if ($state.TooMany -and -not (Show-Question "$($state.TooMany) Start anyway?" '' @(@('Start', $true), @('Cancel', $false)) $false)) { return }
    Set-Visible $ui.Results $false
    Set-Busy $true
    $Shared.Activity = 'Reading the decks...'
    Update-Start
    # You may have changed a deck since DORX read it.
    Add-Task $Local 'Read-Decks' @{ Path = $state.Folder } {
        param($Result, $Problem, $Arguments, $Note)
        Show-DeckList $Result $Problem
        $rows = Get-Chosen
        $gone = @($Note | Where-Object { @($rows | ForEach-Object { $_.Name }) -notcontains $_ })
        if ($gone) {
            Stop-Submission "Nothing was started, because DORX can no longer run $($gone -join ', ').`n$Problem`n$($ui.LeftOut.Text)"
            return
        }
        $server = Get-Server
        Save-Last $state.Last $server.name $state.Changed
        $choices = $state.Choices
        $state.Changed = @{}
        $decks = @(foreach ($row in $rows) {
            # Submit-Jobs changes these.
            $deck = $row.Deck.Clone()
            $deck.abaqus = $row.Convert
            $deck
        })
        Add-Log "To $($server.name) at $(Get-Date -Format 'HH:mm:ss')" 'title'
        $Shared.Activity = 'Preparing the server...'
        Add-Task $Remote 'Submit-Work' @{ Server = $server; Decks = $decks; Choices = $choices; Email = $state.Settings.email } {
            param($Result, $Problem)
            if ($Problem) { Stop-Submission $Problem; return }
            $state.Results = @($Result)[-1]
            Set-Visible $ui.Results $true
            $state.Message = 'Started. The jobs also run on when you close DORX.'
            if ($Shared.StayOpen) { $state.Message = 'Started. Keep DORX open until the jobs have ended.' }
            Set-Busy $false
            Update-Status
        }
    } @(Get-Chosen | ForEach-Object { $_ } | ForEach-Object { $_.Name })
}

function Set-Busy([bool]$Busy) {
    $state.Busy = $Busy
    $ui.Form.IsEnabled = -not $Busy
    $ui.Server.IsEnabled = -not $Busy
    Set-Visible $ui.Busy $Busy
    Update-Choices
    Show-JobsText
}

function Stop-Submission([string]$Problem) {
    $state.Message = ''
    Set-Busy $false
    Add-Log $Problem 'error'
    if (Test-Connection) { Update-Status }
    Show-Message $Problem
}

# ----------------------------------------------------------------------- jobs

function Update-Jobs {
    $state.Refreshed = Get-Date
    Add-Task $Remote 'Read-Jobs' @{ Server = Get-Server; Status = $state.Status; LogOf = $state.LogOf } {
        param($Result, $Problem, $Arguments)
        if ($Arguments.Server.name -ne (Get-Server).name) { return }
        $state.Refreshed = Get-Date
        if ($Problem) {
            if (Test-Connection) { $ui.JobsText.Text = $Problem }
            return
        }
        Show-JobList $Result.jobs
        if ($state.Status) {
            $state.Status.jobs = @($Result.jobs | Where-Object { $_.state -eq 'running' })
            Show-Status
        }
        if ($Arguments.LogOf -eq $state.LogOf) { Show-Log $Result.log }
        if (-not @($Result.jobs | Where-Object { $_.mine -and $_.state -ne 'ended' })) { $Shared.StayOpen = $false }
    }
}

function Show-JobList($Jobs) {
    $state.Jobs = @($Jobs)
    $rows = $state.JobRows
    $same = "$($rows | ForEach-Object { $_.Path })" -ceq "$($state.Jobs | ForEach-Object { $_.path })"
    if (-not $same) {
        $focus = $ui.Jobs.IsKeyboardFocusWithin
        $chosen = $state.LogOf
        $state.Filling = $true
        $rows.Clear()
        foreach ($job in $state.Jobs) { $rows.Add((New-Object Dorx.JobRow -Property @{ Path = $job.path; Name = $job.name })) }
        foreach ($row in $rows) { if ($row.Path -ceq $chosen) { $ui.Jobs.SelectedItem = $row } }
        $state.Filling = $false
        if ($focus) { $null = $ui.Jobs.Focus() }
    }
    for ($i = 0; $i -lt $rows.Count; $i++) {
        $job = $state.Jobs[$i]
        $row = $rows[$i]
        $row.Job = $job
        $row.State = $job.state
        $row.Time = $job.time
        $row.Progress = $job.progress
        if ($job.state -eq 'ended' -and $job.progress -match '^(\w+) *(.*) after (.+)$') {
            $row.State = $Matches[1].ToLower()
            $row.Progress = $Matches[2].Trim('(', ')')
            $row.Time = $Matches[3]
        }
        if ($job.below) { $row.Folder = $job.below.Replace('/', '\') } else { $row.Folder = $job.folder }
        if ($job.mine) { $row.Owner = 'you' } else { $row.Owner = 'someone else' }
        $row.Refresh()
    }
    if (-not $same) { Select-Job }
    Show-JobButtons
    Show-JobsText
}

function Show-JobsText {
    $name = ''
    if (Get-Server) { $name = (Get-Server).name }
    if ($state.Stopping) { $text = $state.Stopping }
    elseif (-not (Test-Ready)) { $text = $ui.ServerText.Text }
    elseif ($state.Busy) { $text = 'DORX shows the jobs again after your submission.' }
    elseif ($state.Jobs.Count) { $text = "Jobs on $name at $($state.Refreshed.ToString('HH:mm:ss'))" }
    else { $text = "No CalculiX jobs are running on $name." }
    $ui.JobsText.Text = $text
    $ui.JobsRefresh.IsEnabled = (Test-Ready) -and -not $state.Busy
}

# Called when you choose another job.
function Select-Job {
    if ($state.Filling) { return }
    $row = $ui.Jobs.SelectedItem
    $path = ''
    if ($row) { $path = $row.Path }
    Show-JobButtons
    if ($path -ceq $state.LogOf) { return }
    $state.LogOf = $path
    $ui.JobLog.Text = ''
    if (-not $path) { return }
    Add-Task $Remote 'Read-Log' @{ LogOf = $path } {
        param($Result, $Problem, $Arguments)
        if ($Arguments.LogOf -ne $state.LogOf) { return }
        if (-not $Problem) { Show-Log $Result } elseif (Test-Connection) { Show-Log $Problem }
    }
}

function Show-Log([string]$Text) {
    if ($Text -ceq $state.Log -and $ui.JobLog.Text) { return }
    $state.Log = $Text
    # Follow the end of the log, unless you are reading something above it.
    $box = $ui.JobLog
    $follow = -not $box.Text -or $box.VerticalOffset + $box.ViewportHeight -ge $box.ExtentHeight - 4
    $box.Text = $Text
    if ($follow) { $box.ScrollToEnd() }
}

function Show-JobButtons {
    $row = $ui.Jobs.SelectedItem
    $title = 'The end of the log'
    $text = ''
    $stop = $false
    $all = 0
    if ($row) {
        $job = $row.Job
        $title += " of $($job.name)"
        if (-not $job.mine) { $text = 'You cannot stop the job of someone else.' }
        elseif (-not $state.Stopping -and $job.state -ne 'ended') {
            $stop = $job.state -eq 'running'
            $all = (Get-Submission $job $state.Jobs).Count
            if (-not $stop) { $text = 'This job has not started yet.' }
        }
    } elseif ($state.JobRows.Count) { $text = 'Choose a job to see its log or to stop it.' }
    # Change each button once: one that goes off and on again loses the keyboard.
    $ui.JobFolder.IsEnabled = [bool]$row
    $ui.StopJob.IsEnabled = $stop
    if ($all) { $ui.StopAll.Content = "Stop all $all jobs of this s_ubmission" }
    Set-Visible $ui.StopAll ($all -gt 1 -or ($all -and -not $stop))
    $ui.JobLogTitle.Text = $title
    $ui.JobText.Text = $text
}

function Stop-Chosen([bool]$Whole) {
    $job = $ui.Jobs.SelectedItem.Job
    $jobs = $state.Jobs
    $all = Get-Submission $job $jobs
    $said = ''
    if ($Whole) {
        $what = "all $($all.Count) jobs"
        $question = "Stop all $($all.Count) jobs of this submission?"
        $said = ($all | ForEach-Object { "$($_.name), $($_.state)" }) -join "`n"
    } else {
        $what = $job.name
        $question = "Stop $($job.name)?"
        if (@($all | Where-Object { $_.state -eq 'waiting' })) { $question += ' The next job of its submission then starts.' }
    }
    if (-not (Show-Question "$question The results up to now stay in the folder." $said @(@('Stop', $true), @('Cancel', $false)) $false)) { return }
    $state.Stopping = "Stopping $what. This can take a minute..."
    Show-JobsText
    Show-JobButtons
    Add-Task $Remote 'Stop-Work' @{ Job = $job; Jobs = $jobs; Whole = $Whole } {
        param($Result, $Problem)
        $state.Stopping = ''
        if ($Problem) { if (-not (Test-Connection)) { return } } else { Update-Jobs }
        Show-JobsText
        Show-JobButtons
        if ($Problem) { Show-Message $Problem }
        elseif (-not $Result) { Show-Message 'It could not be stopped. Perhaps it has just ended.' }
    }
}

function Open-Results([string]$Folder) {
    Add-Task $Local 'Open-Folder' @{ Folder = $Folder } { param($Result, $Problem) if ($Problem) { Show-Message $Problem } }
}

# ----------------------------------------------------------------------- main

# Runs a few times per second.
function Step-Window {
    foreach ($worker in $Remote, $Local) { Step-Worker $worker }
    $line = $null
    while ($Shared.Lines.TryDequeue([ref]$line)) { Add-Log $line.text $line.kind }
    $question = $Shared.Question
    if ($question) {
        $Shared.Question = $null
        $question.answer = $question.buttons[-1][1]
        try { $question.answer = Show-Question $question.text $question.said $question.buttons $question.default }
        finally { $null = $question.ready.Set() }
        foreach ($button in $question.buttons) { if ($button[1] -eq $question.answer) { Add-Log "  $($question.text) $($button[0])" 'note' } }
    }
    if ($state.Busy) { $ui.Activity.Text = $Shared.Activity }
    if ($state.Updating -and $Shared.Activity) { $ui.ProblemText.Text = $Shared.Activity }

    # Look at the server now and then, if you look at the window.
    if (-not (Test-Ready) -or $state.Busy -or -not (Test-Idle $Remote) -or $ui.Window.WindowState -eq 'Minimized') { return }
    $now = Get-Date
    if (($now - $state.Checked).TotalSeconds -ge 60) { Update-Status }
    elseif (($ui.JobsTab.IsSelected -or $Shared.StayOpen) -and ($now - $state.Refreshed).TotalSeconds -ge 15) { Update-Jobs }
}

function Show-Page([string]$Text, [bool]$Buttons) {
    $ui.ProblemText.Text = $Text
    Set-Visible $ui.ProblemButtons $Buttons
    Set-Visible $ui.Problem $Text
    Set-Visible $ui.Main (-not $Text)
}

# Read the settings, and start with the decks and the server.
function Open-Dorx {
    try {
        $state.Settings = Read-Settings $Config
        if (-not (Get-Command ssh -CommandType Application -ErrorAction SilentlyContinue)) {
            throw "ssh was not found. In Windows Settings, add the optional feature 'OpenSSH Client'."
        }
    } catch {
        Show-Page $_.Exception.Message $true
        return
    }
    Show-Page '' $false
    $state.Last = Read-Last
    $state.Filling = $true
    $ui.Server.Items.Clear()
    $ui.Server.SelectedIndex = -1
    foreach ($server in $state.Settings.servers) {
        $null = $ui.Server.Items.Add($server.name)
        if ($server.name -eq $state.Last.server) { $ui.Server.SelectedIndex = $ui.Server.Items.Count - 1 }
    }
    if ($ui.Server.SelectedIndex -lt 0) { $ui.Server.SelectedIndex = 0 }
    $state.Filling = $false
    if ($Path) { Open-Decks $Path } else { Open-Decks $state.Settings.decks_dir }
    Connect-Chosen $false
}

$ui.Decks.ItemsSource = $state.Rows
$ui.Jobs.ItemsSource = $state.JobRows
foreach ($solver in $Solvers.Keys) { $null = $ui.Solver.Items.Add($solver.ToUpper()) }
if (Get-DorxVersion) { $ui.Window.Title = "DORX $(Get-DorxVersion)" }
$ui.Window.Width = [Math]::Min($ui.Window.Width, [Windows.SystemParameters]::WorkArea.Width)
$ui.Window.Height = [Math]::Min($ui.Window.Height, [Windows.SystemParameters]::WorkArea.Height)

$ui.Server.add_SelectionChanged({
    if ($state.Filling) { return }
    if (-not (Confirm-Leaving)) {
        $state.Filling = $true
        $ui.Server.SelectedItem = $args[1].RemovedItems[0]
        $state.Filling = $false
        return
    }
    # The threads depend on the server.
    $state.Changed.Remove('threads')
    $state.Changed.Remove('parallel')
    $state.BadThreads = $false
    Show-JobList @()
    Connect-Chosen $false
    Update-Choices
})
$ui.LoginButton.add_Click({
    if ($state.Connection -eq 'asking') { [Dorx.Native]::ShowConsole($Shared.Console, $Shared.Window) }
    else { Connect-Chosen ($state.Connection -eq 'question') }
})
$ui.Folder.add_KeyDown({ if ($args[1].Key -eq 'Return') { Open-Decks $ui.Folder.Text } })
$ui.Folder.add_LostKeyboardFocus({ if ($ui.Folder.Text -and $ui.Folder.Text -ne $state.Asked) { Open-Decks $ui.Folder.Text } })
$ui.Reload.add_Click({ if ($ui.Folder.Text) { Open-Decks $ui.Folder.Text } })
$ui.Browse.add_Click({
    $browser = New-Object Microsoft.Win32.OpenFileDialog -Property @{
        Title = 'Choose one or more decks'; Filter = 'Decks (*.inp)|*.inp'; Multiselect = $true; InitialDirectory = $state.Folder }
    $state.Dialog = $true
    try { $chosen = $browser.ShowDialog($ui.Window) } finally { $state.Dialog = $false }
    if ($chosen) { Open-Decks $browser.FileNames[0] $browser.FileNames }
})
$ui.All.add_Checked({ Set-AllDecks $true })
# If only some are chosen, a click also ends here, and then chooses the others too.
$ui.All.add_Unchecked({ Set-AllDecks ((Get-Chosen).Count -lt $state.Rows.Count) })
function Set-AllDecks([bool]$Run) {
    if ($state.Filling) { return }
    $state.Filling = $true
    foreach ($row in $state.Rows) { $row.Run = $Run }
    $state.Filling = $false
    Update-Choices
}
$ui.Threads.add_TextChanged({
    if ($state.Filling) { return }
    $number = 0
    $state.BadThreads = -not [int]::TryParse($ui.Threads.Text, [ref]$number) -or $number -lt 1
    if ($state.BadThreads) { Update-Start } else { Set-Choice 'threads' $number }
})
$ui.Parallel.add_SelectionChanged({ Set-Choice 'parallel' ($ui.Parallel.SelectedIndex + 1) })
$ui.Solver.add_SelectionChanged({ Set-Choice 'solver' @($Solvers.Keys)[$ui.Solver.SelectedIndex] })
$ui.View.add_Checked({ Enable-View })
$ui.View.add_Unchecked({ Set-Choice 'view' $false })
$ui.Paraview.add_Checked({ Set-Choice 'paraview' $true })
$ui.Paraview.add_Unchecked({ Set-Choice 'paraview' $false })
$ui.Email.add_TextChanged({ Set-Choice 'to' $ui.Email.Text.Trim() })
$ui.OneEmail.add_Checked({ Set-Choice 'one_email' $true })
$ui.EachEmail.add_Checked({ Set-Choice 'one_email' $false })
$ui.Start.add_Click({ Start-Submission })
$ui.Results.add_Click({ Open-Results $state.Results })

$ui.Tabs.add_SelectionChanged({
    # The lists in the tabs send this too.
    if ($args[1].OriginalSource -eq $ui.Tabs -and $ui.JobsTab.IsSelected -and (Test-Ready) -and -not $state.Busy) { Update-Jobs }
})
$ui.JobsRefresh.add_Click({ Update-Status })
$ui.Jobs.add_SelectionChanged({ Select-Job })
$ui.JobFolder.add_Click({ Open-Results $ui.Jobs.SelectedItem.Job.place })
$ui.StopJob.add_Click({ Stop-Chosen $false })
$ui.StopAll.add_Click({ Stop-Chosen $true })

$ui.Window.add_PreviewDragOver({
    if ($args[1].Data.GetDataPresent('FileDrop')) { $args[1].Effects = 'Copy'; $args[1].Handled = $true }
})
$ui.Window.add_PreviewDrop({
    if (-not $args[1].Data.GetDataPresent('FileDrop')) { return }
    $args[1].Handled = $true
    if ($state.Settings -and -not $state.Busy) { Open-Dropped $args[1].Data.GetData('FileDrop') }
})
$ui.OpenDorx.add_Click({ Open-Results (Split-Path -Parent $Config) })
$ui.Retry.add_Click({ Open-Dorx })
$ui.Window.add_Closing({
    if ($state.Busy) {
        $close = Show-Question 'DORX is still busy with your submission. Close it anyway?' '' @(@('Close', $true), @('Cancel', $false)) $false
    } else { $close = Confirm-Leaving }
    $args[1].Cancel = -not $close
})
$ui.Window.add_SourceInitialized({ $Shared.Window = (New-Object Windows.Interop.WindowInteropHelper $ui.Window).Handle })
$ui.Window.add_ContentRendered({
    # dorx-window.bat starts PowerShell minimized, to hide its console.
    $ui.Window.WindowState = 'Normal'
    [Dorx.Native]::ToFront($Shared.Window)
})
$ui.Window.Dispatcher.add_UnhandledException({
    $args[1].Handled = $true
    Show-Error $args[1].Exception.GetBaseException().Message
})

$exitCode = 0
try {
    $Remote = New-Worker
    $Local = New-Worker
    $timer = New-Object Windows.Threading.DispatcherTimer
    $timer.Interval = [timespan]::FromMilliseconds(150)
    $timer.add_Tick({
        # A dialog has to be answered first.
        if ($state.Dialog) { return }
        try { Step-Window } catch { Show-Error $_.Exception.GetBaseException().Message }
    })
    if ((Get-DorxVersion) -and -not $env:DORX_UPDATED) {
        $state.Updating = $true
        Show-Page 'Looking for a newer version of DORX...' $false
        Add-Task $Local 'Update-Dorx' @{} {
            param($Result)
            $state.Updating = $false
            if (-not $Result) { Open-Dorx; return }
            $env:DORX_UPDATED = 'yes'
            $again = @{ FilePath = Join-Path $PSScriptRoot 'dorx-window.bat'; WindowStyle = 'Hidden' }
            if ($Path) { $again.ArgumentList = "`"$Path`"" }
            Start-Process @again
            $ui.Window.Close()
        }
    } else { Open-Dorx }
    $timer.Start()
    $null = $ui.Window.ShowDialog()
} catch {
    $null = [Windows.MessageBox]::Show("DORX has to stop.`n`n$($_.Exception.GetBaseException().Message)", 'DORX')
    $exitCode = 1
}
# Log out. If a task still uses the connection, there is no polite way.
try {
    if ($Shared.Starting) { $Shared.Starting.Kill() }
    if ($Shared.Session) { if (Test-Idle $Remote) { Disconnect-Server $Shared.Session } else { $Shared.Session.Process.Kill() } }
} catch { }
[Environment]::Exit($exitCode)
