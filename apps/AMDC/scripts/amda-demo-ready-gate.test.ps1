$ErrorActionPreference = 'Stop'
$sourcePath = Join-Path $PSScriptRoot 'run_amda_after_amdc.ps1'
$source = Get-Content -LiteralPath $sourcePath -Raw -Encoding UTF8
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($sourcePath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count -ne 0) { throw 'Trigger script has PowerShell syntax errors' }
$markerFunction = $ast.Find({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Test-DemoReadyMessage'
}, $true)
if ($null -eq $markerFunction) { throw 'Demo-ready marker function is missing' }
. ([scriptblock]::Create($markerFunction.Extent.Text))

$start = $source.IndexOf('  $preFormalParityPassed = $false')
$end = $source.IndexOf('  # Explicit Demo-only runs', $start)
if ($start -lt 0 -or $end -lt 0) { throw 'Demo-ready gate block is missing' }
$gate = [scriptblock]::Create($source.Substring($start, $end - $start))
function Test-TrendWindowGate { $script:trendCalls++; return $script:trendResult }
function Test-FormalParity {
    param($FormalPath, $DemoPath, $ResultPath)
    $script:parityCalls++
    return $script:parityResult
}

$cases = @(
    @{ Name='standalone marker'; Message="Demo verified.`r`n`r`nAMDA_AUTOMATION_DEMO_READY`r`n"; Exit=0; Ready=$true; Parity=$true; Calls=1; Passed=$true },
    @{ Name='legacy standalone marker'; Message="Verified.`nAMDA_AUTOMATION_FINAL_OK"; Exit=0; Ready=$true; Parity=$true; Calls=1; Passed=$true },
    @{ Name='negative statement'; Message='不能输出 `AMDA_AUTOMATION_DEMO_READY`。'; Exit=0; Ready=$false; Parity=$true; Calls=0; Passed=$false },
    @{ Name='inline marker'; Message='Not ready: AMDA_AUTOMATION_DEMO_READY'; Exit=0; Ready=$false; Parity=$true; Calls=0; Passed=$false },
    @{ Name='marker not last'; Message="AMDA_AUTOMATION_DEMO_READY`nLater failure"; Exit=0; Ready=$false; Parity=$true; Calls=0; Passed=$false },
    @{ Name='marker suffix'; Message='AMDA_AUTOMATION_DEMO_READY_EXTRA'; Exit=0; Ready=$false; Parity=$true; Calls=0; Passed=$false },
    @{ Name='failed worker'; Message='AMDA_AUTOMATION_DEMO_READY'; Exit=7; Ready=$true; Parity=$true; Calls=0; Passed=$false },
    @{ Name='failed trend gate'; Message='AMDA_AUTOMATION_DEMO_READY'; Exit=0; Ready=$true; Trend=$false; Parity=$true; Calls=0; Passed=$false },
    @{ Name='failed parity'; Message='AMDA_AUTOMATION_DEMO_READY'; Exit=0; Ready=$true; Parity=$false; Calls=1; Passed=$false }
)
foreach ($case in $cases) {
    $finalMessage = $case.Message
    $exitCode = $case.Exit
    $script:parityCalls = 0
    $script:trendCalls = 0
    $script:trendResult = if ($case.ContainsKey('Trend')) { $case.Trend } else { $true }
    $script:parityResult = $case.Parity
    . $gate
    if ($demoReady -ne $case.Ready -or $script:parityCalls -ne $case.Calls -or $preFormalParityPassed -ne $case.Passed) {
        throw "Demo-ready gate failed case: $($case.Name)"
    }
}

$publisherGuard = 'if ($exitCode -eq 0 -and $trendWindowPassed -and $preFormalParityPassed -and $demoReady)'
if (-not $source.Contains($publisherGuard)) { throw 'Publisher guard no longer requires both the marker and parity' }
$stateStart = $source.IndexOf('  if ($exitCode -ne 0) {', $end)
$markerFailure = $source.IndexOf('  } elseif (-not $demoReady) {', $stateStart)
$parityFailure = $source.IndexOf('  } elseif (-not $preFormalParityPassed) {', $stateStart)
if ($stateStart -lt 0 -or $markerFailure -lt $stateStart -or $parityFailure -lt $markerFailure) {
    throw 'Worker failure must be reported before a parity failure'
}
$stateEnd = $source.IndexOf('  if ($VerificationOnly) {', $parityFailure)
if ($stateEnd -lt 0) { throw 'Failure classification block is missing' }
$stateBlock = [scriptblock]::Create($source.Substring($stateStart, $stateEnd - $stateStart))
function Write-State([string]$Status, [string]$Detail) { $script:actualStatus = $Status; $script:actualDetail = $Detail }
function Write-TriggerLog([string]$Message) { }
$LastMessageFile = 'last-message-fixture'
$PreParityResultFile = 'parity-fixture'
$WorkerLogFile = 'worker-fixture'
$workerSelection = [pscustomobject]@{ Worker = 'agy' }
$FormalPublisherLogFile = 'publisher-fixture'
$formalCoverPassed = $false
foreach ($case in @(
    @{ Exit=0; Ready=$false; Trend=$false; Parity=$false; Expected='*standalone Demo-ready*' },
    @{ Exit=0; Ready=$true; Trend=$false; Parity=$false; Expected='*Trend window numeric gate failed*' },
    @{ Exit=0; Ready=$true; Trend=$true; Parity=$false; Expected='*Formal parity gate failed*' },
    @{ Exit=7; Ready=$false; Trend=$false; Parity=$false; Expected='*Worker (agy) exit code 7*' }
)) {
    $exitCode = $case.Exit
    $demoReady = $case.Ready
    $trendWindowPassed = $case.Trend
    $preFormalParityPassed = $case.Parity
    $script:actualStatus = ''
    $script:actualDetail = ''
    . $stateBlock
    if ($script:actualStatus -ne 'failed' -or $script:actualDetail -notlike $case.Expected -or $event -ne 'amda_update_failed') {
        throw "Wrong failure classification: $($case.Expected)"
    }
}
'AMDA_DEMO_READY_GATE: PASS (standalone final marker, worker exit, parity ordering, publisher guard and failure classification)'
