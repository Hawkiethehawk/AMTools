$ErrorActionPreference = 'Stop'
$powerShell = 'C:\Users\cy\AppData\Local\Microsoft\WindowsApps\pwsh.exe'
$trigger = Join-Path $PSScriptRoot 'run_amda_after_amdc.ps1'
$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('amda-audit-' + [guid]::NewGuid().ToString('N'))
$fixtureRoot = [IO.Path]::GetFullPath($fixtureRoot)
$tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$previousLocalAppData = $env:LOCALAPPDATA
$previousAppData = $env:APPDATA
$parseTokens=$null
$parseErrors=$null
$triggerAst=[System.Management.Automation.Language.Parser]::ParseFile($trigger,[ref]$parseTokens,[ref]$parseErrors)
if($parseErrors.Count){throw 'Trigger syntax invalid'}
$titleParameter=@($triggerAst.ParamBlock.Parameters|Where-Object {$_.Name.VariablePath.UserPath -eq 'ExpectedFormalTitle'})
if($titleParameter.Count -ne 1 -or $titleParameter[0].DefaultValue.SafeGetValue() -ne ''){throw 'Trigger default hard-codes a title instead of deferring to private configuration'}
function Get-FixturePublisherArguments([string]$VariableName,[string]$Title,[string]$Url){
    $assignment=$triggerAst.Find({param($item)
        $item -is [System.Management.Automation.Language.AssignmentStatementAst] -and
        $item.Left.Extent.Text -eq ('$'+$VariableName) -and $item.Operator.ToString() -eq 'Equals'
    }.GetNewClosure(),$true)
    if($null -eq $assignment){throw "Argument constructor missing: $VariableName"}
    $statements=@($assignment.Parent.Statements)
    $index=[Array]::IndexOf($statements,$assignment)
    $constructor=[scriptblock]::Create(($statements[$index..($index+2)] | ForEach-Object {$_.Extent.Text}) -join [Environment]::NewLine)
    $ExpectedFormalTitle=$Title
    $FormalDocumentUrl=$Url
    $FormalPublisher='fixture-publisher.ps1'
    $BatchId='20261021-000000-abcd'
    $DemoRegistryFile='fixture-demo.json'
    $AmdaProjectDir='fixture-amda'
    $FormalAfterCoverFile='fixture-after.json'
    . $constructor
    $argumentList=Get-Variable -Name $VariableName -ValueOnly
    foreach($argument in $argumentList){Write-Output $argument}
}
foreach($argumentVariable in @('formalPublishArguments','publishedAuditArguments')){
    foreach($case in @('default','whitespace','explicit')){
        $title=if($case -eq 'explicit'){'已批准正式报告'}elseif($case -eq 'whitespace'){'  '}else{''}
        $url=if($case -eq 'explicit'){'https://example.invalid/wiki/fixture'}elseif($case -eq 'whitespace'){'  '}else{''}
        $constructed=@(Get-FixturePublisherArguments $argumentVariable $title $url)
        if($case -eq 'explicit'){
            $titleIndex=[Array]::IndexOf($constructed,'-ExpectedFormalTitle')
            $urlIndex=[Array]::IndexOf($constructed,'-FormalDocumentUrl')
            if($titleIndex -lt 0 -or $urlIndex -lt 0 -or $constructed[$titleIndex+1] -cne $title -or $constructed[$urlIndex+1] -cne $url){throw "Explicit target was not forwarded exactly: $argumentVariable"}
        }elseif($constructed -contains '-ExpectedFormalTitle' -or $constructed -contains '-FormalDocumentUrl' -or $constructed -contains 'AppMagic市场分析'){
            throw "Default/blank target overrides private configuration: $argumentVariable"
        }
    }
    $splattedCalls=@($triggerAst.FindAll({param($item)
        $item -is [System.Management.Automation.Language.CommandAst] -and
        @($item.CommandElements|Where-Object {$_ -is [System.Management.Automation.Language.VariableExpressionAst] -and $_.Splatted -and $_.VariablePath.UserPath -eq $argumentVariable}).Count -eq 1
    }.GetNewClosure(),$true))
    if($splattedCalls.Count -ne 1){throw "Publisher call does not use its tested argument constructor: $argumentVariable"}
}
try {
    $amdc = Join-Path $fixtureRoot 'AMDC'
    $amda = Join-Path $fixtureRoot 'AMDA'
    $triggers = Join-Path $amdc 'logs/amda-triggers'
    $forbiddenMarker = Join-Path $fixtureRoot 'forbidden-side-effect.txt'
    $fakeLocalAppData = Join-Path $fixtureRoot 'localappdata'
    $fakeAppData = Join-Path $fixtureRoot 'appdata'
    New-Item -ItemType Directory -Force -Path $triggers, (Join-Path $amda 'scripts'), (Join-Path $amdc 'scripts'), (Join-Path $fakeLocalAppData 'agy\bin'), (Join-Path $fakeLocalAppData 'omp'), (Join-Path $fakeAppData 'npm') | Out-Null
    ('@echo forbidden worker>>"' + $forbiddenMarker + '"' + [Environment]::NewLine + '@exit /b 99') |
        Set-Content -LiteralPath (Join-Path $fakeLocalAppData 'agy\bin\agy.cmd') -Encoding ascii
    ('@echo forbidden worker>>"' + $forbiddenMarker + '"' + [Environment]::NewLine + '@exit /b 99') |
        Set-Content -LiteralPath (Join-Path $fakeLocalAppData 'omp\omp.cmd') -Encoding ascii
    ('@echo forbidden worker>>"' + $forbiddenMarker + '"' + [Environment]::NewLine + '@exit /b 99') |
        Set-Content -LiteralPath (Join-Path $fakeAppData 'npm\codex.cmd') -Encoding ascii
    "require('fs').writeFileSync(process.env.LOCALAPPDATA + '/../forbidden-side-effect.txt', 'notify'); process.exit(99);" |
        Set-Content -LiteralPath (Join-Path $amdc 'scripts/notify.js') -Encoding utf8
    $env:LOCALAPPDATA = $fakeLocalAppData
    $env:APPDATA = $fakeAppData
    '{}' | Set-Content -LiteralPath (Join-Path $amdc 'amdc-config.json') -Encoding utf8
    '# Target verification is covered by the mocked auditor in this fixture.' |
        Set-Content -LiteralPath (Join-Path $amda 'scripts/verify-amda-demo-target.ps1') -Encoding utf8
    $batch = '20261021-000000-abcd'
    @{ batch = $batch; title = 'AM-Demo-fixture'; url = 'https://example.invalid/demo' } |
        ConvertTo-Json | Set-Content -LiteralPath (Join-Path $triggers "$batch.demo.json") -Encoding utf8
    $auditor = Join-Path $amda 'scripts/verify-amda-existing-demo.ps1'
    $lastMessage = Join-Path $triggers "$batch.last-message.md"
    foreach ($mode in @('exit-failure', 'missing-marker', 'success')) {
        $body = switch ($mode) {
            'exit-failure' { "'AMDA_EXISTING_DEMO_AUDIT: PASS'; exit 7" }
            'missing-marker' { "'Audit did not complete'; exit 0" }
            'success' { "'AMDA_EXISTING_DEMO_AUDIT: PASS'; exit 0" }
        }
        @'
param([string]$BatchId, [string]$ExpectedTitle, [string]$RegistryFile, [string]$AmdaProjectDir)
'@ + [Environment]::NewLine + $body | Set-Content -LiteralPath $auditor -Encoding utf8
        'stale AMDA_AUTOMATION_DEMO_READY' | Set-Content -LiteralPath $lastMessage -Encoding utf8
        & $powerShell -NoProfile -File $trigger -BatchId $batch -WeekAnchor '2026-10-12' -RunDir $fixtureRoot -AmdcProjectDir $amdc -AmdaProjectDir $amda -VerificationOnly -DemoOnly *> (Join-Path $fixtureRoot "$mode.log")
        $childExitCode = $LASTEXITCODE
        $state = Get-Content -LiteralPath (Join-Path $triggers "$batch.json") -Raw -Encoding utf8 | ConvertFrom-Json
        if ($mode -eq 'success') {
            if ($childExitCode -ne 0 -or $state.status -ne 'completed' -or $state.detail -notlike 'Demo-only*Demo retained') {
                throw 'Successful Demo audit did not preserve the Demo-only result'
            }
            $message = Get-Content -LiteralPath $lastMessage -Raw -Encoding utf8
            if ($message -notmatch 'AMDA_AUTOMATION_DEMO_READY' -or $message -match 'AMDA_AUTOMATION_FINAL_OK') {
                throw 'Demo-only audit used the wrong final marker'
            }
        } elseif ($childExitCode -eq 0 -or $state.status -ne 'failed' -or (Test-Path -LiteralPath $lastMessage)) {
            throw "Failed audit was accepted or retained a stale message: $mode"
        }
    }

    # Published-result verification must not touch a deleted Demo or fall through
    # into a worker, publisher write, delete, notification, or duplicate skip.
    Remove-Item -LiteralPath (Join-Path $amda 'scripts/verify-amda-demo-target.ps1') -Force
    Remove-Item -LiteralPath $auditor -Force
    $publisher = Join-Path $amda 'scripts/publish-formal-from-demo.ps1'
    $publisherCalled = Join-Path $amda 'publisher-called.json'
    $resultDir = Join-Path $amda "output/charts/formal-cover-$batch"
    $resultFile = Join-Path $resultDir 'result.json'
    New-Item -ItemType Directory -Force -Path $resultDir | Out-Null
    $publisherHeader = @'
param(
    [string]$BatchId, [string]$DemoRegistryFile, [string]$AmdaProjectDir,
    [string]$ExpectedFormalTitle, [string]$FormalDocumentUrl,
    [switch]$VerificationOnly, [switch]$DeferDemoDeletion,
    [switch]$FinalizeAfterVisualReview, [switch]$DryRun
)
if (-not $VerificationOnly -or $DeferDemoDeletion -or $FinalizeAfterVisualReview -or $DryRun) {
    throw 'Publisher write/delete path is forbidden in this audit fixture'
}
if ($PSBoundParameters.ContainsKey('FormalDocumentUrl') -or $PSBoundParameters.ContainsKey('ExpectedFormalTitle')) {
    if ($FormalDocumentUrl -ne 'https://example.invalid/wiki/fixture' -or $ExpectedFormalTitle -ne '已批准正式报告') {
        throw 'Published audit did not forward the exact target override and UTF-8 title'
    }
}
@{ batchId = $BatchId; verificationOnly = [bool]$VerificationOnly; title = $ExpectedFormalTitle; targetParameters=@($PSBoundParameters.Keys | Where-Object {$_ -in @('ExpectedFormalTitle','FormalDocumentUrl')}) } |
    ConvertTo-Json | Set-Content -LiteralPath (Join-Path $AmdaProjectDir 'publisher-called.json') -Encoding utf8
'@
    foreach ($mode in @('success-started', 'success-completed', 'success-default', 'exit-failure', 'missing-marker',
            'missing-evidence', 'incomplete-result', 'demo-retained', 'string-deleted', 'wrong-batch',
            'invalid-without-verification', 'invalid-with-demo', 'dry-run')) {
        Remove-Item -LiteralPath $publisherCalled, $resultFile -Force -ErrorAction SilentlyContinue
        $publication = @{ status = 'completed'; batchId = $batch; demoDeleted = $true }
        switch ($mode) {
            'incomplete-result' { $publication.status = 'awaiting_visual_review' }
            'demo-retained' { $publication.demoDeleted = $false }
            'string-deleted' { $publication.demoDeleted = 'false' }
            'wrong-batch' { $publication.batchId = '20261021-000000-dcba' }
        }
        if ($mode -ne 'missing-evidence') {
            $publication | ConvertTo-Json | Set-Content -LiteralPath $resultFile -Encoding utf8
        }
        $body = switch ($mode) {
            'exit-failure' { "'AMDA_FORMAL_COVER_OK'; exit 7" }
            'missing-marker' { "'Audit did not complete'; exit 0" }
            default { "'AMDA_FORMAL_COVER_OK'; exit 0" }
        }
        $publisherHeader + [Environment]::NewLine + $body | Set-Content -LiteralPath $publisher -Encoding utf8
        $existingStatus = if ($mode -eq 'success-completed') { 'completed' } else { 'started' }
        @{ status = $existingStatus; detail = 'old fixture status' } | ConvertTo-Json |
            Set-Content -LiteralPath (Join-Path $triggers "$batch.json") -Encoding utf8
        'stale AMDA_AUTOMATION_FINAL_OK' | Set-Content -LiteralPath $lastMessage -Encoding utf8
        $auditArguments = @('-NoProfile', '-File', $trigger, '-BatchId', $batch,
            '-WeekAnchor', '2026-10-12', '-RunDir', $fixtureRoot, '-AmdcProjectDir', $amdc,
            '-AmdaProjectDir', $amda, '-PublishedResultOnly')
        if($mode -ne 'success-default'){$auditArguments += @('-FormalDocumentUrl', 'https://example.invalid/wiki/fixture', '-ExpectedFormalTitle', '已批准正式报告')}
        if ($mode -ne 'invalid-without-verification') { $auditArguments += '-VerificationOnly' }
        if ($mode -eq 'invalid-with-demo') { $auditArguments += '-DemoOnly' }
        if ($mode -eq 'dry-run') { $auditArguments += '-DryRun' }
        & $powerShell @auditArguments *> (Join-Path $fixtureRoot "published-$mode.log")
        $childExitCode = $LASTEXITCODE
        $state = Get-Content -LiteralPath (Join-Path $triggers "$batch.json") -Raw -Encoding utf8 | ConvertFrom-Json
        if ($mode -like 'success-*') {
            if ($childExitCode -ne 0 -or $state.status -ne 'completed' -or $state.detail -notlike '*formal publication*verified*') {
                throw "Successful published-result audit was not recorded: $mode"
            }
            $message = Get-Content -LiteralPath $lastMessage -Raw -Encoding utf8
            if ($message -notmatch 'AMDA_AUTOMATION_FINAL_OK' -or $message -match 'stale|AMDA_AUTOMATION_DEMO_READY') {
                throw "Published-result audit used a stale or incorrect final marker: $mode"
            }
            if (-not (Test-Path -LiteralPath $publisherCalled)) { throw "Duplicate state swallowed the audit: $mode" }
            $forwarded=Get-Content -LiteralPath $publisherCalled -Raw -Encoding utf8 | ConvertFrom-Json
            if($mode -eq 'success-default' -and @($forwarded.targetParameters).Count -ne 0){throw 'Default published-result audit passed an unsolicited target/title override'}
            if($mode -ne 'success-default' -and @($forwarded.targetParameters).Count -ne 2){throw 'Explicit published-result audit lost target/title parameters'}
        } elseif ($mode -eq 'dry-run') {
            if ($childExitCode -ne 0 -or $state.status -ne 'dry_run' -or (Test-Path -LiteralPath $lastMessage) -or (Test-Path -LiteralPath $publisherCalled)) {
                throw 'Published-result DryRun started an audit or retained a stale message'
            }
        } elseif ($childExitCode -eq 0 -or $state.status -ne 'failed' -or (Test-Path -LiteralPath $lastMessage)) {
            throw "Invalid published-result audit was accepted or retained a stale message: $mode"
        }
        if ($mode -like 'invalid-*' -and (Test-Path -LiteralPath $publisherCalled)) {
            throw "Invalid mode reached the publisher: $mode"
        }
        if (Test-Path -LiteralPath $forbiddenMarker) { throw "Worker or notification was started: $mode" }
        if (Test-Path -LiteralPath (Join-Path $triggers "$batch.prompt.txt")) { throw "Audit entered the worker prompt path: $mode" }
    }
    'AMDA_VERIFICATION_ONLY: PASS (Demo audit, published-result audit, modes, target, markers, evidence, duplicate bypass, no worker/notifications)'
} finally {
    $env:LOCALAPPDATA = $previousLocalAppData
    $env:APPDATA = $previousAppData
    if ($fixtureRoot.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase) -and (Split-Path $fixtureRoot -Leaf) -like 'amda-audit-*') {
        Remove-Item -LiteralPath $fixtureRoot -Recurse -Force
    }
}
