$ErrorActionPreference = 'Stop'
$app = Join-Path $PSScriptRoot 'app'
foreach ($file in Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.ps1' -Recurse) {
    $tokens = $null
    $errors = $null
    [void][Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
    if ($errors.Count) { throw ($errors | Out-String) }
}
. (Join-Path $app 'operations.ps1')

function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

$fixture = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
[void][IO.Directory]::CreateDirectory($fixture)
try {
    $target = Safe-Target $fixture 'Data/enUS/test.bin'
    Assert-True ($target -eq (Join-Path $fixture 'Data/enUS/test.bin')) 'Valid client path was rejected.'
    foreach ($path in '../escape.bin', 'Data/../escape.bin', 'C:/escape.bin', '/escape.bin', 'Data/con.txt', 'Data/test.bin.dfpart') {
        $rejected = $false
        try { Safe-Target $fixture $path | Out-Null } catch { $rejected = $true }
        Assert-True $rejected "Unsafe path accepted: $path"
    }

    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $target))
    [byte[]]$script:payload = 1, 2, 3, 4, 5, 6, 7, 8
    $expected = Join-Path $fixture 'expected.bin'
    [IO.File]::WriteAllBytes($expected, $script:payload)
    $hash = (Get-FileHash -LiteralPath $expected -Algorithm SHA256).Hash
    [IO.File]::WriteAllBytes($target, [byte[]](9, 9))
    [IO.File]::WriteAllBytes("$target.dfpart", [byte[]](1, 2, 3))
    $queue = [Collections.Concurrent.ConcurrentQueue[object]]::new()

    function Open-Response($Url, [int64]$Offset, $Launcher) {
        $script:lastOffset = $Offset
        $result = [pscustomobject]@{
            ContentLength = $script:payload.Length - $Offset
            StatusCode = if ($Offset) { [Net.HttpStatusCode]::PartialContent } else { [Net.HttpStatusCode]::OK }
            Headers = @{ 'Content-Range' = "bytes $Offset-7/8" }
            Payload = [byte[]]$script:payload[$Offset..7]
        }
        $result | Add-Member ScriptMethod GetResponseStream { [IO.MemoryStream]::new($this.Payload) }
        $result | Add-Member ScriptMethod Dispose {}
        return $result
    }

    Fetch-VerifiedFile 'https://example.invalid' $hash $target 8 100 $queue 'test' 0 8
    Assert-True ($script:lastOffset -eq 3) 'Download did not resume from the existing offset.'
    Assert-True ((Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash -eq $hash) 'Verified file did not replace the damaged client file.'
    Assert-True (-not [IO.File]::Exists("$target.dfpart")) 'Partial file was not consumed.'
    $badHash = '0' * 64
    $failed = $false
    try { Fetch-VerifiedFile 'https://example.invalid' $badHash $target 8 100 $queue 'test' 0 8 } catch {
        $failed = $_.Exception.Message -like 'SHA-256 verification failed*'
    }
    Assert-True $failed 'Invalid SHA-256 was accepted.'
    Assert-True ((Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash -eq $hash) 'Failed repair damaged the installed file.'
} finally { Remove-Item -LiteralPath $fixture -Recurse -Force }

if ($env:OS -eq 'Windows_NT') {
    & (Join-Path $app 'launcher.ps1') -AppDirectory $app -LauncherExe (Join-Path $PSScriptRoot 'dist/DawnForgePandariaLauncher.exe') -SmokeTest
    $icon = [Drawing.Icon]::ExtractAssociatedIcon((Join-Path $PSScriptRoot 'dist/DawnForgePandariaLauncher.exe'))
    if (-not $icon) { throw 'Executable icon is missing.' }
    $icon.Dispose()
}
Write-Output 'Pandaria parser, download and repair tests passed.'
