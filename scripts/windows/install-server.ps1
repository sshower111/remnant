# One-time setup on the PC: start Remnant's recipe server whenever you log in to Windows, so
# it never has to be started by hand. Registers the "Remnant server" scheduled task (it runs
# run-server.ps1 hidden, restarts it if it crashes), then starts it now, stopping a server
# already running in a console window.
#
#   .\scripts\windows\install-server.ps1      set up (again) and start
#   .\scripts\windows\restart-server.ps1      after `git pull`
#   Unregister-ScheduledTask -TaskName "Remnant server" -Confirm:$false     undo

$ErrorActionPreference = "Stop"
$task = "Remnant server"
$run = Join-Path $PSScriptRoot "run-server.ps1"
$python = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path + "\.venv\Scripts\python.exe"
if (-not (Test-Path $python)) {
    Write-Host "No virtual environment at $python; set it up first (README)."
    exit 1
}

$action = New-ScheduledTaskAction -Execute "powershell.exe" `
    -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$run`""
$trigger = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) `
    -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName $task -Action $action -Trigger $trigger -Principal $principal -Settings $settings `
    -Description "Remnant's recipe server for the iPhone app (uvicorn on port 8000). See scripts\windows." -Force | Out-Null
Write-Host "Set up: the recipe server now starts when you log in to Windows."

& (Join-Path $PSScriptRoot "restart-server.ps1")
