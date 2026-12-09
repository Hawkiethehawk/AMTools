#requires -Version 7.0
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$utf8 = [Text.UTF8Encoding]::new($false)
$pwsh = 'C:\Users\cy\AppData\Local\Microsoft\WindowsApps\pwsh.exe'
$subject = Join-Path $PSScriptRoot 'prepare-amda-batch.ps1'
$subjectHash = (Get-FileHash -LiteralPath $subject -Algorithm SHA256).Hash
$node = (Get-Command node.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
$root = Join-Path ([IO.Path]::GetTempPath()) ('amda-batch-test-' + [Guid]::NewGuid().ToString('N'))

function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw "ASSERTION FAILED: $Message" }
}

function Assert-Keys($Value, [string[]]$Expected, [string]$Label) {
    Assert-True ($Value -is [pscustomobject]) "$Label must be a JSON object"
    $actual = @($Value.PSObject.Properties.Name | Sort-Object)
    Assert-True (($actual -join '|') -ceq (($Expected | Sort-Object) -join '|')) "$Label has incorrect schema: $($actual -join ', ')"
}

function Write-Utf8([string]$Path, [string]$Content) {
    [IO.File]::WriteAllText($Path, $Content, $utf8)
}

function Invoke-Subject($Fixture) {
    $si = [Diagnostics.ProcessStartInfo]::new()
    $si.FileName = $pwsh
    $si.UseShellExecute = $false
    $si.CreateNoWindow = $true
    $si.RedirectStandardOutput = $true
    $si.RedirectStandardError = $true
    $si.StandardOutputEncoding = $utf8
    $si.StandardErrorEncoding = $utf8
    foreach ($argument in @(
        '-NoProfile', '-NonInteractive', '-File', $subject,
        '-BatchId', $Fixture.BatchId, '-WeekAnchor', '2026-11-30',
        '-CollectionScopeFile', $Fixture.Scope, '-AmdaProjectDir', $Fixture.Project,
        '-ResourceConfigPath', $Fixture.Config, '-LarkCliPath', $Fixture.Cli,
        '-MaxParallel', '2', '-MaxRetries', '2', '-SkipLocalPipeline'
    )) { $si.ArgumentList.Add($argument) }
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $si
    try {
        [void]$process.Start()
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(60000)) { throw 'Subject exceeded 60-second timeout' }
        $result = [pscustomobject]@{
            ExitCode = $process.ExitCode
            Stdout = $stdout.GetAwaiter().GetResult()
            Stderr = $stderr.GetAwaiter().GetResult()
        }
        Write-Utf8 (Join-Path $Fixture.Dir 'stdout.txt') $result.Stdout
        Write-Utf8 (Join-Path $Fixture.Dir 'stderr.txt') $result.Stderr
        return $result
    } finally {
        if ($process.Id -and -not $process.HasExited) {
            $process.Kill($true)
            $process.WaitForExit()
        }
        $process.Dispose()
    }
}

$fakeJs = @'
'use strict';
const fs = require('fs');
const path = require('path');
const mode = fs.readFileSync(path.join(__dirname, 'mode.txt'), 'utf8').trim();
const args = process.argv.slice(2);
function reply(code, payload, stderr = '') {
  fs.writeFileSync(path.join(__dirname, 'calls', `${process.pid}.json`),
    JSON.stringify({args, code, payload, stderr}));
  if (payload !== null) process.stdout.write(JSON.stringify(payload) + '\n');
  if (stderr) process.stderr.write(stderr + '\n');
  process.exitCode = code;
}
function sheet(title, sheet_id, hidden = false, rows = 12, columns = 4) {
  return {title, sheet_id, hidden, grid_properties: {row_count: rows, column_count: columns}};
}
if (args[0] === 'sheets' && args[1] === '+workbook-info') {
  // Deliberately unsorted; exercise both accepted date formats and all exclusions.
  let sheets = [sheet('20261207', 'future'), sheet('2026-11-30', 'anchor', false, 240, 27),
    sheet('说明', 'notes'), sheet('20261116', 'hidden', true), sheet('20261123', 'previous')];
  if (mode === 'missing-anchor') sheets = sheets.filter(s => s.sheet_id !== 'anchor');
  reply(0, {ok: true, data: {sheets}});
} else if (args[0] === 'docs' && args[1] === '+fetch') {
  reply(0, {ok: true, data: {document: {content: 'Offline formal document readback'}}});
} else if (args[0] === 'sheets' && args[1] === '+csv-get') {
  const prefix = args.indexOf('--include-row-prefix');
  const id = args[args.indexOf('--sheet-id') + 1];
  if (prefix < 0 || /^(true|false)$/i.test(args[prefix + 1] || '')) {
    reply(2, null, 'Invalid --include-row-prefix switch');
  } else if (!['anchor', 'previous'].includes(id)) {
    reply(2, null, 'Unexpected sheet export: ' + id);
  } else {
    const marker = path.join(__dirname, 'retried-anchor');
    if (mode === 'success' && id === 'anchor' && !fs.existsSync(marker)) {
      fs.writeFileSync(marker, 'first attempt failed');
      reply(1, null, '429 Too Many Requests / Retry-After: 0');
    } else {
      reply(0, {ok: true, data: {annotated_csv: `row,name,value\n1,${id},42\n`,
        has_more: mode === 'truncated' && id === 'anchor'}});
    }
  }
} else {
  reply(2, null, 'Unexpected offline CLI invocation: ' + JSON.stringify(args));
}
'@

function New-Fixture([string]$Mode, [string]$BatchId) {
    $dir = Join-Path $root $Mode
    $project = Join-Path $dir 'project'
    $charts = Join-Path $project 'output\charts'
    [void][IO.Directory]::CreateDirectory($charts)
    [void][IO.Directory]::CreateDirectory((Join-Path $dir 'calls'))
    $fixture = [pscustomobject]@{
        Dir = $dir; Project = $project; Charts = $charts; BatchId = $BatchId
        Scope = Join-Path $dir 'scope.json'
        Config = Join-Path $dir 'resources.json'
        Cli = Join-Path $dir 'lark-cli.cmd'
        Current = Join-Path $charts 'all-sheets-csv.json'
        Original = "{`r`n  `"source`": {`"sentinel`": `"original-$Mode`"},`r`n  `"sheets`": []`r`n}`r`n"
    }
    Write-Utf8 $fixture.Current $fixture.Original
    Write-Utf8 $fixture.Scope '{}'
    Write-Utf8 $fixture.Config '{"data_workbook":{"url":"https://offline.invalid/sheets/test?sheet=s1&view=v2"},"formal_document":{"url":"https://offline.invalid/docs/test?tab=1&mode=full"}}'
    Write-Utf8 (Join-Path $dir 'mode.txt') $Mode
    Write-Utf8 (Join-Path $dir 'fake-lark.cjs') $fakeJs
    Write-Utf8 $fixture.Cli ("@echo off`r`n`"$node`" `"%~dp0fake-lark.cjs`" %*`r`nexit /b %errorlevel%`r`n")
    return $fixture
}

function Read-Calls($Fixture) {
    foreach ($file in Get-ChildItem -LiteralPath (Join-Path $Fixture.Dir 'calls') -Filter '*.json') {
        Get-Content -LiteralPath $file.FullName -Raw -Encoding utf8 | ConvertFrom-Json -Depth 100
    }
}

try {
    [void][IO.Directory]::CreateDirectory($root)
    $success = New-Fixture 'success' '20261130-120000-a001'
    $originalHash = (Get-FileHash -LiteralPath $success.Current -Algorithm SHA256).Hash
    $result = Invoke-Subject $success
    Assert-True ($result.ExitCode -eq 0) "Success case exit=$($result.ExitCode): $($result.Stdout) $($result.Stderr)"
    Assert-True ($result.Stdout -match '(?m)^AMDA_BATCH_PREPARE: PASS \(sheets=2, drift=SKIPPED,') 'Expected subject PASS marker with two sheets and local pipeline skipped'
    $output = Get-Content -LiteralPath $success.Current -Raw -Encoding utf8 | ConvertFrom-Json -Depth 100
    Assert-Keys $output @('source', 'sheets') 'root'
    Assert-Keys $output.source @('origin', 'cutoff', 'exported_at_utc') 'source'
    Assert-True ($output.source.origin -ceq 'configured_appmagic_workbook') 'source.origin'
    Assert-True ($output.source.cutoff -ceq '2026-11-30') 'source.cutoff'
    # Inspect the raw JSON token so automatic date conversion cannot hide its type.
    $rawOutput = [Text.Json.JsonDocument]::Parse([IO.File]::ReadAllText($success.Current, $utf8))
    try {
        $timestamp = $rawOutput.RootElement.GetProperty('source').GetProperty('exported_at_utc')
        Assert-True ($timestamp.ValueKind -eq [Text.Json.JsonValueKind]::String) 'exported_at_utc must be a JSON string'
        $date = [DateTimeOffset]::MinValue
        Assert-True ([DateTimeOffset]::TryParse($timestamp.GetString(), [ref]$date)) 'exported_at_utc must be a valid timestamp'
        Assert-True ($timestamp.GetString().EndsWith('Z')) 'exported_at_utc must be UTC'
    } finally { $rawOutput.Dispose() }
    Assert-True ($output.sheets -is [array] -and $output.sheets.Count -eq 2) 'Exactly two sheets in a JSON array'
    $names = @('20261123', '2026-11-30')
    $ranges = @('A1:T200', 'A1:AA240')
    $ids = @('previous', 'anchor')
    for ($i = 0; $i -lt 2; $i++) {
        $sheet = $output.sheets[$i]
        Assert-Keys $sheet @('name', 'range', 'data') "sheets[$i]"
        Assert-Keys $sheet.data @('annotated_csv') "sheets[$i].data"
        Assert-True ($sheet.name -is [string] -and $sheet.name -ceq $names[$i]) "Ascending visible sheet name at index $i"
        Assert-True ($sheet.range -is [string] -and $sheet.range -ceq $ranges[$i]) "Sheet range at index $i"
        Assert-True ($sheet.data.annotated_csv -is [string] -and $sheet.data.annotated_csv -ceq "row,name,value`n1,$($ids[$i]),42`n") "Unmodified CSV at index $i"
    }
    $baseline = Join-Path $success.Charts "source-baseline-$($success.BatchId).json"
    Assert-True (Test-Path -LiteralPath $baseline) 'Baseline exists'
    Assert-True ((Get-FileHash -LiteralPath $baseline -Algorithm SHA256).Hash -ceq $originalHash) 'Baseline preserves original all-sheets-csv.json byte for byte'
    $readbackPath = Join-Path $success.Charts "formal-readback-$($success.BatchId).json"
    Assert-True (Test-Path -LiteralPath $readbackPath) 'Formal readback exists'
    $readback = Get-Content -LiteralPath $readbackPath -Raw -Encoding utf8 | ConvertFrom-Json
    Assert-True ($readback.ok -eq $true -and $readback.data.document.content -ceq 'Offline formal document readback') 'Formal readback content preserved'
    $calls = @(Read-Calls $success)
    $csvCalls = @($calls | Where-Object { $_.args[1] -eq '+csv-get' })
    Assert-True ($calls.Count -eq 5 -and $csvCalls.Count -eq 3) 'Two metadata/readback calls and three CSV attempts'
    foreach ($call in $csvCalls) {
        $urlIdx = [array]::IndexOf($call.args, '--url')
        Assert-True ($urlIdx -ge 0 -and $call.args[$urlIdx + 1] -ceq 'https://offline.invalid/sheets/test?sheet=s1&view=v2') 'Query-string URL with & must not be split by cmd.exe'
        $index = [array]::IndexOf($call.args, '--include-row-prefix')
        Assert-True ($index -ge 0 -and $call.args[$index + 1] -ceq '--max-chars') '--include-row-prefix is a bare switch'
        Assert-True (@($call.args | Where-Object { $_ -match '^(true|false)$' }).Count -eq 0) 'No positional true/false argument'
    }
    $anchorCalls = @($csvCalls | Where-Object { $_.args -contains 'anchor' })
    Assert-True ($anchorCalls.Count -eq 2) 'Anchor CSV retried exactly once'
    Assert-True (@($anchorCalls | Where-Object { $_.code -eq 1 -and $_.stderr -ceq '429 Too Many Requests / Retry-After: 0' }).Count -eq 1) 'First anchor attempt returned exit 1 / 429 / Retry-After: 0'
    Assert-True (@($anchorCalls | Where-Object { $_.code -eq 0 }).Count -eq 1) 'Second anchor attempt succeeded'
    Write-Output $result.Stdout.Trim()
    Write-Output 'TEST success: PASS (exact schema, sorted/filtering, baseline, readback, bare switch, 429 retry)'

    foreach ($mode in @('missing-anchor', 'truncated')) {
        $batchId = if ($mode -eq 'missing-anchor') { '20261130-120001-a002' } else { '20261130-120002-a003' }
        $fixture = New-Fixture $mode $batchId
        $beforeHash = (Get-FileHash -LiteralPath $fixture.Current -Algorithm SHA256).Hash
        $result = Invoke-Subject $fixture
        Assert-True ($result.ExitCode -ne 0) "$mode must exit nonzero"
        $expectedError = if ($mode -eq 'missing-anchor') { 'WeekAnchor sheet missing: 2026-11-30' } else { 'CSV truncated \(has_more=true\)' }
        Assert-True (($result.Stdout + $result.Stderr) -match $expectedError) "$mode expected failure reason: $($result.Stdout) $($result.Stderr)"
        Assert-True ($result.Stdout -notmatch 'AMDA_BATCH_PREPARE: PASS') "$mode must not report PASS"
        Assert-True ((Get-FileHash -LiteralPath $fixture.Current -Algorithm SHA256).Hash -ceq $beforeHash) "$mode preserves original all-sheets-csv.json byte for byte"
        $calls = @(Read-Calls $fixture)
        if ($mode -eq 'missing-anchor') {
            Assert-True (@($calls | Where-Object { $_.args[1] -eq '+csv-get' }).Count -eq 0) 'Missing anchor fails before CSV exports'
        } else {
            Assert-True (@($calls | Where-Object { $_.args[1] -eq '+csv-get' -and $_.payload.data.has_more -eq $true }).Count -eq 1) 'Truncation fixture actually returned has_more=true'
        }
        Write-Output "TEST ${mode}: PASS (exit=$($result.ExitCode), expected error, original preserved)"
    }
} finally {
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
    Assert-True (-not (Test-Path -LiteralPath $root)) 'Temporary fixtures cleaned up'
    Assert-True ((Get-FileHash -LiteralPath $subject -Algorithm SHA256).Hash -ceq $subjectHash) 'Subject script unchanged'
}
Write-Output 'AMDA_BATCH_PREPARE_TEST: PASS (3/3 cases; temporary fixtures cleaned; subject unchanged)'
