param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^\d{8}-\d{6}-[a-f0-9]{4}$')]
    [string]$BatchId,

    [Parameter(Mandatory = $true)]
    [string]$ExpectedTitle,

    [Parameter(Mandatory = $true)]
    [string]$RegistryFile,

    [string]$AmdaProjectDir = (Join-Path $PSScriptRoot '..')
)

$ErrorActionPreference = 'Stop'
$AmdaProjectDir = (Resolve-Path -LiteralPath $AmdaProjectDir).Path
$ChartsDir = Join-Path $AmdaProjectDir 'output\charts'
$PowerShellPath = 'C:\Users\cy\AppData\Local\Microsoft\WindowsApps\pwsh.exe'
$PythonPath = (Get-Command python -ErrorAction Stop).Source
$TargetVerifier = Join-Path $PSScriptRoot 'verify-amda-demo-target.ps1'
$DemoReadback = Join-Path $ChartsDir "demo-after-$BatchId.json"
$FormalReadback = Join-Path $ChartsDir "formal-readback-$BatchId.json"
$Analysis = Join-Path $ChartsDir "analysis-$BatchId.json"
$ReportData = Join-Path $ChartsDir "report-data-$BatchId.json"
$SourceBaseline = Join-Path $ChartsDir "source-baseline-$BatchId.json"
$SourceCurrent = Join-Path $ChartsDir 'all-sheets-csv.json'
$PreviewRelativeDir = "output\charts\whiteboard-previews-$BatchId"
$PreviewAbsoluteDir = Join-Path $AmdaProjectDir $PreviewRelativeDir
$PreviewCheck = Join-Path $ChartsDir "whiteboard-visible-check-$BatchId.txt"

function Write-Utf8Text([string]$PathValue, [string]$Content) {
    [System.IO.File]::WriteAllText($PathValue, $Content, [System.Text.UTF8Encoding]::new($false))
}

$script:QueuedValidators = $null

function Invoke-PendingValidators {
    if ($null -eq $script:QueuedValidators -or $script:QueuedValidators.Count -eq 0) { return }
    $queue = $script:QueuedValidators
    $script:QueuedValidators = $null
    $utf8 = [System.Text.UTF8Encoding]::new($false)
    $maxParallel = 6
    $active = [System.Collections.Generic.List[object]]::new()
    $next = 0
    try {
        while ($next -lt $queue.Count -or $active.Count -gt 0) {
            while ($next -lt $queue.Count -and $active.Count -lt $maxParallel) {
                $job = $queue[$next++]
                $psi = [System.Diagnostics.ProcessStartInfo]::new()
                $psi.UseShellExecute = $false
                $psi.CreateNoWindow = $true
                $psi.RedirectStandardOutput = $true
                $psi.RedirectStandardError = $true
                $psi.StandardOutputEncoding = $utf8
                $psi.StandardErrorEncoding = $utf8
                if ($job.Kind -eq 'pwsh') {
                    $psi.FileName = $PowerShellPath
                    foreach ($a in @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $job.ScriptPath)) { [void]$psi.ArgumentList.Add([string]$a) }
                } else {
                    $psi.FileName = $PythonPath
                    $psi.Environment['PYTHONIOENCODING'] = 'utf-8'
                    $psi.Environment['PYTHONDONTWRITEBYTECODE'] = '1'
                    [void]$psi.ArgumentList.Add([string]$job.ScriptPath)
                }
                foreach ($a in @($job.ArgumentList)) { [void]$psi.ArgumentList.Add([string]$a) }
                $proc = [System.Diagnostics.Process]::Start($psi)
                $job.Process = $proc
                $job.OutTask = $proc.StandardOutput.ReadToEndAsync()
                $job.ErrTask = $proc.StandardError.ReadToEndAsync()
                [void]$active.Add($job)
            }
            for ($idx = $active.Count - 1; $idx -ge 0; $idx--) {
                $job = $active[$idx]
                if (-not $job.Process.HasExited) { continue }
                $job.Process.WaitForExit()
                $job.ExitCode = $job.Process.ExitCode
                $stdout = $job.OutTask.GetAwaiter().GetResult()
                $stderr = $job.ErrTask.GetAwaiter().GetResult()
                $job.Text = if ($stderr) { $stdout + [Environment]::NewLine + $stderr } else { $stdout }
                $job.Process.Dispose()
                $job.Process = $null
                $active.RemoveAt($idx)
            }
            if ($active.Count -gt 0) { Start-Sleep -Milliseconds 10 }
        }
        foreach ($job in $queue) {
            $markerMatched = @($job.PassMarker | Where-Object { $job.Text -match [regex]::Escape($_) }).Count -gt 0
            if ($job.ExitCode -ne 0 -or -not $markerMatched) {
                throw "$($job.Name) validator failed"
            }
            Write-Output "$($job.Name): PASS"
        }
    } finally {
        foreach ($job in $queue) {
            if ($null -ne $job.Process) {
                try { if (-not $job.Process.HasExited) { $job.Process.Kill($true) }; $job.Process.WaitForExit() } catch {}
                $job.Process.Dispose()
            }
        }
    }
}

function Invoke-PowerShellValidator {
    param(
        [string]$Name,
        [string]$ScriptPath,
        [string[]]$ArgumentList,
        [string]$PassMarker
    )

    if ($null -ne $script:QueuedValidators) {
        [void]$script:QueuedValidators.Add([pscustomobject]@{
            Kind = 'pwsh'; Name = $Name; ScriptPath = $ScriptPath; ArgumentList = @($ArgumentList); PassMarker = @($PassMarker);
            Process = $null; OutTask = $null; ErrTask = $null; ExitCode = -1; Text = ''
        })
        return
    }
    $lines = & $PowerShellPath -NoProfile -ExecutionPolicy Bypass -File $ScriptPath @ArgumentList 2>&1
    $exitCode = $LASTEXITCODE
    $text = (@($lines | ForEach-Object { [string]$_ }) -join [Environment]::NewLine)
    if ($exitCode -ne 0 -or $text -notmatch [regex]::Escape($PassMarker)) {
        throw "$Name validator failed"
    }
    Write-Output "${Name}: PASS"
}

function Invoke-PythonValidator {
    param(
        [string]$Name,
        [string]$ScriptPath,
        [string[]]$ArgumentList,
        [string[]]$PassMarker
    )

    if ($null -ne $script:QueuedValidators) {
        [void]$script:QueuedValidators.Add([pscustomobject]@{
            Kind = 'python'; Name = $Name; ScriptPath = $ScriptPath; ArgumentList = @($ArgumentList); PassMarker = @($PassMarker);
            Process = $null; OutTask = $null; ErrTask = $null; ExitCode = -1; Text = ''
        })
        return
    }
    $lines = & $PythonPath $ScriptPath @ArgumentList 2>&1
    $exitCode = $LASTEXITCODE
    $text = (@($lines | ForEach-Object { [string]$_ }) -join [Environment]::NewLine)
    $markerMatched = @($PassMarker | Where-Object { $text -match [regex]::Escape($_) }).Count -gt 0
    if ($exitCode -ne 0 -or -not $markerMatched) {
        throw "$Name validator failed"
    }
    Write-Output "${Name}: PASS"
}

function Invoke-LarkJsonReadback([string]$DocumentUrl) {
    $savedUpdateNotifier = $env:LARKSUITE_CLI_NO_UPDATE_NOTIFIER
    $savedSkillsNotifier = $env:LARKSUITE_CLI_NO_SKILLS_NOTIFIER
    $savedConsoleOutputEncoding = [Console]::OutputEncoding
    try {
        $env:LARKSUITE_CLI_NO_UPDATE_NOTIFIER = '1'
        $env:LARKSUITE_CLI_NO_SKILLS_NOTIFIER = '1'
        # lark-cli emits UTF-8; a fresh pwsh child decodes native stdout with the ANSI code page
        # by default on Chinese Windows, which corrupts the payload before ConvertFrom-Json sees it.
        [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
        for ($attempt = 1; $attempt -le 5; $attempt++) {
            $lines = & lark-cli docs +fetch --as user --doc $DocumentUrl --detail full --doc-format xml 2>&1
            $exitCode = $LASTEXITCODE
            $text = (@($lines | ForEach-Object { [string]$_ }) -join [Environment]::NewLine)
            if ($exitCode -eq 0) {
                try {
                    $payload = $text | ConvertFrom-Json
                    if ($payload.ok -and $null -ne $payload.data.document) { return $text }
                }
                catch {}
            }
            if ($attempt -lt 5) { Start-Sleep -Seconds 2 }
        }
    }
    finally {
        if ($null -ne $savedUpdateNotifier) { $env:LARKSUITE_CLI_NO_UPDATE_NOTIFIER = $savedUpdateNotifier }
        else { Remove-Item Env:LARKSUITE_CLI_NO_UPDATE_NOTIFIER -ErrorAction SilentlyContinue }
        if ($null -ne $savedSkillsNotifier) { $env:LARKSUITE_CLI_NO_SKILLS_NOTIFIER = $savedSkillsNotifier }
        else { Remove-Item Env:LARKSUITE_CLI_NO_SKILLS_NOTIFIER -ErrorAction SilentlyContinue }
            [Console]::OutputEncoding = $savedConsoleOutputEncoding
    }
    throw 'Registered AMDA Demo readback failed after 5 attempts'
}

function Export-WhiteboardPreview {
    param(
        [string]$WhiteboardToken,
        [string]$RelativePath
    )

    $savedUpdateNotifier = $env:LARKSUITE_CLI_NO_UPDATE_NOTIFIER
    $savedSkillsNotifier = $env:LARKSUITE_CLI_NO_SKILLS_NOTIFIER
    Push-Location -LiteralPath $AmdaProjectDir
    try {
        $env:LARKSUITE_CLI_NO_UPDATE_NOTIFIER = '1'
        $env:LARKSUITE_CLI_NO_SKILLS_NOTIFIER = '1'
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            & lark-cli whiteboard +query --as user --whiteboard-token $WhiteboardToken --output_as image --output $RelativePath --overwrite *> $null
            if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath (Join-Path $AmdaProjectDir $RelativePath) -PathType Leaf)) {
                return
            }
            if ($attempt -lt 3) { Start-Sleep -Seconds 2 }
        }
    }
    finally {
        Pop-Location
        if ($null -ne $savedUpdateNotifier) { $env:LARKSUITE_CLI_NO_UPDATE_NOTIFIER = $savedUpdateNotifier }
        else { Remove-Item Env:LARKSUITE_CLI_NO_UPDATE_NOTIFIER -ErrorAction SilentlyContinue }
        if ($null -ne $savedSkillsNotifier) { $env:LARKSUITE_CLI_NO_SKILLS_NOTIFIER = $savedSkillsNotifier }
        else { Remove-Item Env:LARKSUITE_CLI_NO_SKILLS_NOTIFIER -ErrorAction SilentlyContinue }
    }
    throw 'Whiteboard preview export failed after 3 attempts'
}

$targetLines = & $PowerShellPath -NoProfile -ExecutionPolicy Bypass -File $TargetVerifier `
    -RegistryFile $RegistryFile `
    -ExpectedTitle $ExpectedTitle `
    -ExpectedBatchId $BatchId 2>&1
$targetExitCode = $LASTEXITCODE
$targetText = (@($targetLines | ForEach-Object { [string]$_ }) -join [Environment]::NewLine)
if ($targetExitCode -ne 0 -or $targetText -notmatch 'AMDA_DEMO_TARGET_OK') {
    throw 'Registered AMDA Demo target validation failed'
}
Write-Output 'demo-target: PASS'

$registry = Get-Content -LiteralPath $RegistryFile -Raw -Encoding UTF8 | ConvertFrom-Json
$readbackText = Invoke-LarkJsonReadback ([string]$registry.url)
Write-Utf8Text $DemoReadback $readbackText

$script:QueuedValidators = [System.Collections.Generic.List[object]]::new()
Invoke-PowerShellValidator -Name 'report-data' `
    -ScriptPath (Join-Path $PSScriptRoot 'verify-report-data.ps1') `
    -ArgumentList @('-Data', $ReportData) `
    -PassMarker 'REPORT_DATA_CHECK: PASS'
Invoke-PowerShellValidator -Name 'chart-layout' `
    -ScriptPath (Join-Path $PSScriptRoot 'verify-chart-layout.ps1') `
    -ArgumentList @('-InputDir', $ChartsDir) `
    -PassMarker 'CHART_LAYOUT_CHECK: PASS'
Invoke-PowerShellValidator -Name 'table-layout' `
    -ScriptPath (Join-Path $PSScriptRoot 'verify-report-table-layout.ps1') `
    -ArgumentList @('-Content', $DemoReadback) `
    -PassMarker 'REPORT_TABLE_LAYOUT_CHECK: PASS'
Invoke-PowerShellValidator -Name 'report-contract' `
    -ScriptPath (Join-Path $PSScriptRoot 'verify-report-contract.ps1') `
    -ArgumentList @('-Content', $DemoReadback, '-ExamplesPath', (Join-Path $AmdaProjectDir 'references\examples.md')) `
    -PassMarker 'REPORT_CONTRACT_CHECK: PASS'
Invoke-PowerShellValidator -Name 'document' `
    -ScriptPath (Join-Path $PSScriptRoot 'verify-amda-document.ps1') `
    -ArgumentList @('-Content', $DemoReadback, '-ExpectedTitle', $ExpectedTitle, '-RemoteReadback') `
    -PassMarker 'REPORT_DOCUMENT_CHECK: PASS'
Invoke-PythonValidator -Name 'category-language' `
    -ScriptPath (Join-Path $PSScriptRoot 'verify-report-category-language.py') `
    -ArgumentList @('--document', $DemoReadback, '--charts-dir', $ChartsDir) `
    -PassMarker 'REPORT_CATEGORY_LANGUAGE: PASS'
Invoke-PowerShellValidator -Name 'formal-parity' `
    -ScriptPath (Join-Path $PSScriptRoot 'verify-formal-parity.ps1') `
    -ArgumentList @('-FormalContent', $FormalReadback, '-DemoContent', $DemoReadback) `
    -PassMarker 'FORMAL_PARITY_CHECK: PASS'
Invoke-PythonValidator -Name 'numeric-parity' `
    -ScriptPath (Join-Path $PSScriptRoot 'verify-report-numeric-parity.py') `
    -ArgumentList @('--analysis', $Analysis, '--report-data', $ReportData, '--demo', $DemoReadback, '--charts-dir', $ChartsDir) `
    -PassMarker 'REPORT_NUMERIC_PARITY: PASS'
Invoke-PythonValidator -Name 'source-drift' `
    -ScriptPath (Join-Path $PSScriptRoot 'verify-source-drift.py') `
    -ArgumentList @('--current', $SourceCurrent, '--baseline', $SourceBaseline, '--output', (Join-Path $ChartsDir "source-drift-audit-$BatchId.json")) `
    -PassMarker @('SOURCE_DRIFT_CHECK: PASS', 'SOURCE_DRIFT_CHECK: WARN')

$analysisPayload = Get-Content -LiteralPath $Analysis -Raw -Encoding UTF8 | ConvertFrom-Json
if ($null -ne $analysisPayload.metadata -and $null -ne $analysisPayload.metadata.PSObject.Properties['category_completeness']) {
    # Completeness-aware batches must prove their limitations on the fresh remote
    # readback. Legacy analysis artifacts retain the existing eight audit checks.
    Invoke-PythonValidator -Name 'category-disclosure' `
        -ScriptPath (Join-Path $PSScriptRoot 'verify-report-category-disclosure.py') `
        -ArgumentList @('--analysis', $Analysis, '--document', $DemoReadback) `
        -PassMarker 'REPORT_CATEGORY_DISCLOSURE: PASS'
}
Invoke-PendingValidators

$readback = $readbackText | ConvertFrom-Json
[xml]$xml = '<root>' + [string]$readback.data.document.content + '</root>'
$whiteboards = @($xml.root.SelectNodes('./whiteboard'))
if ($whiteboards.Count -ne 5) { throw "Expected 5 whiteboards, got $($whiteboards.Count)" }

New-Item -ItemType Directory -Path $PreviewAbsoluteDir -Force | Out-Null
$boardSpecs = for ($index = 0; $index -lt $whiteboards.Count; $index++) {
    $token = [string]$whiteboards[$index].GetAttribute('token')
    if ([string]::IsNullOrWhiteSpace($token)) { throw "Whiteboard $($index + 1) token is missing" }
    $relativeFile = '{0}\{1:D2}.png' -f $PreviewRelativeDir, ($index + 1)
    [pscustomobject]@{ Index = ($index + 1); Token = $token; RelativePath = $relativeFile; AbsolutePath = (Join-Path $AmdaProjectDir $relativeFile) }
}
$exportErrors = @($boardSpecs | ForEach-Object -ThrottleLimit 3 -Parallel {
    $spec = $_
    $amdaDir = $using:AmdaProjectDir
    $savedUpdateNotifier = $env:LARKSUITE_CLI_NO_UPDATE_NOTIFIER
    $savedSkillsNotifier = $env:LARKSUITE_CLI_NO_SKILLS_NOTIFIER
    Push-Location -LiteralPath $amdaDir
    try {
        $env:LARKSUITE_CLI_NO_UPDATE_NOTIFIER = '1'
        $env:LARKSUITE_CLI_NO_SKILLS_NOTIFIER = '1'
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            & lark-cli whiteboard +query --as user --whiteboard-token $spec.Token --output_as image --output $spec.RelativePath --overwrite *> $null
            if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $spec.AbsolutePath -PathType Leaf)) {
                return $null
            }
            if ($attempt -lt 3) { Start-Sleep -Seconds 2 }
        }
        return "Whiteboard preview $($spec.Index) export failed after 3 attempts"
    } finally {
        Pop-Location
        if ($null -ne $savedUpdateNotifier) { $env:LARKSUITE_CLI_NO_UPDATE_NOTIFIER = $savedUpdateNotifier }
        else { Remove-Item Env:LARKSUITE_CLI_NO_UPDATE_NOTIFIER -ErrorAction SilentlyContinue }
        if ($null -ne $savedSkillsNotifier) { $env:LARKSUITE_CLI_NO_SKILLS_NOTIFIER = $savedSkillsNotifier }
        else { Remove-Item Env:LARKSUITE_CLI_NO_SKILLS_NOTIFIER -ErrorAction SilentlyContinue }
    }
} | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
if ($exportErrors.Count -gt 0) { throw ($exportErrors -join '; ') }

Add-Type -AssemblyName System.Drawing
$previewRows = [System.Collections.Generic.List[object]]::new()
foreach ($spec in $boardSpecs) {
    $absoluteFile = $spec.AbsolutePath
    $item = Get-Item -LiteralPath $absoluteFile
    if ($item.Length -lt 1000) { throw "Whiteboard preview $($spec.Index) is unexpectedly small" }
    $bytes = [System.IO.File]::ReadAllBytes($absoluteFile)
    $encoding = if ($bytes.Length -ge 8 -and $bytes[0] -eq 137 -and $bytes[1] -eq 80 -and $bytes[2] -eq 78 -and $bytes[3] -eq 71) {
        'PNG'
    }
    elseif ($bytes.Length -ge 3 -and $bytes[0] -eq 255 -and $bytes[1] -eq 216 -and $bytes[2] -eq 255) {
        'JPEG'
    }
    else {
        throw "Whiteboard preview $($spec.Index) is not a supported JPEG or PNG"
    }

    $image = [System.Drawing.Image]::FromFile($absoluteFile)
    try {
        if ($image.Width -lt 100 -or $image.Height -lt 100) {
            throw "Whiteboard preview $($spec.Index) dimensions are unexpectedly small"
        }
        [void]$previewRows.Add([pscustomobject]@{
            index = $spec.Index
            file = [System.IO.Path]::GetFileName($absoluteFile)
            encoding = $encoding
            bytes = $item.Length
            width = $image.Width
            height = $image.Height
        })
    }
    finally {
        $image.Dispose()
    }
}

$previewText = @(
    'WHITEBOARD_VISIBLE_CHECK: PASS'
    $previewRows | ForEach-Object { "PREVIEW_$($_.index) $($_.encoding) $($_.width)x$($_.height) bytes=$($_.bytes)" }
) -join [Environment]::NewLine
Write-Utf8Text $PreviewCheck $previewText
Write-Output 'whiteboard-previews: PASS'
Write-Output 'AMDA_EXISTING_DEMO_AUDIT: PASS'
