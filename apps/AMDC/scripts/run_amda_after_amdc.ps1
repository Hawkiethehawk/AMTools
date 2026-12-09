param(
  [Parameter(Mandatory = $true)]
  [ValidatePattern('^\d{8}-\d{6}-[a-f0-9]{4}$')]
  [string]$BatchId,

  [Parameter(Mandatory = $true)]
  [ValidatePattern('^\d{4}-\d{2}-\d{2}$')]
  [string]$WeekAnchor,

  [Parameter(Mandatory = $true)]
  [string]$RunDir,

  [string]$AmdcProjectDir = (Join-Path $PSScriptRoot '..'),
  [string]$AmdaProjectDir = (Join-Path $PSScriptRoot '..\..\..\skills\AMDA'),
  [string]$ConfigFile = '',
  [string]$Worker = '',
  [Alias('AgyModel', 'CodexModel')]
  [string]$WorkerModel = '',
  [int]$WorkerTimeoutSeconds = 0,
  [switch]$SkipBatchPrepare,
  [switch]$DemoOnly,
  [switch]$VerificationOnly,
  [switch]$PublishedResultOnly,
  [string]$FormalDocumentUrl = '',
  [string]$ExpectedFormalTitle = '',
  [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'amda-worker-adapter.ps1')

function Resolve-Directory([string]$PathValue, [string]$Label) {
  if (-not (Test-Path -LiteralPath $PathValue -PathType Container)) {
    throw "$Label does not exist: $PathValue"
  }
  return (Resolve-Path -LiteralPath $PathValue).Path
}

$AmdcProjectDir = Resolve-Directory $AmdcProjectDir 'AMDC project directory'
$AmdaProjectDir = Resolve-Directory $AmdaProjectDir 'AMDA project directory'
$PowerShellPath = 'C:\Users\cy\AppData\Local\Microsoft\WindowsApps\pwsh.exe'
$RepositoryRoot = (& git -C $PSScriptRoot rev-parse --show-toplevel 2>$null | Select-Object -First 1)
if ([string]::IsNullOrWhiteSpace($RepositoryRoot)) {
  $RepositoryRoot = (& git -C $AmdcProjectDir rev-parse --show-toplevel 2>$null | Select-Object -First 1)
}
if ([string]::IsNullOrWhiteSpace($RepositoryRoot)) {
  throw "无法从 AMDC 项目目录解析仓库根目录: $AmdcProjectDir"
}
$RepositoryRoot = (Resolve-Path -LiteralPath $RepositoryRoot.Trim()).Path
$CategoryScopeFile = Join-Path $RepositoryRoot 'packages\contracts\amdc-category-scope.json'
if (-not (Test-Path -LiteralPath $CategoryScopeFile -PathType Leaf)) {
  throw "AMDC 品类契约不存在: $CategoryScopeFile"
}
$CategoryScope = Get-Content -LiteralPath $CategoryScopeFile -Raw -Encoding UTF8 | ConvertFrom-Json
$CategoryLabels = @($CategoryScope.categories | ForEach-Object { [string]$_.label })
if ($CategoryLabels.Count -ne 7 -or @($CategoryLabels | Select-Object -Unique).Count -ne 7) {
  throw 'AMDC 品类契约必须包含七个唯一标签'
}
$NewCategoryLabels = @($CategoryScope.categories | Where-Object { [bool]$_.newLabel } | ForEach-Object { [string]$_.label })
if (-not $ConfigFile) { $ConfigFile = Join-Path $AmdcProjectDir 'amdc-config.json' }
if (-not (Test-Path -LiteralPath $ConfigFile -PathType Leaf)) {
  throw "AMDC config file does not exist: $ConfigFile"
}
$ConfigFile = (Resolve-Path -LiteralPath $ConfigFile).Path
$BatchStateFile = Join-Path $AmdcProjectDir "Cache\history\batch-state\$BatchId.json"

$LogDir = Join-Path $AmdcProjectDir 'logs'
$TriggerDir = Join-Path $LogDir 'amda-triggers'
New-Item -ItemType Directory -Force -Path $TriggerDir | Out-Null
$LogFile = Join-Path $LogDir 'amda-update.log'
$StateFile = Join-Path $TriggerDir "$BatchId.json"
$PromptFile = Join-Path $TriggerDir "$BatchId.prompt.txt"
$WorkerLogFile = Join-Path $TriggerDir "$BatchId.worker.log"
$WorkerResultFile = Join-Path $TriggerDir "$BatchId.worker-result.json"
$PrepareLogFile = Join-Path $TriggerDir "$BatchId.prepare.log"
$LastMessageFile = Join-Path $TriggerDir "$BatchId.last-message.md"
$DemoRegistryFile = Join-Path $TriggerDir "$BatchId.demo.json"
$FormalParityScript = Join-Path $AmdaProjectDir 'scripts\verify-formal-parity.ps1'
$DemoTargetVerifier = Join-Path $AmdaProjectDir 'scripts\verify-amda-demo-target.ps1'
$ExistingDemoAuditor = Join-Path $AmdaProjectDir 'scripts\verify-amda-existing-demo.ps1'
$FormalPublisher = Join-Path $AmdaProjectDir 'scripts\publish-formal-from-demo.ps1'
$BatchPreparer = Join-Path $AmdaProjectDir 'scripts\prepare-amda-batch.ps1'
$BatchValidatorRunner = Join-Path $AmdaProjectDir 'scripts\run-amda-validators.ps1'
$FormalReadbackFile = Join-Path $AmdaProjectDir "output\charts\formal-readback-$BatchId.json"
$CollectionScopeFile = Join-Path $AmdaProjectDir "output\charts\collection-scope-$BatchId.json"
$DemoCandidateFile = Join-Path $AmdaProjectDir "output\charts\demo-content-$BatchId.xml"
$DemoAfterFile = Join-Path $AmdaProjectDir "output\charts\demo-after-$BatchId.json"
$FormalAfterCoverFile = Join-Path $AmdaProjectDir "output\charts\formal-after-cover-$BatchId.json"
$AnalysisFile = Join-Path $AmdaProjectDir "output\charts\analysis-$BatchId.json"
$ReportDataFile = Join-Path $AmdaProjectDir "output\charts\report-data-$BatchId.json"
$NumericParityScript = Join-Path $AmdaProjectDir 'scripts\verify-report-numeric-parity.py'
$PreParityResultFile = Join-Path $AmdaProjectDir "output\charts\pre-formal-parity-$BatchId.txt"
$PostParityResultFile = Join-Path $AmdaProjectDir "output\charts\post-formal-parity-$BatchId.txt"
$FormalPublisherLogFile = Join-Path $TriggerDir "$BatchId.formal-cover.log"
$DemoDate = Get-Date -Format 'yyyyMMdd'
$DemoTitle = "AM-Demo-$DemoDate"
$AmdaStartedAt = Get-Date
$FinalNotificationSent = $false

function Write-CollectionScope {
  if (-not (Test-Path -LiteralPath $BatchStateFile -PathType Leaf)) {
    throw "AMDC 批次状态文件不存在: $BatchStateFile"
  }
  $batchState = Get-Content -LiteralPath $BatchStateFile -Raw -Encoding UTF8 | ConvertFrom-Json
  if ([string]$batchState.batchId -ne $BatchId) {
    throw "AMDC 批次状态文件与 BatchId 不匹配: $BatchStateFile"
  }
  if ([string]$batchState.state -ne 'done') {
    throw "AMDC 批次尚未完成，禁止进入 AMDA: state=$($batchState.state)"
  }
  $children = @($batchState.children)
  if ($children.Count -eq 0) {
    throw 'AMDC 批次没有子周状态，禁止进入 AMDA'
  }
  $weekAnchors = [System.Collections.Generic.List[string]]::new()
  foreach ($child in $children) {
    if ([string]$child.state -ne 'done') {
      throw "AMDC 子周尚未完成，禁止进入 AMDA: $($child.historyId) state=$($child.state)"
    }
    $historyId = [string]$child.historyId
    $weekAnchor = [string]$child.weekAnchor
    if ([string]::IsNullOrWhiteSpace($historyId) -or $weekAnchor -notmatch '^\d{4}-\d{2}-\d{2}$') {
      throw "AMDC 子周缺少有效 historyId/weekAnchor: $historyId / $weekAnchor"
    }
    if (-not $weekAnchors.Contains($weekAnchor)) { [void]$weekAnchors.Add($weekAnchor) }
    $metadataFile = Join-Path $AmdcProjectDir "Cache\history\$historyId\metadata.json"
    if (-not (Test-Path -LiteralPath $metadataFile -PathType Leaf)) {
      throw "AMDC 子周元数据不存在: $metadataFile"
    }
    $metadata = Get-Content -LiteralPath $metadataFile -Raw -Encoding UTF8 | ConvertFrom-Json
    if ([string]$metadata.status -ne 'done') {
      throw "AMDC 子周元数据尚未完成: $historyId status=$($metadata.status)"
    }
    if ([string]$metadata.feishuSync.status -ne 'done') {
      throw "AMDC 子周飞书同步尚未完成，禁止进入 AMDA: $historyId status=$($metadata.feishuSync.status)"
    }
    $metadataCategories = @($metadata.categories | ForEach-Object { [string]$_ })
    if ($metadataCategories.Count -ne $CategoryLabels.Count -or
        (Compare-Object -ReferenceObject $CategoryLabels -DifferenceObject $metadataCategories -CaseSensitive).Count -gt 0) {
      throw "AMDC 子周不是新版完整七类采集，禁止复用旧标签数据: $historyId"
    }
    $metadataScope = $metadata.categoryScope
    if ($null -eq $metadataScope -or [string]$metadataScope.scopeId -ne [string]$CategoryScope.scopeId) {
      throw "AMDC 子周缺少新版标签范围证据，禁止复用旧标签数据: $historyId"
    }
    $expectedScopeEntries = @($CategoryScope.categories | ForEach-Object {
      "{0}|{1}|{2}" -f [string]$_.label, [string]$_.tagPath, [bool]$_.newLabel
    })
    $actualScopeEntries = @($metadataScope.categories | ForEach-Object {
      "{0}|{1}|{2}" -f [string]$_.label, [string]$_.tagPath, [bool]$_.newLabel
    })
    if ($actualScopeEntries.Count -ne $expectedScopeEntries.Count -or
        (Compare-Object -ReferenceObject $expectedScopeEntries -DifferenceObject $actualScopeEntries -CaseSensitive).Count -gt 0) {
      throw "AMDC 子周标签路径不是当前七类契约，禁止复用旧标签数据: $historyId"
    }
    if ([string]$metadata.weekAnchor -ne $weekAnchor) {
      throw "AMDC 子周元数据日期不一致: $historyId"
    }
  }
  $scopeCategories = @($CategoryScope.categories | ForEach-Object {
    [ordered]@{
      label = [string]$_.label
      tagPath = [string]$_.tagPath
      newLabel = [bool]$_.newLabel
    }
  })
  $approvedWeekSets = @{}
  foreach ($label in $NewCategoryLabels) {
    $approvedWeekSets[$label] = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($week in $weekAnchors) { [void]$approvedWeekSets[$label].Add($week) }
  }
  # Carry forward only scope files produced by a completed batch with the same
  # immutable contract. Legacy workbooks without this evidence stay excluded.
  $scopeDir = Split-Path -Parent $CollectionScopeFile
  if (Test-Path -LiteralPath $scopeDir -PathType Container) {
    foreach ($priorFile in Get-ChildItem -LiteralPath $scopeDir -Filter 'collection-scope-*.json' -File -ErrorAction SilentlyContinue) {
      try {
        $prior = Get-Content -LiteralPath $priorFile.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
        if ([string]$prior.scopeId -ne [string]$CategoryScope.scopeId) { continue }
        $priorWeeks = $prior.approvedNewLabelWeeks
        if ($null -eq $priorWeeks) { continue }
        foreach ($label in $NewCategoryLabels) {
          $property = @($priorWeeks.PSObject.Properties | Where-Object { $_.Name -eq $label }) | Select-Object -First 1
          if ($null -eq $property) { continue }
          foreach ($week in @($property.Value)) {
            if ([string]$week -match '^\d{4}-\d{2}-\d{2}$') { [void]$approvedWeekSets[$label].Add([string]$week) }
          }
        }
      } catch {
        Write-TriggerLog "忽略无效的历史新版标签范围文件: $($priorFile.Name)"
      }
    }
  }
  $approvedNewLabelWeeks = [ordered]@{}
  foreach ($label in $NewCategoryLabels) { $approvedNewLabelWeeks[$label] = @($approvedWeekSets[$label] | Sort-Object) }
  $scope = [ordered]@{
    schemaVersion = '1.0'
    scopeId = [string]$CategoryScope.scopeId
    batchId = $BatchId
    source = 'AMDC completed batch'
    collectionWeeks = @($weekAnchors | Sort-Object)
    categories = $scopeCategories
    excludedHistoricalLabels = @($CategoryScope.excludedHistoricalLabels)
    historicalPolicy = $CategoryScope.historicalPolicy
    disclosure = [string]$CategoryScope.historicalPolicy.disclosure
    approvedNewLabelWeeks = $approvedNewLabelWeeks
  }
  New-Item -ItemType Directory -Force -Path (Split-Path -Parent $CollectionScopeFile) | Out-Null
  [System.IO.File]::WriteAllText(
    $CollectionScopeFile,
    ($scope | ConvertTo-Json -Depth 10),
    [System.Text.UTF8Encoding]::new($false)
  )
  Write-TriggerLog "AMDC 新版七类范围已锁定: weeks=$($weekAnchors -join ','); scope=$CollectionScopeFile"
  return $scope
}

function Write-TriggerLog([string]$Message) {
  Add-Content -LiteralPath $LogFile -Value ("{0} {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message) -Encoding UTF8
}

function Write-State([string]$Status, [string]$Detail = '') {
  $state = [ordered]@{
    batchId = $BatchId
    weekAnchor = $WeekAnchor
    source = 'scheduled'
    status = $Status
    detail = $Detail
    updatedAt = (Get-Date).ToUniversalTime().ToString('o')
  }
  [System.IO.File]::WriteAllText(
    $StateFile,
    ($state | ConvertTo-Json -Depth 4),
    (New-Object System.Text.UTF8Encoding($false))
  )
}

function Get-AmdaElapsedMs {
  return [int64]([math]::Max(0, ((Get-Date) - $AmdaStartedAt).TotalMilliseconds))
}

function Send-AmdaNotification([string]$Event, [int64]$DurationMs) {
  if ($script:FinalNotificationSent) {
    Write-TriggerLog "AMDA status notification skipped: final event already sent ($Event)"
    return
  }
  $script:FinalNotificationSent = $true
  $notifyScript = Join-Path $AmdcProjectDir 'scripts\notify.js'
  if (-not (Test-Path -LiteralPath $notifyScript -PathType Leaf) -or -not (Test-Path -LiteralPath $RunDir -PathType Container)) {
    Write-TriggerLog 'AMDA status notification skipped: notify script or AMDC history directory is missing'
    return
  }
  & node $notifyScript $RunDir '--event' $Event '--config' $ConfigFile '--duration-ms' ([string]$DurationMs) *> (Join-Path $TriggerDir "$BatchId.$Event.notify.log")
  if ($LASTEXITCODE -ne 0) { Write-TriggerLog "AMDA status notification failed: $Event, exit code $LASTEXITCODE" }
}

function Test-DemoReadyMessage([string]$Message) {
  if ([string]::IsNullOrWhiteSpace($Message)) { return $false }
  return $Message.Trim() -match '(?m)(?:\A|\r?\n)[ \t]*(?:AMDA_AUTOMATION_DEMO_READY|AMDA_AUTOMATION_FINAL_OK)[ \t]*\z'
}

function Test-TrendWindowGate {
  if (-not (Test-Path -LiteralPath $NumericParityScript -PathType Leaf)) {
    Write-TriggerLog 'Trend window numeric validator is missing'
    return $false
  }
  $gateLog = Join-Path $TriggerDir "$BatchId.trend-window-gate.log"
  & python $NumericParityScript --analysis $AnalysisFile --report-data $ReportDataFile --demo $DemoAfterFile --charts-dir (Join-Path $AmdaProjectDir 'output\charts') --require-trend-window *> $gateLog
  $gateExit = $LASTEXITCODE
  Write-TriggerLog "Trend window numeric gate completed: exit code $gateExit"
  return $gateExit -eq 0
}

function Test-FormalParity {
  param(
    [string]$FormalPath,
    [string]$DemoPath,
    [string]$ResultPath
  )

  if (-not (Test-Path -LiteralPath $FormalParityScript -PathType Leaf)) {
    Write-TriggerLog "Formal parity validator is missing: $FormalParityScript"
    Set-Content -LiteralPath $ResultPath -Value @(
      'FORMAL_PARITY_CHECK: FAIL'
      '- validator script is missing'
    ) -Encoding UTF8
    return $false
  }
  $formalReadbackMissing = -not (Test-Path -LiteralPath $FormalPath -PathType Leaf)
  $demoReadbackMissing = -not (Test-Path -LiteralPath $DemoPath -PathType Leaf)
  if ($formalReadbackMissing -or $demoReadbackMissing) {
    if ($formalReadbackMissing -and $demoReadbackMissing) {
      $missingReason = 'formal and Demo readbacks are missing'
    }
    elseif ($formalReadbackMissing) {
      $missingReason = 'formal readback is missing'
    }
    else {
      $missingReason = 'Demo readback is missing'
    }
    Write-TriggerLog "Formal parity readback is missing: formal=$formalReadbackMissing demo=$demoReadbackMissing"
    Set-Content -LiteralPath $ResultPath -Value @(
      'FORMAL_PARITY_CHECK: FAIL'
      "- $missingReason"
    ) -Encoding UTF8
    return $false
  }

  $powerShell = 'C:\Users\cy\AppData\Local\Microsoft\WindowsApps\pwsh.exe'
  if (-not (Test-Path -LiteralPath $powerShell -PathType Leaf)) {
    throw "Current PowerShell executable is unavailable: $powerShell"
  }
  & $powerShell -NoProfile -ExecutionPolicy Bypass -File $FormalParityScript -FormalContent $FormalPath -DemoContent $DemoPath *> $ResultPath
  $parityExitCode = $LASTEXITCODE
  Write-TriggerLog "Formal parity check completed: exit code $parityExitCode; result=$ResultPath"
  return $parityExitCode -eq 0
}

try {
  # This audit must run before duplicate-trigger checks and never resume a worker
  # or enter the publisher's write/delete paths, even for a stale started state.
  if ($PublishedResultOnly) {
    if (Test-Path -LiteralPath $LastMessageFile) { Remove-Item -LiteralPath $LastMessageFile -Force }
    if (-not $VerificationOnly -or $DemoOnly) {
      throw 'PublishedResultOnly requires VerificationOnly and cannot be combined with DemoOnly'
    }
    if (-not (Test-Path -LiteralPath $FormalPublisher -PathType Leaf)) {
      throw "AMDA formal publisher is missing: $FormalPublisher"
    }
    if ($DryRun) {
      Write-State 'dry_run' 'Published-result verification parameters and paths validated; audit was not started'
      Write-TriggerLog 'Published-result verification-only DryRun completed; audit was not started'
      exit 0
    }

    Write-State 'started' 'Deterministic AMDA published-result verification started'
    Write-TriggerLog "Starting deterministic AMDA published-result verification: batch $BatchId"
    $publishedAuditArguments = @(
      '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $FormalPublisher,
      '-BatchId', $BatchId, '-DemoRegistryFile', $DemoRegistryFile,
      '-AmdaProjectDir', $AmdaProjectDir,
      '-VerificationOnly'
    )
    if (-not [string]::IsNullOrWhiteSpace($ExpectedFormalTitle)) {
      $publishedAuditArguments += @('-ExpectedFormalTitle', $ExpectedFormalTitle)
    }
    if (-not [string]::IsNullOrWhiteSpace($FormalDocumentUrl)) {
      $publishedAuditArguments += @('-FormalDocumentUrl', $FormalDocumentUrl)
    }
    $previousConsoleOutputEncoding = [Console]::OutputEncoding
    $previousOutputEncoding = $OutputEncoding
    try {
      [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
      $OutputEncoding = [System.Text.UTF8Encoding]::new($false)
      & $PowerShellPath @publishedAuditArguments *> $FormalPublisherLogFile
      $publishedAuditExitCode = $LASTEXITCODE
    } finally {
      [Console]::OutputEncoding = $previousConsoleOutputEncoding
      $OutputEncoding = $previousOutputEncoding
    }
    $publishedAuditText = if (Test-Path -LiteralPath $FormalPublisherLogFile -PathType Leaf) {
      Get-Content -LiteralPath $FormalPublisherLogFile -Raw -Encoding UTF8
    } else { '' }
    if ($publishedAuditExitCode -ne 0 -or $publishedAuditText -notmatch 'AMDA_FORMAL_COVER_OK') {
      throw "Published-result verification failed with exit code $publishedAuditExitCode or missing completion marker"
    }
    $publishedResultFile = Join-Path $AmdaProjectDir "output\charts\formal-cover-$BatchId\result.json"
    if (-not (Test-Path -LiteralPath $publishedResultFile -PathType Leaf)) {
      throw 'Published-result verification is missing its completed publication evidence'
    }
    $publishedResult = Get-Content -LiteralPath $publishedResultFile -Raw -Encoding UTF8 | ConvertFrom-Json
    if ([string]$publishedResult.status -ne 'completed' -or [string]$publishedResult.batchId -ne $BatchId -or
        $publishedResult.demoDeleted -isnot [bool] -or -not $publishedResult.demoDeleted) {
      throw 'Published-result verification requires a completed result for this batch with demoDeleted=true'
    }
    [System.IO.File]::WriteAllText(
      $LastMessageFile,
      "AMDA published-result verification passed.`r`n`r`nAMDA_AUTOMATION_FINAL_OK",
      [System.Text.UTF8Encoding]::new($false)
    )
    Write-State 'completed' 'AMDA formal publication and Demo deletion verified; published-result readback and validation passed'
    Write-TriggerLog 'Published-result verification completed; worker, formal writes, Demo deletion, and notifications skipped'
    exit 0
  }
  if (-not (Test-Path -LiteralPath $DemoTargetVerifier -PathType Leaf)) {
    throw "AMDA Demo target verifier is missing: $DemoTargetVerifier"
  }
  if (Test-Path -LiteralPath $StateFile -PathType Leaf) {
    $existing = Get-Content -LiteralPath $StateFile -Raw -Encoding UTF8 | ConvertFrom-Json
    if ([string]$existing.status -eq 'started' -or
        ([string]$existing.status -eq 'completed' -and -not $VerificationOnly)) {
      Write-TriggerLog "Duplicate trigger skipped: batch $BatchId is already $($existing.status)"
      exit 0
    }
  }

  if ($VerificationOnly) {
    if (-not (Test-Path -LiteralPath $ExistingDemoAuditor -PathType Leaf)) {
      throw "AMDA existing Demo auditor is missing: $ExistingDemoAuditor"
    }
    if ($DryRun) {
      Write-State 'dry_run' 'Verification-only parameters and paths validated; audit was not started'
      Write-TriggerLog 'Verification-only DryRun completed; audit was not started'
      exit 0
    }

    Write-State 'started' 'Deterministic AMDA verification-only audit started'
    Write-TriggerLog "Starting deterministic AMDA verification-only audit: batch $BatchId"
    if (Test-Path -LiteralPath $LastMessageFile) { Remove-Item -LiteralPath $LastMessageFile -Force }
    $auditRegistry = Get-Content -LiteralPath $DemoRegistryFile -Raw -Encoding UTF8 | ConvertFrom-Json
    $auditTitle = [string]$auditRegistry.title
    & $PowerShellPath -NoProfile -ExecutionPolicy Bypass -File $ExistingDemoAuditor `
      -BatchId $BatchId `
      -ExpectedTitle $auditTitle `
      -RegistryFile $DemoRegistryFile `
      -AmdaProjectDir $AmdaProjectDir *> $WorkerLogFile
    $auditExitCode = $LASTEXITCODE
    $auditText = if (Test-Path -LiteralPath $WorkerLogFile -PathType Leaf) {
      Get-Content -LiteralPath $WorkerLogFile -Raw -Encoding UTF8
    } else { '' }

    if ($auditExitCode -eq 0 -and $auditText -match 'AMDA_EXISTING_DEMO_AUDIT: PASS') {
      $auditMarker = if ($DemoOnly) { 'AMDA_AUTOMATION_DEMO_READY' } else { 'AMDA_AUTOMATION_FINAL_OK' }
      [System.IO.File]::WriteAllText(
        $LastMessageFile,
        "AMDA verification-only audit passed.`r`n`r`n$auditMarker",
        [System.Text.UTF8Encoding]::new($false)
      )
      $auditDetail = if ($DemoOnly) {
        'Demo-only update and deterministic validation passed; formal document was not modified; Demo retained'
      } else { 'Deterministic AMDA verification-only audit passed' }
      Write-State 'completed' $auditDetail
      Write-TriggerLog 'Deterministic AMDA verification-only audit completed'
    } else {
      Write-State 'failed' "Deterministic AMDA verification-only audit failed with exit code $auditExitCode"
      Write-TriggerLog "Deterministic AMDA verification-only audit failed: exit code $auditExitCode"
      Write-TriggerLog 'AMDA verification-only notification skipped'
      exit 1
    }
    Write-TriggerLog 'AMDA verification-only notification skipped'
    exit 0
  }

  $CollectionScope = Write-CollectionScope
  $workerSelection = Resolve-AmdaWorkerConfig -Worker $Worker -WorkerModel $WorkerModel -ConfigFile $ConfigFile
  $WorkerLogFile = Join-Path $TriggerDir "$BatchId.$($workerSelection.Worker).log"
  $WorkerResultFile = Join-Path $TriggerDir "$BatchId.$($workerSelection.ResultExtension)"
  $runKind = if ($VerificationOnly) { 'verification-only recovery' } else { 'Demo update' }

  if ($DryRun) {
    Write-State 'dry_run' "Trigger parameters and paths validated (worker=$($workerSelection.Worker)); the AMDA worker was not started"
    Write-TriggerLog "DryRun completed (worker=$($workerSelection.Worker)); the AMDA worker was not started"
    exit 0
  }

  Write-State 'started' "AMDA $runKind started ($($workerSelection.Worker) worker); source is fixed to scheduled"
  Write-TriggerLog "Starting AMDA $runKind`: batch $BatchId, collection week $WeekAnchor, worker=$($workerSelection.Worker) (source=$($workerSelection.Source))"

  $batchPrepared = $false
  $batchPrepareSummary = ''
  if (-not $SkipBatchPrepare -and (Test-Path -LiteralPath $BatchPreparer -PathType Leaf)) {
    $prepareArguments = @(
      '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $BatchPreparer,
      '-BatchId', $BatchId,
      '-WeekAnchor', $WeekAnchor,
      '-CollectionScopeFile', $CollectionScopeFile,
      '-AmdaProjectDir', $AmdaProjectDir
    )
    if (-not [string]::IsNullOrWhiteSpace($FormalDocumentUrl)) {
      $prepareArguments += @('-FormalDocumentUrl', $FormalDocumentUrl)
    }
    $previousPrepareConsole = [Console]::OutputEncoding
    $previousPrepareOutput = $OutputEncoding
    try {
      [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
      $OutputEncoding = [System.Text.UTF8Encoding]::new($false)
      & $PowerShellPath @prepareArguments *> $PrepareLogFile
      $prepareExitCode = $LASTEXITCODE
    } finally {
      [Console]::OutputEncoding = $previousPrepareConsole
      $OutputEncoding = $previousPrepareOutput
    }
    $prepareText = if (Test-Path -LiteralPath $PrepareLogFile -PathType Leaf) {
      [System.IO.File]::ReadAllText($PrepareLogFile, [System.Text.UTF8Encoding]::new($false))
    } else { '' }
    if ($prepareExitCode -ne 0 -or $prepareText -notmatch 'AMDA_BATCH_PREPARE: PASS[^\r\n]*') {
      throw "Deterministic AMDA batch preparation failed with exit code $prepareExitCode; see $PrepareLogFile"
    }
    $batchPrepared = $true
    $batchPrepareSummary = $Matches[0]
    Write-TriggerLog "Deterministic AMDA batch preparation completed: $batchPrepareSummary"
  }

  $preFlightNote = if ($batchPrepared) {
@"

PRE-COMPUTED DETERMINISTIC ARTIFACTS READY ($batchPrepareSummary):
- The parent trigger ALREADY verified the target weekly sheet ($WeekAnchor), exported all qualifying visible sheets to $AmdaProjectDir\output\charts\all-sheets-csv.json, preserved $AmdaProjectDir\output\charts\source-baseline-$BatchId.json, fetched $FormalReadbackFile, ran verify-source-drift.py ($AmdaProjectDir\output\charts\source-drift-$BatchId.json), ran analyze-amda.py ($AnalysisFile), ran prepare-report-data.py ($ReportDataFile), and rendered + layout-verified all five SVGs (01-global.svg .. 05-regions.svg).
- Do NOT re-export all 41+ weekly sheets or re-run analyze-amda.py / prepare-report-data.py / render-market-charts.ps1 unless you detect a concrete defect in these existing artifacts. Inspect source-drift-$BatchId.json, analysis-$BatchId.json, and report-data-$BatchId.json directly, build/refine $DemoCandidateFile (you may start from scripts/build-amda-demo.py), and use the fast parallel isolated validator runner below.
"@
  } else { '' }

  $fastValidatorNote = if (Test-Path -LiteralPath $BatchValidatorRunner -PathType Leaf) {
@"
- FAST PARALLEL VALIDATION: You may run all isolated fresh-child validators concurrently in one call via:
  & "$PowerShellPath" -NoProfile -ExecutionPolicy Bypass -File "$BatchValidatorRunner" -Mode PreWrite -ContentFile "$DemoCandidateFile" -ExpectedTitle "$DemoTitle" -FormalReadbackFile "$FormalReadbackFile" -AnalysisFile "$AnalysisFile" -ReportDataFile "$ReportDataFile" -ChartsDir "$AmdaProjectDir\output\charts" -RequireTrendWindow
  (and -Mode PostWrite with -ContentFile "$DemoAfterFile" after writing the Demo). Each validator still runs in its own clean child process with independent exit-code and PASS-marker verification.
"@
  } else { '' }

  $publicationInstruction = if ($DemoOnly) {
    'The parent will retain the Demo and will not publish the formal document or send notifications.'
  } else {
    'The parent will then run the deterministic formal publisher.'
  }
  $prompt = @"
This is an AMDA update triggered by a completed AMDC Windows scheduled batch.

Batch information:
- AMDC batch: $BatchId
- AMDC collection week: $WeekAnchor
- AMDC project: $AmdcProjectDir
- AMDA project: $AmdaProjectDir
- Verification-only recovery: $VerificationOnly
- Approved collection scope record: $CollectionScopeFile (scope/provenance only; all numerical observations must still come from the fixed workbook snapshot)
- Approved category labels: $($CategoryLabels -join ', ')
- Legacy-label isolation: new labels use only records collected after this scope became effective; legacy labels are excluded, never mapped, merged, or used as a historical baseline.

Run the AMDA workflow from $AmdaProjectDir. First read and strictly follow $AmdaProjectDir\SKILL.md, README.md, and every required reference file.

Hard boundaries for this run:
0. If 'Verification-only recovery' is True, this is a read-only clean-audit round for an existing completed Demo. The registry and populated Demo must already exist. Do not create a document, write or update any Demo block, regenerate data/tables/charts, or send notifications. Validate the registered target without -RequireEmpty, refresh the full API readback, run all validators against existing artifacts, re-export and inspect the five whiteboard previews, and return the final marker only if this round has no failed command or tool call. This rule overrides every create/write instruction below.
   - Feishu operations are available through the locally installed lark-cli, not only through separately listed MCP tools. Before declaring an interface unavailable, run 'lark-cli skills read lark-doc', 'lark-cli skills read lark-sheets', and 'lark-cli skills read lark-whiteboard', and follow the relevant CLI skill instructions. Check the actual command result and report any authentication, permission, or interface error without exposing credentials or private URLs; do not change the CLI identity or authorization.
   - Start with a read-only 'lark-cli sheets +workbook-info' for the configured workbook using the existing user identity. Verify the target weekly sheet as specified below before creating the Demo. The parent has already set this batch state to 'started'; that state, an absent Demo registry, and not-yet-created analysis artifacts are normal starting conditions, not reasons to stop. If the metadata call succeeds, continue the workflow; if it fails, report the actual sanitized error. Inspect only this batch's artifacts and required fixed files, without listing the complete charts directory or installing packages merely to check their versions.
1. This is the unattended scheduled path. After the target weekly sheet has been verified, create exactly one new Demo draft in the root of My Library for a new AMDC batch. During this worker stage do not overwrite, delete, or modify the formal market analysis document. After the Demo write, full API readback, all validators, and all five visible whiteboard checks pass, end the final response with the exact marker AMDA_AUTOMATION_DEMO_READY. $publicationInstruction Do not cover the formal document or delete the Demo yourself.
   - The Demo title must be exactly: $DemoTitle (format AM-Demo-yyyyMMdd, using the scheduled run date)
   - The Demo registry file is: $DemoRegistryFile
   - The registry JSON must use exactly the keys 'batch', 'title', and 'url'. Write the created Demo URL to 'url'; never use 'demo_url', 'document_url', or another alias.
   - If the registry already contains a usable Demo URL for this batch, use that URL directly for a retry or resume. Do not search My Library or any other cloud location.
   - If the registry does not contain a usable Demo URL, first verify the target weekly sheet, then create one new Demo, capture the URL returned by the create operation, and immediately write that URL and title to the registry file.
   - From the moment the Demo URL is known, every Demo read, write, API readback, scheduled visual check, and retry in this run must use only that exact URL. Never call `drive files list`, search for documents, resolve another Demo, or create a second Demo for this batch.
   - Before the first body write, run & "$DemoTargetVerifier" -RegistryFile "$DemoRegistryFile" -ExpectedTitle "$DemoTitle" -ExpectedBatchId "$BatchId" -RequireEmpty. This verifier owns the exact registry-key, batch, absolute-URL, title, and bounded post-create checks; do not reimplement any registry or title validation with inline PowerShell. On a resume with existing body blocks, validate the same registered target without -RequireEmpty, inspect its current blocks, and use precise block updates instead of appending the full candidate again.
   - On a resume, inspect the current batch artifacts and failure detail before doing work. Reuse every data, table, chart, validator, API-readback, and preview artifact already proven valid. If the prior failure affected only a validator or preview tool, do not regenerate data or rewrite any Demo block; rerun only that read-only check, then run the full validator set against the existing API readback.
   - When a previous candidate and formal readback already exist, first refresh the formal document readback without modifying the formal document, then validate that candidate against the refreshed readback and the full local validator set before rebuilding. If it passes, reuse that exact candidate and the existing analysis, report-data, charts, and workbook snapshot; do not regenerate it. Resume writing only to the registered Demo after verifying that target and its current contents. Run the full post-write readback and preview checks as usual.
   - If a prior preview proves a chart layout defect, rerender only that chart with its current canonical generator and this batch's existing report-data JSON, then update only that existing registered Demo whiteboard in place. Keep the other whiteboard tokens, document blocks, analysis cutoff and source snapshot unchanged. Re-export and inspect the corrected remote preview, then run all validators and inspect all five previews. Repair runtime artifacts and retry the affected stage until acceptance passes; an identical failure requires a different corrective action, never an unchanged retry. If a source change is required, stop and report the exact defect; do not change source or weaken validators from this worker.
2. Write all charts and other local artifacts only under $AmdaProjectDir\output\charts. Do not write to any other output, artifacts, diagrams, tmp, or repository-root directory.
   - Before exporting a new workbook snapshot, if $AmdaProjectDir\output\charts\all-sheets-csv.json already exists, copy it to $AmdaProjectDir\output\charts\source-baseline-$BatchId.json. After the export, run `python $AmdaProjectDir\scripts\verify-source-drift.py --current $AmdaProjectDir\output\charts\all-sheets-csv.json --baseline $AmdaProjectDir\output\charts\source-baseline-$BatchId.json --output $AmdaProjectDir\output\charts\source-drift-$BatchId.json`. A WARN records historical backfill or correction and is non-blocking; do not hide it or treat a new weekly sheet as drift.
3. Use only the fixed workbook and formal document URLs from the AMDA private local resource configuration. The formal document URL and title are bound by formal_document.url and formal_document.title; preserve that formal title and do not use a retired target as a fallback. Do not search for, invent, or substitute cloud document URLs.
4. Apply the scheduled-sheet rule automatically; do not ask the user for date confirmation and do not stop at the general manual date gate.
   - Use the AMDC collection week $WeekAnchor as the effective analysis cutoff date. Read workbook sheet metadata after synchronization and verify that its visible date-named weekly sheet for $WeekAnchor exists (accept the workbook's YYYYMMDD or YYYY-MM-DD naming form). If it is missing, stop before analysis or Demo creation and report the precise failure.
   - Include every visible date-named weekly sheet whose sheet date is on or before $WeekAnchor (including YYYYMMDD or YYYY-MM-DD forms used by the workbook). Exclude sheets dated after $WeekAnchor, hidden sheets, non-date sheets, and non-weekly sheets.
   - Analyze all included sheets through $WeekAnchor; do not advance the cutoff to a later sheet date.
   - For the second trend chart only, plot actual weeks from 2026-10-26 through the analysis cutoff using the canonical report-data generator; keep full-history analysis, narrative, other charts, and tables on their existing scope. If 2026-10-26 is absent, fewer than two actual weeks remain, or a week in the period is missing, stop and report the missing data rather than inventing or misrepresenting the chart range. The chart title is 重点分组变化 and its subtitle must show the actual dates; cross-year date labels include the year.
   - Read metadata.category_completeness from the canonical analysis JSON before writing any conclusion. It records each week's observed/missing categories and each category's record, download-valid, and income-valid week counts in the previous/recent four-week windows. Source category absence is separate from income-field coverage, whose denominator contains only existing records.
   - If the approved collection scope record exists, read it to explain the explicitly authorized collection exclusions for this batch. Do not infer that an absent category means zero demand or zero revenue.
   - This run must use the complete current seven-category scope from $CollectionScopeFile. Preserve all seven report rows and the existing report structure. Do not substitute a broader category, discard current categories, carry an old observation into a missing week, map a legacy label into a new label, or insert zero-valued application records. Use the actual analysis completeness metadata to identify dates and categories missing source records.
   - The report must explicitly state that the new labels are a new observation series: only post-switch records collected under the current tag paths are included; pre-switch legacy-label records are excluded and are not a historical baseline. Keep this statement in the data-scope section.
   - All report category names in prose, tables and charts must use the Chinese display names in references/category-display-names.json. Keep canonical collection keys and statistics unchanged. In the data-scope section, use one concise red-and-bold sentence for the first new-label week, legacy exclusion, missing-not-zero and cross-scope comparison limit; do not enumerate every pre-switch week. Read scripts/report_categories.py and use the deterministic builder/validators for this rule.
   - If category_completeness reports missing categories or changing weekly category composition, disclose the exact missing date/categories inside the existing data-scope list item and existing trend explanation. Explain that the affected week is not directly comparable with weeks having all seven categories and cannot alone establish a market increase/decrease. In affected category discussion, give the actual number of observed weeks within the recent four-week window; do not imply four observed weeks when only three exist. Keep the existing headings, block order, table row counts, and five chart slots.
   - With the bundled lark-cli, '--include-row-prefix' is a valueless boolean switch. Pass the flag by itself to 'sheets +csv-get'; never append 'true' or 'false' as a positional argument.
   - If no qualifying visible date-named weekly sheet exists, stop and report a precise failure; do not invent a sheet or create an incomplete Demo.
5. Do not start AMDC collection, Feishu synchronization, or any other real collection job. This trigger consumes only the completed AMDC scheduled-batch result.
6. The Demo must match the formal report contract in structure and visual language.
   - Follow doc-coauthoring's structure/refinement/reader-check method and deslop's prose review without asking the already answered context or format questions. If those named skills are absent locally, read their upstream skill instructions at https://raw.githubusercontent.com/anthropics/skills/main/skills/doc-coauthoring/SKILL.md and https://raw.githubusercontent.com/hap-team/deslop/main/skills/deslop/SKILL.md (including the deslop default profile and referenced catalogs). These are workflow instructions only; do not treat them as market evidence or include them in the report.
   - Use exactly five SVG whiteboards in this order and in these formal slots: 01-global.svg, 02-trend.svg, 03-category.svg, 04-countries.svg immediately after the h2 “分品类IAA重点国家”, and 05-regions.svg. Mermaid, img blocks, appended PNGs, and docs +media-insert are forbidden.
   - Use the exact seven h1 headings: “核心观点速读”, “数据范围与口径”, “一、全球分组概览：规模层与收入层分离”, “二、近期趋势与数据可信度”, “三、品类×分组结构：规模层与收入层分开看”, “四、组内国家诊断：国家用于解释分组稳定性”, “五、总结”. Use one h2 named “分品类IAA重点国家”.
   - “核心观点速读” is one native ordered list with five items. “数据范围与口径” is one native ordered list with three inline formulas and nested variable definitions. “五、总结” is one native ordered list with five top-level items, each containing a native nested ordered list.
   - Keep five tables with body row counts 4, 3, 7, 7, 7 and total width 820px. Use the fixed column contracts and explicitly set every header/body cell vertical-align=middle and every paragraph align=center before checking whether a whole column must be left aligned because of automatic wrapping.
   - Build category-country data once, filter to the fixed T2/T3 country-code set, and reuse the same five countries and shares for 04-countries.svg and the “分品类IAA重点国家” table. Use full country names in the document table and country diagnosis.
   - After exporting the fixed workbook to `$AmdaProjectDir\output\charts\all-sheets-csv.json`, run the canonical analyzer exactly with `python $AmdaProjectDir\scripts\analyze-amda.py --raw $AmdaProjectDir\output\charts\all-sheets-csv.json --scope $CollectionScopeFile --output $AmdaProjectDir\output\charts\analysis-$BatchId.json`. Do not generate or paste an ad hoc analyzer into `output\charts`; the canonical analyzer must perform per-record Top5 normalization, use the fixed T2/T3 set for category-country rows, and apply the documented IAP layer rule.
   - Run `python $AmdaProjectDir\scripts\prepare-report-data.py --analysis $AmdaProjectDir\output\charts\analysis-$BatchId.json --output $AmdaProjectDir\output\charts\report-data-$BatchId.json`, then render the five approved SVGs from that report-data file. Do not substitute a second calculation path.
   - Before writing, save the formal-document API readback to $FormalReadbackFile and the complete candidate Demo XML to $DemoCandidateFile. Run verify-formal-parity.ps1 against those two files and save its complete output to $PreParityResultFile. Do not compare the formal document with the initial empty Demo readback, and do not write the Demo unless the candidate passes.
   - The candidate and API document content are XML fragments with multiple top-level blocks. Whenever inspecting them as XML, first wrap the fragment in one synthetic '<root>...</root>' element; never cast the bare fragment directly to [xml] or assume DocumentElement already exists.
   - Also run verify-report-category-disclosure.py --analysis output/charts/analysis-$BatchId.json --document <candidate-or-readback-file> before writing and after full API readback. Missing-category disclosures must pass this check as well as a full prose review; a table label alone cannot replace the scope, trend, or affected-category explanation.
   - Run the local data and document validators before writing and again after full API readback: verify-source-drift.py, verify-report-data.ps1, verify-chart-layout.ps1, verify-report-table-layout.ps1, verify-report-contract.ps1, verify-amda-document.ps1, verify-formal-parity.ps1, and verify-report-numeric-parity.py. Before writing, numeric parity and verify-amda-document.ps1 must use $DemoCandidateFile without `-RemoteReadback`; after the Demo write, they must use $DemoAfterFile with `-RemoteReadback`; never run verify-amda-document.ps1 against a remote API readback without the -RemoteReadback switch - remote API readback whiteboard blocks do not carry the type attribute, so a readback validated in local mode wrongly fails with 'Every local chart whiteboard must use type=svg'. That message on a readback file always means the switch is missing: rerun the exact same command with -RemoteReadback. Never patch the validator, never add a type attribute to a readback artifact, and never report it as a document defect unless the local candidate file itself reports it without the switch; after formal publication, the publisher must use verify-amda-document.ps1 with `-FormalDocument` and reject workflow text anywhere in the formal body (the validators accept both XML and API JSON). They must compare canonical analysis JSON, report-data JSON, all five SVG value labels, and all five Demo table bodies. After the write, save the full Demo API readback to $DemoAfterFile and the formal parity result to $PostParityResultFile. Export and inspect all five whiteboard previews. A successful write response alone is not completion.
   - This unattended scheduled path must not call Browser, Chrome, computer-use, Microsoft Edge, or any visible browser for an additional full-page rendering check. Its visual acceptance is the full API XML readback plus all validators and direct inspection of the five remotely exported whiteboard preview images with a local image-inspection tool. Browser unavailability is not a reason to retry a forbidden visible-browser check or to withhold the final marker after those scheduled checks pass.
   - Every PowerShell command must explicitly use C:\Users\cy\AppData\Local\Microsoft\WindowsApps\pwsh.exe; do not invoke a versioned Store installation path. Run every PowerShell validator in a fresh child PowerShell process and check that child's immediate exit code plus its PASS marker. Never use an inherited or stale `$LASTEXITCODE` from an earlier external command to classify a validator result. Do not define an Invoke-Validator helper, do not pass arguments through a positional [string[]] parameter, and do not build an inline validator batch. Invoke each validator child directly with its literal named parameters.
   - For each whiteboard preview, pass '--output' a path relative to $AmdaProjectDir (for example 'output\charts\whiteboard-previews-$BatchId\01.jpg'), run lark-cli with $AmdaProjectDir as the working directory, and verify that same path under $AmdaProjectDir. Do not mix the caller's current directory with the AMDA-relative output path. The CLI may return JPEG bytes even when a caller used a .png name; identify JPEG or PNG from the file signature, accept either supported image encoding, and inspect it with the local image tool. Never fail only because the filename extension differs from the actual JPEG/PNG encoding.
7. This trigger owns notifications and any formal publication step. Do not call notify.js from the worker, do not send start/progress/pending notifications, and do not wait for user confirmation. Only after the Demo write, full API readback, all validators, and all five visible whiteboard checks pass, end the final response with the exact marker AMDA_AUTOMATION_DEMO_READY. Do not delete the Demo. $publicationInstruction If any Demo check fails, end without the marker and describe the failure.
8. This unattended run must not modify repository source, Skill instructions, references, templates, generators, validators, or tests. Validator failure is evidence to stop the run and report the exact mismatch; it is never permission to patch the validator or relax a contract. Runtime writes remain limited to $AmdaProjectDir\output\charts and the batch files under $TriggerDir. Do not create, update, pause, or remove scheduled tasks, and do not write long-term memory.
9. Do not spawn or delegate sub-agents, threads, or isolated writer tasks. The unattended worker process must perform the single registered Demo write and all readback checks itself.

If the Demo can be completed, run the AMDA data, chart, table, API readback, and scheduled visual checks, then report the Demo location and verified results. Do not wait for user confirmation or perform formal publication in this worker stage.
$preFlightNote
$fastValidatorNote
"@

  [IO.File]::WriteAllText($PromptFile, $prompt, [Text.UTF8Encoding]::new($false))
  if ($DemoOnly) {
    $prompt += "
EXECUTION SCOPE OVERRIDE: This is a Demo-only run explicitly authorized by the user. The parent will NOT publish the formal document or delete the Demo. Keep the formal document strictly read-only, retain the registered Demo, send no notifications, and return AMDA_AUTOMATION_DEMO_READY only after all Demo checks pass.
"
    [IO.File]::WriteAllText($PromptFile, $prompt, [Text.UTF8Encoding]::new($false))
  }

  # Run the resolved universal AMDA worker CLI (agy, codex, omp, or registered provider).
  $workerResult = Invoke-AmdaWorker `
    -Selection $workerSelection `
    -PromptFile $PromptFile `
    -AmdaProjectDir $AmdaProjectDir `
    -AmdcProjectDir $AmdcProjectDir `
    -LastMessageFile $LastMessageFile `
    -LogFile $WorkerLogFile `
    -ResultFile $WorkerResultFile `
    -TimeoutSeconds $WorkerTimeoutSeconds
  $exitCode = $workerResult.ExitCode
  $finalMessage = $workerResult.FinalMessage

  $preFormalParityPassed = $false
  $demoReady = Test-DemoReadyMessage $finalMessage
  $trendWindowPassed = $false
  if ($exitCode -eq 0 -and $demoReady) {
    $trendWindowPassed = Test-TrendWindowGate
  }
  if ($exitCode -eq 0 -and $demoReady -and $trendWindowPassed) {
    $preFormalParityPassed = Test-FormalParity $FormalReadbackFile $DemoAfterFile $PreParityResultFile
  }

  # Explicit Demo-only runs terminate before the formal publisher and notifications.
  if ($DemoOnly) {
    if ($exitCode -ne 0 -or -not $trendWindowPassed -or -not $preFormalParityPassed -or -not $demoReady) {
      Write-State 'failed' 'Demo-only verification failed; formal document was not modified'
      Write-TriggerLog 'Demo-only verification failed; formal publication and notifications skipped'
      exit 1
    }
    Write-State 'completed' 'Demo-only update and validation passed; formal document was not modified; Demo retained'
    Write-TriggerLog 'Demo-only completed; formal publication, Demo deletion, and notifications skipped'
    exit 0
  }
  $formalCoverPassed = $false
  if ($exitCode -eq 0 -and $trendWindowPassed -and $preFormalParityPassed -and $demoReady) {
    if (-not (Test-Path -LiteralPath $FormalPublisher -PathType Leaf)) {
      Write-TriggerLog "Formal publisher is missing: $FormalPublisher"
    } else {
      $formalPublishArguments = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $FormalPublisher,
        '-BatchId', $BatchId, '-DemoRegistryFile', $DemoRegistryFile,
        '-AmdaProjectDir', $AmdaProjectDir, '-FormalAfterFile', $FormalAfterCoverFile
      )
      if (-not [string]::IsNullOrWhiteSpace($ExpectedFormalTitle)) {
        $formalPublishArguments += @('-ExpectedFormalTitle', $ExpectedFormalTitle)
      }
      if (-not [string]::IsNullOrWhiteSpace($FormalDocumentUrl)) {
        $formalPublishArguments += @('-FormalDocumentUrl', $FormalDocumentUrl)
      }
      & $PowerShellPath @formalPublishArguments *> $FormalPublisherLogFile
      $publisherExitCode = $LASTEXITCODE
      $publisherText = if (Test-Path -LiteralPath $FormalPublisherLogFile -PathType Leaf) {
        Get-Content -LiteralPath $FormalPublisherLogFile -Raw -Encoding UTF8
      } else { '' }
      $formalCoverPassed = $publisherExitCode -eq 0 -and $publisherText -match 'AMDA_FORMAL_COVER_OK'
      Write-TriggerLog "Formal publisher completed: exit code $publisherExitCode; passed=$formalCoverPassed; see $FormalPublisherLogFile"
      if ($formalCoverPassed) {
        [System.IO.File]::WriteAllText(
          $LastMessageFile,
          (($finalMessage.TrimEnd()) + "`r`n`r`nFormal document cover and post-cover validation passed.`r`n`r`nAMDA_AUTOMATION_FINAL_OK"),
          [System.Text.UTF8Encoding]::new($false)
        )
      }
    }
  }

  if ($exitCode -ne 0) {
    $workerLabel = if ($null -ne $workerSelection -and -not [string]::IsNullOrWhiteSpace([string]$workerSelection.Worker)) { [string]$workerSelection.Worker } else { 'worker' }
    Write-State 'failed' "Worker ($workerLabel) exit code $exitCode"
    Write-TriggerLog "AMDA update failed: Worker ($workerLabel) exit code $exitCode; see $WorkerLogFile"
    $event = 'amda_update_failed'
  } elseif (-not $demoReady) {
    $workerLabel = if ($null -ne $workerSelection -and -not [string]::IsNullOrWhiteSpace([string]$workerSelection.Worker)) { [string]$workerSelection.Worker } else { 'worker' }
    Write-State 'failed' "Worker ($workerLabel) completed without the required standalone Demo-ready verification marker; see the worker final message for the reason"
    Write-TriggerLog "AMDA update failed: required standalone Demo-ready marker is missing; see $LastMessageFile"
    $event = 'amda_update_failed'
  } elseif (-not $trendWindowPassed) {
    Write-State 'failed' 'Trend window numeric gate failed before formal publication'
    Write-TriggerLog 'AMDA update failed: trend window numeric gate did not pass'
    $event = 'amda_update_failed'
  } elseif (-not $preFormalParityPassed) {
    Write-State 'failed' 'Formal parity gate failed before formal publication; readbacks or parity validation did not pass'
    Write-TriggerLog "AMDA update failed: Formal parity gate failed before formal publication; see $PreParityResultFile"
    $event = 'amda_update_failed'
  } elseif (-not $formalCoverPassed) {
    Write-State 'failed' 'Formal document cover or post-cover validation failed; Demo was retained'
    Write-TriggerLog "AMDA update failed: formal document publisher did not pass; see $FormalPublisherLogFile"
    $event = 'amda_update_failed'
  } else {
    Write-State 'completed' 'AMDA Demo validation, formal document cover, post-cover validation, and Demo deletion passed'
    Write-TriggerLog "AMDA formal publication process completed; see $LastMessageFile"
    $event = 'amda_update_complete'
  }

  if ($VerificationOnly) {
    Write-TriggerLog "AMDA verification-only notification skipped: $event"
  } else {
    Send-AmdaNotification $event (Get-AmdaElapsedMs)
  }
  exit 0
} catch {
  try {
    Write-State 'failed' $_.Exception.Message
    Write-TriggerLog "AMDA trigger error: $($_.Exception.Message)"
    if (-not $FinalNotificationSent -and -not $DryRun -and -not $VerificationOnly -and -not $DemoOnly -and -not $PublishedResultOnly) {
      Send-AmdaNotification 'amda_update_failed' (Get-AmdaElapsedMs)
    }
  } catch {}
  exit 1
}
