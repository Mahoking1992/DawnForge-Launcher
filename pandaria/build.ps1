$ErrorActionPreference = 'Stop'
$env:GOOS = 'windows'
$env:GOARCH = 'amd64'
$env:CGO_ENABLED = '0'
$artifact = Join-Path $PSScriptRoot 'dist/DawnForgePandariaLauncher.exe'
New-Item -ItemType Directory -Force (Split-Path -Parent $artifact) | Out-Null
Push-Location (Join-Path $PSScriptRoot 'app')
try {
    go build -trimpath -ldflags '-s -w -H windowsgui' -o $artifact .
    if ($LASTEXITCODE) { throw 'Build failed.' }
    Get-FileHash -LiteralPath $artifact -Algorithm SHA256
} finally { Pop-Location }
