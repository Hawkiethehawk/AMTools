#requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][ValidatePattern('^\d{8}-\d{6}-[a-f0-9]{4}$')][string]$BatchId,
    [Parameter(Mandatory=$true)][ValidatePattern('^\d{4}-\d{2}-\d{2}$')][string]$WeekAnchor,
    [Parameter(Mandatory=$true)][string]$CollectionScopeFile,
    [string]$AmdaProjectDir = (Join-Path $PSScriptRoot '..'),
    [string]$ResourceConfigPath = '',
    [string]$FormalDocumentUrl = '',
    [string]$LarkCliPath = 'lark-cli',
    [ValidateRange(1, 6)][int]$MaxParallel = 3,
    [ValidateRange(1, 8)][int]$MaxRetries = 4,
    [switch]$SkipLocalPipeline
)
$ErrorActionPreference = 'Stop'
$clock = [Diagnostics.Stopwatch]::StartNew()
$utf8 = [Text.UTF8Encoding]::new($false)
$pwsh = 'C:\Users\cy\AppData\Local\Microsoft\WindowsApps\pwsh.exe'

function Assert-WebUrl([string]$Value, [string]$Name) {
    $uri = $null
    if ([string]::IsNullOrWhiteSpace($Value) -or
        -not [Uri]::TryCreate($Value, [UriKind]::Absolute, [ref]$uri) -or
        $uri.Scheme -notin @('http', 'https') -or -not $uri.Host) {
        throw "Invalid absolute http/https URL: $Name"
    }
}

function Resolve-DirectNodeShim([string]$File) {
    if ([IO.Path]::GetExtension($File) -notin @('.cmd', '.bat') -or -not [IO.File]::Exists($File)) {
        return $null
    }
    $text = [IO.File]::ReadAllText($File, $utf8)
    $dir = [IO.Path]::GetDirectoryName($File)
    if ($text -match '"%_prog%"\s+"%dp0%\\([^"]+\.(?:js|cjs|mjs))"\s+%\*') {
        $scriptPath = Join-Path $dir $Matches[1]
        if ([IO.File]::Exists($scriptPath)) {
            $localNode = Join-Path $dir 'node.exe'
            $nodeExe = if ([IO.File]::Exists($localNode)) { $localNode } else { (Get-Command node.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source }
            if ($nodeExe) { return @{ Node = $nodeExe; Script = $scriptPath } }
        }
    }
    if ($text -match '"([^"]*node(?:\.exe)?)"\s+"(%~dp0)?([^"]+\.(?:js|cjs|mjs))"\s+%\*') {
        $nodeExe = $Matches[1]
        $scriptPath = if ($Matches[2]) { Join-Path $dir $Matches[3] } else { $Matches[3] }
        if ([IO.File]::Exists($nodeExe) -and [IO.File]::Exists($scriptPath)) {
            return @{ Node = $nodeExe; Script = $scriptPath }
        }
    }
    return $null
}

function Start-CapturedProcess([string]$File, [string[]]$Arguments) {
    $si = [Diagnostics.ProcessStartInfo]::new()
    $si.UseShellExecute = $false
    $si.CreateNoWindow = $true
    $si.RedirectStandardOutput = $true
    $si.RedirectStandardError = $true
    $si.StandardOutputEncoding = $utf8
    $si.StandardErrorEncoding = $utf8
    $si.Environment['LARKSUITE_CLI_NO_UPDATE_NOTIFIER'] = '1'
    $si.Environment['LARKSUITE_CLI_NO_SKILLS_NOTIFIER'] = '1'
    $si.Environment['PYTHONIOENCODING'] = 'utf-8'
    $shim = Resolve-DirectNodeShim $File
    if ($null -ne $shim) {
        # Bypass cmd.exe completely for Node .cmd shims: immune to &/|/^/% metacharacters and faster.
        $si.FileName = $shim.Node
        $si.ArgumentList.Add($shim.Script)
        foreach ($a in $Arguments) { $si.ArgumentList.Add($a) }
    } elseif ([IO.Path]::GetExtension($File) -in @('.cmd', '.bat') -and
              @($Arguments | Where-Object { $_ -match '[&|<>^()%!]' }).Count -gt 0) {
        # Arbitrary non-Node .cmd with shell metacharacters: pass via EncodedCommand to prevent cmd.exe splitting.
        $literals = @(@($File) + $Arguments | ForEach-Object { "'" + $_.Replace("'", "''") + "'" })
        $body = '[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false); $OutputEncoding=[Console]::OutputEncoding; & ' +
            ($literals -join ' ') + '; exit $LASTEXITCODE'
        $si.FileName = $pwsh
        foreach ($a in @('-NoProfile', '-NonInteractive', '-EncodedCommand',
            [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($body)))) { $si.ArgumentList.Add($a) }
    } else {
        $si.FileName = $File
        foreach ($a in $Arguments) { $si.ArgumentList.Add($a) }
    }
    $p = [Diagnostics.Process]::new()
    $p.StartInfo = $si
    try {
        [void]$p.Start()
        return @{ Process = $p; Out = $p.StandardOutput.ReadToEndAsync(); Err = $p.StandardError.ReadToEndAsync() }
    } catch { $p.Dispose(); throw }
}

function Get-RetryDelay([string]$Text, [int]$Retry) {
    if ($Text -match '(?im)Retry-After["\s]*[:=]\s*"?([^\r\n"]+)') {
        $value = $Matches[1].Trim()
        $seconds = 0.0
        if ([double]::TryParse($value, [Globalization.NumberStyles]::Float,
            [Globalization.CultureInfo]::InvariantCulture, [ref]$seconds) -and $seconds -ge 0) { return $seconds }
        $date = [DateTimeOffset]::MinValue
        if ([DateTimeOffset]::TryParse($value, [ref]$date)) {
            return [Math]::Max(0, ($date - [DateTimeOffset]::UtcNow).TotalSeconds)
        }
    }
    return [Math]::Min(30, [Math]::Pow(2, $Retry - 1))
}

function Invoke-LarkBatch([object[]]$Commands, [int]$Limit) {
    $tasks = @($Commands | ForEach-Object {
        @{ Arguments = [string[]]$_; Handle = $null; Retries = 0; Due = [DateTime]::MinValue; Done = $false; Payload = $null }
    })
    try {
        while (@($tasks | Where-Object { -not $_.Done }).Count -gt 0) {
            $active = @($tasks | Where-Object { $null -ne $_.Handle }).Count
            foreach ($t in $tasks) {
                if ($t.Done) { continue }
                if ($null -eq $t.Handle -and $active -lt $Limit -and [DateTime]::UtcNow -ge $t.Due) {
                    $t.Handle = Start-CapturedProcess $script:cli $t.Arguments
                    $active++
                }
                if ($null -eq $t.Handle -or -not $t.Handle.Process.HasExited) { continue }
                $h = $t.Handle
                $stdout = $h.Out.GetAwaiter().GetResult()
                $stderr = $h.Err.GetAwaiter().GetResult()
                $code = $h.Process.ExitCode
                $h.Process.Dispose()
                $t.Handle = $null
                $active--
                if ($code -ne 0) {
                    $text = "$stdout`n$stderr"
                    if ($t.Retries -lt $MaxRetries -and $text -match '(?i)429|rate\s*limit|Too Many Requests|timeout') {
                        $t.Retries++
                        $t.Due = [DateTime]::UtcNow.AddSeconds((Get-RetryDelay $text $t.Retries))
                        continue
                    }
                    throw "lark-cli failed (exit=$code): $text"
                }
                $start = $stdout.IndexOf('{')
                if ($start -lt 0) { throw 'lark-cli stdout contains no JSON object' }
                $payload = $stdout.Substring($start) | ConvertFrom-Json -Depth 100
                if ([bool]$payload.ok -ne $true) { throw 'lark-cli payload.ok is not true' }
                $t.Payload = $payload
                $t.Done = $true
            }
            if (@($tasks | Where-Object { -not $_.Done }).Count) { Start-Sleep -Milliseconds 20 }
        }
        return $tasks
    } finally {
        foreach ($t in $tasks) {
            if ($null -ne $t.Handle) {
                try { if (-not $t.Handle.Process.HasExited) { $t.Handle.Process.Kill($true) }; $t.Handle.Process.WaitForExit() }
                finally { $t.Handle.Process.Dispose() }
            }
        }
    }
}

function Write-JsonAtomic([string]$Path, $Value) {
    $temp = "$Path.$([Guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllText($temp, ($Value | ConvertTo-Json -Depth 100), $utf8)
        [IO.File]::Move($temp, $Path, $true)
    } finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
}

function Get-ColumnName([long]$Number) {
    $name = ''
    while ($Number -gt 0) {
        $Number--
        $name = [string][char](65 + ($Number % 26)) + $name
        $Number = [long][Math]::Floor($Number / 26)
    }
    return $name
}

function Invoke-LocalStep([string]$File, [string[]]$Arguments, [string]$Marker) {
    $h = Start-CapturedProcess $File $Arguments
    try {
        $h.Process.WaitForExit()
        $stdout = $h.Out.GetAwaiter().GetResult()
        $stderr = $h.Err.GetAwaiter().GetResult()
        if ($h.Process.ExitCode -ne 0 -or $stdout -notmatch $Marker) {
            throw "Local pipeline failed: $File (exit=$($h.Process.ExitCode))`n$stdout`n$stderr"
        }
        return $stdout
    } finally {
        if (-not $h.Process.HasExited) { $h.Process.Kill($true) }
        $h.Process.Dispose()
    }
}

$anchor = [DateTime]::ParseExact($WeekAnchor, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
$AmdaProjectDir = [IO.Path]::GetFullPath($AmdaProjectDir)
if ([string]::IsNullOrWhiteSpace($ResourceConfigPath)) { $ResourceConfigPath = $env:AM_MARKET_ANALYTICS_CONFIG }
if ([string]::IsNullOrWhiteSpace($ResourceConfigPath)) {
    $ResourceConfigPath = Join-Path $env:LOCALAPPDATA 'am-market-analytics\resources.json'
}
$config = [IO.File]::ReadAllText([IO.Path]::GetFullPath($ResourceConfigPath), $utf8) | ConvertFrom-Json
$workbookUrl = [string]$config.data_workbook.url
if ([string]::IsNullOrWhiteSpace($FormalDocumentUrl)) { $FormalDocumentUrl = [string]$config.formal_document.url }
Assert-WebUrl $workbookUrl 'data_workbook.url'
Assert-WebUrl $FormalDocumentUrl 'formal_document.url'
$script:cli = (Get-Command $LarkCliPath -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
$charts = Join-Path $AmdaProjectDir 'output\charts'
[void][IO.Directory]::CreateDirectory($charts)
$current = Join-Path $charts 'all-sheets-csv.json'
$baseline = Join-Path $charts "source-baseline-$BatchId.json"

# Metadata and formal readback always start together (independent of CSV limit).
$initial = @(Invoke-LarkBatch @(
    ,@('sheets', '+workbook-info', '--as', 'user', '--url', $workbookUrl, '--format', 'json')
    ,@('docs', '+fetch', '--as', 'user', '--doc', $FormalDocumentUrl, '--detail', 'full', '--format', 'json')
) 2)
if ([string]::IsNullOrWhiteSpace([string]$initial[1].Payload.data.document.content)) {
    throw 'Formal document content is empty'
}
Write-JsonAtomic (Join-Path $charts "formal-readback-$BatchId.json") $initial[1].Payload
$weekly = @(
    foreach ($s in $initial[0].Payload.data.sheets) {
        if ([bool]$s.hidden) { continue }
        $title = [string]$s.title
        if ([string]::IsNullOrWhiteSpace($title)) { $title = [string]$s.sheet_name }
        if ($title -notmatch '^(?:\d{8}|\d{4}-\d{2}-\d{2})$') { continue }
        $date = [DateTime]::MinValue
        $format = if ($title.Length -eq 8) { 'yyyyMMdd' } else { 'yyyy-MM-dd' }
        if (-not [DateTime]::TryParseExact($title, $format, [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::None, [ref]$date) -or $date -gt $anchor) { continue }
        if ([string]::IsNullOrWhiteSpace([string]$s.sheet_id)) { throw "Missing sheet_id: $title" }
        $rows = [Math]::Max(200, [long]$s.grid_properties.row_count)
        $cols = [Math]::Max(20, [long]$s.grid_properties.column_count)
        [pscustomobject]@{ Name = $title; Date = $date; Id = [string]$s.sheet_id; Range = "A1:$(Get-ColumnName $cols)$rows" }
    }
) | Sort-Object Date, Name
$weekly = @($weekly)
if (-not @($weekly | Where-Object { $_.Date -eq $anchor }).Count) {
    throw "WeekAnchor sheet missing: $WeekAnchor"
}
$commands = @(
    foreach ($s in $weekly) {
        ,@('sheets', '+csv-get', '--as', 'user', '--url', $workbookUrl, '--sheet-id', $s.Id,
            '--range', $s.Range, '--include-row-prefix', '--max-chars', '500000', '--format', 'json')
    }
)
$exports = @(Invoke-LarkBatch $commands $MaxParallel)
$sheets = @(
    for ($i = 0; $i -lt $weekly.Count; $i++) {
        $data = $exports[$i].Payload.data
        if ($data.has_more -eq $true) { throw "CSV truncated (has_more=true): $($weekly[$i].Name)" }
        if ([string]::IsNullOrWhiteSpace([string]$data.annotated_csv)) { throw "Empty annotated_csv: $($weekly[$i].Name)" }
        [ordered]@{ name = $weekly[$i].Name; range = $weekly[$i].Range; data = @{ annotated_csv = [string]$data.annotated_csv } }
    }
)
if ([IO.File]::Exists($current) -and -not [IO.File]::Exists($baseline)) {
    [IO.File]::Copy($current, $baseline, $false)
}
Write-JsonAtomic $current ([ordered]@{
    source = [ordered]@{ origin = 'configured_appmagic_workbook'; cutoff = $WeekAnchor; exported_at_utc = [DateTime]::UtcNow.ToString('o') }
    sheets = $sheets
})

$drift = 'SKIPPED'
if (-not $SkipLocalPipeline) {
    $scripts = Join-Path $AmdaProjectDir 'scripts'
    $analysis = Join-Path $charts "analysis-$BatchId.json"
    $report = Join-Path $charts "report-data-$BatchId.json"
    $text = Invoke-LocalStep 'python' @('-B', (Join-Path $scripts 'verify-source-drift.py'), '--current', $current,
        '--baseline', $baseline, '--output', (Join-Path $charts "source-drift-$BatchId.json")) 'SOURCE_DRIFT_CHECK: (PASS|WARN)\b'
    [void]($text -match 'SOURCE_DRIFT_CHECK: (PASS|WARN)\b')
    $drift = $Matches[1]
    # These two existing Python scripts emit JSON status, not PASS/WARN lines.
    [void](Invoke-LocalStep 'python' @('-B', (Join-Path $scripts 'analyze-amda.py'), '--raw', $current,
        '--scope', $CollectionScopeFile, '--output', $analysis) '"status"\s*:\s*"ANALYSIS_DATA_SAVED"')
    [void](Invoke-LocalStep 'python' @('-B', (Join-Path $scripts 'prepare-report-data.py'), '--analysis', $analysis,
        '--output', $report) '"status"\s*:\s*"REPORT_DATA_SAVED"')
    [void](Invoke-LocalStep $pwsh @('-NoProfile', '-File', (Join-Path $scripts 'render-market-charts.ps1'),
        '-DataPath', $report, '-OutputDir', $charts) 'MARKET_CHART_RENDER: PASS\b')
    foreach ($file in @('01-global.svg', '02-trend.svg', '03-category.svg', '04-countries.svg', '05-regions.svg')) {
        $path = Join-Path $charts $file
        if (-not [IO.File]::Exists($path) -or (Get-Item -LiteralPath $path).Length -eq 0) { throw "Missing SVG: $file" }
    }
}
Write-Output "AMDA_BATCH_PREPARE: PASS (sheets=$($sheets.Count), drift=$drift, elapsedMs=$($clock.ElapsedMilliseconds))"
