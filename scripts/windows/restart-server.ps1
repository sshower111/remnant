# Restarts Remnant's recipe server, e.g. after `git pull`: stops whatever serves port 8000
# (the scheduled task's server, or one started by hand), then starts the "Remnant server"
# task again. install-server.ps1 sets the task up.

$task = "Remnant server"
if (-not (Get-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue)) {
    Write-Host "The '$task' task isn't set up yet: run scripts\windows\install-server.ps1 first."
    exit 1
}

Stop-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue
foreach ($c in @(Get-NetTCPConnection -LocalPort 8000 -State Listen -ErrorAction SilentlyContinue)) {
    Stop-Process -Id $c.OwningProcess -Force -ErrorAction SilentlyContinue
}
Start-Sleep -Seconds 2

Start-ScheduledTask -TaskName $task
for ($i = 0; $i -lt 15; $i++) {
    Start-Sleep -Seconds 1
    if (Get-NetTCPConnection -LocalPort 8000 -State Listen -ErrorAction SilentlyContinue) {
        Write-Host "Remnant's recipe server is running on port 8000."
        exit 0
    }
}
Write-Host "The server didn't start within 15 s; see the end of data\server.log."
exit 1
