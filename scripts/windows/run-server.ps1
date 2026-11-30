# Runs Remnant's recipe server (uvicorn) from this checkout, appending its output to
# data\server.log. The "Remnant server" scheduled task starts it at logon (install-server.ps1);
# it also works by hand.

$ErrorActionPreference = "Stop"
$repo = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
Set-Location $repo
New-Item -ItemType Directory -Force -Path data | Out-Null

# Keep the log small: start a new one past 5 MB (the previous one is kept as server.old.log).
$log = Join-Path $repo "data\server.log"
if ((Test-Path $log) -and (Get-Item $log).Length -gt 5MB) {
    Move-Item -Force $log (Join-Path $repo "data\server.old.log")
}
Add-Content -Path $log -Value "--- $(Get-Date -Format s) starting the recipe server" -Encoding utf8

$python = Join-Path $repo ".venv\Scripts\python.exe"
# cmd does the redirect so the log stays plain UTF-8 text (PowerShell 5 would write UTF-16).
cmd /c "`"$python`" -m uvicorn api.app:app --host 0.0.0.0 --port 8000 >> `"$log`" 2>&1"
