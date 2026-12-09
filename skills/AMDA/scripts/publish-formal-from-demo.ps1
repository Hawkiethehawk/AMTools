[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [ValidatePattern('^\d{8}-\d{6}-[a-f0-9]{4}$')]
  [string]$BatchId,

  [Parameter(Mandatory = $true)]
  [string]$DemoRegistryFile,

  [string]$AmdaProjectDir = (Join-Path $PSScriptRoot '..'),
  [string]$ExpectedFormalTitle = '',
  [string]$FormalAfterFile = '',
  [string]$FormalDocumentUrl = '',
  [switch]$InitializeEmptyFormal,
  [switch]$DeferDemoDeletion,
  [switch]$FinalizeAfterVisualReview,
  [switch]$RevalidatePending,
  [switch]$VerificationOnly,
  [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

function Resolve-Directory([string]$PathValue, [string]$Label) {
  if (-not (Test-Path -LiteralPath $PathValue -PathType Container)) {
    throw "$Label does not exist: $PathValue"
  }
  return (Resolve-Path -LiteralPath $PathValue).Path
}

function Read-JsonPath([string]$PathValue, [string]$Label) {
  if (-not (Test-Path -LiteralPath $PathValue -PathType Leaf)) {
    throw "$Label does not exist: $PathValue"
  }
  try {
    return (Get-Content -LiteralPath $PathValue -Raw -Encoding UTF8 | ConvertFrom-Json)
  } catch {
    throw "$Label is not valid JSON: $($_.Exception.Message)"
  }
}

function Write-JsonPath([string]$PathValue, [object]$Value) {
  [System.IO.File]::WriteAllText(
    $PathValue,
    ($Value | ConvertTo-Json -Depth 12),
    (New-Object System.Text.UTF8Encoding($false))
  )
}

function Get-NormalizedDocumentContent([string]$RawContent) {
  try {
    [xml]$document = '<root>' + $RawContent + '</root>'
  } catch {
    throw "Formal document content is not valid XML: $($_.Exception.Message)"
  }
  foreach ($node in @($document.DocumentElement.SelectNodes('//*'))) {
    foreach ($attributeName in @('id', 'seq', 'seq-marker')) {
      if ($null -ne $node.Attributes[$attributeName]) {
        $node.RemoveAttribute($attributeName)
      }
    }
  }
  return [string]$document.DocumentElement.InnerXml
}

$AmdaProjectDir = Resolve-Directory $AmdaProjectDir 'AMDA project directory'
$DemoRegistryFile = (Resolve-Path -LiteralPath $DemoRegistryFile).Path
$OutputDir = Join-Path $AmdaProjectDir 'output\charts'
$CoverDir = Join-Path $OutputDir "formal-cover-$BatchId"
New-Item -ItemType Directory -Force -Path $CoverDir | Out-Null
if (-not $FormalAfterFile) {
  $FormalAfterFile = Join-Path $OutputDir "formal-after-cover-$BatchId.json"
}

$ResultFile = Join-Path $CoverDir 'result.json'
$FailureFile = Join-Path $CoverDir 'failure.json'
$PowerShellPath = 'C:\Users\cy\AppData\Local\Microsoft\WindowsApps\pwsh.exe'
$DemoTargetVerifier = Join-Path $AmdaProjectDir 'scripts\verify-amda-demo-target.ps1'
$DocumentVerifier = Join-Path $AmdaProjectDir 'scripts\verify-amda-document.ps1'
$TableVerifier = Join-Path $AmdaProjectDir 'scripts\verify-report-table-layout.ps1'
$ContractVerifier = Join-Path $AmdaProjectDir 'scripts\verify-report-contract.ps1'
$ParityVerifier = Join-Path $AmdaProjectDir 'scripts\verify-formal-parity.ps1'
$ReportDataVerifier = Join-Path $AmdaProjectDir 'scripts\verify-report-data.ps1'
$ChartLayoutVerifier = Join-Path $AmdaProjectDir 'scripts\verify-chart-layout.ps1'
$NumericParityVerifier = Join-Path $AmdaProjectDir 'scripts\verify-report-numeric-parity.py'
$CategoryDisclosureVerifier = Join-Path $AmdaProjectDir 'scripts\verify-report-category-disclosure.py'
$CategoryLanguageVerifier = Join-Path $AmdaProjectDir 'scripts\verify-report-category-language.py'
$ExamplesFile = Join-Path $AmdaProjectDir 'references\examples.md'
$AnalysisFile = Join-Path $OutputDir "analysis-$BatchId.json"
$ReportDataFile = Join-Path $OutputDir "report-data-$BatchId.json"
$FormalBeforeFile = Join-Path $CoverDir 'formal-before-cover.json'
$DemoBeforeFile = Join-Path $CoverDir 'demo-before-cover.json'

function Assert-FormalRevisionAdvanced([object]$BeforePayload, [object]$AfterPayload) {
  $before = $BeforePayload.data.document
  $after = $AfterPayload.data.document
  if ([string]::IsNullOrWhiteSpace([string]$before.document_id) -or
      [string]$before.document_id -ne [string]$after.document_id) {
    throw 'Formal before/after evidence does not identify the same document'
  }
  $beforeRevision = 0L
  $afterRevision = 0L
  if (-not [int64]::TryParse([string]$before.revision_id, [ref]$beforeRevision) -or
      -not [int64]::TryParse([string]$after.revision_id, [ref]$afterRevision) -or
      $beforeRevision -lt 0 -or $afterRevision -le $beforeRevision) {
    throw 'Formal document revision did not advance after cover'
  }
}

function Assert-EmptyFormalTarget([object]$FormalPayload, [object]$DemoPayload) {
  $formal = $FormalPayload.data.document
  $demo = $DemoPayload.data.document
  if ([string]::IsNullOrWhiteSpace([string]$formal.document_id) -or
      [string]::IsNullOrWhiteSpace([string]$demo.document_id) -or
      [string]$formal.document_id -eq [string]$demo.document_id) {
    throw 'Initial formal target must identify a document distinct from the approved Demo'
  }
  $revision = 0L
  if (-not [int64]::TryParse([string]$formal.revision_id, [ref]$revision) -or $revision -lt 0) {
    throw 'Initial formal target has no valid revision'
  }
  [xml]$xml = '<root>' + [string]$formal.content + '</root>'
  $nodes = @($xml.root.ChildNodes | Where-Object { $_.NodeType -eq [System.Xml.XmlNodeType]::Element })
  if ($nodes.Count -ne 2 -or $nodes[0].LocalName -ne 'title' -or $nodes[1].LocalName -ne 'p') {
    throw 'Initial formal target must contain only an empty title and paragraph'
  }
  foreach ($node in $nodes) {
    if (-not [string]::IsNullOrWhiteSpace($node.InnerText) -or $node.ChildNodes.Count -ne 0) {
      throw 'Initial formal target contains existing text or resources'
    }
    foreach ($attribute in $node.Attributes) {
      if ($attribute.Name -notin @('id', 'align')) {
        throw 'Initial formal target contains unexpected block attributes'
      }
    }
  }
  foreach ($node in $xml.root.ChildNodes) {
    if ($node.NodeType -notin @([System.Xml.XmlNodeType]::Element, [System.Xml.XmlNodeType]::Whitespace,
        [System.Xml.XmlNodeType]::SignificantWhitespace) -and
        -not ($node.NodeType -eq [System.Xml.XmlNodeType]::Text -and [string]::IsNullOrWhiteSpace($node.Value))) {
      throw 'Initial formal target contains unexpected content'
    }
  }
}

function New-InitialFormalContent([object]$DemoPayload, [string]$FormalTitle, [string[]]$ApprovedSvgContents) {
  if ([string]::IsNullOrWhiteSpace($FormalTitle)) { throw 'Initial formal title is required' }
  if ($ApprovedSvgContents.Count -ne 5) { throw 'Initial formal content requires five approved SVGs' }
  [xml]$xml = '<root>' + [string]$DemoPayload.data.document.content + '</root>'
  $nodes = @($xml.root.ChildNodes | Where-Object { $_.NodeType -eq [System.Xml.XmlNodeType]::Element })
  if ($nodes.Count -lt 2 -or $nodes[0].LocalName -ne 'title') {
    throw 'Approved Demo is missing its title or body'
  }
  $nodes[0].InnerText = $FormalTitle
  Convert-DemoOpeningForFormal $nodes[1] 1
  $boards = @($xml.root.SelectNodes('./whiteboard'))
  if ($boards.Count -ne 5 -or @($xml.root.SelectNodes('.//whiteboard')).Count -ne 5) {
    throw 'Approved Demo must contain exactly five top-level whiteboards'
  }
  foreach ($node in @($xml.root.SelectNodes('.//*'))) {
    foreach ($attributeName in @('id', 'seq-marker')) {
      if ($null -ne $node.Attributes[$attributeName]) { $node.RemoveAttribute($attributeName) }
    }
  }
  for ($index = 0; $index -lt 5; $index++) {
    [xml]$svg = $ApprovedSvgContents[$index]
    if ($null -eq $svg.DocumentElement -or $svg.DocumentElement.LocalName -ne 'svg') {
      throw 'Initial formal chart source is not an SVG document'
    }
    $boards[$index].RemoveAll()
    $boards[$index].SetAttribute('type', 'svg')
    $null = $boards[$index].AppendChild($xml.ImportNode($svg.DocumentElement, $true))
  }
  return [string]$xml.root.InnerXml
}

function Assert-VisualReviewEvidence([object]$Review, [object]$Result) {
  if ([string]$Review.status -ne 'passed' -or [string]$Review.batchId -ne $BatchId -or
      [string]$Review.formalReadbackSha256 -ne (Get-FileHash -LiteralPath $FormalAfterFile -Algorithm SHA256).Hash) {
    throw 'Visual review is missing or does not match the formal readback'
  }
  if ([string]$Review.visualSource -notin @('existing_user_opened_Microsoft_Edge_tab', 'Microsoft_Edge') -or
      [string]$Review.rendering.status -ne 'passed' -or [int]$Review.rendering.charts -ne 5 -or
      @($Review.rendering.checks).Count -ne 5) {
    throw 'Visual review must record actual Microsoft Edge inspection of all five formal charts'
  }
  if ([string]$Review.document.fullText -ne 'passed' -or
      [string]$Review.document.categoryDisclosure -ne 'passed' -or
      [int]$Review.document.tables -ne 5 -or [string]$Review.document.headers -ne 'center' -or
      [string]$Review.document.titleColumns -ne 'center' -or
      [string]$Review.document.verticalAlignment -ne 'middle' -or
      [string]::IsNullOrWhiteSpace([string]$Review.document.bodyAlignment)) {
    throw 'Visual review must record full-text, disclosure, and all table layout checks'
  }
  $previewDir = Join-Path $OutputDir "formal-cover-previews-$BatchId"
  $previews = @($Review.previews)
  if ($previews.Count -ne 5 -or @($previews.index | Sort-Object -Unique).Count -ne 5) {
    throw 'Visual review must cover all five formal previews'
  }
  foreach ($index in 1..5) {
    $entry = @($previews | Where-Object { [int]$_.index -eq $index })
    if ($entry.Count -ne 1) { throw 'Visual review has an invalid preview index' }
    if ([string]$entry[0].artifactRole -eq 'diagnostic_placeholder') {
      if ([string]$entry[0].visualStatus -ne 'not_used_for_acceptance' -or
          $Review.rendering.exportedPngVisualPass -isnot [bool] -or $Review.rendering.exportedPngVisualPass) {
        throw 'Diagnostic placeholder images cannot serve as visual acceptance evidence'
      }
    } elseif ([string]$entry[0].visualStatus -ne 'passed') {
      throw "Formal preview $index has not passed visual review"
    }
    $preview = Join-Path $previewDir ($index.ToString('D2') + '.png')
    if (-not (Test-Path -LiteralPath $preview)) { $preview = [IO.Path]::ChangeExtension($preview, '.jpg') }
    if (-not (Test-Path -LiteralPath $preview) -or
        [string]$entry[0].sha256 -ne (Get-FileHash -LiteralPath $preview -Algorithm SHA256).Hash) {
      throw "Visual review does not match formal preview $index"
    }
  }
  $before = Read-JsonPath $FormalBeforeFile 'formal before evidence'
  $after = Read-JsonPath $FormalAfterFile 'formal after evidence'
  Assert-FormalRevisionAdvanced $before $after
  if ([int64]$Result.formalRevision -ne [int64]$after.data.document.revision_id) {
    throw 'Pending formal result does not match its readback revision'
  }
}

function Assert-FormalWhiteboardsUnchanged([object]$FormalPayload) {
  [xml]$currentXml = '<root>' + [string]$FormalPayload.data.document.content + '</root>'
  $tokens = @($currentXml.root.SelectNodes('whiteboard') | ForEach-Object { $_.GetAttribute('token') })
  if ($tokens.Count -ne 5) { throw 'Formal whiteboards changed after visual review' }
  for ($i = 1; $i -le 5; $i++) {
    $baseline = Read-JsonPath (Join-Path $CoverDir ("whiteboard-raw-{0:D2}.json" -f $i)) 'formal whiteboard evidence'
    $current = Invoke-LarkJson @('whiteboard', '+query', '--as', 'user', '--whiteboard-token', $tokens[$i - 1], '--output_as', 'raw', '--format', 'json') ("whiteboard-recheck-{0:D2}.json" -f $i)
    if ($null -eq $baseline.data.nodes -or $null -eq $current.data.nodes -or
        @($baseline.data.nodes).Count -eq 0 -or @($current.data.nodes).Count -eq 0) {
      throw "Formal whiteboard $i has no verifiable nodes; Demo retained"
    }
    $baselineNodes = @($baseline.data.nodes | Sort-Object id | ConvertTo-Json -Depth 100 -Compress)
    $currentNodes = @($current.data.nodes | Sort-Object id | ConvertTo-Json -Depth 100 -Compress)
    if (($baselineNodes -join '') -ne ($currentNodes -join '')) {
      throw "Formal whiteboard $i changed after visual review; Demo retained"
    }
  }
}

function Invoke-LarkJson {
  param(
    [Parameter(Mandatory = $true)]
    [string[]]$Arguments,
    [Parameter(Mandatory = $true)]
    [string]$OutputName
  )

  $outputPath = Join-Path $CoverDir $OutputName
  # lark-cli emits UTF-8; a fresh pwsh child decodes native stdout with the ANSI code page
  # by default on Chinese Windows, which corrupts the redirected payload before ConvertFrom-Json sees it.
  $previousConsoleOutputEncoding = [Console]::OutputEncoding
  $previousOutputEncoding = $OutputEncoding
  $savedUpdateNotifier = $env:LARKSUITE_CLI_NO_UPDATE_NOTIFIER
  $savedSkillsNotifier = $env:LARKSUITE_CLI_NO_SKILLS_NOTIFIER
  [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
  $OutputEncoding = [System.Text.UTF8Encoding]::new($false)
  $env:LARKSUITE_CLI_NO_UPDATE_NOTIFIER = '1'
  $env:LARKSUITE_CLI_NO_SKILLS_NOTIFIER = '1'
  try {
    & lark-cli @Arguments *> $outputPath
    $exitCode = $LASTEXITCODE
  } finally {
    [Console]::OutputEncoding = $previousConsoleOutputEncoding
    $OutputEncoding = $previousOutputEncoding
    if ($null -ne $savedUpdateNotifier) { $env:LARKSUITE_CLI_NO_UPDATE_NOTIFIER = $savedUpdateNotifier }
    else { Remove-Item Env:LARKSUITE_CLI_NO_UPDATE_NOTIFIER -ErrorAction SilentlyContinue }
    if ($null -ne $savedSkillsNotifier) { $env:LARKSUITE_CLI_NO_SKILLS_NOTIFIER = $savedSkillsNotifier }
    else { Remove-Item Env:LARKSUITE_CLI_NO_SKILLS_NOTIFIER -ErrorAction SilentlyContinue }
  }
  $raw = if (Test-Path -LiteralPath $outputPath -PathType Leaf) {
    Get-Content -LiteralPath $outputPath -Raw -Encoding UTF8
  } else { '' }
  $jsonStart = $raw.IndexOf('{')
  if ($exitCode -ne 0 -or $jsonStart -lt 0) {
    throw "lark-cli failed for $OutputName with exit code $exitCode; see $outputPath"
  }
  try {
    $payload = $raw.Substring($jsonStart) | ConvertFrom-Json
  } catch {
    throw "lark-cli returned invalid JSON for ${OutputName}: $($_.Exception.Message)"
  }
  if (-not [bool]$payload.ok) {
    throw "lark-cli returned ok=false for $OutputName; see $outputPath"
  }
  return $payload
}

function Invoke-WhiteboardReadback([string[]]$Arguments, [string]$OutputName) {
  for ($attempt = 1; $attempt -le 5; $attempt++) {
    try { return (Invoke-LarkJson $Arguments $OutputName) } catch {
      $responseFile = Join-Path $CoverDir $OutputName
      $response = if (Test-Path -LiteralPath $responseFile -PathType Leaf) {
        Get-Content -LiteralPath $responseFile -Raw -Encoding UTF8
      } else { '' }
      # Newly created/updated boards can briefly report 2890007. Retry reads only,
      # never replay writes or hide unrelated permission/validation failures.
      if ($attempt -eq 5 -or $response -notmatch '(?<!\d)2890007(?!\d)') { throw }
      Start-Sleep -Seconds 2
    }
  }
}

$script:CheckBatchDepth = 0
$script:CheckQueue = $null

function Start-CheckBatch {
  if ($script:CheckBatchDepth -eq 0) {
    $script:CheckQueue = [System.Collections.Generic.List[object]]::new()
  }
  $script:CheckBatchDepth++
}

function Complete-CheckBatch {
  if ($script:CheckBatchDepth -le 0) { return }
  $script:CheckBatchDepth--
  if ($script:CheckBatchDepth -gt 0) { return }
  $queue = $script:CheckQueue
  $script:CheckQueue = $null
  if ($null -eq $queue -or $queue.Count -eq 0) { return }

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
          $psi.FileName = (Get-Command python -ErrorAction Stop | Select-Object -First 1).Source
          $psi.Environment['PYTHONIOENCODING'] = 'utf-8'
          $psi.Environment['PYTHONDONTWRITEBYTECODE'] = '1'
          [void]$psi.ArgumentList.Add([string]$job.ScriptPath)
        }
        foreach ($a in @($job.Arguments)) { [void]$psi.ArgumentList.Add([string]$a) }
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
        $combined = if ($stderr) {
          if ($stdout -and -not $stdout.EndsWith("`n")) { $stdout + [Environment]::NewLine + $stderr } else { $stdout + $stderr }
        } else { $stdout }
        [System.IO.File]::WriteAllText($job.OutputPath, [string]$combined, $utf8)
        $job.Output = [string]$combined
        $job.Process.Dispose()
        $job.Process = $null
        $active.RemoveAt($idx)
      }
      if ($active.Count -gt 0) { Start-Sleep -Milliseconds 10 }
    }
    foreach ($job in $queue) {
      if ($job.ExitCode -ne 0 -or $job.Output -notmatch $job.SuccessPattern) {
        throw "formal cover validator failed: $($job.Name); exit code $($job.ExitCode); see $($job.OutputPath)"
      }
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

function Invoke-PowerShellCheck {
  param(
    [string]$Name,
    [string]$ScriptPath,
    [string[]]$Arguments,
    [string]$SuccessPattern = 'PASS'
  )

  $outputPath = Join-Path $CoverDir "$Name.log"
  if ($null -ne $script:CheckQueue) {
    [void]$script:CheckQueue.Add([pscustomobject]@{
      Kind = 'pwsh'; Name = $Name; ScriptPath = $ScriptPath; Arguments = @($Arguments);
      SuccessPattern = $SuccessPattern; OutputPath = $outputPath; Process = $null; OutTask = $null; ErrTask = $null; ExitCode = -1; Output = ''
    })
    return
  }
  & $PowerShellPath -NoProfile -ExecutionPolicy Bypass -File $ScriptPath @Arguments *> $outputPath
  $exitCode = $LASTEXITCODE
  $text = if (Test-Path -LiteralPath $outputPath -PathType Leaf) {
    Get-Content -LiteralPath $outputPath -Raw -Encoding UTF8
  } else { '' }
  if ($exitCode -ne 0 -or $text -notmatch $SuccessPattern) {
    throw "formal cover validator failed: $Name; exit code $exitCode; see $outputPath"
  }
}

function Invoke-PythonCheck {
  param(
    [string]$Name,
    [string]$ScriptPath,
    [string[]]$Arguments,
    [string]$SuccessPattern = 'PASS'
  )

  $outputPath = Join-Path $CoverDir "$Name.log"
  if ($null -ne $script:CheckQueue) {
    [void]$script:CheckQueue.Add([pscustomobject]@{
      Kind = 'python'; Name = $Name; ScriptPath = $ScriptPath; Arguments = @($Arguments);
      SuccessPattern = $SuccessPattern; OutputPath = $outputPath; Process = $null; OutTask = $null; ErrTask = $null; ExitCode = -1; Output = ''
    })
    return
  }
  & python $ScriptPath @Arguments *> $outputPath
  $exitCode = $LASTEXITCODE
  $text = if (Test-Path -LiteralPath $outputPath -PathType Leaf) {
    Get-Content -LiteralPath $outputPath -Raw -Encoding UTF8
  } else { '' }
  if ($exitCode -ne 0 -or $text -notmatch $SuccessPattern) {
    throw "formal cover validator failed: $Name; exit code $exitCode; see $outputPath"
  }
}

function Test-FormalBlockUnchanged([System.Xml.XmlElement]$FormalNode, [System.Xml.XmlElement]$PreparedDemoNode) {
  if ($null -eq $FormalNode -or $null -eq $PreparedDemoNode) { return $false }
  $formalClone = $FormalNode.CloneNode($true)
  $demoClone = $PreparedDemoNode.CloneNode($true)
  foreach ($clone in @($formalClone, $demoClone)) {
    foreach ($attr in @('id', 'seq', 'seq-marker')) {
      if ($clone.HasAttribute($attr)) { $clone.RemoveAttribute($attr) }
    }
    foreach ($desc in @($clone.SelectNodes('.//*[@id or @seq or @seq-marker]'))) {
      foreach ($attr in @('id', 'seq', 'seq-marker')) {
        if ($desc.HasAttribute($attr)) { $desc.RemoveAttribute($attr) }
      }
    }
  }
  return ($formalClone.OuterXml -ceq $demoClone.OuterXml)
}

function Convert-DemoOpeningForFormal([System.Xml.XmlElement]$Block, [int]$Index) {
  if ($Index -ne 1 -or $Block.LocalName -ne 'p') {
    return
  }

  $reviewSuffix = '，供审校确认。确认前不会覆盖正式市场分析文档。'
  $textNodes = @($Block.SelectNodes('.//text()') | Where-Object { $_.Value.Contains('供审校确认') })
  if ($textNodes.Count -ne 1 -or -not $textNodes[0].Value.Contains($reviewSuffix)) {
    throw 'Demo opening block does not contain the expected review-only suffix'
  }
  $textNodes[0].Value = $textNodes[0].Value.Replace($reviewSuffix, '。')
  if ($Block.InnerText -match '供审校确认|确认前不会覆盖正式市场分析文档') {
    throw 'Formal opening still contains the review-only disclaimer'
  }
}

function Invoke-DocsUpdate {
  param(
    [string]$Command,
    [string]$BlockId,
    [string]$ContentArgument = '',
    [string]$RevisionId = '-1'
  )

  $script:OperationNumber++
  $name = "update-{0:D3}-{1}.json" -f $script:OperationNumber, $Command
  $arguments = @(
    'docs', '+update', '--as', 'user', '--doc', $script:FormalUrl,
    '--command', $Command, '--revision-id', $RevisionId, '--format', 'json'
  )
  if ($Command -like 'block_*') { $arguments += @('--block-id', $BlockId) }
  if ($Command -in @('block_replace', 'block_insert_after', 'overwrite')) {
    $arguments += @('--content', $ContentArgument)
  }
  $oldLocation = Get-Location
  try {
    Set-Location $AmdaProjectDir
    $payload = Invoke-LarkJson $arguments $name
  } finally {
    Set-Location $oldLocation
  }
  if ([string]$payload.data.result -ne 'success') {
    throw "formal document update was not successful: $Command $BlockId"
  }
}

function Test-CompletedFormalResult([object]$PreviousResult) {
  if ([string]$PreviousResult.formalTitle -ne $ExpectedFormalTitle) {
    throw 'Completed formal cover result has an unexpected formal title'
  }
  if ($null -eq $PreviousResult.formalRevision) {
    throw 'Completed formal cover result does not record a formal revision'
  }
  if (-not (Test-Path -LiteralPath $FormalAfterFile -PathType Leaf)) {
    throw 'Completed formal cover result is missing its formal readback evidence'
  }

  $previousFormalPayload = Read-JsonPath $FormalAfterFile 'previous formal readback'
  Assert-FormalRevisionAdvanced (Read-JsonPath $FormalBeforeFile 'formal before evidence') $previousFormalPayload
  $previousContent = [string]$previousFormalPayload.data.document.content
  if ([string]::IsNullOrWhiteSpace($previousContent)) {
    throw 'Previous formal readback does not contain document content'
  }

  $currentFormalPayload = Invoke-LarkJson @(
    'docs', '+fetch', '--as', 'user', '--doc', $script:FormalUrl,
    '--detail', 'full', '--format', 'json'
  ) 'formal-recheck.json'
  $currentFormalFile = Join-Path $CoverDir 'formal-recheck.json'
  Write-JsonPath $currentFormalFile $currentFormalPayload
  $currentContent = [string]$currentFormalPayload.data.document.content
  if ([string]::IsNullOrWhiteSpace($currentContent)) {
    throw 'Formal recheck does not contain document content'
  }
  if ([int64]$currentFormalPayload.data.document.revision_id -lt [int64]$PreviousResult.formalRevision) {
    throw 'Formal document revision regressed after the completed cover'
  }
  if ([string]$currentFormalPayload.data.document.document_id -ne [string]$previousFormalPayload.data.document.document_id) {
    throw 'Completed formal cover belongs to a different target document'
  }

  Invoke-PowerShellCheck 'formal-document-recheck' $DocumentVerifier @(
    '-Content', $currentFormalFile, '-ExpectedTitle', $ExpectedFormalTitle,
    '-RemoteReadback', '-FormalDocument'
  )
  if ((Get-NormalizedDocumentContent $currentContent) -ne (Get-NormalizedDocumentContent $previousContent)) {
    throw 'Formal document drifted after the completed cover; refusing cached success'
  }
  Assert-FormalWhiteboardsUnchanged $currentFormalPayload
  Invoke-FormalPostChecks $currentFormalFile $DemoBeforeFile
  Write-Output 'AMDA_FORMAL_COVER_OK'
}

function Invoke-FormalPostChecks([string]$ReadbackFile, [string]$DemoFile) {
  $batched = $null -ne (Get-Command Start-CheckBatch -ErrorAction SilentlyContinue)
  if ($batched) { Start-CheckBatch }
  try {
    Invoke-PowerShellCheck 'formal-document-after' $DocumentVerifier @('-Content', $ReadbackFile, '-ExpectedTitle', $ExpectedFormalTitle, '-RemoteReadback', '-FormalDocument')
    Invoke-PowerShellCheck 'formal-table-layout-after' $TableVerifier @('-Content', $ReadbackFile)
    Invoke-PowerShellCheck 'formal-report-contract-after' $ContractVerifier @('-Content', $ReadbackFile, '-ExamplesPath', $ExamplesFile)
    Invoke-PowerShellCheck 'formal-parity-after' $ParityVerifier @('-FormalContent', $ReadbackFile, '-DemoContent', $DemoFile)
    Invoke-PowerShellCheck 'report-data-after' $ReportDataVerifier @('-Data', $ReportDataFile)
    Invoke-PowerShellCheck 'chart-layout-after' $ChartLayoutVerifier @('-InputDir', $OutputDir)
    Invoke-PythonCheck 'numeric-parity-after' $NumericParityVerifier @('--analysis', $AnalysisFile, '--report-data', $ReportDataFile, '--demo', $ReadbackFile, '--charts-dir', $OutputDir)
    Invoke-PythonCheck 'category-disclosure-after' $CategoryDisclosureVerifier @('--analysis', $AnalysisFile, '--document', $ReadbackFile)
    Invoke-PythonCheck 'category-language-after' $CategoryLanguageVerifier @('--document', $ReadbackFile, '--charts-dir', $OutputDir)
  } finally {
    if ($batched) { Complete-CheckBatch }
  }
}

function Invoke-PendingRevalidation {
  $pending = Read-JsonPath $ResultFile 'pending formal cover result'
  if ([string]$pending.status -ne 'awaiting_visual_review' -or [string]$pending.batchId -ne $BatchId -or
      [string]$pending.formalTitle -ne $ExpectedFormalTitle -or
      $pending.demoDeleted -isnot [bool] -or $pending.demoDeleted) {
    throw 'Revalidation requires an unpublished pending result for this batch and formal title'
  }
  $savedDemo = Read-JsonPath $DemoBeforeFile 'approved Demo before evidence'
  $savedFormal = Read-JsonPath $FormalAfterFile 'pending formal readback evidence'
  $originalBefore = Read-JsonPath $FormalBeforeFile 'original formal before evidence'
  Assert-FormalRevisionAdvanced $originalBefore $savedFormal
  if ([int64]$pending.formalRevision -ne [int64]$savedFormal.data.document.revision_id -or
      [int64]$pending.formalBeforeRevision -ne [int64]$originalBefore.data.document.revision_id) {
    throw 'Pending result does not match the saved formal revision evidence'
  }
  $currentDemo = Invoke-LarkJson @('docs', '+fetch', '--as', 'user', '--doc', $demoUrl, '--detail', 'full', '--format', 'json') 'demo-pending-recheck.json'
  $currentFormal = Invoke-LarkJson @('docs', '+fetch', '--as', 'user', '--doc', $script:FormalUrl, '--detail', 'full', '--format', 'json') 'formal-pending-recheck.json'
  foreach ($pair in @(@($savedDemo, $currentDemo), @($savedFormal, $currentFormal))) {
    if ([string]::IsNullOrWhiteSpace([string]$pair[0].data.document.document_id) -or
        [string]$pair[0].data.document.document_id -ne [string]$pair[1].data.document.document_id -or
        [int64]$pair[1].data.document.revision_id -lt [int64]$pair[0].data.document.revision_id -or
        [string]::IsNullOrWhiteSpace([string]$pair[1].data.document.content)) {
      throw 'Pending revalidation target changed or its revision regressed; evidence was not refreshed'
    }
  }
  if ([string]$currentDemo.data.document.document_id -eq [string]$currentFormal.data.document.document_id) {
    throw 'Pending Demo and formal target must remain distinct documents'
  }
  Assert-FormalRevisionAdvanced $originalBefore $currentFormal
  Assert-FormalWhiteboardsUnchanged $currentFormal
  $freshDemoFile = Join-Path $CoverDir 'demo-pending-recheck.json'
  $freshFormalFile = Join-Path $CoverDir 'formal-pending-recheck.json'
  Invoke-PowerShellCheck 'pending-demo-target' $DemoTargetVerifier @('-RegistryFile', $DemoRegistryFile, '-ExpectedTitle', $demoTitle, '-ExpectedBatchId', $BatchId) 'AMDA_DEMO_TARGET_OK'
  Invoke-PowerShellCheck 'pending-demo-document' $DocumentVerifier @('-Content', $freshDemoFile, '-ExpectedTitle', $demoTitle, '-RemoteReadback')
  Invoke-PowerShellCheck 'pending-demo-table-layout' $TableVerifier @('-Content', $freshDemoFile)
  Invoke-PowerShellCheck 'pending-demo-contract' $ContractVerifier @('-Content', $freshDemoFile, '-ExamplesPath', $ExamplesFile)
  Invoke-PowerShellCheck 'pending-report-data' $ReportDataVerifier @('-Data', $ReportDataFile)
  Invoke-PowerShellCheck 'pending-chart-layout' $ChartLayoutVerifier @('-InputDir', $OutputDir)
  Invoke-PythonCheck 'pending-demo-numeric-parity' $NumericParityVerifier @('--analysis', $AnalysisFile, '--report-data', $ReportDataFile, '--demo', $freshDemoFile, '--charts-dir', $OutputDir)
  Invoke-PythonCheck 'pending-demo-category-disclosure' $CategoryDisclosureVerifier @('--analysis', $AnalysisFile, '--document', $freshDemoFile)
  Invoke-PythonCheck 'pending-demo-category-language' $CategoryLanguageVerifier @('--document', $freshDemoFile, '--charts-dir', $OutputDir)
  Invoke-FormalPostChecks $freshFormalFile $freshDemoFile

  # Preserve previous acceptance evidence before refreshing local readbacks.
  # This mode performs cloud reads only and never updates documents or deletes Demo.
  $backupDir = Join-Path $CoverDir ('evidence-before-revalidate-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
  New-Item -ItemType Directory -Path $backupDir | Out-Null
  foreach ($path in @($DemoBeforeFile, $FormalAfterFile, $ResultFile, (Join-Path $CoverDir 'visual-review.json'))) {
    if (Test-Path -LiteralPath $path -PathType Leaf) { Copy-Item -LiteralPath $path -Destination (Join-Path $backupDir (Split-Path $path -Leaf)) }
  }
  Write-JsonPath $DemoBeforeFile $currentDemo
  Write-JsonPath $FormalAfterFile $currentFormal
  $pending.formalRevision = [int64]$currentFormal.data.document.revision_id
  $pending.updatedAt = (Get-Date).ToUniversalTime().ToString('o')
  Write-JsonPath $ResultFile $pending
  Write-Output 'AMDA_FORMAL_PENDING_REVALIDATED'
}

function Complete-DemoDeletion([object]$FormalPayload) {
  $inspect = Invoke-LarkJson @('drive', '+inspect', '--as', 'user', '--url', $demoUrl, '--format', 'json') 'demo-inspect.json'
  $demoToken = [string]$inspect.data.token
  $demoType = [string]$inspect.data.type
  if ([string]::IsNullOrWhiteSpace($demoToken) -or $demoType -ne 'docx') {
    throw 'Registered Demo target is not a deletable docx resource'
  }
  $savedDemo = Read-JsonPath $DemoBeforeFile 'approved Demo before evidence'
  $savedDemoId = [string]$savedDemo.data.document.document_id
  $formalId = [string]$FormalPayload.data.document.document_id
  if ([string]::IsNullOrWhiteSpace($savedDemoId) -or [string]::IsNullOrWhiteSpace($formalId) -or
      $demoToken -ne $savedDemoId -or $demoToken -eq $formalId) {
    throw 'Registered deletion target does not match the approved Demo or points to the formal document'
  }
  $deleted = Invoke-LarkJson @('drive', '+delete', '--as', 'user', '--file-token', $demoToken, '--type', $demoType, '--yes', '--format', 'json') 'demo-delete.json'
  if (-not [bool]$deleted.data.deleted) {
    throw 'Formal validation passed but Demo deletion was not confirmed'
  }
  $result = [ordered]@{
    status = 'completed'
    batchId = $BatchId
    formalTitle = $ExpectedFormalTitle
    formalBeforeRevision = [int64](Read-JsonPath $FormalBeforeFile 'formal before evidence').data.document.revision_id
    formalRevision = [int64]$FormalPayload.data.document.revision_id
    demoTitle = $demoTitle
    demoDeleted = $true
    updatedAt = (Get-Date).ToUniversalTime().ToString('o')
  }
  Write-JsonPath $ResultFile $result
  Write-Output 'AMDA_FORMAL_COVER_OK'
}

try {
  if ($InitializeEmptyFormal -and (-not $DeferDemoDeletion -or $FinalizeAfterVisualReview -or $VerificationOnly -or $RevalidatePending)) {
    throw 'Empty formal initialization requires deferred Demo deletion and cannot finalize or verify a prior result'
  }
  if (@($DeferDemoDeletion, $FinalizeAfterVisualReview, $VerificationOnly, $RevalidatePending | Where-Object { $_ }).Count -gt 1 -or
      ($DryRun -and ($FinalizeAfterVisualReview -or $VerificationOnly -or $RevalidatePending))) {
    throw 'Formal publication modes are mutually exclusive'
  }
  $registry = Read-JsonPath $DemoRegistryFile 'Demo registry'
  if ([string]$registry.batch -ne $BatchId) {
    throw "Demo registry batch does not match: expected $BatchId"
  }
  if ([string]::IsNullOrWhiteSpace([string]$registry.title) -or
      [string]::IsNullOrWhiteSpace([string]$registry.url)) {
    throw 'Demo registry must contain non-empty batch, title, and url'
  }
  $demoTitle = [string]$registry.title
  $demoUrl = [string]$registry.url
  $demoUri = [System.Uri]$demoUrl
  if (-not $demoUri.IsAbsoluteUri -or $demoUri.Scheme -notin @('http', 'https')) {
    throw 'Demo registry url is not an absolute http(s) URL'
  }

  $configPath = $env:AM_MARKET_ANALYTICS_CONFIG
  if ([string]::IsNullOrWhiteSpace($configPath)) {
    $configPath = Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)) 'am-market-analytics\resources.json'
  }
  $resourceConfig = Read-JsonPath $configPath 'AMDA local resource configuration'
  $script:FormalUrl = if ($FormalDocumentUrl) { $FormalDocumentUrl } else { [string]$resourceConfig.formal_document.url }
  if ([string]::IsNullOrWhiteSpace($script:FormalUrl)) {
    throw 'AMDA local resource configuration is missing formal_document.url'
  }
  if ([string]::IsNullOrWhiteSpace($ExpectedFormalTitle)) {
    $ExpectedFormalTitle = [string]$resourceConfig.formal_document.title
    if ([string]::IsNullOrWhiteSpace($ExpectedFormalTitle)) {
      throw 'AMDA local resource configuration is missing formal_document.title'
    }
  }

  if (Test-Path -LiteralPath $ResultFile -PathType Leaf) {
    $previous = Read-JsonPath $ResultFile 'formal cover result'
    if ([string]$previous.status -eq 'completed' -and
        [string]$previous.batchId -eq $BatchId -and
        [bool]$previous.demoDeleted) {
      if ($RevalidatePending) { throw 'Completed publication cannot be revalidated as pending' }
      Test-CompletedFormalResult $previous
      exit 0
    }
  }

  if ($VerificationOnly) {
    throw 'No completed formal publication evidence is available for read-only verification'
  }
  if ($RevalidatePending) {
    Invoke-PendingRevalidation
    exit 0
  }
  if ($FinalizeAfterVisualReview) {
    $pending = Read-JsonPath $ResultFile 'pending formal cover result'
    if ([string]$pending.status -ne 'awaiting_visual_review' -or
        [string]$pending.batchId -ne $BatchId -or [bool]$pending.demoDeleted -or
        [string]$pending.formalTitle -ne $ExpectedFormalTitle) {
      throw 'Formal cover is not awaiting visual review for this batch and target'
    }
    Assert-VisualReviewEvidence (Read-JsonPath (Join-Path $CoverDir 'visual-review.json') 'formal visual review') $pending
    $savedAfter = Read-JsonPath $FormalAfterFile 'formal after evidence'
    $currentAfter = Invoke-LarkJson @('docs', '+fetch', '--as', 'user', '--doc', $script:FormalUrl, '--detail', 'full', '--format', 'json') 'formal-finalize-recheck.json'
    if ([string]$currentAfter.data.document.document_id -ne [string]$savedAfter.data.document.document_id -or
        [int64]$currentAfter.data.document.revision_id -lt [int64]$savedAfter.data.document.revision_id -or
        (Get-NormalizedDocumentContent ([string]$currentAfter.data.document.content)) -ne
        (Get-NormalizedDocumentContent ([string]$savedAfter.data.document.content))) {
      throw 'Formal target or content changed after visual review; Demo retained'
    }
    Assert-FormalWhiteboardsUnchanged $currentAfter
    Invoke-FormalPostChecks (Join-Path $CoverDir 'formal-finalize-recheck.json') $DemoBeforeFile
    Complete-DemoDeletion $currentAfter
    exit 0
  }
  if ($null -ne $previous -and [string]$previous.status -eq 'awaiting_visual_review') {
    throw 'Formal cover already awaits visual review; use the finalize mode without repeating writes'
  }

  $demoTargetArguments = @(
    '-RegistryFile', $DemoRegistryFile,
    '-ExpectedTitle', $demoTitle,
    '-ExpectedBatchId', $BatchId,
    # A transient Feishu readback hiccup right after a heavy API-using worker run must not
    # fail the whole cover before any write happened; retry wider than the default 5 x 2s.
    '-MaxAttempts', '10',
    '-RetryDelaySeconds', '5'
  )
  Invoke-PowerShellCheck 'demo-target' $DemoTargetVerifier $demoTargetArguments 'AMDA_DEMO_TARGET_OK'

  $demoPayload = Invoke-LarkJson @('docs', '+fetch', '--as', 'user', '--doc', $demoUrl, '--detail', 'full', '--format', 'json') 'demo-before-fetch.json'
  $demoDocument = $demoPayload.data.document
  if ($null -eq $demoDocument -or [string]::IsNullOrWhiteSpace([string]$demoDocument.content)) {
    throw 'Demo API readback did not contain document content'
  }
  $DemoBeforeFile = Join-Path $CoverDir 'demo-before-cover.json'
  Write-JsonPath $DemoBeforeFile $demoPayload

  $formalPayload = Invoke-LarkJson @('docs', '+fetch', '--as', 'user', '--doc', $script:FormalUrl, '--detail', 'full', '--format', 'json') 'formal-before-fetch.json'
  $formalDocument = $formalPayload.data.document
  if ($null -eq $formalDocument -or [string]::IsNullOrWhiteSpace([string]$formalDocument.content)) {
    throw 'formal API readback did not contain document content'
  }
  $FormalBeforeFile = Join-Path $CoverDir 'formal-before-cover.json'
  Write-JsonPath $FormalBeforeFile $formalPayload

  Start-CheckBatch
  try {
    Invoke-PowerShellCheck 'demo-document-before' $DocumentVerifier @('-Content', $DemoBeforeFile, '-ExpectedTitle', $demoTitle, '-RemoteReadback')
    Invoke-PowerShellCheck 'demo-table-layout-before' $TableVerifier @('-Content', $DemoBeforeFile)
    Invoke-PowerShellCheck 'demo-report-contract-before' $ContractVerifier @('-Content', $DemoBeforeFile, '-ExamplesPath', $ExamplesFile)
    Invoke-PowerShellCheck 'report-data-before' $ReportDataVerifier @('-Data', $ReportDataFile)
    Invoke-PowerShellCheck 'chart-layout-before' $ChartLayoutVerifier @('-InputDir', $OutputDir)
    Invoke-PythonCheck 'numeric-parity-before' $NumericParityVerifier @('--analysis', $AnalysisFile, '--report-data', $ReportDataFile, '--demo', $DemoBeforeFile, '--charts-dir', $OutputDir)
    Invoke-PythonCheck 'category-disclosure-before' $CategoryDisclosureVerifier @('--analysis', $AnalysisFile, '--document', $DemoBeforeFile)
    Invoke-PythonCheck 'category-language-before' $CategoryLanguageVerifier @('--document', $DemoBeforeFile, '--charts-dir', $OutputDir)
    if ($InitializeEmptyFormal) {
      Assert-EmptyFormalTarget $formalPayload $demoPayload
      # The explicitly approved, fully validated Demo supplies the first structure;
      # an empty destination cannot be a report baseline.
    } else {
      Invoke-PowerShellCheck 'formal-parity-before' $ParityVerifier @('-FormalContent', $FormalBeforeFile, '-DemoContent', $DemoBeforeFile)
    }
  } finally {
    Complete-CheckBatch
  }

  [xml]$formalXml = '<root>' + [string]$formalDocument.content + '</root>'
  [xml]$demoXml = '<root>' + [string]$demoDocument.content + '</root>'
  $formalNodes = @($formalXml.root.ChildNodes | Where-Object { $_.NodeType -eq [System.Xml.XmlNodeType]::Element })
  $demoNodes = @($demoXml.root.ChildNodes | Where-Object { $_.NodeType -eq [System.Xml.XmlNodeType]::Element })
  if (-not $InitializeEmptyFormal -and $formalNodes.Count -ne $demoNodes.Count) {
    throw "Formal and Demo top-level block counts differ: $($formalNodes.Count) vs $($demoNodes.Count)"
  }
  if (-not $InitializeEmptyFormal -and ($formalNodes[0].LocalName -ne 'title' -or $formalNodes[0].InnerText.Trim() -ne $ExpectedFormalTitle)) {
    throw 'Formal title block is not the protected expected title'
  }

  $coverBlocks = Join-Path $CoverDir 'blocks'
  New-Item -ItemType Directory -Force -Path $coverBlocks | Out-Null
  $blockReplacements = @()
  $listReplacements = @()
  $whiteboards = @()
  $skippedUnchangedBlocks = 0
  $fallbackOpeningBlock = $null
  $svgNames = @('01-global.svg', '02-trend.svg', '03-category.svg', '04-countries.svg', '05-regions.svg')
  $whiteboardIndex = 0
  $initialContentFile = Join-Path $coverBlocks 'initial-formal.xml'
  if ($InitializeEmptyFormal) {
    $approvedSvgContents = @()
    foreach ($svg in $svgNames) {
      if (-not (Test-Path -LiteralPath (Join-Path $OutputDir $svg) -PathType Leaf)) { throw 'Approved initialization SVG is missing' }
      $approvedSvgContents += Get-Content -LiteralPath (Join-Path $OutputDir $svg) -Raw -Encoding UTF8
    }
    [System.IO.File]::WriteAllText($initialContentFile, (New-InitialFormalContent $demoPayload $ExpectedFormalTitle $approvedSvgContents), [System.Text.UTF8Encoding]::new($false))
    Start-CheckBatch
    try {
      Invoke-PowerShellCheck 'initial-formal-document-before' $DocumentVerifier @('-Content', $initialContentFile, '-ExpectedTitle', $ExpectedFormalTitle, '-FormalDocument')
      Invoke-PowerShellCheck 'initial-formal-table-before' $TableVerifier @('-Content', $initialContentFile)
      Invoke-PowerShellCheck 'initial-formal-contract-before' $ContractVerifier @('-Content', $initialContentFile, '-ExamplesPath', $ExamplesFile)
      Invoke-PowerShellCheck 'formal-parity-before' $ParityVerifier @('-FormalContent', $initialContentFile, '-DemoContent', $DemoBeforeFile)
      Invoke-PythonCheck 'initial-numeric-parity-before' $NumericParityVerifier @('--analysis', $AnalysisFile, '--report-data', $ReportDataFile, '--demo', $initialContentFile, '--charts-dir', $OutputDir)
      Invoke-PythonCheck 'initial-category-disclosure-before' $CategoryDisclosureVerifier @('--analysis', $AnalysisFile, '--document', $initialContentFile)
      Invoke-PythonCheck 'initial-category-language-before' $CategoryLanguageVerifier @('--document', $initialContentFile, '--charts-dir', $OutputDir)
    } finally {
      Complete-CheckBatch
    }
  }
  for ($index = 1; -not $InitializeEmptyFormal -and $index -lt $formalNodes.Count; $index++) {
    $formalNode = $formalNodes[$index]
    $demoNode = $demoNodes[$index]
    if ($formalNode.LocalName -ne $demoNode.LocalName) {
      throw "Formal and Demo block types differ at index $index"
    }
    if ($formalNode.LocalName -eq 'whiteboard') {
      $whiteboardIndex++
      $formalToken = $formalNode.GetAttribute('token')
      if ([string]::IsNullOrWhiteSpace($formalToken)) {
        throw "Formal whiteboard token is missing at index $index"
      }
      $svgPath = Join-Path $OutputDir $svgNames[$whiteboardIndex - 1]
      if (-not (Test-Path -LiteralPath $svgPath -PathType Leaf)) {
        throw "Approved SVG is missing: $svgPath"
      }
      $whiteboards += [ordered]@{
        index = $index
        boardNumber = $whiteboardIndex
        token = $formalToken
        svg = $svgNames[$whiteboardIndex - 1]
      }
      continue
    }

    $copy = $demoNode.CloneNode($true)
    foreach ($node in @($copy.SelectNodes('//*[@id]'))) {
      $node.RemoveAttribute('id')
    }
    if ($copy.HasAttribute('id')) {
      $copy.RemoveAttribute('id')
    }
    Convert-DemoOpeningForFormal $copy $index

    if (Test-FormalBlockUnchanged $formalNode $copy) {
      $skippedUnchangedBlocks++
      if ($index -eq 1 -and $formalNode.LocalName -notin @('ol', 'ul') -and -not [string]::IsNullOrWhiteSpace($formalNode.GetAttribute('id'))) {
        $fallbackFile = Join-Path $coverBlocks 'block-opening-fallback.xml'
        [System.IO.File]::WriteAllText($fallbackFile, $copy.OuterXml, (New-Object System.Text.UTF8Encoding($false)))
        $fallbackOpeningBlock = [ordered]@{
          index = $index
          blockId = $formalNode.GetAttribute('id')
          file = $fallbackFile.Substring($AmdaProjectDir.Length + 1)
        }
      }
      continue
    }

    $blockFile = Join-Path $coverBlocks ("block-{0:D2}.xml" -f ($blockReplacements.Count + $listReplacements.Count + 1))
    [System.IO.File]::WriteAllText($blockFile, $copy.OuterXml, (New-Object System.Text.UTF8Encoding($false)))
    $relativeBlockFile = $blockFile.Substring($AmdaProjectDir.Length + 1)

    if ($formalNode.LocalName -in @('ol', 'ul') -and [string]::IsNullOrWhiteSpace($formalNode.GetAttribute('id'))) {
      $deleteIds = @($formalNode.ChildNodes | Where-Object { $_.LocalName -eq 'li' } | ForEach-Object { $_.GetAttribute('id') } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
      $anchorId = if ($index -gt 0) { $formalNodes[$index - 1].GetAttribute('id') } else { '' }
      if ($deleteIds.Count -eq 0 -or [string]::IsNullOrWhiteSpace($anchorId)) {
        throw "Formal list cannot be safely replaced at index $index"
      }
      $listReplacements += [ordered]@{
        index = $index
        deleteIds = $deleteIds
        anchorId = $anchorId
        file = $relativeBlockFile
      }
    } else {
      $formalBlockId = $formalNode.GetAttribute('id')
      if ([string]::IsNullOrWhiteSpace($formalBlockId)) {
        throw "Formal block id is missing at index $index"
      }
      $blockReplacements += [ordered]@{
        index = $index
        blockId = $formalBlockId
        file = $relativeBlockFile
      }
    }
  }
  if (-not $InitializeEmptyFormal -and $blockReplacements.Count -eq 0 -and $listReplacements.Count -eq 0 -and $null -ne $fallbackOpeningBlock) {
    $blockReplacements += $fallbackOpeningBlock
  }
  if (-not $InitializeEmptyFormal -and $whiteboards.Count -ne 5) {
    throw "Expected exactly five formal whiteboards, got $($whiteboards.Count)"
  }

  if ($DryRun) {
    Write-Output 'AMDA_FORMAL_COVER_DRY_RUN_OK'
    exit 0
  }

  $script:OperationNumber = 0
  if ($InitializeEmptyFormal) {
    # Only this explicit, guarded first publication may create the whole document.
    # Refuse retries once any content exists; never use overwrite for normal updates.
    $freshFormal = Invoke-LarkJson @('docs', '+fetch', '--as', 'user', '--doc', $script:FormalUrl, '--detail', 'full', '--format', 'json') 'formal-empty-recheck.json'
    Assert-EmptyFormalTarget $freshFormal $demoPayload
    if ([string]$freshFormal.data.document.document_id -ne [string]$formalPayload.data.document.document_id -or
        [string]$freshFormal.data.document.revision_id -ne [string]$formalPayload.data.document.revision_id) {
      throw 'Initial formal target changed after approval checks'
    }
    $relativeInitialFile = $initialContentFile.Substring($AmdaProjectDir.Length + 1)
    Invoke-DocsUpdate 'overwrite' '' ('@' + $relativeInitialFile) ([string]$formalPayload.data.document.revision_id)
    $initialized = Invoke-LarkJson @('docs', '+fetch', '--as', 'user', '--doc', $script:FormalUrl, '--detail', 'full', '--format', 'json') 'formal-initialized.json'
    Assert-FormalRevisionAdvanced $formalPayload $initialized
    [xml]$initializedXml = '<root>' + [string]$initialized.data.document.content + '</root>'
    $newBoards = @($initializedXml.root.SelectNodes('./whiteboard'))
    if ($newBoards.Count -ne 5) { throw 'Initial formal document did not create all five whiteboards' }
    $demoBoardTokens = @($demoXml.root.SelectNodes('./whiteboard') | ForEach-Object { $_.GetAttribute('token') })
    for ($boardIndex = 0; $boardIndex -lt 5; $boardIndex++) {
      $token = $newBoards[$boardIndex].GetAttribute('token')
      if ([string]::IsNullOrWhiteSpace($token) -or $demoBoardTokens -contains $token) {
        throw 'Initial formal whiteboard must be a new resource independent of the Demo'
      }
      $whiteboards += [ordered]@{ index = $boardIndex; boardNumber = ($boardIndex + 1); token = $token; svg = $svgNames[$boardIndex] }
    }
    if (@($whiteboards.token | Sort-Object -Unique).Count -ne 5) { throw 'Initial formal whiteboards are not five distinct resources' }
    Invoke-PowerShellCheck 'initial-formal-parity' $ParityVerifier @('-FormalContent', (Join-Path $CoverDir 'formal-initialized.json'), '-DemoContent', $DemoBeforeFile)
  }
  foreach ($list in $listReplacements) {
    Invoke-DocsUpdate 'block_delete' ($list.deleteIds -join ',')
    Invoke-DocsUpdate 'block_insert_after' $list.anchorId ('@' + $list.file)
  }
  $listIndexes = @($listReplacements | ForEach-Object { [int]$_.index })
  $anchorIndexes = @($listReplacements | ForEach-Object { [int]$_.index - 1 })
  foreach ($block in $blockReplacements) {
    if ($anchorIndexes -contains [int]$block.index) {
      continue
    }
    Invoke-DocsUpdate 'block_replace' $block.blockId ('@' + $block.file)
  }
  foreach ($block in $blockReplacements) {
    if ($anchorIndexes -contains [int]$block.index) {
      Invoke-DocsUpdate 'block_replace' $block.blockId ('@' + $block.file)
    }
  }

  $previewDir = Join-Path $OutputDir "formal-cover-previews-$BatchId"
  New-Item -ItemType Directory -Force -Path $previewDir | Out-Null
  # Five whiteboards have independent tokens; keep update -> preview -> raw strictly ordered
  # per whiteboard while capping concurrency at 3 to stay gentle on Feishu rate limits.
  $boardErrors = @($whiteboards | ForEach-Object -ThrottleLimit 3 -Parallel {
    $ErrorActionPreference = 'Stop'
    $wb = $_
    $boardNum = if ($wb.boardNumber) { [int]$wb.boardNumber } else { [int]$wb.index + 1 }
    $amdaDir = $using:AmdaProjectDir
    $coverDir = $using:CoverDir
    $batchId = $using:BatchId
    $utf8 = [System.Text.UTF8Encoding]::new($false)
    $prevC = [Console]::OutputEncoding
    $prevO = $OutputEncoding
    $savedU = $env:LARKSUITE_CLI_NO_UPDATE_NOTIFIER
    $savedS = $env:LARKSUITE_CLI_NO_SKILLS_NOTIFIER
    $env:LARKSUITE_CLI_NO_UPDATE_NOTIFIER = '1'
    $env:LARKSUITE_CLI_NO_SKILLS_NOTIFIER = '1'
    [Console]::OutputEncoding = $utf8
    $OutputEncoding = $utf8
    Push-Location -LiteralPath $amdaDir
    try {
      function Invoke-BoardLark([string[]]$CmdArgs, [string]$OutName, [int]$MaxAttempts = 5, [bool]$RetryTransient = $false) {
        $outFile = Join-Path $coverDir $OutName
        for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
          & lark-cli @CmdArgs *> $outFile
          $ec = $LASTEXITCODE
          $raw = if (Test-Path -LiteralPath $outFile -PathType Leaf) { [System.IO.File]::ReadAllText($outFile, $utf8) } else { '' }
          $js = $raw.IndexOf('{')
          if ($ec -eq 0 -and $js -ge 0) {
            try {
              $payload = $raw.Substring($js) | ConvertFrom-Json
              if ([bool]$payload.ok) { return $payload }
            } catch {}
          }
          $isRetryable = ($raw -match '(?<!\d)2890007(?!\d)') -or ($RetryTransient -and $raw -match '(?i)429|rate\s*limit|Too Many Requests')
          if ($attempt -eq $MaxAttempts -or -not $isRetryable) {
            throw "lark-cli failed for $OutName with exit code $ec; see $outFile"
          }
          Start-Sleep -Seconds ([Math]::Min(10, 2 * $attempt))
        }
      }

      $sourcePath = 'output\charts\' + $wb.svg
      $previewPath = "output\charts\formal-cover-previews-$batchId\$($boardNum.ToString('D2')).png"
      $updateArgs = @(
        'whiteboard', '+update', '--as', 'user', '--whiteboard-token', $wb.token,
        '--input_format', 'svg', '--source', ('@' + $sourcePath), '--overwrite',
        '--idempotent-token', ("amda-cover-$batchId-" + $boardNum.ToString('D2')), '--format', 'json'
      )
      $null = Invoke-BoardLark $updateArgs ("whiteboard-update-{0:D2}.json" -f $boardNum) 3 $true
      $queryArgs = @(
        'whiteboard', '+query', '--as', 'user', '--whiteboard-token', $wb.token,
        '--output_as', 'image', '--output', $previewPath, '--overwrite', '--format', 'json'
      )
      $null = Invoke-BoardLark $queryArgs ("whiteboard-preview-{0:D2}.json" -f $boardNum) 5 $true
      $null = Invoke-BoardLark @('whiteboard', '+query', '--as', 'user', '--whiteboard-token', $wb.token, '--output_as', 'raw', '--format', 'json') ("whiteboard-raw-{0:D2}.json" -f $boardNum) 5 $true
      $pngPath = Join-Path $amdaDir $previewPath
      $jpgPath = [System.IO.Path]::ChangeExtension($pngPath, '.jpg')
      $actualPreview = if (Test-Path -LiteralPath $pngPath) { $pngPath } elseif (Test-Path -LiteralPath $jpgPath) { $jpgPath } else { '' }
      if ([string]::IsNullOrWhiteSpace($actualPreview) -or (Get-Item -LiteralPath $actualPreview).Length -le 0) {
        throw "Formal whiteboard preview is missing or empty: $boardNum"
      }
      return $null
    } catch {
      return "Whiteboard ${boardNum}: $($_.Exception.Message)"
    } finally {
      Pop-Location
      [Console]::OutputEncoding = $prevC
      $OutputEncoding = $prevO
      if ($null -ne $savedU) { $env:LARKSUITE_CLI_NO_UPDATE_NOTIFIER = $savedU } else { Remove-Item Env:LARKSUITE_CLI_NO_UPDATE_NOTIFIER -ErrorAction SilentlyContinue }
      if ($null -ne $savedS) { $env:LARKSUITE_CLI_NO_SKILLS_NOTIFIER = $savedS } else { Remove-Item Env:LARKSUITE_CLI_NO_SKILLS_NOTIFIER -ErrorAction SilentlyContinue }
    }
  } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
  if ($boardErrors.Count -gt 0) {
    throw ($boardErrors -join '; ')
  }

  $formalAfterPayload = Invoke-LarkJson @('docs', '+fetch', '--as', 'user', '--doc', $script:FormalUrl, '--detail', 'full', '--format', 'json') 'formal-after-fetch.json'
  Write-JsonPath $FormalAfterFile $formalAfterPayload

  Assert-FormalRevisionAdvanced $formalPayload $formalAfterPayload
  Invoke-FormalPostChecks $FormalAfterFile $DemoBeforeFile
  if ($DeferDemoDeletion) {
    Write-JsonPath $ResultFile ([ordered]@{
      status = 'awaiting_visual_review'
      batchId = $BatchId
      formalTitle = $ExpectedFormalTitle
      formalBeforeRevision = [int64]$formalPayload.data.document.revision_id
      formalRevision = [int64]$formalAfterPayload.data.document.revision_id
      demoTitle = $demoTitle
      demoDeleted = $false
      updatedAt = (Get-Date).ToUniversalTime().ToString('o')
    })
    Write-Output 'AMDA_FORMAL_COVER_AWAITING_VISUAL_REVIEW'
    exit 0
  }
  Complete-DemoDeletion $formalAfterPayload
} catch {
  $failure = [ordered]@{
    status = 'failed'
    batchId = $BatchId
    error = $_.Exception.Message
    updatedAt = (Get-Date).ToUniversalTime().ToString('o')
  }
  try { Write-JsonPath $FailureFile $failure } catch {}
  throw
}
