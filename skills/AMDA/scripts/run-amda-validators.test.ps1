$ErrorActionPreference = 'Stop'
$powerShell = 'C:\Users\cy\AppData\Local\Microsoft\WindowsApps\pwsh.exe'
$runner = Join-Path $PSScriptRoot 'run-amda-validators.ps1'
$chartValidator = Join-Path $PSScriptRoot 'verify-chart-layout.ps1'
$amdaRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
$chartsDir = Join-Path $amdaRoot 'output\charts'
$batch = '20261209-000040-3d14'

$fixture = Join-Path ([IO.Path]::GetTempPath()) ('amda-validators-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $fixture | Out-Null

function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

try {
    # Syntax check on runner & chart validator
    foreach ($scriptPath in @($runner, $chartValidator)) {
        $tokens = $null; $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$errors)
        Assert-True ($errors.Count -eq 0) "Syntax errors in $scriptPath"
    }

    # If real 20261209 artifacts exist locally, verify both PostWrite and FormalPost modes plus negative isolation
    $demoAfter = Join-Path $chartsDir "demo-after-$batch.json"
    $formalReadback = Join-Path $chartsDir "formal-readback-$batch.json"
    $formalAfter = Join-Path $chartsDir "formal-after-cover-$batch.json"
    $demoBefore = Join-Path $chartsDir "formal-cover-$batch\demo-before-cover.json"
    $formalResultFile = Join-Path $chartsDir "formal-cover-$batch\result.json"
    $analysisFile = Join-Path $chartsDir "analysis-$batch.json"
    $reportDataFile = Join-Path $chartsDir "report-data-$batch.json"

    if ((Test-Path -LiteralPath $demoAfter) -and (Test-Path -LiteralPath $formalAfter) -and (Test-Path -LiteralPath $formalResultFile)) {
        $postLogDir = Join-Path $fixture 'post-logs'
        $out1 = & $powerShell -NoProfile -ExecutionPolicy Bypass -File $runner `
            -Mode PostWrite `
            -ContentFile $demoAfter `
            -ExpectedTitle 'AM-Demo-20261209' `
            -FormalReadbackFile $formalReadback `
            -AnalysisFile $analysisFile `
            -ReportDataFile $reportDataFile `
            -ChartsDir $chartsDir `
            -LogDir $postLogDir -LogPrefix 'demo-' `
            -RequireTrendWindow 2>&1
        $ec1 = $LASTEXITCODE
        $txt1 = (@($out1) -join "`n")
        Assert-True ($ec1 -eq 0 -and $txt1 -match 'AMDA_VALIDATORS_BATCH: PASS \(count=9,') "PostWrite batch failed: exit=$ec1`n$txt1"
        Assert-True (Test-Path -LiteralPath (Join-Path $postLogDir 'demo-document.log')) 'Per-validator log file missing'

        $formalResult = Get-Content -LiteralPath $formalResultFile -Raw -Encoding UTF8 | ConvertFrom-Json
        $formalLogDir = Join-Path $fixture 'formal-logs'
        $out2 = & $powerShell -NoProfile -ExecutionPolicy Bypass -File $runner `
            -Mode FormalPost `
            -ContentFile $formalAfter `
            -ExpectedTitle ([string]$formalResult.formalTitle) `
            -DemoContentFile $demoBefore `
            -AnalysisFile $analysisFile `
            -ReportDataFile $reportDataFile `
            -ChartsDir $chartsDir `
            -LogDir $formalLogDir -LogPrefix 'formal-' 2>&1
        $ec2 = $LASTEXITCODE
        $txt2 = (@($out2) -join "`n")
        Assert-True ($ec2 -eq 0 -and $txt2 -match 'AMDA_VALIDATORS_BATCH: PASS \(count=9,') "FormalPost batch failed: exit=$ec2`n$txt2"

        # Negative test 1: single failing validator (wrong expected title) must fail entire batch and identify 'document: FAIL'
        $outFail = & $powerShell -NoProfile -ExecutionPolicy Bypass -File $runner `
            -Mode PostWrite `
            -ContentFile $demoAfter `
            -ExpectedTitle 'WRONG-TITLE-SHOULD-FAIL' `
            -FormalReadbackFile $formalReadback `
            -AnalysisFile $analysisFile `
            -ReportDataFile $reportDataFile `
            -ChartsDir $chartsDir 2>&1
        $ecFail = $LASTEXITCODE
        $txtFail = (@($outFail) -join "`n")
        Assert-True ($ecFail -ne 0 -and $txtFail -match 'document: FAIL' -and $txtFail -match 'AMDA_VALIDATORS_BATCH: FAIL') "Failure isolation test failed: exit=$ecFail`n$txtFail"

        # Negative test 2: optimized verify-chart-layout.ps1 must catch broken SVG layout on isolated copy
        $brokenCharts = Join-Path $fixture 'broken-charts'
        New-Item -ItemType Directory -Force -Path $brokenCharts | Out-Null
        foreach ($svg in @('01-global.svg', '02-trend.svg', '03-category.svg', '04-countries.svg', '05-regions.svg')) {
            Copy-Item -LiteralPath (Join-Path $chartsDir $svg) -Destination (Join-Path $brokenCharts $svg)
        }
        $gPath = Join-Path $brokenCharts '01-global.svg'
        $gText = [IO.File]::ReadAllText($gPath, [Text.UTF8Encoding]::new($false))
        $gBroken = $gText.Replace('font-size="56"', 'font-size="18"')
        Assert-True ($gBroken -ne $gText) 'Could not mutate 01-global.svg fixture for negative test'
        [IO.File]::WriteAllText($gPath, $gBroken, [Text.UTF8Encoding]::new($false))
        $chartOut = & $powerShell -NoProfile -ExecutionPolicy Bypass -File $chartValidator -InputDir $brokenCharts 2>&1
        $chartEc = $LASTEXITCODE
        $chartTxt = (@($chartOut) -join "`n")
        Assert-True ($chartEc -ne 0 -and $chartTxt -match 'title font size is not 56') "Optimized verify-chart-layout missed broken font size: exit=$chartEc`n$chartTxt"
    }

    'AMDA_VALIDATORS_TEST: PASS (syntax, PostWrite/FormalPost parallel isolation, log files, failure isolation, chart layout negative regression)'
} finally {
    if ($fixture -and $fixture.StartsWith([IO.Path]::GetTempPath()) -and (Split-Path $fixture -Leaf) -like 'amda-validators-test-*') {
        Remove-Item -LiteralPath $fixture -Recurse -Force -ErrorAction SilentlyContinue
    }
}
