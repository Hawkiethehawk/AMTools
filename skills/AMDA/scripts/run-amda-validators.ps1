# Run read-only AMDA validators in isolated processes; never dot-source validators.
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)]
    [ValidateSet('PreWrite','PostWrite','FormalPost','ExistingDemo')]
    [string]$Mode,
    [string]$ContentFile = '',
    [string]$ExpectedTitle = '',
    [string]$FormalReadbackFile = '',
    [string]$DemoContentFile = '',
    [string]$AnalysisFile = '',
    [string]$ReportDataFile = '',
    [string]$ChartsDir = '',
    [string]$ExamplesPath = '',
    [string]$AmdaProjectDir = (Join-Path $PSScriptRoot '..'),
    [string]$LogDir = '',
    [string]$LogPrefix = '',
    [string]$SourceCurrent = '',
    [string]$SourceBaseline = '',
    [string]$SourceDriftOutput = '',
    [switch]$RemoteReadback,
    [switch]$FormalDocument,
    [switch]$RequireTrendWindow,
    [switch]$SkipFormalParity,
    [switch]$SkipCategoryDisclosure,
    [ValidateRange(1, 2147483647)]
    [int]$MaxParallel = 6
)

$ErrorActionPreference = 'Stop'
$clock = [Diagnostics.Stopwatch]::StartNew()
$utf8 = [Text.UTF8Encoding]::new($false)
$jobs = [Collections.Generic.List[object]]::new()
$active = [Collections.Generic.List[object]]::new()

function Add-Validator {
    param([string]$Name, [string]$Script, [string[]]$Arguments, [string[]]$PassMarker)
    $jobs.Add([pscustomobject]@{
        Name = $Name; Script = (Join-Path $PSScriptRoot $Script)
        Arguments = $Arguments; PassMarker = $PassMarker
        Process = $null; Stdout = $null; Stderr = $null; Clock = $null
        ExitCode = -1; Output = ''; Passed = $false; ElapsedMs = 0
    })
}

function Save-ValidatorLog($Job) {
    if ($LogDir) {
        [IO.File]::WriteAllText((Join-Path $LogDir "$LogPrefix$($Job.Name).log"), $Job.Output, $utf8)
    }
}

try {
    $powerShellPath = 'C:\Users\cy\AppData\Local\Microsoft\WindowsApps\pwsh.exe'
    $pythonPath = (Get-Command python -ErrorAction Stop).Source
    if (-not $ChartsDir) { $ChartsDir = Join-Path $AmdaProjectDir 'output\charts' }
    if (-not $ExamplesPath) { $ExamplesPath = Join-Path $AmdaProjectDir 'references\examples.md' }
    if ($LogPrefix.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0) {
        throw 'LogPrefix must be a filename prefix, not a path.'
    }
    if ($LogDir) { [void][IO.Directory]::CreateDirectory($LogDir) }

    # This list also defines output order, independently of process completion order.
    Add-Validator 'report-data' 'verify-report-data.ps1' @('-Data', $ReportDataFile) 'REPORT_DATA_CHECK: PASS'
    Add-Validator 'chart-layout' 'verify-chart-layout.ps1' @('-InputDir', $ChartsDir) 'CHART_LAYOUT_CHECK: PASS'
    Add-Validator 'table-layout' 'verify-report-table-layout.ps1' @('-Content', $ContentFile) 'REPORT_TABLE_LAYOUT_CHECK: PASS'
    Add-Validator 'report-contract' 'verify-report-contract.ps1' @('-Content', $ContentFile, '-ExamplesPath', $ExamplesPath) 'REPORT_CONTRACT_CHECK: PASS'
    $documentArgs = @('-Content', $ContentFile, '-ExpectedTitle', $ExpectedTitle)
    if ($RemoteReadback -or $Mode -ne 'PreWrite') { $documentArgs += '-RemoteReadback' }
    if ($FormalDocument -or $Mode -eq 'FormalPost') { $documentArgs += '-FormalDocument' }
    Add-Validator 'document' 'verify-amda-document.ps1' $documentArgs 'REPORT_DOCUMENT_CHECK: PASS'
    Add-Validator 'category-language' 'verify-report-category-language.py' @('--document', $ContentFile, '--charts-dir', $ChartsDir) 'REPORT_CATEGORY_LANGUAGE: PASS'
    if (-not $SkipFormalParity) {
        $formal = $FormalReadbackFile
        $demo = $ContentFile
        if ($Mode -eq 'FormalPost') { $formal = $ContentFile; $demo = $DemoContentFile }
        Add-Validator 'formal-parity' 'verify-formal-parity.ps1' @('-FormalContent', $formal, '-DemoContent', $demo) 'FORMAL_PARITY_CHECK: PASS'
    }
    $numericArgs = @('--analysis', $AnalysisFile, '--report-data', $ReportDataFile, '--demo', $ContentFile, '--charts-dir', $ChartsDir)
    if ($RequireTrendWindow) { $numericArgs += '--require-trend-window' }
    Add-Validator 'numeric-parity' 'verify-report-numeric-parity.py' $numericArgs 'REPORT_NUMERIC_PARITY: PASS'
    if ($Mode -in @('PostWrite', 'ExistingDemo') -and $SourceCurrent -and $SourceBaseline -and $SourceDriftOutput) {
        Add-Validator 'source-drift' 'verify-source-drift.py' @('--current', $SourceCurrent, '--baseline', $SourceBaseline, '--output', $SourceDriftOutput) @('SOURCE_DRIFT_CHECK: PASS', 'SOURCE_DRIFT_CHECK: WARN')
    }
    if (-not $SkipCategoryDisclosure) {
        Add-Validator 'category-disclosure' 'verify-report-category-disclosure.py' @('--analysis', $AnalysisFile, '--document', $ContentFile) 'REPORT_CATEGORY_DISCLOSURE: PASS'
    }

    $next = 0
    while ($next -lt $jobs.Count -or $active.Count -gt 0) {
        while ($next -lt $jobs.Count -and $active.Count -lt $MaxParallel) {
            $job = $jobs[$next++]
            $job.Clock = [Diagnostics.Stopwatch]::StartNew()
            try {
                $info = [Diagnostics.ProcessStartInfo]::new()
                $info.UseShellExecute = $false
                $info.CreateNoWindow = $true
                $info.RedirectStandardOutput = $true
                $info.RedirectStandardError = $true
                $info.StandardOutputEncoding = $utf8
                $info.StandardErrorEncoding = $utf8
                if ($job.Script.EndsWith('.ps1')) {
                    $info.FileName = $powerShellPath
                    foreach ($arg in @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $job.Script)) { $info.ArgumentList.Add($arg) }
                } else {
                    $info.FileName = $pythonPath
                    $info.ArgumentList.Add($job.Script)
                    $info.Environment['PYTHONIOENCODING'] = 'utf-8'
                    # Imported project modules must not create __pycache__ files.
                    $info.Environment['PYTHONDONTWRITEBYTECODE'] = '1'
                }
                foreach ($arg in $job.Arguments) { $info.ArgumentList.Add($arg) }
                $job.Process = [Diagnostics.Process]::new()
                $job.Process.StartInfo = $info
                [void]$job.Process.Start()
                # Drain both pipes immediately, before waiting for either stream/process.
                $job.Stdout = $job.Process.StandardOutput.ReadToEndAsync()
                $job.Stderr = $job.Process.StandardError.ReadToEndAsync()
                $active.Add($job)
            } catch {
                $job.Output = "Could not start $($job.Name): $($_.Exception.Message)"
                $job.Clock.Stop()
                $job.ElapsedMs = $job.Clock.ElapsedMilliseconds
                Save-ValidatorLog $job
            }
        }
        for ($i = $active.Count - 1; $i -ge 0; $i--) {
            $job = $active[$i]
            if (-not $job.Process.HasExited) { continue }
            $job.Process.WaitForExit()
            $job.ExitCode = $job.Process.ExitCode
            $stdout = $job.Stdout.GetAwaiter().GetResult()
            $stderr = $job.Stderr.GetAwaiter().GetResult()
            $job.Output = $stdout
            if ($stderr) {
                if ($stdout -and -not $stdout.EndsWith("`n")) { $job.Output += [Environment]::NewLine }
                $job.Output += $stderr
            }
            $markerMatched = $false
            foreach ($marker in $job.PassMarker) {
                # Exact, case-sensitive marker lines: PASSING is not PASS.
                if ([regex]::IsMatch($job.Output, '(?m)^' + [regex]::Escape($marker) + '\r?$')) {
                    $markerMatched = $true
                    break
                }
            }
            $job.Passed = $job.ExitCode -eq 0 -and $markerMatched
            $job.Clock.Stop()
            $job.ElapsedMs = $job.Clock.ElapsedMilliseconds
            Save-ValidatorLog $job
            $active.RemoveAt($i)
        }
        if ($active.Count -gt 0) { Start-Sleep -Milliseconds 10 }
    }

    $failed = 0
    foreach ($job in $jobs) {
        if ($job.Passed) {
            Write-Output "$($job.Name): PASS ($($job.ElapsedMs)ms)"
        } else {
            $failed++
            Write-Output "$($job.Name): FAIL (exitCode=$($job.ExitCode), elapsedMs=$($job.ElapsedMs), expected=$($job.PassMarker -join ' OR '))"
            Write-Output $job.Output
        }
    }
    $clock.Stop()
    if ($failed -gt 0) {
        Write-Output "AMDA_VALIDATORS_BATCH: FAIL (failed=$failed, count=$($jobs.Count), elapsedMs=$($clock.ElapsedMilliseconds))"
        exit 1
    }
    Write-Output "AMDA_VALIDATORS_BATCH: PASS (count=$($jobs.Count), elapsedMs=$($clock.ElapsedMilliseconds))"
    exit 0
} catch {
    Write-Output "AMDA_VALIDATORS_BATCH: FAIL ($($_.Exception.Message))"
    exit 1
} finally {
    foreach ($job in $jobs) {
        if ($null -ne $job.Process) {
            try {
                if (-not $job.Process.HasExited) { $job.Process.Kill($true); $job.Process.WaitForExit() }
            } catch { } # Start() may have failed before a process handle existed.
            $job.Process.Dispose()
        }
    }
}
