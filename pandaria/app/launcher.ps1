param(
    [Parameter(Mandatory=$true)][string]$AppDirectory,
    [Parameter(Mandatory=$true)][string]$LauncherExe
)
$ErrorActionPreference='Stop'
Add-Type -AssemblyName System.Drawing,PresentationFramework,PresentationCore,WindowsBase,System.Windows.Forms,Microsoft.VisualBasic,System.IO.Compression,System.IO.Compression.FileSystem
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$settingsFile=Join-Path $AppDirectory 'settings.json'
$defaultManifest='https://77.216.169.219/launcher-update.json'
$defaultClientManifest='https://77.216.169.219/client/manifest.json'
$defaults=@{
    SiteUrl='https://dawnforge.eu/pandaria'
    ManifestUrl=$defaultManifest
    GameDir=''
    ConnectorExe=''
    ServerHost=''
    ServerPort=3724
}
function Load-Settings {
    $v=@{}
    foreach($k in $defaults.Keys) {$v[$k]=$defaults[$k]}
    if(Test-Path -LiteralPath $settingsFile) {
        try {
            $r=Get-Content -LiteralPath $settingsFile -Raw | ConvertFrom-Json
            foreach($k in $defaults.Keys) {if($null -ne $r.$k) {$v[$k]=$r.$k}}
        } catch { }
    }
    return $v
}
$cfg=Load-Settings
function Save-Settings {
    $json=$cfg | ConvertTo-Json -Depth 5
    $temp="$settingsFile.tmp"
    [IO.File]::WriteAllText($temp,$json,[Text.Encoding]::UTF8)
    Move-Item -LiteralPath $temp -Destination $settingsFile -Force
}
function Valid-Https([string]$url) {
    $uri=$null
    if(-not [Uri]::TryCreate($url,[UriKind]::Absolute,[ref]$uri)) {return $false}
    return $uri.Scheme -eq 'https' -and -not $uri.UserInfo -and $uri.Host
}
function Msg([string]$body,[string]$caption='DawnForge Pandaria') {
    [System.Windows.MessageBox]::Show($body,$caption,[System.Windows.MessageBoxButton]::OK,[System.Windows.MessageBoxImage]::Information) | Out-Null
}
function Err([string]$body) {
    [System.Windows.MessageBox]::Show($body,'DawnForge Pandaria',[System.Windows.MessageBoxButton]::OK,[System.Windows.MessageBoxImage]::Warning) | Out-Null
}
function Set-Status([string]$str,[int]$pct=-1) {
    $StatusText.Text=$str
    if($pct -ge 0){$Progress.Value=[Math]::Min(100,[Math]::Max(0,$pct))}
    [System.Windows.Forms.Application]::DoEvents()
}
function Get-Manifest([string]$url='') {
    if([string]::IsNullOrWhiteSpace($url)){$url=[string]$cfg.ManifestUrl}
    if(-not (Valid-Https $url)){throw 'Update manifest URL must be HTTPS.'}
    $req=[Net.HttpWebRequest][Net.WebRequest]::Create($url)
    $req.Timeout=12000; $req.ReadWriteTimeout=12000
    $req.UserAgent='DawnForgePandariaLauncher/0.1'
    $response=$req.GetResponse()
    if($response.ResponseUri.Scheme -ne 'https') { $response.Dispose(); throw 'Manifest redirected away from HTTPS.' }
    try {
        $stream=$response.GetResponseStream()
        $reader=New-Object IO.StreamReader($stream)
        $raw=$reader.ReadToEnd()
        if($raw.Length -gt 4194304){throw 'Manifest exceeds 4 MB.'}
        $obj=$raw | ConvertFrom-Json
    } finally {if($reader){$reader.Dispose()};$response.Dispose()}
    if($obj.schemaVersion -ne 1){throw 'Unsupported manifest schema.'}
    return $obj
}
function Safe-Target([string]$base,[string]$relative) {
    if([string]::IsNullOrWhiteSpace($relative) -or [IO.Path]::IsPathRooted($relative) -or $relative -match '(^|[\\/])\.\.([\\/]|$)|[:*?"<>|]') {throw "Unsafe file path in manifest: $relative"}
    $fullBase=[IO.Path]::GetFullPath($base).TrimEnd('\')+'\'
    $full=[IO.Path]::GetFullPath((Join-Path $fullBase $relative))
    if(-not $full.StartsWith($fullBase,[StringComparison]::OrdinalIgnoreCase)){throw 'Manifest attempted to escape the selected client directory.'}
    return $full
}
function Fetch-VerifiedFile([string]$url,[string]$sha,[string]$target,[Int64]$maxBytes=85899345920,[Int64]$expectedSize=-1) {
    if(-not (Valid-Https $url)){throw "Untrusted download address (HTTPS required): $url"}
    if($sha -notmatch '^[A-Fa-f0-9]{64}$'){throw 'SHA-256 missing or invalid in manifest.'}
    if($expectedSize -gt $maxBytes){throw 'File exceeds maximum permitted size.'}
    if(Test-Path -LiteralPath $target) {
        if($expectedSize -lt 0 -or ([IO.FileInfo]$target).Length -eq $expectedSize) {
            if((Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash -ieq $sha){return $false}
        }
    }
    $dir=Split-Path -Parent $target
    [IO.Directory]::CreateDirectory($dir) | Out-Null
    $part="$target.dfpart"
    [Int64]$offset=0
    if(Test-Path -LiteralPath $part){$offset=([IO.FileInfo]$part).Length}
    if($offset -gt $maxBytes -or ($expectedSize -ge 0 -and $offset -gt $expectedSize)) {
        Remove-Item -LiteralPath $part -Force
        $offset=0
    }
    $response=$null
    for($attempt=0;$attempt -lt 2;$attempt++){
        $req=[Net.HttpWebRequest][Net.WebRequest]::Create($url)
        $req.Timeout=20000
        $req.ReadWriteTimeout=30000
        $req.UserAgent='DawnForgePandariaLauncher/0.1.0'
        $req.AutomaticDecompression=[Net.DecompressionMethods]::None
        if($offset -gt 0){$req.AddRange($offset)}
        try {
            $response=$req.GetResponse()
        } catch {
            if($offset -gt 0){
                Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue
                $offset=0
                continue
            }
            throw
        }
        if($response.ResponseUri.Scheme -ne 'https') {
            $response.Dispose()
            throw 'Download redirected away from HTTPS.'
        }
        if($offset -gt 0) {
            $range=[string]$response.Headers['Content-Range']
            if($response.StatusCode -ne [Net.HttpStatusCode]::PartialContent -or
               -not $range.StartsWith("bytes $offset-",[StringComparison]::OrdinalIgnoreCase)) {
                $response.Dispose()
                $response=$null
                Remove-Item -LiteralPath $part -Force
                $offset=0
                continue
            }
        }
        break
    }
    if($null -eq $response){throw 'Unable to resume or restart file download.'}
    $stream=$null
    $out=$null
    try {
        if($response.ContentLength -ge 0 -and $offset+$response.ContentLength -gt $maxBytes){
            throw 'File exceeds maximum permitted size.'
        }
        $stream=$response.GetResponseStream()
        $mode=if($offset -gt 0){[IO.FileMode]::Append}else{[IO.FileMode]::Create}
        $out=[IO.File]::Open($part,$mode,[IO.FileAccess]::Write,[IO.FileShare]::None)
        $buffer=New-Object byte[] 1048576
        [Int64]$total=$offset
        [Int64]$denominator=if($expectedSize -ge 0){$expectedSize}else{
            if($response.ContentLength -ge 0){$offset+$response.ContentLength}else{0}
        }
        $clock=[Diagnostics.Stopwatch]::StartNew()
        $lastUi=-1.0
        while(($n=$stream.Read($buffer,0,$buffer.Length)) -gt 0) {
            $total+=$n
            if($total -gt $maxBytes){throw 'Download exceeded permitted size.'}
            $out.Write($buffer,0,$n)
            if($denominator -gt 0) {
                if($clock.Elapsed.TotalSeconds-$lastUi -ge 0.25){
                    $lastUi=$clock.Elapsed.TotalSeconds
                    $speed=($total-$offset)/[Math]::Max(0.1,$lastUi)
                    $all=if($script:downloadTotal -gt 0){$script:downloadTotal}else{$denominator}
                    $done=if($script:downloadTotal -gt 0){$script:downloadDone+$total}else{$total}
                    $pct=[Math]::Min(100,100*$done/$all)
                    $eta=[TimeSpan]::FromSeconds([Math]::Min(864000,[Math]::Max(0,($all-$done)/[Math]::Max(1,$speed))))
                    Set-Status ("{0:N2} / {1:N2} GB | {2:N1}% | {3:N1} MB/s | ETA {4}" -f ($done/1e9),($all/1e9),$pct,($speed/1e6),$eta.ToString('hh\:mm\:ss')) ([int]$pct)
                }
            }
        }
    } finally {
        if($out){$out.Dispose()}
        if($stream){$stream.Dispose()}
        $response.Dispose()
    }
    if($expectedSize -ge 0 -and ([IO.FileInfo]$part).Length -ne $expectedSize) {
        throw "Download incomplete: $target (partial file kept for resume)"
    }
    $got=(Get-FileHash -LiteralPath $part -Algorithm SHA256).Hash
    if($got -ine $sha) {
        Remove-Item -LiteralPath $part -Force
        throw "SHA-256 mismatch: $target"
    }
    Move-Item -LiteralPath $part -Destination $target -Force
    return $true
}
function Ensure-GameFolder {
    if($cfg.GameDir -and (Test-Path -LiteralPath $cfg.GameDir -PathType Container)){return $true}
    $dialog=New-Object Windows.Forms.FolderBrowserDialog
    $dialog.Description='Choose the installation folder for DawnForge Pandaria.'
    if($dialog.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK){return $false}
    $selected=$dialog.SelectedPath
    if((Split-Path -Leaf $selected) -eq '_pandaria_' -and (Test-Path -LiteralPath (Join-Path $selected 'Wow.exe'))) { $selected=Split-Path -Parent $selected }
    $cfg.GameDir=$selected
    Save-Settings
    return $true
}
function Sync-Files([bool]$repair=$false) {
    if(-not (Ensure-GameFolder)){return}
    $manifest=Get-Manifest $defaultClientManifest
    $files=@($manifest.files | Where-Object { $null -ne $_ })
    if($files.Count -gt 30000){throw 'Manifest file count exceeds safety limit.'}
    if($files.Count -eq 0) {
        Set-Status 'No downloadable files have been published yet.' 0
        Msg 'No DawnForge patches are currently published. Select your existing legitimate Pandaria client in Options. Full game files are not distributed by this launcher.'
        return
    }
    $pending=Join-Path ([string]$cfg.GameDir) '.dawnforge-pandaria-download-pending'
    [IO.File]::WriteAllText($pending,'Pending download or repair; resume via DOWNLOAD.')
    $script:downloadTotal=[Int64](($files | Measure-Object -Property size -Sum).Sum)
    $script:downloadDone=[Int64]0
    $count=0
    foreach($f in $files){
        $count++
        if(-not $f.path -or -not $f.url -or -not $f.sha256){throw 'Incomplete file entry in manifest.'}
        $dest=Safe-Target ([string]$cfg.GameDir) ([string]$f.path)
        Set-Status "Checking $count / $($files.Count): $($f.path)"
        $fileSize=if($null -ne $f.size){[Int64]$f.size}else{[Int64]-1}
        Fetch-VerifiedFile ([string]$f.url) ([string]$f.sha256) $dest 85899345920 $fileSize | Out-Null
        $script:downloadDone += $fileSize
    }
    $script:downloadTotal=0
    Remove-Item -LiteralPath $pending -Force
    Set-Status 'Client files verified and up to date.' 100
    Refresh-PlayState
}
function Check-Server {
 $ServerTitle.Text='Checking server...'
 $ServerTitle.Foreground=[System.Windows.Media.Brushes]::Goldenrod
 $window.FindName('StatusDot').Fill=[System.Windows.Media.Brushes]::Goldenrod
 $window.FindName('PlayerCount').Text='Players online: unknown'
 try {
 $r=Invoke-RestMethod -Uri 'https://77.216.169.219/api/status' -TimeoutSec 5
 $online=$r.auth -and $r.world
 $ServerTitle.Text=if($online){'Online'}else{'Offline'}
 $ServerTitle.Foreground=if($online){[System.Windows.Media.Brushes]::LawnGreen}else{[System.Windows.Media.Brushes]::Tomato}
 $window.FindName('StatusDot').Fill=$ServerTitle.Foreground
 if($null -ne $r.online_players){$window.FindName('PlayerCount').Text="Players online: $($r.online_players)"}
 }catch{}
}
function Update-Launcher {
    try {$manifest=Get-Manifest} catch {return $false}
    $remote=$manifest.launcher
    if(-not $remote -or -not $remote.version -or -not $remote.url -or -not $remote.sha256){return $false}
    $current=[Version]'0.1.4';$latest=[Version]([string]$remote.version)
    if($latest -le $current){return $false}
    $res=[System.Windows.MessageBox]::Show("A newer launcher ($latest) is available. Install verified update now?",'Launcher update',[System.Windows.MessageBoxButton]::YesNo,[System.Windows.MessageBoxImage]::Question)
    if($res -ne 'Yes'){return $true}
    $next="$LauncherExe.dfnew"
    Fetch-VerifiedFile ([string]$remote.url) ([string]$remote.sha256) $next 104857600 | Out-Null
    $updater=Join-Path $AppDirectory 'apply-update.ps1'
    $script=@'
param([string]$OldExe,[string]$NewExe)
for($i=0;$i -lt 40;$i++) {
    try {
        Copy-Item -LiteralPath $NewExe -Destination $OldExe -Force -ErrorAction Stop
        Remove-Item -LiteralPath $NewExe -Force -ErrorAction SilentlyContinue
        Start-Process -FilePath $OldExe
        exit
    } catch {Start-Sleep -Milliseconds 500}
}
'@
    [IO.File]::WriteAllText($updater,$script)
    Start-Process powershell.exe -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-File',('"'+$updater+'"'),('"'+$LauncherExe+'"'),('"'+$next+'"')) -WindowStyle Hidden
    $window.Close()
    return $true
}
function Client-Installed {
 if(-not $cfg.GameDir){return $false}
 if(Test-Path (Join-Path $cfg.GameDir '.dawnforge-pandaria-download-pending')){return $false}
 return (Test-Path (Join-Path $cfg.GameDir 'Wow.exe') -PathType Leaf) -and (Test-Path (Join-Path $cfg.GameDir 'Data') -PathType Container)
}
function Refresh-PlayState {
 $window.FindName('Play').Content=if(Client-Installed){'PLAY'}else{'DOWNLOAD'}
}
function Play-Game {
 if(-not (Ensure-GameFolder)){return}
 if(-not (Client-Installed)){Sync-Files; if(-not (Client-Installed)){return}}
 $exe=Join-Path $cfg.GameDir 'Wow-64.exe'
 if(-not (Test-Path -LiteralPath $exe)){$exe=Join-Path $cfg.GameDir 'Wow.exe'}
 Start-Process -FilePath $exe -WorkingDirectory $cfg.GameDir
}
function Show-Options {
    # Public options deliberately expose only the user's local game folder.
    # Server routing, website and update endpoints are managed by the release configuration.
    $xaml=@'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" Title="DawnForge Pandaria - Options" Width="720" Height="222" Background="#10271F" Foreground="#FFF0D8A7" WindowStartupLocation="CenterOwner" ResizeMode="NoResize">
 <Grid Margin="22">
  <Grid.RowDefinitions><RowDefinition Height="58"/><RowDefinition Height="*"/></Grid.RowDefinitions>
  <TextBlock Grid.Row="0" Text="Game folder" VerticalAlignment="Center" FontSize="16"/>
  <TextBox Grid.Row="0" Name="Game" Margin="135,9,116,9" VerticalContentAlignment="Center" FontSize="14" Background="#18392D" Foreground="White" BorderBrush="#A88A4E"/>
  <Button Grid.Row="0" Name="Browse" Content="BROWSE" Width="104" Height="39" HorizontalAlignment="Right" VerticalAlignment="Center" Background="#285443" BorderBrush="#A88A4E" Foreground="White" Cursor="Hand"/>
  <TextBlock Grid.Row="1" Text="Choose the folder containing your existing WoW Pandaria game." FontSize="13" Foreground="#B8C6D5" VerticalAlignment="Top" Margin="0,8,0,0"/>
  <Button Grid.Row="1" Name="Save" Content="SAVE SETTINGS" Height="40" Width="180" HorizontalAlignment="Right" VerticalAlignment="Bottom" Background="#285443" BorderBrush="#A88A4E" Foreground="White" Cursor="Hand"/>
 </Grid>
</Window>
'@
    $o=[System.Windows.Markup.XamlReader]::Parse($xaml);$o.Owner=$window
    $game=$o.FindName('Game')
    $game.Text=[string]$cfg.GameDir
    $o.FindName('Browse').Add_Click({
        $picker=New-Object Windows.Forms.FolderBrowserDialog
        $picker.Description='Select your existing WoW Pandaria game folder'
        if($game.Text -and (Test-Path -LiteralPath $game.Text -PathType Container)){$picker.SelectedPath=$game.Text}
        try {
            if($picker.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK){$game.Text=$picker.SelectedPath}
        } finally {$picker.Dispose()}
    })
    $o.FindName('Save').Add_Click({
        $chosen=$game.Text.Trim()
        if($chosen -and -not (Test-Path -LiteralPath $chosen -PathType Container)){
            Err 'The selected game folder does not exist.'
            return
        }
        if((Split-Path -Leaf $chosen) -eq '_pandaria_' -and (Test-Path -LiteralPath (Join-Path $chosen 'Wow.exe'))) { $chosen=Split-Path -Parent $chosen }
        $cfg.GameDir=$chosen
        Save-Settings
        $o.DialogResult=$true
        $o.Close()
    })
    $o.ShowDialog() | Out-Null
    Check-Server
    Refresh-PlayState
}
$xaml=@'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" Title="DawnForge Pandaria Launcher" Width="1229" Height="819" Background="#10251D" WindowStyle="None" ResizeMode="NoResize" AllowsTransparency="True" WindowStartupLocation="CenterScreen">
<Viewbox Stretch="Uniform"><Canvas Width="1536" Height="1024">
<Image x:Name="Art" Width="1536" Height="1024" Stretch="Fill"/>
<Button x:Name="Home" Canvas.Left="53" Canvas.Top="360" Width="280" Height="75" Background="Transparent" BorderThickness="0" Cursor="Hand" Opacity="0.01"/>
<Button x:Name="Website" Canvas.Left="343" Canvas.Top="360" Width="280" Height="75" Background="Transparent" BorderThickness="0" Cursor="Hand" Opacity="0.01"/>
<Button x:Name="Downloads" Canvas.Left="633" Canvas.Top="360" Width="280" Height="75" Background="Transparent" BorderThickness="0" Cursor="Hand" Opacity="0.01"/>
<Button x:Name="Updates" Canvas.Left="923" Canvas.Top="360" Width="280" Height="75" Background="Transparent" BorderThickness="0" Cursor="Hand" Opacity="0.01"/>
<Button x:Name="Options" Canvas.Left="1213" Canvas.Top="360" Width="280" Height="75" Background="Transparent" BorderThickness="0" Cursor="Hand" Opacity="0.01"/>
<Button x:Name="Close" Canvas.Left="1463" Canvas.Top="10" Width="64" Height="55" Background="Transparent" BorderThickness="0" Cursor="Hand" Opacity="0.01"/>
<Button x:Name="Minimize" Canvas.Left="1397" Canvas.Top="10" Width="64" Height="55" Background="Transparent" BorderThickness="0" Cursor="Hand" Opacity="0.01"/>
<Button x:Name="Maximize" Canvas.Left="1330" Canvas.Top="10" Width="60" Height="55" Background="Transparent" BorderThickness="0" Cursor="Hand" Opacity="0.01"/>
<Border Canvas.Left="1040" Canvas.Top="466" Width="450" Height="282" CornerRadius="8" BorderBrush="#FFB99551" BorderThickness="0"><Border.Background><LinearGradientBrush StartPoint="0,0" EndPoint="1,1"><GradientStop Color="#FF081710" Offset="0"/><GradientStop Color="#FF183A2B" Offset="0.48"/><GradientStop Color="#FF07140E" Offset="1"/></LinearGradientBrush></Border.Background><StackPanel Margin="16,12"><StackPanel Orientation="Horizontal"><Ellipse x:Name="StatusDot" Width="22" Height="22" Fill="Goldenrod" Margin="0,0,14,0"><Ellipse.Effect><DropShadowEffect Color="#FF60DF30" BlurRadius="16" ShadowDepth="0"/></Ellipse.Effect></Ellipse><StackPanel><TextBlock Text="DawnForge Pandaria" FontSize="26" FontWeight="SemiBold" Foreground="#FFFFE7B7"/><TextBlock x:Name="ServerTitle" Text="Checking server..." FontSize="22" Foreground="Goldenrod"/></StackPanel></StackPanel><Border Height="1" Background="#806A4B" Margin="0,12,0,10"/><TextBlock x:Name="PlayerCount" Foreground="#FFF1E9D7" FontSize="23" Text="Players online: unknown"/><Border Height="1" Background="#806A4B" Margin="0,10,0,10"/><TextBlock Foreground="#FFF1E9D7" FontSize="22" Text="Website: dawnforge.eu"/><Border Height="1" Background="#806A4B" Margin="0,10,0,10"/><TextBlock Foreground="#FFF1E9D7" FontSize="22" Text="Client: 5.4.8 (18414)"/></StackPanel></Border>
<Border Canvas.Left="82" Canvas.Top="821" Width="900" Height="128" ><Border.Background><LinearGradientBrush StartPoint="0,0" EndPoint="0,1"><GradientStop Color="#FF142A20" Offset="0"/><GradientStop Color="#FF060F0B" Offset="1"/></LinearGradientBrush></Border.Background><StackPanel Margin="12"><TextBlock x:Name="Status" Foreground="#FFEBD3AA" FontSize="20" TextWrapping="Wrap" Text="Choose DOWNLOADS to install."/><ProgressBar x:Name="Progress" Height="22" Margin="0,16,0,0" Maximum="100" Background="#FF050C08" BorderBrush="#FFB99551" BorderThickness="1"><ProgressBar.Foreground><LinearGradientBrush StartPoint="0,0" EndPoint="0,1"><GradientStop Color="#FFBBFF72" Offset="0"/><GradientStop Color="#FF50C926" Offset="0.45"/><GradientStop Color="#FF19650B" Offset="1"/></LinearGradientBrush></ProgressBar.Foreground></ProgressBar></StackPanel></Border>
<Button x:Name="Play" Canvas.Left="1090" Canvas.Top="830" Width="360" Height="100" Foreground="#FFFFE7B7" FontFamily="Georgia" FontSize="43" FontWeight="Bold" Content="DOWNLOAD" Cursor="Hand"><Button.Template><ControlTemplate TargetType="Button"><Border CornerRadius="14" BorderBrush="#FFD9BB60" BorderThickness="1"><Border.Background><RadialGradientBrush Center="0.5,0.5" GradientOrigin="0.5,0.5" RadiusX="0.75" RadiusY="0.7"><GradientStop Color="#FF438D16" Offset="0"/><GradientStop Color="#FF1B5209" Offset="0.55"/><GradientStop Color="#FF082306" Offset="1"/></RadialGradientBrush></Border.Background><ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"><ContentPresenter.Effect><DropShadowEffect Color="#FF111900" ShadowDepth="2" BlurRadius="5"/></ContentPresenter.Effect></ContentPresenter></Border></ControlTemplate></Button.Template></Button>
<TextBlock Canvas.Left="55" Canvas.Top="980" Foreground="#FFFFE7B7" FontSize="17" Text="DAWNFORGE PANDARIA  |  Auto Updates  |  SHA-256 File Repair  |  Full Client Download"/><TextBlock Canvas.Left="1320" Canvas.Top="980" Foreground="#FFFFE7B7" FontSize="17" Text="Launcher v0.1.4"/>
</Canvas></Viewbox></Window>
'@
Add-Type -TypeDefinition @'
using System.Runtime.InteropServices;
public static class PandariaIdentity {
 [DllImport("shell32.dll", CharSet=CharSet.Unicode)]
 public static extern int SetCurrentProcessExplicitAppUserModelID(string id);
}
'@
[PandariaIdentity]::SetCurrentProcessExplicitAppUserModelID('DawnForge.Pandaria.Launcher') | Out-Null
$window=[System.Windows.Markup.XamlReader]::Parse($xaml)
try {
 $ico=[System.Drawing.Icon]::ExtractAssociatedIcon($LauncherExe)
 $window.Icon=[System.Windows.Interop.Imaging]::CreateBitmapSourceFromHIcon($ico.Handle,[System.Windows.Int32Rect]::Empty,[System.Windows.Media.Imaging.BitmapSizeOptions]::FromEmptyOptions())
 $ico.Dispose()
}catch{}
$Art=$window.FindName('Art');$StatusText=$window.FindName('Status');$Progress=$window.FindName('Progress');$ServerTitle=$window.FindName('ServerTitle')
$img=Join-Path $AppDirectory 'artwork.png'
if(Test-Path -LiteralPath $img){
    $bitmap=New-Object System.Windows.Media.Imaging.BitmapImage
    $bitmap.BeginInit();$bitmap.UriSource=[Uri]::new($img);$bitmap.CacheOption=[System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad;$bitmap.EndInit();$bitmap.Freeze()
    $Art.Source=$bitmap
}
$window.FindName('Close').Add_Click({$window.Close()})
$window.FindName('Minimize').Add_Click({$window.WindowState=[System.Windows.WindowState]::Minimized})
$window.FindName('Maximize').Add_Click({if($window.WindowState -eq 'Maximized'){$window.WindowState='Normal'}else{$window.WindowState='Maximized'}})
$window.Add_MouseLeftButtonDown({if([System.Windows.Input.Mouse]::GetPosition($window).Y -lt 48 -and $_.ChangedButton -eq [System.Windows.Input.MouseButton]::Left){$window.DragMove()}})
$window.FindName('Home').Add_Click({Check-Server;Set-Status 'Ready. Download or update your game.' 0})
$window.FindName('Website').Add_Click({if(Valid-Https $cfg.SiteUrl){Start-Process ([string]$cfg.SiteUrl)}else{Err 'Website URL is invalid.'}})
$window.FindName('Options').Add_Click({try{Show-Options}catch{Err $_.Exception.Message}})
$window.FindName('Downloads').Add_Click({try{Sync-Files}catch{Set-Status 'Download or repair failed.' 0;Err $_.Exception.Message}})
$window.FindName('Updates').Add_Click({try{if(-not (Update-Launcher)){Sync-Files}}catch{Set-Status 'Update check failed.' 0;Err $_.Exception.Message}})
$window.FindName('Play').Add_Click({try{Play-Game}catch{Err $_.Exception.Message}})
$statusTimer=New-Object System.Windows.Threading.DispatcherTimer
$statusTimer.Interval=[TimeSpan]::FromSeconds(30)
$statusTimer.Add_Tick({Check-Server})
$window.Add_ContentRendered({Check-Server;Refresh-PlayState;$statusTimer.Start()})
$window.Add_Closed({$statusTimer.Stop()})
$window.ShowDialog() | Out-Null