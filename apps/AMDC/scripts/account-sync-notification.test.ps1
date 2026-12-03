$ErrorActionPreference = 'Stop'
$sourcePath = Join-Path $PSScriptRoot 'sync-account-profiles.ps1'
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($sourcePath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count) { throw ($parseErrors | Out-String) }

$wrapper = $ast.Find({
  param($node)
  $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Send-NtfyBestEffort'
}, $true)
$main = $ast.EndBlock.Statements | Where-Object {
  $_ -is [System.Management.Automation.Language.TryStatementAst] -and $_.Extent.Text.Contains('===== AMDC 账号登录态检测开始 =====')
} | Select-Object -First 1
if (-not $wrapper -or -not $main) { throw 'Notification wrapper or main flow not found.' }
$flow = $main.Extent.Text
if (@([regex]::Matches($flow, '\bSend-NtfyBestEffort\b')).Count -ne 4 -or
    [regex]::IsMatch($flow, '\bSend-Ntfy\s+-')) {
  throw 'Every notification in the main flow must use the notification wrapper.'
}
$gateIndex = $flow.IndexOf('Test-AllProfilesAuthenticated')
$cleanupIndex = $flow.IndexOf('Invoke-AccountCacheCleanup')
$pushIndex = $flow.IndexOf('Push-ToGitHub')
if ($gateIndex -lt 0 -or $cleanupIndex -le $gateIndex -or $pushIndex -le $cleanupIndex -or
    -not $flow.Contains("throw 'auth check failed to run'") -or
    -not $flow.Contains('账号检查未全部通过')) {
  throw 'Authentication failures must still stop the backup before cleanup and push.'
}
Invoke-Expression $wrapper.Extent.Text

$script:TestLogs = [System.Collections.Generic.List[string]]::new()
$script:MockCalls = [System.Collections.Generic.List[object]]::new()
function Write-SyncLog([string]$Message) { $script:TestLogs.Add($Message) }
function Send-Ntfy {
  param($Title, $Body, $Priority, $Tags)
  $script:MockCalls.Add(@($Title, $Body, $Priority, $Tags))
  if ($script:ThrowNotification) { throw 'synthetic private error' }
}

$script:ThrowNotification = $true
foreach ($title in @('start', 'check result', 'sync result')) {
  Send-NtfyBestEffort -Title $title -Body 'mock body' -Priority 4 -Tags 'warning'
}
if ($script:MockCalls.Count -ne 3 -or @($script:TestLogs | Where-Object { $_ -match 'ntfy 通知异常，流程继续' }).Count -ne 3 -or
    ($script:TestLogs -match 'synthetic private error')) {
  throw 'Notification exceptions must be recorded without exposing the original error or interrupting the caller.'
}
$script:ThrowNotification = $false
Send-NtfyBestEffort -Title 'success' -Body 'mock body' -Priority 2 -Tags 'ok'
$last = $script:MockCalls[-1]
if ($script:TestLogs.Count -ne 3 -or $last[0] -ne 'success' -or $last[1] -ne 'mock body' -or $last[2] -ne 2 -or $last[3] -ne 'ok') {
  throw 'Successful notification arguments or logging changed.'
}
$sender = $ast.Find({
  param($node)
  $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Send-Ntfy'
}, $true)
if (-not $sender) { throw 'Notification sender not found.' }
Invoke-Expression $sender.Extent.Text
function Get-NtfyConfig { throw 'Skipped notification must not access configuration.' }
$SkipNotifications = $true
$DryRun = $false
Send-Ntfy -Title 'skip test' -Body 'mock body'
if (-not ($script:TestLogs -match '已按请求跳过 ntfy 通知: skip test')) {
  throw 'SkipNotifications did not suppress the notification.'
}
Write-Output 'account sync notification isolation test ok'
