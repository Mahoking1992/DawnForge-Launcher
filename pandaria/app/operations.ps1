$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$script:origin = 'https://77.216.169.219'
$script:launcherVersion = [version]'0.1.9'
$script:pendingFile = '.dawnforge-pandaria-download-pending'

function Open-Response([string]$Url, [int64]$Offset = 0, [bool]$AllowReleaseRedirect = $false) {
    for ($hop = 0; $hop -lt 5; $hop++) {
        $uri = [uri]$Url
        if (-not $uri.IsAbsoluteUri -or $uri.Scheme -ne 'https' -or $uri.UserInfo -or -not $uri.IsDefaultPort) {
            throw 'The download address must use HTTPS.'
        }
        $trusted = $uri.Host -eq '77.216.169.219'
        if ($AllowReleaseRedirect) {
            $trusted = ($uri.Host -eq 'github.com' -and $uri.AbsolutePath -like '/Mahoking1992/DawnForge-Launcher/releases/download/*') -or
                ($hop -gt 0 -and $uri.Host -in 'release-assets.githubusercontent.com', 'objects.githubusercontent.com')
        }
        if (-not $trusted) { throw 'The download address is outside the Pandaria update channel.' }
        $request = [Net.HttpWebRequest][Net.WebRequest]::Create($uri)
        $request.UserAgent = "DawnForgePandariaLauncher/$script:launcherVersion"
        $request.AllowAutoRedirect = $false
        $request.Timeout = 12000
        $request.ReadWriteTimeout = 15000
        if ($Offset -gt 0) { $request.AddRange($Offset) }
        try {
            $response = $request.GetResponse()
        } catch [Net.WebException] {
            if ($_.Exception.Response) { $_.Exception.Response.Dispose() }
            throw
        }
        if ([int]$response.StatusCode -notin 301, 302, 303, 307, 308) { return $response }
        try { $Url = [uri]::new($uri, $response.Headers['Location']).AbsoluteUri }
        finally { $response.Dispose() }
    }
    throw 'Too many download redirects.'
}

function Read-Endpoint([string]$Path) {
    $response = Open-Response "$script:origin/$Path"
    try {
        $reader = [IO.StreamReader]::new($response.GetResponseStream())
        try {
            $buffer = New-Object char[] 8192
            $json = [Text.StringBuilder]::new()
            while (($read = $reader.Read($buffer, 0, $buffer.Length)) -gt 0) {
                if ($json.Length + $read -gt 4194304) { throw 'Response exceeds the size limit.' }
                [void]$json.Append($buffer, 0, $read)
            }
            return ConvertFrom-Json -InputObject $json.ToString()
        } finally { $reader.Dispose() }
    } finally { $response.Dispose() }
}

function Safe-Target([string]$Base, [string]$Relative) {
    $segments = $Relative -split '[\\/]'
    $root = [IO.Path]::GetFullPath($Base)
    $target = $root
    foreach ($segment in $segments) {
        if (-not $segment -or $segment -match '[<>:"|?*\x00-\x1f]|[. ]$|^(?i:CON|PRN|AUX|NUL|COM[1-9¹²³]|LPT[1-9¹²³])(?:\.|$)|\.dfpart$|^\.dawnforge-pandaria-download-pending$') {
            throw "Unsafe client manifest path: $Relative"
        }
        $target = Join-Path $target $segment
        Assert-RegularPath $target
    }
    return $target
}

function Assert-RegularPath([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "The download path contains a symbolic link or junction: $Path"
    }
}

function Publish-Progress($Queue, [string]$Message, [int64]$Done = 0, [int64]$Total = 0, [double]$Speed = 0) {
    $Queue.Enqueue(@{ Message = $Message; Done = $Done; Total = $Total; Speed = $Speed })
}

function Fetch-VerifiedFile($Url, [string]$Sha, [string]$Target, [int64]$Size, [int64]$Limit,
        $Queue, [string]$Label, [int64]$Done, [int64]$Total, [bool]$Launcher = $false) {
    if ($Sha -notmatch '^[0-9a-f]{64}$' -or $Size -gt $Limit) { throw 'Invalid download size or SHA-256.' }
    Assert-RegularPath $Target
    if ([IO.File]::Exists($Target) -and ($Size -lt 0 -or ([IO.FileInfo]$Target).Length -eq $Size) -and
        (Get-FileHash -LiteralPath $Target -Algorithm SHA256).Hash -eq $Sha) { return }

    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $Target))
    $part = "$Target.dfpart"
    Assert-RegularPath $part
    [int64]$offset = if ([IO.File]::Exists($part)) { ([IO.FileInfo]$part).Length } else { 0 }
    if ($offset -gt $Limit -or ($Size -ge 0 -and $offset -gt $Size)) {
        [IO.File]::Delete($part)
        $offset = 0
    }

    $complete = [IO.File]::Exists($part) -and ($offset -eq $Size -or $Size -lt 0) -and
        (Get-FileHash -LiteralPath $part -Algorithm SHA256).Hash -eq $Sha
    if (-not $complete) {
        if ($offset -eq $Size) {
            [IO.File]::Delete($part)
            $offset = 0
        }
        try {
            $response = Open-Response $Url $offset $Launcher
        } catch [Net.WebException] {
            if ($offset -eq 0 -or $_.Exception.Response.StatusCode -ne [Net.HttpStatusCode]::RequestedRangeNotSatisfiable) { throw }
            [IO.File]::Delete($part)
            $offset = 0
            $response = Open-Response $Url 0 $Launcher
        }
        try {
            if ($offset -gt 0 -and $response.StatusCode -eq [Net.HttpStatusCode]::OK) { $offset = 0 }
            if ($offset -gt 0) {
                $range = [string]$response.Headers['Content-Range']
                if ($response.StatusCode -ne [Net.HttpStatusCode]::PartialContent -or $range -notmatch "^bytes $offset-(\d+)/(\d+)$" -or
                    ($Size -ge 0 -and [int64]$Matches[2] -ne $Size)) { throw 'Invalid response to a resume request.' }
                if ($Size -lt 0 -and [int64]$Matches[2] -gt $Limit) { throw 'Download exceeds the size limit.' }
            } elseif ($response.StatusCode -ne [Net.HttpStatusCode]::OK) { throw 'Unexpected download response.' }

            $fileLimit = if ($Size -ge 0) { $Size } else { $Limit }
            if ($response.ContentLength -ge 0 -and $offset + $response.ContentLength -gt $fileLimit) { throw 'Download exceeds the expected size.' }
            $aggregate = if ($Total -gt 0) { $Total } elseif ($response.ContentLength -ge 0) { $offset + $response.ContentLength } else { 0 }
            $mode = if ($offset -gt 0) { [IO.FileMode]::Append } else { [IO.FileMode]::Create }
            $stream = $response.GetResponseStream()
            $output = $null
            try {
                $output = [IO.File]::Open($part, $mode, [IO.FileAccess]::Write, [IO.FileShare]::None)
                $buffer = New-Object byte[] 262144
                $clock = [Diagnostics.Stopwatch]::StartNew()
                $position = $offset
                $lastPosition = $offset
                $lastTime = 0
                Publish-Progress $Queue $Label ($Done + $position) $aggregate
                while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                    $position += $read
                    if ($position -gt $fileLimit) { throw 'Download exceeds the expected size.' }
                    $output.Write($buffer, 0, $read)
                    $time = $clock.Elapsed.TotalSeconds
                    if ($time - $lastTime -ge 0.3) {
                        Publish-Progress $Queue $Label ($Done + $position) $aggregate (($position - $lastPosition) / ($time - $lastTime))
                        $lastPosition = $position
                        $lastTime = $time
                    }
                }
            } finally {
                if ($output) { $output.Dispose() }
                $stream.Dispose()
            }
        } finally { $response.Dispose() }
        if ($Size -ge 0 -and ([IO.FileInfo]$part).Length -ne $Size) { throw 'Download interrupted. Run Downloads to continue.' }
        Publish-Progress $Queue "Verifying $Label" ($Done + $position) $aggregate
        if ((Get-FileHash -LiteralPath $part -Algorithm SHA256).Hash -ne $Sha) {
            [IO.File]::Delete($part)
            throw 'SHA-256 verification failed. Retry to download a fresh copy.'
        }
    }

    if ([IO.File]::Exists($Target)) {
        [IO.File]::Replace($part, $Target, [NullString]::Value)
    } else {
        [IO.File]::Move($part, $Target)
    }
}


function Set-PandariaRealmlist([string]$GameDir) {
    foreach ($relative in @(
        'WTF/Config.wtf',
        'WTF/RunOnce.wtf',
        'Data/enUS/realmlist.wtf'
    )) {
        $path = Safe-Target $GameDir $relative
        [void][IO.Directory]::CreateDirectory(
            (Split-Path -Parent $path)
        )

        $lines = @()
        if ([IO.File]::Exists($path)) {
            $lines = @(
                [IO.File]::ReadAllLines($path) |
                Where-Object {
                    $_ -notmatch '^\s*SET\s+realmlist\s+'
                }
            )
        }

        $lines += 'SET realmlist "77.216.169.219"'

        [IO.File]::WriteAllLines(
            $path,
            [string[]]$lines,
            [Text.UTF8Encoding]::new($false)
        )
    }
}

function Sync-Client([string]$GameDir, $Queue, [string]$LauncherExe) {
    $data = Join-Path $GameDir 'Data'
    $archive = Join-Path $GameDir '.pandaria-client.zip'
    $zipPending = Join-Path $GameDir '.pandaria-archive-pending'

    if (-not (Test-Path -LiteralPath $data) -or
        (Test-Path -LiteralPath $zipPending) -or
        (Test-Path -LiteralPath $archive)) {

        Assert-RegularPath $GameDir
        Assert-RegularPath $zipPending

        $pending = Join-Path $GameDir $script:pendingFile
        Assert-RegularPath $pending
        [IO.File]::WriteAllText($pending, 'Installation pending')
        [IO.File]::WriteAllText($zipPending, 'ZIP installation pending')

        Publish-Progress $Queue 'Starting parallel ZIP download...'

        $errorFile = Join-Path $GameDir '.pandaria-install-error'
        Remove-Item -LiteralPath $errorFile -Force -ErrorAction SilentlyContinue


        $phaseFile = Join-Path $GameDir '.pandaria-phase'
        Remove-Item -LiteralPath $phaseFile -Force -ErrorAction SilentlyContinue
        $lastPhase = ''
        [int64]$phasePrevious = 0

        $process = Start-Process -FilePath $LauncherExe `
            -ArgumentList ('--install-archive "' + $GameDir + '"') `
            -PassThru -WindowStyle Hidden

        [int64]$total = 23963441085
        [int64]$previous = 0
        $last = Get-Date

        while (-not $process.HasExited) {
            [int64]$done = 0

            $progressFile = Join-Path $GameDir '.pandaria-progress'
            $done = $previous

            if (Test-Path -LiteralPath $progressFile) {
                try {
                    [int64]$value = [IO.File]::ReadAllText($progressFile)
                    if ($value -ge $previous -and $value -le $total) {
                        $done = $value
                    }
                } catch {}
            }

            $now = Get-Date
            $elapsed = ($now - $last).TotalSeconds
            $speed = 0

            if ($elapsed -gt 0 -and $done -ge $previous) {
                $speed = ($done - $previous) / $elapsed
            }


            $phaseShown = $false
            if (Test-Path -LiteralPath $phaseFile) {
                try {
                    $parts = [IO.File]::ReadAllText($phaseFile).Split('|')
                    if ($parts.Count -eq 5) {
                        $phase = $parts[0]
                        [int64]$phaseDone = $parts[1]
                        [int64]$phaseTotal = $parts[2]
                        $phaseSpeed = 0
                        if ($phase -eq $lastPhase -and $elapsed -gt 0) {
                            $phaseSpeed = [Math]::Max(0, ($phaseDone - $phasePrevious) / $elapsed)
                        }
                        $message = $phase
                        if ($phase -eq 'Extracting client') {
                            $message += " - $($parts[3]) / $($parts[4]) files"
                        }
                        Publish-Progress $Queue $message $phaseDone $phaseTotal $phaseSpeed
                        $lastPhase = $phase
                        $phasePrevious = $phaseDone
                        $phaseShown = $true
                    }
                } catch {}
            }
            if (-not $phaseShown) {
                Publish-Progress $Queue 'Downloading with 8 connections...' $done $total $speed
            }

            $previous = $done
            $last = $now

            Start-Sleep -Seconds 1
            $process.Refresh()
        }


        $process.WaitForExit()
        Remove-Item -LiteralPath $phaseFile -Force -ErrorAction SilentlyContinue

        if ($process.ExitCode -ne 0) {
            if (Test-Path -LiteralPath $errorFile) {
                throw ([IO.File]::ReadAllText($errorFile))
            }
            throw 'ZIP installation failed. Retry to resume.'
        }

        Set-PandariaRealmlist $GameDir

        [IO.File]::Delete($zipPending)
        [IO.File]::Delete($pending)

        Publish-Progress $Queue 'Installation complete. Ready to play.' $total $total
        return
    }

    $manifest = Read-Endpoint 'client/manifest.json'
    if ($manifest.schemaVersion -ne 1 -or $manifest.build -ne 18414) { throw 'Unsupported Pandaria client manifest.' }
    $files = @($manifest.files)
    if (-not $files.Count -or $files.Count -gt 30000) { throw 'Invalid Pandaria client file count.' }
    $paths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    [int64]$total = 0
    foreach ($file in $files) {
        $target = Safe-Target $GameDir $file.path
        $uri = [uri]$file.url
        if (-not $paths.Add($target) -or $file.size -isnot [ValueType] -or $file.size -lt 0 -or
            $file.size -gt 80GB -or $file.sha256 -notmatch '^[0-9a-f]{64}$' -or
            -not $uri.IsAbsoluteUri -or $uri.GetLeftPart([UriPartial]::Authority) -ne $script:origin -or
            -not $uri.AbsolutePath.StartsWith('/client/', [StringComparison]::Ordinal)) { throw 'Invalid client manifest entry.' }
        $total += [int64]$file.size
    }
    $pending = Join-Path $GameDir $script:pendingFile
    Assert-RegularPath $pending
    [IO.File]::WriteAllText($pending, 'Resume download or repair from Downloads.')
    [int64]$done = 0
    foreach ($file in $files) {
        $target = Safe-Target $GameDir $file.path
        Publish-Progress $Queue "Checking $($file.path)" $done $total
        if ($file.path -notin @(
            'WTF/Config.wtf',
            'WTF/RunOnce.wtf',
            'Data/enUS/realmlist.wtf'
        )) {
        Fetch-VerifiedFile $file.url $file.sha256 $target $file.size 80GB $Queue $file.path $done $total
        }
        $done += [int64]$file.size
    }
    Set-PandariaRealmlist $GameDir
    [IO.File]::Delete($pending)
    Publish-Progress $Queue 'Client files verified and ready to play.' $done $total
}

function Get-LauncherUpdate {
    $manifest = Read-Endpoint 'launcher-update.json'
    if ($manifest.schemaVersion -ne 1 -or -not $manifest.launcher) { throw 'Invalid launcher update manifest.' }
    if ([version]$manifest.launcher.version -gt $script:launcherVersion) { return $manifest.launcher }
}
