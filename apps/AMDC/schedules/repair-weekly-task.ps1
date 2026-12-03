[CmdletBinding(SupportsShouldProcess = $true)]
param()
$ErrorActionPreference = 'Stop'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '../../..')).Path
$projectDir = Join-Path $repoRoot 'apps/AMDC'
$task = Get-ScheduledTask -TaskName 'AMDC Weekly'
if ($task.State -eq 'Running') { throw 'Weekly task is running; refusing to change it.' }
$runtime = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\pwsh.exe'
if (-not (Test-Path -LiteralPath $runtime)) { throw "Missing runtime: $runtime" }
$next = (Get-Date).Date.AddHours(8)
while ($next.DayOfWeek -ne [DayOfWeek]::Wednesday -or $next -le (Get-Date)) { $next = $next.AddDays(1) }
$trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Wednesday -At $next
$trigger.StartBoundary = $next.ToString('yyyy-MM-ddTHH:mm:ss')
$script = Join-Path $projectDir 'scripts/run_amdc_scheduled.ps1'
$arguments = '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $script + '" -ProjectDir "' + $projectDir + '"'
$action = New-ScheduledTaskAction -Execute $runtime -Argument $arguments -WorkingDirectory $projectDir
if ($PSCmdlet.ShouldProcess('AMDC Weekly', 'Enable future Wednesday 08:00 runs with stable PowerShell; do not run now')) {
    $backup = Join-Path $projectDir ('Cache/schedule-backups/' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
    New-Item -ItemType Directory -Path $backup -Force | Out-Null
    Export-ScheduledTask -TaskName 'AMDC Weekly' | Set-Content -LiteralPath (Join-Path $backup 'AMDC-Weekly-before.xml') -Encoding unicode
    $configPath = Join-Path $projectDir 'amdc-config.json'
    Copy-Item -LiteralPath $configPath -Destination (Join-Path $backup 'amdc-config-before.json')
    $task.Settings.Enabled = $true
    Set-ScheduledTask -TaskName 'AMDC Weekly' -Action $action -Trigger $trigger -Settings $task.Settings | Out-Null
    Enable-ScheduledTask -TaskName 'AMDC Weekly' | Out-Null
    $config = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
    $config.schedule.enabled = $true
    $config.schedule.hour = 8
    $config.schedule.minute = 0
    $config | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $configPath -Encoding utf8
    $actual = Get-ScheduledTask -TaskName 'AMDC Weekly'
    $info = Get-ScheduledTaskInfo -TaskName 'AMDC Weekly'
    if (-not $actual.Settings.Enabled -or $actual.Actions[0].Execute -ne $runtime -or $actual.Triggers[0].StartBoundary -ne $trigger.StartBoundary) { throw 'Task verification failed.' }
    [pscustomobject]@{state=[string]$actual.State;execute=$actual.Actions[0].Execute;nextRun=$info.NextRunTime;backup=$backup} | ConvertTo-Json
}
