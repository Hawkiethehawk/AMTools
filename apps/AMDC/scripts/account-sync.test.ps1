$ErrorActionPreference = 'Stop'

$sourcePath = Join-Path $PSScriptRoot 'sync-account-profiles.ps1'
$sourceText = Get-Content -LiteralPath $sourcePath -Raw -Encoding UTF8
$mainFlowIndex = $sourceText.IndexOf("try {`n  Write-SyncLog '===== AMDC")
if ($mainFlowIndex -lt 0) {
  $mainFlowIndex = $sourceText.IndexOf("try {`r`n  Write-SyncLog '===== AMDC")
}
if (-not $sourceText.Contains('Invoke-AccountCacheCleanup') -or
    $mainFlowIndex -lt 0 -or
    $sourceText.IndexOf('Invoke-AccountCacheCleanup', $mainFlowIndex) -lt 0) {
  throw 'The daily account sync does not invoke Chromium cache cleanup.'
}
$authGateIndex = $sourceText.IndexOf('Test-AllProfilesAuthenticated', $mainFlowIndex)
$cacheCleanupIndex = $sourceText.IndexOf('Invoke-AccountCacheCleanup', $mainFlowIndex)
$stagingIndex = $sourceText.IndexOf('Sync-Staging -OkDirs', $mainFlowIndex)
$pushIndex = $sourceText.IndexOf('Push-ToGitHub', $mainFlowIndex)
if ($authGateIndex -lt 0 -or $cacheCleanupIndex -le $authGateIndex -or
    $stagingIndex -le $authGateIndex -or $pushIndex -le $authGateIndex) {
  throw 'The all-profile authentication gate must precede cache cleanup, staging, and GitHub push.'
}
$retryGuardPattern = '(?s)if\s*\(\s*\$okDirs\.Count\s*-eq\s*0\s*\)\s*\{\s*Write-SyncLog\s+''[^'']+''\s*throw\s+''[^'']+''\s*\}'
if (-not [regex]::IsMatch($sourceText, $retryGuardPattern)) {
  throw 'The daily account sync must fail when no account passes authentication so Task Scheduler can retry.'
}
if (-not $sourceText.Contains("'--noproxy', `$ntfyHost") -or
    -not $sourceText.Contains("'--retry', '2', '--retry-all-errors'") -or
    -not $sourceText.Contains('throw "ntfy notification failed:')) {
  throw 'ntfy notifications must bypass the failing local proxy, retry, and surface final failure.'
}
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
  $sourcePath,
  [ref]$tokens,
  [ref]$parseErrors
)
if ($parseErrors.Count) {
  throw ($parseErrors | Out-String)
}

$functionAst = $ast.Find({
  param($node)
  $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
    $node.Name -eq 'Sync-Staging'
}, $true)
if (-not $functionAst) {
  throw 'Sync-Staging function not found.'
}
Invoke-Expression $functionAst.Extent.Text

$parserFunctionAst = $ast.Find({
  param($node)
  $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
    $node.Name -eq 'ConvertFrom-AuthCheckOutput'
}, $true)
if (-not $parserFunctionAst) {
  throw 'ConvertFrom-AuthCheckOutput function not found.'
}
Invoke-Expression $parserFunctionAst.Extent.Text

$parsedAuth = ConvertFrom-AuthCheckOutput @'
AUTH_PROBE .amdc-userdata category=ok status=200 attempts=1 durationMs=734
OK .amdc-userdata
AUTH_PROBE .amdc-userdata-b category=timeout status=0 attempts=3 durationMs=31012
UNKNOWN .amdc-userdata-b
AUTH_PROBE .amdc-userdata-c category=auth_failed status=401 attempts=1 durationMs=411
FAIL .amdc-userdata-c
AUTH_PROBE .amdc-userdata-d category=timeout status=0 attempts=3 durationMs=1 body=must-not-parse
'@
if (@($parsedAuth.OkDirs).Count -ne 1 -or
    @($parsedAuth.FailDirs).Count -ne 1 -or
    @($parsedAuth.UnknownDirs).Count -ne 1 -or
    @($parsedAuth.ProbeDetails).Count -ne 3 -or
    $parsedAuth.ProbeDetails[1].Category -ne 'timeout' -or
    $parsedAuth.ProbeDetails[1].Status -ne 0 -or
    $parsedAuth.ProbeDetails[1].Attempts -ne 3 -or
    $parsedAuth.ProbeDetails[1].DurationMs -ne 31012) {
  throw 'Auth probe diagnostics were not parsed safely.'
}

$authGateAst = $ast.Find({
  param($node)
  $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
    $node.Name -eq 'Test-AllProfilesAuthenticated'
}, $true)
if (-not $authGateAst) {
  throw 'Test-AllProfilesAuthenticated function not found.'
}
Invoke-Expression $authGateAst.Extent.Text

$allOkOutput = "OK .amdc-userdata`nOK .amdc-userdata-b"
$tenProfiles = @(1..10 | ForEach-Object { ".amdc-userdata-test$_" })
$tenOkOutput = ($tenProfiles | ForEach-Object { "OK $_" }) -join "`n"
$tenWithMismatchedProfile = @($tenProfiles[0..8]) + '.amdc-userdata-other'
$authGateCases = @(
  [pscustomobject]@{ Name = 'all profiles uniquely OK'; Profiles = @('.amdc-userdata', '.amdc-userdata-b'); Output = $allOkOutput; ExitCode = 0; Expected = $true; Reason = $null },
  [pscustomobject]@{ Name = 'ten unique profiles all OK'; Profiles = $tenProfiles; Output = $tenOkOutput; ExitCode = 0; Expected = $true; Reason = $null },
  [pscustomobject]@{ Name = 'ten OK but one profile differs'; Profiles = $tenWithMismatchedProfile; Output = $tenOkOutput; ExitCode = 0; Expected = $false; Reason = 'profile_set_mismatch' },
  [pscustomobject]@{ Name = 'zero profiles'; Profiles = @(); Output = ''; ExitCode = 0; Expected = $false; Reason = 'no_profiles' },
  [pscustomobject]@{ Name = 'missing profile result'; Profiles = @('.amdc-userdata', '.amdc-userdata-b'); Output = 'OK .amdc-userdata'; ExitCode = 0; Expected = $false; Reason = 'profile_count_mismatch' },
  [pscustomobject]@{ Name = 'duplicate OK result'; Profiles = @('.amdc-userdata', '.amdc-userdata-b'); Output = "OK .amdc-userdata`nOK .amdc-userdata"; ExitCode = 0; Expected = $false; Reason = 'duplicate_ok_profile' },
  [pscustomobject]@{ Name = 'duplicate discovered profile'; Profiles = @('.amdc-userdata', '.amdc-userdata'); Output = $allOkOutput; ExitCode = 0; Expected = $false; Reason = 'duplicate_discovered_profile' },
  [pscustomobject]@{ Name = 'unknown profile result'; Profiles = @('.amdc-userdata', '.amdc-userdata-b'); Output = "OK .amdc-userdata`nUNKNOWN .amdc-userdata-b"; ExitCode = 0; Expected = $false; Reason = 'unknown_profiles' },
  [pscustomobject]@{ Name = 'failed profile result'; Profiles = @('.amdc-userdata', '.amdc-userdata-b'); Output = "OK .amdc-userdata`nFAIL .amdc-userdata-b"; ExitCode = 0; Expected = $false; Reason = 'failed_profiles' },
  [pscustomobject]@{ Name = 'extra profile result'; Profiles = @('.amdc-userdata', '.amdc-userdata-b'); Output = "$allOkOutput`nOK .amdc-userdata-c"; ExitCode = 0; Expected = $false; Reason = 'profile_count_mismatch' },
  [pscustomobject]@{ Name = 'same-count different profiles'; Profiles = @('.amdc-userdata', '.amdc-userdata-c'); Output = $allOkOutput; ExitCode = 0; Expected = $false; Reason = 'profile_set_mismatch' },
  [pscustomobject]@{ Name = 'nonzero auth check exit with complete OK results'; Profiles = @('.amdc-userdata', '.amdc-userdata-b'); Output = $allOkOutput; ExitCode = 1; Expected = $true; Reason = $null }
)
foreach ($case in $authGateCases) {
  $authResult = [pscustomobject]@{ ExitCode = $case.ExitCode; Output = $case.Output }
  $parsed = ConvertFrom-AuthCheckOutput $case.Output
  $reason = 'stale reason'
  $actual = Test-AllProfilesAuthenticated -DiscoveredProfiles $case.Profiles -AuthResult $authResult -Parsed $parsed -FailureReason ([ref]$reason)
  if ($actual -isnot [bool] -or $actual -ne $case.Expected -or $reason -ne $case.Reason) {
    throw "All-profile authentication gate returned '$actual' (reason '$reason') for $($case.Name), expected '$($case.Expected)' (reason '$($case.Reason)')."
  }
}

$authRetryableAst = $ast.Find({
  param($node)
  $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
    $node.Name -eq 'Test-AuthCheckRetryable'
}, $true)
if (-not $authRetryableAst) {
  throw 'Test-AuthCheckRetryable function not found.'
}
Invoke-Expression $authRetryableAst.Extent.Text

$retryableCases = @(
  [pscustomobject]@{ Name = 'unknown profiles only'; Reason = 'unknown_profiles'; FailDirs = @(); UnknownDirs = @('.amdc-userdata'); Expected = $true },
  [pscustomobject]@{ Name = 'failed profile present'; Reason = 'failed_profiles'; FailDirs = @('.amdc-userdata'); UnknownDirs = @(); Expected = $false },
  [pscustomobject]@{ Name = 'unknown reason with failed dir'; Reason = 'unknown_profiles'; FailDirs = @('.amdc-userdata'); UnknownDirs = @('.amdc-userdata-b'); Expected = $false },
  [pscustomobject]@{ Name = 'unknown reason without unknown dirs'; Reason = 'unknown_profiles'; FailDirs = @(); UnknownDirs = @(); Expected = $false },
  [pscustomobject]@{ Name = 'profile count mismatch'; Reason = 'profile_count_mismatch'; FailDirs = @(); UnknownDirs = @(); Expected = $false },
  [pscustomobject]@{ Name = 'no profiles'; Reason = 'no_profiles'; FailDirs = @(); UnknownDirs = @(); Expected = $false },
  [pscustomobject]@{ Name = 'all ok'; Reason = $null; FailDirs = @(); UnknownDirs = @(); Expected = $false }
)
foreach ($case in $retryableCases) {
  $actual = Test-AuthCheckRetryable -FailureReason $case.Reason -FailDirs $case.FailDirs -UnknownDirs $case.UnknownDirs
  if ($actual -isnot [bool] -or $actual -ne $case.Expected) {
    throw "Test-AuthCheckRetryable returned '$actual' for $($case.Name), expected '$($case.Expected)'."
  }
}

$paramBlock = $ast.ParamBlock
$authParam = $paramBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'AuthRetryDelaysSeconds' } | Select-Object -First 1
$gitHubParam = $paramBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'GitHubRetryDelaysSeconds' } | Select-Object -First 1
if (-not $authParam -or $authParam.DefaultValue.Extent.Text -ne '@(300, 600)' -or
    -not $gitHubParam -or $gitHubParam.DefaultValue.Extent.Text -ne '@(15, 45, 120)') {
  throw 'Default layered retry backoff delays do not match expected values (@(300, 600) and @(15, 45, 120)).'
}

$testRoot = Join-Path (Split-Path $PSScriptRoot -Parent) 'Cache\account-sync-isolated-test'
if (Test-Path -LiteralPath $testRoot) {
  throw "Isolated test directory already exists: $testRoot"
}

$script:RecordedSyncLogs = [System.Collections.Generic.List[string]]::new()
function Write-SyncLog([string]$Message) {
  [void]$script:RecordedSyncLogs.Add($Message)
}
function Get-AccountRepoUrl { return $script:TestAccountRepoUrl }
function Invoke-TestGit([string[]]$GitArgs) {
  $output = & git @GitArgs 2>&1
  if ($LASTEXITCODE -ne 0) {
    throw "Local Git fixture failed: git $($GitArgs -join ' '): $($output -join "`n")"
  }
  return ($output -join "`n").Trim()
}

$pushFunctionAst = $ast.Find({
  param($node)
  $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
    $node.Name -eq 'Push-ToGitHub'
}, $true)
if (-not $pushFunctionAst) {
  throw 'Push-ToGitHub function not found.'
}
Invoke-Expression $pushFunctionAst.Extent.Text

try {
  $script:ProjectDir = $testRoot
  $script:StagingDir = Join-Path $testRoot 'Cache\account-sync-staging'
  New-Item -ItemType Directory -Force -Path $script:StagingDir | Out-Null

  $profiles = @('.amdc-userdata', '.amdc-userdata-b')
  foreach ($profile in $profiles) {
    $source = Join-Path $testRoot $profile
    New-Item -ItemType Directory -Force -Path @(
      (Join-Path $source 'Default\Network'),
      (Join-Path $source 'Default\Cache')
    ) | Out-Null
    Set-Content -LiteralPath (Join-Path $source 'amdc-token.json') -Value "token-$profile" -NoNewline
    Set-Content -LiteralPath (Join-Path $source 'Default\Network\Cookies') -Value "cookies-$profile" -NoNewline
    Set-Content -LiteralPath (Join-Path $source 'Default\Cache\discard.bin') -Value 'cache' -NoNewline

    $oldBackup = Join-Path $script:StagingDir $profile
    New-Item -ItemType Directory -Force -Path $oldBackup | Out-Null
    Set-Content -LiteralPath (Join-Path $oldBackup 'stale.txt') -Value 'stale' -NoNewline
  }

  $cleanupResult = & (Join-Path $PSScriptRoot 'cleanup-account-caches.ps1') -ProjectDir $testRoot
  if ($cleanupResult.directories -ne 2 -or $cleanupResult.reclaimableBytes -le 0) {
    throw 'Account cache cleanup summary is invalid.'
  }
  foreach ($profile in $profiles) {
    $source = Join-Path $testRoot $profile
    if (Test-Path -LiteralPath (Join-Path $source 'Default\Cache')) {
      throw "$profile retained a rebuildable cache directory."
    }
    if (-not (Test-Path -LiteralPath (Join-Path $source 'Default\Network\Cookies')) -or
        -not (Test-Path -LiteralPath (Join-Path $source 'amdc-token.json'))) {
      throw "$profile cleanup removed login state."
    }
  }

  $failedAsExpected = $false
  try {
    Sync-Staging -OkDirs @('.amdc-userdata', '.amdc-userdata-missing') -BackupTimestamp '2026-08-13T00:00:00.0000000Z'
  } catch {
    $failedAsExpected = $true
  }
  if (-not $failedAsExpected) {
    throw 'An incomplete backup build did not fail.'
  }
  if (-not (Test-Path -LiteralPath (Join-Path $script:StagingDir '.amdc-userdata\stale.txt'))) {
    throw 'An incomplete backup build changed an existing backup.'
  }

  $timestamp = '2026-08-13T01:23:45.0000000Z'
  Sync-Staging -OkDirs $profiles -BackupTimestamp $timestamp

  foreach ($profile in $profiles) {
    $backup = Join-Path $script:StagingDir $profile
    if (Test-Path -LiteralPath (Join-Path $backup 'stale.txt')) {
      throw "$profile retained a stale file."
    }
    if (Test-Path -LiteralPath (Join-Path $backup 'Default\Cache')) {
      throw "$profile copied an excluded cache directory."
    }
    if (-not (Test-Path -LiteralPath (Join-Path $backup 'Default\Network\Cookies'))) {
      throw "$profile did not copy the current login state."
    }

    $metadata = Get-Content -LiteralPath (Join-Path $backup '.amdc-backup.json') -Raw | ConvertFrom-Json
    $metadataTimestamp = ([datetime]$metadata.backedUpAt).ToUniversalTime().ToString('o')
    if ($metadata.profile -ne $profile -or
        $metadata.authStatus -ne 'OK' -or
        $metadataTimestamp -ne $timestamp) {
      throw "$profile backup metadata is invalid."
    }
  }

  $gitFixture = Join-Path $testRoot 'git-fixture'
  $remote = Join-Path $gitFixture 'remote.git'
  $seed = Join-Path $gitFixture 'seed'
  $local = Join-Path $gitFixture 'local'
  $remoteWriter = Join-Path $gitFixture 'remote-writer'
  New-Item -ItemType Directory -Force -Path $gitFixture, $seed | Out-Null
  Invoke-TestGit @('init', '--bare', '-b', 'master', $remote) | Out-Null
  Invoke-TestGit @('-C', $seed, 'init', '-b', 'master') | Out-Null
  Invoke-TestGit @('-C', $seed, 'config', 'user.name', 'AMDC Test') | Out-Null
  Invoke-TestGit @('-C', $seed, 'config', 'user.email', 'amdc-test@example.invalid') | Out-Null
  Set-Content -LiteralPath (Join-Path $seed 'base.txt') -Value 'base'
  Invoke-TestGit @('-C', $seed, 'add', 'base.txt') | Out-Null
  Invoke-TestGit @('-C', $seed, 'commit', '-m', 'initial backup') | Out-Null
  Invoke-TestGit @('-C', $seed, 'remote', 'add', 'origin', $remote) | Out-Null
  Invoke-TestGit @('-C', $seed, 'push', 'origin', 'master') | Out-Null
  Invoke-TestGit @('clone', '--quiet', $remote, $local) | Out-Null
  Invoke-TestGit @('-C', $local, 'config', 'user.name', 'AMDC Test') | Out-Null
  Invoke-TestGit @('-C', $local, 'config', 'user.email', 'amdc-test@example.invalid') | Out-Null

  $script:StagingDir = $local
  $script:TestAccountRepoUrl = $remote
  $script:DryRun = $false
  $script:RecordedSleeps = [System.Collections.Generic.List[int]]::new()
  $script:RetrySleepAction = { param([int]$Seconds) [void]$script:RecordedSleeps.Add($Seconds) }
  Set-Content -LiteralPath (Join-Path $local 'profile.txt') -Value 'new local backup'
  Push-ToGitHub
  $localHead = Invoke-TestGit @('-C', $local, 'rev-parse', 'HEAD')
  $remoteHead = Invoke-TestGit @('-C', $remote, 'rev-parse', 'refs/heads/master')
  if ($localHead -ne $remoteHead -or $script:RecordedSleeps.Count -ne 0) {
    throw 'A normal fast-forward account backup did not reach the local bare remote without retries.'
  }

  # Transient GitHub fetch failure recovers on retry with expected backoff
  $script:RecordedSleeps.Clear()
  $script:RecordedSyncLogs.Clear()
  Set-Content -LiteralPath (Join-Path $local 'profile.txt') -Value 'fetch retry backup'
  $fetchCalls = 0
  Push-ToGitHub -GitRemoteAction {
    param([string]$Action, [string]$Dir)
    if ($Action -eq 'fetch') {
      $script:fetchCalls++
      if ($script:fetchCalls -le 2) { return 128 }
      & git -C $Dir fetch origin 2>$null | Out-Null
      return $LASTEXITCODE
    }
    & git -C $Dir push origin master 2>$null | Out-Null
    return $LASTEXITCODE
  }
  $localHead = Invoke-TestGit @('-C', $local, 'rev-parse', 'HEAD')
  $remoteHead = Invoke-TestGit @('-C', $remote, 'rev-parse', 'refs/heads/master')
  if ($localHead -ne $remoteHead -or
      $fetchCalls -ne 3 -or
      ($script:RecordedSleeps -join ',') -ne '15,45') {
    throw "Transient fetch retry failed: calls=$fetchCalls sleeps=$($script:RecordedSleeps -join ',')."
  }

  # Transient GitHub push failure recovers on retry with expected backoff
  $script:RecordedSleeps.Clear()
  $script:RecordedSyncLogs.Clear()
  Set-Content -LiteralPath (Join-Path $local 'profile.txt') -Value 'push retry backup'
  $pushCalls = 0
  Push-ToGitHub -GitRemoteAction {
    param([string]$Action, [string]$Dir)
    if ($Action -eq 'fetch') {
      & git -C $Dir fetch origin 2>$null | Out-Null
      return $LASTEXITCODE
    }
    $script:pushCalls++
    if ($script:pushCalls -le 2) { return 1 }
    & git -C $Dir push origin master 2>$null | Out-Null
    return $LASTEXITCODE
  }
  $localHead = Invoke-TestGit @('-C', $local, 'rev-parse', 'HEAD')
  $remoteHead = Invoke-TestGit @('-C', $remote, 'rev-parse', 'refs/heads/master')
  if ($localHead -ne $remoteHead -or
      $pushCalls -ne 3 -or
      ($script:RecordedSleeps -join ',') -ne '15,45') {
    throw "Transient push retry failed: calls=$pushCalls sleeps=$($script:RecordedSleeps -join ',')."
  }

  # Exhausted GitHub push failure retries 3 times (15, 45, 120) and throws without leaking repo path
  $script:RecordedSleeps.Clear()
  $script:RecordedSyncLogs.Clear()
  $remoteHeadBeforePushFail = Invoke-TestGit @('-C', $remote, 'rev-parse', 'refs/heads/master')
  Set-Content -LiteralPath (Join-Path $local 'profile.txt') -Value 'push exhausted backup'
  $pushFailCalls = 0
  $pushExhaustedRejected = $false
  try {
    Push-ToGitHub -GitRemoteAction {
      param([string]$Action, [string]$Dir)
      if ($Action -eq 'fetch') {
        & git -C $Dir fetch origin 2>$null | Out-Null
        return $LASTEXITCODE
      }
      $script:pushFailCalls++
      return 1
    }
  } catch {
    if ($_.Exception.Message -notmatch 'push failed') { throw }
    $pushExhaustedRejected = $true
  }
  if (-not $pushExhaustedRejected -or
      $pushFailCalls -ne 4 -or
      ($script:RecordedSleeps -join ',') -ne '15,45,120' -or
      (Invoke-TestGit @('-C', $remote, 'rev-parse', 'refs/heads/master')) -ne $remoteHeadBeforePushFail -or
      ($script:RecordedSyncLogs | Where-Object { $_.Contains($remote) }).Count -gt 0) {
    throw "Exhausted push retry behavior is invalid: calls=$pushFailCalls sleeps=$($script:RecordedSleeps -join ',')."
  }
  # Push the committed local state cleanly so subsequent divergence fixture starts in sync
  Push-ToGitHub

  Invoke-TestGit @('clone', '--quiet', $remote, $remoteWriter) | Out-Null
  Invoke-TestGit @('-C', $remoteWriter, 'config', 'user.name', 'AMDC Test') | Out-Null
  Invoke-TestGit @('-C', $remoteWriter, 'config', 'user.email', 'amdc-test@example.invalid') | Out-Null
  Set-Content -LiteralPath (Join-Path $remoteWriter 'remote-only.txt') -Value 'preserve this commit'
  Invoke-TestGit @('-C', $remoteWriter, 'add', 'remote-only.txt') | Out-Null
  Invoke-TestGit @('-C', $remoteWriter, 'commit', '-m', 'remote-only backup') | Out-Null
  Invoke-TestGit @('-C', $remoteWriter, 'push', 'origin', 'master') | Out-Null
  $remoteHeadBefore = Invoke-TestGit @('-C', $remote, 'rev-parse', 'refs/heads/master')
  Set-Content -LiteralPath (Join-Path $local 'profile.txt') -Value 'later local backup'
  $script:RecordedSleeps.Clear()
  $divergenceRejected = $false
  try {
    Push-ToGitHub
  } catch {
    if ($_.Exception.Message -notmatch 'history diverged') { throw }
    $divergenceRejected = $true
  }
  $fetchedHead = Invoke-TestGit @('-C', $local, 'rev-parse', 'origin/master')
  $remoteHeadAfter = Invoke-TestGit @('-C', $remote, 'rev-parse', 'refs/heads/master')
  if (-not $divergenceRejected -or $fetchedHead -ne $remoteHeadBefore -or
      $remoteHeadAfter -ne $remoteHeadBefore -or $script:RecordedSleeps.Count -ne 0) {
    throw 'An account backup overwrote a remote-only commit or retried a diverged history.'
  }

  $missingRemote = Join-Path $gitFixture 'missing-remote.git'
  $script:TestAccountRepoUrl = $missingRemote
  $script:RecordedSleeps.Clear()
  $script:RecordedSyncLogs.Clear()
  $fetchFailureRejected = $false
  try {
    Push-ToGitHub
  } catch {
    if ($_.Exception.Message -notmatch 'fetch failed') { throw }
    $fetchFailureRejected = $true
  }
  if (-not $fetchFailureRejected -or
      ($script:RecordedSleeps -join ',') -ne '15,45,120' -or
      (Invoke-TestGit @('-C', $remote, 'rev-parse', 'refs/heads/master')) -ne $remoteHeadBefore -or
      ($script:RecordedSyncLogs | Where-Object { $_.Contains($missingRemote) }).Count -gt 0) {
    throw "An unavailable Git remote was not rejected after expected fetch retries: sleeps=$($script:RecordedSleeps -join ',')."
  }

  # Main flow auth-check retry isolation tests
  $mainTryAst = $ast.EndBlock.Statements | Where-Object {
    $_ -is [System.Management.Automation.Language.TryStatementAst] -and
      $_.Extent.Text.Contains('===== AMDC 账号登录态检测开始 =====')
  } | Select-Object -First 1
  if (-not $mainTryAst) {
    throw 'Main flow try block not found.'
  }
  $mainFlowScriptBlock = [scriptblock]::Create($mainTryAst.Extent.Text)

  function Invoke-IsolatedMainFlow {
    param(
      [Parameter(Mandatory = $true)][object[]]$AuthSequence,
      [int[]]$AuthDelays = @(300, 600),
      [switch]$UseDryRun
    )

    $state = [pscustomobject]@{
      AuthCalls = 0
      Sleeps = [System.Collections.Generic.List[int]]::new()
      NtfyTitles = [System.Collections.Generic.List[string]]::new()
      Logs = [System.Collections.Generic.List[string]]::new()
      CleanupCalls = 0
      StagingCalls = 0
      PushCalls = 0
      ErrorMessage = $null
    }

    & {
      $DryRun = [bool]$UseDryRun
      $SkipCacheCleanup = $false
      $AuthRetryDelaysSeconds = $AuthDelays
      $GitHubRetryDelaysSeconds = @(15, 45, 120)
      $StagingDir = Join-Path $testRoot 'mock-main-staging'

      function Write-SyncLog([string]$Message) { [void]$state.Logs.Add($Message) }
      function Get-DiscoveredProfiles { return @('.amdc-userdata', '.amdc-userdata-b') }
      function Send-NtfyBestEffort {
        param($Title, $Body, $Priority, $Tags)
        [void]$state.NtfyTitles.Add([string]$Title)
      }
      function Invoke-AuthCheck {
        $idx = [Math]::Min($state.AuthCalls, $AuthSequence.Count - 1)
        $state.AuthCalls++
        return $AuthSequence[$idx]
      }
      function Invoke-RetryDelay {
        param([int]$Seconds)
        [void]$state.Sleeps.Add($Seconds)
      }
      function Invoke-AccountCacheCleanup { $state.CleanupCalls++ }
      function Sync-Staging {
        param($OkDirs, $BackupTimestamp)
        $state.StagingCalls++
      }
      function Push-ToGitHub {
        param($RetryDelaysSeconds)
        $state.PushCalls++
      }

      try {
        . $mainFlowScriptBlock
      } catch {
        $state.ErrorMessage = $_.Exception.Message
      }
    }

    return $state
  }

  $unknownOutput = "UNKNOWN .amdc-userdata`nUNKNOWN .amdc-userdata-b"
  $failAndUnknownOutput = "FAIL .amdc-userdata`nUNKNOWN .amdc-userdata-b"

  # 1. Transient UNKNOWN recovers on 2nd retry (300s, 600s) and completes backup
  $recoverRun = Invoke-IsolatedMainFlow -AuthSequence @(
    [pscustomobject]@{ ExitCode = 1; Output = $unknownOutput },
    [pscustomobject]@{ ExitCode = 1; Output = $unknownOutput },
    [pscustomobject]@{ ExitCode = 0; Output = $allOkOutput }
  )
  if ($null -ne $recoverRun.ErrorMessage -or
      $recoverRun.AuthCalls -ne 3 -or
      ($recoverRun.Sleeps -join ',') -ne '300,600' -or
      $recoverRun.CleanupCalls -ne 1 -or
      $recoverRun.StagingCalls -ne 1 -or
      $recoverRun.PushCalls -ne 1 -or
      $recoverRun.NtfyTitles.Count -ne 3) {
    throw "Main flow unknown-recovery retry failed: calls=$($recoverRun.AuthCalls) sleeps=$($recoverRun.Sleeps -join ',') err=$($recoverRun.ErrorMessage)."
  }

  # 2. Persistent UNKNOWN exhausts 2 retries (3 total attempts) and blocks backup
  $exhaustedUnknownRun = Invoke-IsolatedMainFlow -AuthSequence @(
    [pscustomobject]@{ ExitCode = 1; Output = $unknownOutput }
  )
  if ($exhaustedUnknownRun.ErrorMessage -notmatch '账号检查未全部通过' -or
      $exhaustedUnknownRun.AuthCalls -ne 3 -or
      ($exhaustedUnknownRun.Sleeps -join ',') -ne '300,600' -or
      $exhaustedUnknownRun.CleanupCalls -ne 0 -or
      $exhaustedUnknownRun.StagingCalls -ne 0 -or
      $exhaustedUnknownRun.PushCalls -ne 0 -or
      $exhaustedUnknownRun.NtfyTitles.Count -ne 2) {
    throw "Main flow exhausted-unknown behavior is invalid: calls=$($exhaustedUnknownRun.AuthCalls) sleeps=$($exhaustedUnknownRun.Sleeps -join ',')."
  }

  # 3. Explicit FAIL (even mixed with UNKNOWN) must NOT retry
  $failRun = Invoke-IsolatedMainFlow -AuthSequence @(
    [pscustomobject]@{ ExitCode = 1; Output = $failAndUnknownOutput }
  )
  if ($failRun.ErrorMessage -notmatch '账号检查未全部通过' -or
      $failRun.AuthCalls -ne 1 -or
      $failRun.Sleeps.Count -ne 0 -or
      $failRun.CleanupCalls -ne 0 -or
      $failRun.StagingCalls -ne 0 -or
      $failRun.PushCalls -ne 0 -or
      $failRun.NtfyTitles.Count -ne 2) {
    throw "Main flow retried an explicit FAIL profile: calls=$($failRun.AuthCalls) sleeps=$($failRun.Sleeps -join ',')."
  }

  # 4. Auth check execution crash (ExitCode = -1) must NOT retry
  $crashRun = Invoke-IsolatedMainFlow -AuthSequence @(
    [pscustomobject]@{ ExitCode = -1; Output = 'node failed to spawn' }
  )
  if ($crashRun.ErrorMessage -ne 'auth check failed to run' -or
      $crashRun.AuthCalls -ne 1 -or
      $crashRun.Sleeps.Count -ne 0 -or
      $crashRun.CleanupCalls -ne 0 -or
      $crashRun.StagingCalls -ne 0 -or
      $crashRun.PushCalls -ne 0) {
    throw "Main flow retried a crashed auth check process: calls=$($crashRun.AuthCalls) sleeps=$($crashRun.Sleeps -join ',')."
  }

  Write-Output 'account sync isolated test ok'
} finally {
  if (Test-Path -LiteralPath $testRoot) {
    Remove-Item -LiteralPath $testRoot -Recurse -Force
  }
}
