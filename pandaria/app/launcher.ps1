param(
    [Parameter(Mandatory)][string]$AppDirectory,
    [Parameter(Mandatory)][string]$LauncherExe,
    [int]$LauncherPid,
    [switch]$SmokeTest
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing,PresentationFramework,PresentationCore,WindowsBase,System.Windows.Forms
. (Join-Path $AppDirectory 'operations.ps1')

Add-Type -TypeDefinition @'
using System.Runtime.InteropServices;
public static class PandariaIdentity {
    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    public static extern int SetCurrentProcessExplicitAppUserModelID(string id);
}
'@
[PandariaIdentity]::SetCurrentProcessExplicitAppUserModelID('DawnForge.Pandaria.Launcher') | Out-Null
$settingsFile = Join-Path $AppDirectory 'settings.json'
$script:gameDir = ''
if ([IO.File]::Exists($settingsFile)) {
    try { $script:gameDir = [string]((Get-Content -LiteralPath $settingsFile -Raw | ConvertFrom-Json).GameDir) } catch {}
}
$script:applyingUpdate = $false
$script:worker = $null
$script:statusWorker = $null
$script:automaticCheckPending = $true
$progressQueue = [Collections.Concurrent.ConcurrentQueue[object]]::new()

function Load-Image([string]$Name) {
    $bitmap = [Windows.Media.Imaging.BitmapImage]::new()
    $bitmap.BeginInit()
    $bitmap.UriSource = [uri](Join-Path $AppDirectory $Name)
    $bitmap.CacheOption = [Windows.Media.Imaging.BitmapCacheOption]::OnLoad
    $bitmap.EndInit()
    $bitmap.Freeze()
    return $bitmap
}

$window = [Windows.Markup.XamlReader]::Parse([IO.File]::ReadAllText((Join-Path $AppDirectory 'launcher.xaml')))
$window.Icon = Load-Image 'pandaria.ico'
$window.FindName('Art').Source = Load-Image 'artwork.png'
$window.FindName('LauncherVersion').Text = "DawnForge Launcher  $script:launcherVersion"
$workArea = [Windows.SystemParameters]::WorkArea
$window.Width = [Math]::Min(1229, [Math]::Min($workArea.Width * .96, $workArea.Height * 1.44))
$window.Height = $window.Width / 1.5

function Get-ClientExe {
    if (-not $script:gameDir -or -not [IO.Path]::IsPathRooted($script:gameDir)) { return }
    if ([IO.File]::Exists((Join-Path $script:gameDir $script:pendingFile))) { return }
    if (-not [IO.Directory]::Exists((Join-Path $script:gameDir 'Data'))) { return }
    foreach ($name in 'Wow-64.exe', 'Wow.exe') {
        $path = Join-Path $script:gameDir $name
        if ([IO.File]::Exists($path)) { return $path }
    }
}

function Refresh-Controls {
    $busy = [bool]$script:worker -or $script:applyingUpdate
    foreach ($name in 'Play', 'Downloads', 'Updates', 'Options') { $window.FindName($name).IsEnabled = -not $busy }
    $label = if (Get-ClientExe) { 'PLAY' } else { 'DOWNLOAD' }
    $window.FindName('PlayLabel').Text = $label
    [Windows.Automation.AutomationProperties]::SetName($window.FindName('Play'), $label)
    $window.FindName('Downloads').ToolTip = if (Get-ClientExe) { 'Verify and repair client files' } else { 'Install or resume the client download' }
}

function Show-Progress($Info) {
    $window.FindName('Status').Text = $Info.Message
    if ($Info.Total -gt 0) {
        $percent = [Math]::Min(100, 100.0 * $Info.Done / $Info.Total)
        $window.FindName('Total').Text = '{0:N2} / {1:N2} GB   ·   {2:N1}%' -f ($Info.Done / 1e9), ($Info.Total / 1e9), $percent
        $window.FindName('Progress').Value = $percent
    } else {
        $window.FindName('Total').Text = ''
        $window.FindName('Progress').Value = 0
    }
    $window.FindName('Speed').Text = if ($Info.Speed -gt 0) { '{0:N1} MB/s' -f ($Info.Speed / 1e6) } else { '— MB/s' }
    $window.FindName('Eta').Text = if ($Info.Speed -gt 0 -and $Info.Total -gt 0) {
        $seconds = [Math]::Ceiling([Math]::Min(31536000, [Math]::Max(0, ($Info.Total - $Info.Done) / $Info.Speed)))
        $span = [TimeSpan]::FromSeconds($seconds)
        'ETA {0:00}:{1:00}:{2:00}' -f [Math]::Floor($span.TotalHours), $span.Minutes, $span.Seconds
    } else { 'ETA —' }
}

function Set-Notice([string]$Text) {
    Show-Progress @{ Message = $Text; Done = 0; Total = 0; Speed = 0 }
}

function Show-Error([string]$Text) {
    Set-Notice $Text
    [void][Windows.MessageBox]::Show($window, $Text, 'DawnForge Pandaria', 'OK', 'Warning')
}

function Select-GameFolder {
    $picker = [Windows.Forms.FolderBrowserDialog]::new()
    $picker.Description = 'Select the DawnForge Pandaria game folder. You can choose an existing installation or create a new folder.'
    $picker.ShowNewFolderButton = $true
    if ([IO.Directory]::Exists($script:gameDir)) { $picker.SelectedPath = $script:gameDir }
    try {
        if ($picker.ShowDialog() -ne 'OK') { return $false }
        $folder = $picker.SelectedPath
        if ((Split-Path -Leaf $folder) -eq '_pandaria_' -and [IO.Directory]::Exists((Join-Path (Split-Path -Parent $folder) 'Data'))) {
            $folder = Split-Path -Parent $folder
        }
        @{GameDir = $folder} | ConvertTo-Json | Set-Content -LiteralPath "$settingsFile.tmp" -Encoding UTF8
        Move-Item -LiteralPath "$settingsFile.tmp" -Destination $settingsFile -Force
        $script:gameDir = $folder
        Refresh-Controls
        return $true
    } finally { $picker.Dispose() }
}

function Start-Worker([string]$Operation, [bool]$Quiet = $false) {
    $job = [PowerShell]::Create()
    [void]$job.AddScript({
        param($Core, $Operation, $GameDir, $LauncherExe, $Queue)
        . $Core
        switch ($Operation) {
            'status' { Read-Endpoint 'api/status' }
            'client' { Sync-Client $GameDir $Queue $LauncherExe }
            'update' {
                $update = Get-LauncherUpdate
                if ($update) {
                    $next = "$LauncherExe.dfnew"
                    Fetch-VerifiedFile $update.url $update.sha256 $next -1 100MB $Queue 'Downloading launcher update' 0 0 $true
                    @{ Path = $next; Sha = $update.sha256 }
                }
            }
        }
    }).AddArgument((Join-Path $AppDirectory 'operations.ps1')).AddArgument($Operation).AddArgument($script:gameDir).AddArgument($LauncherExe).AddArgument($progressQueue)
    try { return @{ Job = $job; Result = $job.BeginInvoke(); Operation = $Operation; Quiet = $Quiet } }
    catch { $job.Dispose(); throw }
}

function Start-ClientSync {
    if ($script:worker) { return }
    if (-not [IO.Directory]::Exists($script:gameDir) -and -not (Select-GameFolder)) { return }
    Set-Notice 'Reading the client manifest…'
    $script:worker = Start-Worker 'client'
    Refresh-Controls
}

function Start-UpdateCheck([bool]$Quiet = $false) {
    if ($script:worker) { return }
    $script:automaticCheckPending = $false
    if (-not $Quiet) { Set-Notice 'Checking for launcher updates…' }
    $script:worker = Start-Worker 'update' $Quiet
    Refresh-Controls
}

function Apply-LauncherUpdate($Update) {
    $old = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($LauncherExe))
    $new = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes([string]$Update.Path))
    $sha = [string]$Update.Sha
    if ($sha -notmatch '^[0-9a-f]{64}$') { throw 'Invalid launcher SHA-256.' }
    $updater = @"
`$oldExe = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String('$old'))
`$newExe = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String('$new'))
`$log = Join-Path '$($AppDirectory.Replace("'", "''"))' 'update-error.log'
try {
    if ((Get-FileHash -LiteralPath `$newExe -Algorithm SHA256 -ErrorAction Stop).Hash -ne '$sha') { throw 'Launcher update checksum changed.' }
    `$parent = Get-Process -Id $LauncherPid -ErrorAction SilentlyContinue
    if (`$parent -and -not `$parent.WaitForExit(25000)) { throw 'Launcher did not exit to apply the update.' }
    [IO.File]::Replace(`$newExe, `$oldExe, [NullString]::Value)
    Start-Process -FilePath `$oldExe -WorkingDirectory (Split-Path -Parent `$oldExe)
    Remove-Item -LiteralPath `$log -ErrorAction SilentlyContinue
} catch { `$_ | Out-String | Set-Content -LiteralPath `$log -Encoding UTF8 }
"@
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($updater))
    Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList "-NoProfile -WindowStyle Hidden -EncodedCommand $encoded" -WindowStyle Hidden
    $script:applyingUpdate = $true
    $window.Close()
}

function Set-ServiceState([string]$Service, $State) {
    $text, $color = if ($State -isnot [bool]) { 'UNKNOWN', '#E8BE72' }
        elseif ($State) { 'ONLINE', '#83EE9C' } else { 'OFFLINE', '#FF8B81' }
    $brush = [Windows.Media.BrushConverter]::new().ConvertFromString($color)
    $indicator = $window.FindName("${Service}State")
    $indicator.Text = $text
    $indicator.Foreground = $brush
    $window.FindName("${Service}Dot").Fill = $brush
}

function Refresh-Status {
    if (-not $script:statusWorker) { $script:statusWorker = Start-Worker 'status' }
}

function Receive-Status {
    $run = $script:statusWorker
    if (-not $run -or -not $run.Result.IsCompleted) { return }
    $state = $null
    try { $state = $run.Job.EndInvoke($run.Result) | Select-Object -First 1 }
    catch {}
    finally { $run.Job.Dispose(); $script:statusWorker = $null }
    Set-ServiceState 'Auth' $state.auth
    Set-ServiceState 'World' $state.world
    $window.FindName('Players').Text = if ($state.online_players -is [ValueType] -and $state.online_players -ge 0) { '{0:N0}' -f $state.online_players } else { '—' }
    $window.FindName('ClientVersion').Text = if ($state.version -and $state.build) { "$($state.version) ($($state.build))" } else { '—' }
}

function Receive-Operation {
    $info = $null
    $latest = $null
    while ($progressQueue.TryDequeue([ref]$info)) { $latest = $info }
    if ($latest) { Show-Progress $latest }
    $run = $script:worker
    if (-not $run -or -not $run.Result.IsCompleted) { return }
    if ($progressQueue.TryPeek([ref]$info)) { return }
    $script:worker = $null
    try {
        $result = $run.Job.EndInvoke($run.Result) | Select-Object -First 1
        if ($run.Operation -eq 'update') {
            if ($result) { Apply-LauncherUpdate $result }
            elseif (-not $run.Quiet) { Set-Notice "Launcher $script:launcherVersion is up to date." }
        }
    } catch {
        if ($run.Quiet) { Set-Notice 'Automatic update check failed. Select Updates to retry.' }
        else { Show-Error $_.Exception.Message }
    } finally {
        $run.Job.Dispose()
        Refresh-Controls
    }
}

$window.FindName('Close').Add_Click({ $window.Close() })
$window.FindName('Minimize').Add_Click({ $window.WindowState = 'Minimized' })
$window.FindName('TitleBar').Add_MouseLeftButtonDown({ $window.DragMove() })
$window.FindName('Home').Add_Click({ Refresh-Status })
$window.FindName('Website').Add_Click({ try { Start-Process 'https://dawnforge.eu/' } catch { Show-Error $_.Exception.Message } })
$window.FindName('Options').Add_Click({
    try { if (Select-GameFolder) { Set-Notice "Game folder: $script:gameDir" } } catch { Show-Error $_.Exception.Message }
})
$window.FindName('Downloads').Add_Click({ try { Start-ClientSync } catch { Show-Error $_.Exception.Message } })
$window.FindName('Updates').Add_Click({ try { Start-UpdateCheck } catch { Show-Error $_.Exception.Message } })
$window.FindName('Play').Add_Click({
    try {
        $exe = Get-ClientExe
        if ($exe) {
            Set-PandariaRealmlist $script:gameDir
            Start-Process -FilePath $exe -WorkingDirectory $script:gameDir
            Set-Notice 'Game launched.'
        } else { Start-ClientSync }
    } catch { Show-Error $_.Exception.Message }
})
$window.Add_Closing({
    param($sender, $eventArgs)
    if ($script:worker -and -not $script:applyingUpdate) {
        $answer = [Windows.MessageBox]::Show($window, 'Close the launcher? You can resume an interrupted download the next time you open it.', 'DawnForge Pandaria', 'YesNo', 'Question')
        $eventArgs.Cancel = $answer -ne 'Yes'
    }
})

$pulse = [Windows.Threading.DispatcherTimer]::new()
$pulse.Interval = [TimeSpan]::FromMilliseconds(150)
$pulse.Add_Tick({ Receive-Status; Receive-Operation })
$refresh = [Windows.Threading.DispatcherTimer]::new()
$refresh.Interval = [TimeSpan]::FromSeconds(30)
$refresh.Add_Tick({
    Refresh-Status
    if ($script:automaticCheckPending -and -not $script:worker) { Start-UpdateCheck $true }
})
Refresh-Controls
Set-Notice $(if (Get-ClientExe) { 'Ready to play.' } elseif ($script:gameDir) { 'Select Download to install or resume.' } else { 'Select Download to choose a game folder.' })
if ($SmokeTest) {
    $window.Add_ContentRendered({
        Set-ServiceState 'Auth' $true
        Set-ServiceState 'World' $false
        Show-Progress @{ Message = 'Test download'; Done = 500000000; Total = 1000000000; Speed = 10000000 }
        $script:smokePassed = $window.FindName('AuthState').Text -eq 'ONLINE' -and
            $window.FindName('WorldState').Text -eq 'OFFLINE' -and $window.FindName('Progress').Value -eq 50 -and
            $window.FindName('Eta').Text -eq 'ETA 00:00:50' -and $window.WindowStyle -eq 'None' -and $null -ne $window.Icon
        $window.Close()
    })
} else {
    $window.Add_ContentRendered({ Refresh-Status; Start-UpdateCheck $true; $pulse.Start(); $refresh.Start() })
}
[void]$window.ShowDialog()
$pulse.Stop()
$refresh.Stop()
if ($SmokeTest -and -not $script:smokePassed) { throw 'Pandaria window smoke test failed.' }
