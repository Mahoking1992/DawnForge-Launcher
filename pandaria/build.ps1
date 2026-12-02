$ErrorActionPreference='Stop'
Set-Location $PSScriptRoot
$env:GOOS='windows'
$env:GOARCH='amd64'
$env:CGO_ENABLED='0'
New-Item -ItemType Directory -Force dist | Out-Null
go build -trimpath -ldflags '-s -w -H windowsgui' -o dist/DawnForgePandariaLauncher.exe app/main.go
if($LASTEXITCODE -ne 0){throw 'Build failed'}
Get-FileHash dist/DawnForgePandariaLauncher.exe -Algorithm SHA256
