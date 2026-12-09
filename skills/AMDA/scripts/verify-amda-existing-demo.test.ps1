$ErrorActionPreference = 'Stop'

$auditor = Join-Path $PSScriptRoot 'verify-amda-existing-demo.ps1'
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($auditor, [ref]$tokens, [ref]$parseErrors)
if (@($parseErrors).Count -gt 0) { throw 'Existing Demo auditor has PowerShell syntax errors' }

# Exercise the real isolated local gate, including its native exit/marker helper,
# without invoking the auditor's cloud readback or whiteboard export stages.
$helper = $ast.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-PythonValidator'
}, $true) | Select-Object -First 1
$assignment = $ast.EndBlock.Statements | Where-Object {
    $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and $_.Left.Extent.Text -eq '$analysisPayload'
} | Select-Object -First 1
$condition = $ast.EndBlock.Statements | Where-Object {
    $_ -is [System.Management.Automation.Language.IfStatementAst] -and $_.Extent.Text -match 'category_completeness'
} | Select-Object -First 1
if ($null -eq $helper -or $null -eq $assignment -or $null -eq $condition) { throw 'Auditor category disclosure gate was not found' }
. ([scriptblock]::Create($helper.Extent.Text))
$gateBody = ($assignment.Extent.Text + [Environment]::NewLine + $condition.Extent.Text).Replace('$PSScriptRoot', '$GateScriptRoot')
# A dynamic scriptblock has no script-file root; pass the auditor directory explicitly.
$gate = [scriptblock]::Create('param([string]$GateScriptRoot)' + [Environment]::NewLine + $gateBody)
$PythonPath = (Get-Command python -ErrorAction Stop).Source

$validatorNames = @($ast.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -in @('Invoke-PowerShellValidator', 'Invoke-PythonValidator')
}, $true) | ForEach-Object {
    $match = [regex]::Match($_.Extent.Text, "-Name\s+'([^']+)'")
    if ($match.Success) { $match.Groups[1].Value }
})
$expectedNames = @('report-data','chart-layout','table-layout','report-contract','document','category-language','formal-parity','numeric-parity','source-drift','category-disclosure')
if (($validatorNames -join ',') -ne ($expectedNames -join ',')) { throw 'Original eight validator calls or added disclosure gate are missing or reordered' }

$chartsRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\output\charts'))
$testRoot = [System.IO.Path]::GetFullPath((Join-Path $chartsRoot ('.existing-demo-audit-test-' + [guid]::NewGuid().ToString('N'))))
if (-not $testRoot.StartsWith($chartsRoot + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw 'Existing Demo audit test directory escaped output\charts'
}

function Write-TestJson([string]$File, [object]$Value) {
    [System.IO.File]::WriteAllText($File, ($Value | ConvertTo-Json -Depth 12), [System.Text.UTF8Encoding]::new($false))
}

function Invoke-DisclosureGate {
    $savedConsoleEncoding = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
        $lines = & $gate -GateScriptRoot $PSScriptRoot 2>&1
        return [pscustomobject]@{ Passed = $true; Output = (@($lines) -join [Environment]::NewLine) }
    }
    catch {
        return [pscustomobject]@{ Passed = $false; Output = [string]$_.Exception.Message }
    }
    finally { [Console]::OutputEncoding = $savedConsoleEncoding }
}

try {
    New-Item -ItemType Directory -Path $testRoot | Out-Null
    $Analysis = Join-Path $testRoot 'analysis.json'
    $DemoReadback = Join-Path $testRoot 'demo-readback.json'
    Write-TestJson $DemoReadback @{ ok = $true; data = @{ document = @{ content = '<p>Legacy report</p>' } } }
    Write-TestJson $Analysis @{ metadata = @{} }
    $legacy = Invoke-DisclosureGate
    if (-not $legacy.Passed -or $legacy.Output -match 'category-disclosure') { throw 'Legacy analysis must retain original audit behavior' }

    Write-TestJson $Analysis @{ metadata = @{ category_completeness = $null } }
    $invalid = Invoke-DisclosureGate
    if ($invalid.Passed -or $invalid.Output -notmatch 'category-disclosure validator failed') { throw "Present but invalid completeness metadata must fail: passed=$($invalid.Passed); output=$($invalid.Output)" }

    $latest = @{ date = '2026-10-12'; missing_categories = @() }
    $completeness = @{
        weekly = @($latest); latest_week = $latest; weekly_category_composition_stable = $true
        recent_four_weeks = @{ week_count = 4; categories = @{ 'Customization & Ringtones' = @{ record_week_count = 4 }; 'Browsers & Search Engines' = @{ record_week_count = 4 } } }
    }
    Write-TestJson $Analysis @{ metadata = @{ category_completeness = $completeness } }
    $complete = Invoke-DisclosureGate
    if (-not $complete.Passed -or $complete.Output -notmatch 'category-disclosure: PASS') { throw 'Complete sources must pass without artificial missing-data prose' }

    $latest.missing_categories = @('Customization & Ringtones','Browsers & Search Engines')
    $completeness.weekly_category_composition_stable = $false
    $completeness.recent_four_weeks.categories.'Customization & Ringtones'.record_week_count = 3
    $completeness.recent_four_weeks.categories.'Browsers & Search Engines'.record_week_count = 3
    Write-TestJson $Analysis @{ metadata = @{ category_completeness = $completeness } }
    $missing = Invoke-DisclosureGate
    if ($missing.Passed -or $missing.Output -notmatch 'category-disclosure validator failed') { throw 'Undisclosed source absence must fail the remote-readback audit' }

    $content = @'
<h1>数据范围与口径</h1><ol><li><p><b><span text-color="red">2026-10-12未取得Customization &amp; Ringtones、Browsers &amp; Search Engines记录，缺失不补零。</span></b>收入数据覆盖率仅以已有应用×周记录为分母。</p></li></ol>
<h1>二、近期趋势与数据可信度</h1><p>本周样本构成由7类变为5类，不能与完整周直接比较。</p>
<h1>三、品类×分组结构：规模层与收入层分开看</h1><p>Customization &amp; Ringtones、Browsers &amp; Search Engines最近4周仅3个周表有记录，使用实际取得的样本。</p>
'@
    Write-TestJson $DemoReadback @{ ok = $true; data = @{ document = @{ content = $content } } }
    $disclosed = Invoke-DisclosureGate
    if (-not $disclosed.Passed -or $disclosed.Output -notmatch 'category-disclosure: PASS') { throw 'Verified source-limitations prose must pass the remote-readback gate' }
    Write-Output 'AMDA_EXISTING_DEMO_DISCLOSURE_TEST: PASS'
}
finally {
    if (Test-Path -LiteralPath $testRoot) { Remove-Item -LiteralPath $testRoot -Recurse -Force }
}
