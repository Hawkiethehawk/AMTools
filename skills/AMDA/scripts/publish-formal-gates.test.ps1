$ErrorActionPreference = 'Stop'
$powerShell = 'C:\Users\cy\AppData\Local\Microsoft\WindowsApps\pwsh.exe'
$publisher = Join-Path $PSScriptRoot 'publish-formal-from-demo.ps1'
$parseTokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($publisher, [ref]$parseTokens, [ref]$parseErrors)
if ($parseErrors.Count) { throw 'Publisher has PowerShell syntax errors' }
$script:Assertions = 0

function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
    $script:Assertions++
}

function Assert-Rejected([scriptblock]$Action, [string]$Message) {
    $rejected = $false
    try { & $Action | Out-Null } catch { $rejected = $true }
    Assert-True $rejected $Message
}

function Import-PublisherFunction([string]$Name) {
    $node = $ast.Find({ param($item)
        $item -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $item.Name -eq $Name
    }.GetNewClosure(), $true)
    if ($null -eq $node) { throw "Publisher function missing: $Name" }
    # Import only a declared function, never execute the cloud-writing script body.
    . ([scriptblock]::Create($node.Extent.Text.Replace("function $Name", "function script:$Name")))
}

function New-DocumentPayload($Revision, [string]$DocumentId = 'formal-fixture') {
    return [pscustomobject]@{ data = [pscustomobject]@{ document = [pscustomobject]@{
        revision_id = $Revision; document_id = $DocumentId; content = '<title>fixture</title>'
    } } }
}

Import-PublisherFunction 'Assert-FormalRevisionAdvanced'
$before = New-DocumentPayload '644'
$after = New-DocumentPayload '645'
Assert-FormalRevisionAdvanced $before $after | Out-Null
$script:Assertions++
foreach ($revision in @('644', '643', $null, '', '644.5', 'not-a-number', '9223372036854775808')) {
    $badAfter = New-DocumentPayload $revision
    Assert-Rejected { Assert-FormalRevisionAdvanced $before $badAfter } "Invalid/unadvanced after revision accepted: $revision"
}
foreach ($revision in @($null, '', '643.5', 'not-a-number', '9223372036854775808')) {
    $badBefore = New-DocumentPayload $revision
    Assert-Rejected { Assert-FormalRevisionAdvanced $badBefore $after } "Invalid before revision accepted: $revision"
}
$different = New-DocumentPayload '645' 'another-document'
Assert-Rejected { Assert-FormalRevisionAdvanced $before $different } 'A different formal document was accepted'
$missingId = New-DocumentPayload '645' ''
Assert-Rejected { Assert-FormalRevisionAdvanced $before $missingId } 'Missing formal document identity was accepted'

Import-PublisherFunction 'Assert-EmptyFormalTarget'
Import-PublisherFunction 'Convert-DemoOpeningForFormal'
Import-PublisherFunction 'New-InitialFormalContent'
$emptyFormal = New-DocumentPayload '2'
$emptyFormal.data.document.content = '<title id="blank-title" align="left"/><p id="blank-paragraph"/>'
$approvedInitialDemo = New-DocumentPayload '11' 'demo-fixture'
$approvedInitialDemo.data.document.content = '<title id="demo-title" align="left">Approved Demo</title><p id="demo-opening">本次结果，供审校确认。确认前不会覆盖正式市场分析文档。</p><h1 id="heading">一、概况</h1><ol><li id="list-id" seq="auto" seq-marker="1.">批准内容</li></ol>' + ((1..5 | ForEach-Object {'<whiteboard id="demo-board-{0}" token="demo-resource-{0}" />' -f $_}) -join '')
Assert-EmptyFormalTarget $emptyFormal $approvedInitialDemo
$script:Assertions++
foreach ($case in @('title-text','paragraph-text','resource','nested-format','extra-block','comment','same-document','missing-document','bad-revision','attribute')) {
    $badEmpty = $emptyFormal | ConvertTo-Json -Depth 8 | ConvertFrom-Json
    switch ($case) {
        'title-text' {$badEmpty.data.document.content='<title>existing title</title><p/>'}
        'paragraph-text' {$badEmpty.data.document.content='<title/><p>existing text</p>'}
        'resource' {$badEmpty.data.document.content='<title/><p/><whiteboard token="existing"/>'}
        'nested-format' {$badEmpty.data.document.content='<title/><p><b/></p>'}
        'extra-block' {$badEmpty.data.document.content='<title/><p/><p/>'}
        'comment' {$badEmpty.data.document.content='<title/><!--existing--><p/>'}
        'same-document' {$badEmpty.data.document.document_id='demo-fixture'}
        'missing-document' {$badEmpty.data.document.document_id=''}
        'bad-revision' {$badEmpty.data.document.revision_id='unknown'}
        'attribute' {$badEmpty.data.document.content='<title/><p token="existing"/>'}
    }
    Assert-Rejected {Assert-EmptyFormalTarget $badEmpty $approvedInitialDemo} "Unsafe first-publication target accepted: $case"
}
$initialSvgs = @((1..5 | ForEach-Object {'<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100"><text>{0}</text></svg>' -f $_}))
$initialContent = New-InitialFormalContent $approvedInitialDemo '正式标题 & 结果' $initialSvgs
[xml]$initialXml = '<root>' + $initialContent + '</root>'
Assert-True ($initialXml.root.title.InnerText -eq '正式标题 & 结果') 'Initial formal title did not use explicit private-config title'
Assert-True ($initialXml.root.SelectSingleNode('./p').InnerText -eq '本次结果。') 'Initial formal opening retained Demo review-only wording'
Assert-True (@($initialXml.root.SelectNodes('.//*[@id or @seq-marker]')).Count -eq 0) 'Initial copy retained Demo block IDs or derived list markers'
Assert-True (@($initialXml.root.SelectNodes('./whiteboard[@type="svg"]')).Count -eq 5 -and @($initialXml.root.SelectNodes('.//whiteboard/@token')).Count -eq 0) 'Initial formal copy shared the Demo whiteboard resources'
Assert-True (@($initialXml.root.SelectNodes('./whiteboard/*[local-name()="svg"]')).Count -eq 5) 'Initial formal content did not embed the approved SVGs'
Assert-True ($initialXml.root.SelectSingleNode('./ol/li').InnerText -eq '批准内容' -and $initialXml.root.SelectSingleNode('./h1').InnerText -eq '一、概况') 'Initialization changed approved Demo body content'
$invalidInitialDemo = $approvedInitialDemo | ConvertTo-Json -Depth 8 | ConvertFrom-Json
$invalidInitialDemo.data.document.content = $approvedInitialDemo.data.document.content -replace '<whiteboard id="demo-board-5" token="demo-resource-5" />', ''
Assert-Rejected {New-InitialFormalContent $invalidInitialDemo 'formal title' $initialSvgs} 'Initialization accepted fewer than five approved charts'
$invalidInitialDemo.data.document.content = $approvedInitialDemo.data.document.content -replace '，供审校确认。确认前不会覆盖正式市场分析文档。', ''
Assert-Rejected {New-InitialFormalContent $invalidInitialDemo 'formal title' $initialSvgs} 'Initialization accepted an unrecognized opening rather than verifying the approved transformation'
Assert-Rejected {New-InitialFormalContent $approvedInitialDemo '' $initialSvgs} 'Initialization accepted an empty formal title'
Assert-Rejected {New-InitialFormalContent $approvedInitialDemo 'formal title' @('<svg/>')} 'Initialization accepted an incomplete approved SVG set'

Import-PublisherFunction 'Read-JsonPath'
Import-PublisherFunction 'Assert-VisualReviewEvidence'
Import-PublisherFunction 'Assert-FormalWhiteboardsUnchanged'
Import-PublisherFunction 'Complete-DemoDeletion'
Import-PublisherFunction 'Write-JsonPath'
Import-PublisherFunction 'Invoke-WhiteboardReadback'
function Invoke-LarkJson([string[]]$Arguments, [string]$OutputName) {
    if ($Arguments[0] -eq 'whiteboard' -and $Arguments[1] -eq '+query') {
        $script:WhiteboardQueries++
        if ($script:MockReadFailureCount -gt 0) {
            $script:MockReadFailureCount--
            ('{"code":' + $script:MockReadFailureCode + '}') | Set-Content -LiteralPath (Join-Path $CoverDir $OutputName) -Encoding utf8
            throw 'mock board readback failed'
        }
        if ($null -ne $script:MockRawPayloadOverride) { return $script:MockRawPayloadOverride }
        return [pscustomobject]@{data=[pscustomobject]@{nodes=@($script:MockReadbackNodes)}}
    }
    if ($Arguments[0] -eq 'drive' -and $Arguments[1] -eq '+inspect') { return $script:MockInspect }
    if ($Arguments[0] -eq 'drive' -and $Arguments[1] -eq '+delete') {
        $script:DeleteCalls++
        return [pscustomobject]@{data=[pscustomobject]@{deleted=$script:MockDeleteConfirmed}}
    }
    throw 'Unexpected mock cloud command: isolated test cannot access the network'
}
$fixtureRoot = [IO.Path]::GetFullPath((Join-Path ([IO.Path]::GetTempPath()) ('amda-cover-gates-' + [guid]::NewGuid().ToString('N'))))
$tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
try {
    $BatchId = '20261021-000000-abcd'
    $OutputDir = Join-Path $fixtureRoot 'charts'
    $CoverDir = Join-Path $OutputDir "formal-cover-$BatchId"
    $previewDir = Join-Path $OutputDir "formal-cover-previews-$BatchId"
    New-Item -ItemType Directory -Force -Path $CoverDir, $previewDir | Out-Null
    function Start-Sleep([int]$Seconds) {$script:RetryDelays += $Seconds}
    $script:MockReadFailureCount=2
    $script:MockReadFailureCode=2890007
    $script:WhiteboardQueries=0
    $script:RetryDelays=@()
    Invoke-WhiteboardReadback @('whiteboard','+query') 'readiness-fixture.json' | Out-Null
    Assert-True ($script:WhiteboardQueries -eq 3 -and $script:RetryDelays.Count -eq 2 -and @($script:RetryDelays | Where-Object {$_ -ne 2}).Count -eq 0) 'Board readiness retries did not perform only bounded delayed reads'
    $script:MockReadFailureCount=9
    $script:WhiteboardQueries=0
    Assert-Rejected {Invoke-WhiteboardReadback @('whiteboard','+query') 'readiness-fixture.json'} 'Board readiness retries were unbounded'
    Assert-True ($script:WhiteboardQueries -eq 5) 'Board readiness did not stop at five read attempts'
    $script:MockReadFailureCode=99991663
    $script:MockReadFailureCount=9
    $script:WhiteboardQueries=0
    Assert-Rejected {Invoke-WhiteboardReadback @('whiteboard','+query') 'readiness-fixture.json'} 'Unrelated permission failures were retried as board readiness'
    Assert-True ($script:WhiteboardQueries -eq 1) 'Non-readiness error was retried'
    $script:MockReadFailureCount=0
    Remove-Item Function:Start-Sleep
    $titleParameter = @($ast.ParamBlock.Parameters | Where-Object {$_.Name.VariablePath.UserPath -eq 'ExpectedFormalTitle'})
    Assert-True ($titleParameter.Count -eq 1 -and $titleParameter[0].DefaultValue.SafeGetValue() -eq '') 'Publisher title default overrides private configuration'
    $configRead = $ast.Find({param($item) $item -is [System.Management.Automation.Language.AssignmentStatementAst] -and $item.Left.Extent.Text -eq '$resourceConfig'},$true)
    $formalUrlAssignment = $ast.Find({param($item) $item -is [System.Management.Automation.Language.AssignmentStatementAst] -and $item.Left.Extent.Text -eq '$script:FormalUrl'},$true)
    $formalUrlGuard = $ast.Find({param($item) $item -is [System.Management.Automation.Language.IfStatementAst] -and $item.Clauses[0].Item1.Extent.Text -match '^\[string\]::IsNullOrWhiteSpace\(\$script:FormalUrl\)'},$true)
    $formalTitleResolution = $ast.Find({param($item) $item -is [System.Management.Automation.Language.IfStatementAst] -and $item.Clauses[0].Item1.Extent.Text -match '^\[string\]::IsNullOrWhiteSpace\(\$ExpectedFormalTitle\)'},$true)
    Assert-True ($null -ne $configRead -and $null -ne $formalUrlAssignment -and $null -ne $formalUrlGuard -and $null -ne $formalTitleResolution) 'Publisher private target resolution is missing'
    $resolveTarget = [scriptblock]::Create(($configRead.Extent.Text,$formalUrlAssignment.Extent.Text,$formalUrlGuard.Extent.Text,$formalTitleResolution.Extent.Text) -join [Environment]::NewLine)
    $configPath = Join-Path $fixtureRoot 'private-fixture-resources.json'
    $fixtureNewTitle='AppMagic市场分析（20261021之后）'
    foreach ($case in @('config-title','explicit-priority','missing-title','blank-title','explicit-missing-title')) {
        $ExpectedFormalTitle=''
        $FormalDocumentUrl=''
        $targetConfig=@{formal_document=@{url='https://example.invalid/config-formal';title=$fixtureNewTitle}}
        switch ($case) {
            'explicit-priority' {$ExpectedFormalTitle='显式批准的正式报告';$FormalDocumentUrl='https://example.invalid/explicit-formal'}
            'missing-title' {$targetConfig.formal_document.Remove('title')}
            'blank-title' {$targetConfig.formal_document.title='  '}
            'explicit-missing-title' {$targetConfig.formal_document.Remove('title');$ExpectedFormalTitle='显式批准的正式报告'}
        }
        $targetConfig | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $configPath -Encoding utf8
        if($case -in @('missing-title','blank-title')) {
            Assert-Rejected {. $resolveTarget} "Missing configured title silently fell back to an implicit target: $case"
            continue
        }
        . $resolveTarget
        $expectedTitle=if($case -like 'explicit-*'){'显式批准的正式报告'}else{$fixtureNewTitle}
        $expectedUrl=if($case -eq 'explicit-priority'){'https://example.invalid/explicit-formal'}else{'https://example.invalid/config-formal'}
        Assert-True ($ExpectedFormalTitle -ceq $expectedTitle -and $script:FormalUrl -ceq $expectedUrl) "Private target resolution failed: $case"
    }
    $FormalBeforeFile = Join-Path $CoverDir 'formal-before-cover.json'
    $FormalAfterFile = Join-Path $OutputDir "formal-after-cover-$BatchId.json"
    $before | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $FormalBeforeFile -Encoding utf8
    $after | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $FormalAfterFile -Encoding utf8
    $previewEvidence = foreach ($index in 1..5) {
        $previewPath = Join-Path $previewDir ($index.ToString('D2') + '.png')
        [IO.File]::WriteAllBytes($previewPath, [byte[]](1, 2, 3, $index))
        [pscustomobject]@{index = $index; sha256 = (Get-FileHash -LiteralPath $previewPath -Algorithm SHA256).Hash; visualStatus='passed'; artifactRole='remote_export'}
    }
    $review = [pscustomobject]@{
        status = 'passed'; batchId = $BatchId
        formalReadbackSha256 = (Get-FileHash -LiteralPath $FormalAfterFile -Algorithm SHA256).Hash
        previews = @($previewEvidence)
        visualSource = 'existing_user_opened_Microsoft_Edge_tab'
        rendering = [pscustomobject]@{status='passed'; charts=5; checks=@('chart1','chart2','chart3','chart4','chart5'); exportedPngVisualPass=$true}
        document = [pscustomobject]@{fullText='passed'; categoryDisclosure='passed'; tables=5; headers='center'; titleColumns='center'; verticalAlignment='middle'; bodyAlignment='column wrapping rules verified'}
    }
    $result = [pscustomobject]@{formalRevision = 645}
    Assert-VisualReviewEvidence $review $result
    $script:Assertions++
    foreach ($case in @('not-passed', 'wrong-batch', 'wrong-readback-hash', 'only-four', 'duplicate-index', 'out-of-range', 'wrong-preview-hash')) {
        $invalid = $review | ConvertTo-Json -Depth 8 | ConvertFrom-Json
        switch ($case) {
            'not-passed' { $invalid.status = 'pending' }
            'wrong-batch' { $invalid.batchId = '20261020-000000-abcd' }
            'wrong-readback-hash' { $invalid.formalReadbackSha256 = 'stale' }
            'only-four' { $invalid.previews = @($invalid.previews | Select-Object -First 4) }
            'duplicate-index' { $invalid.previews[4].index = 4 }
            'out-of-range' { $invalid.previews[4].index = 6 }
            'wrong-preview-hash' { $invalid.previews[4].sha256 = 'stale' }
        }
        Assert-Rejected { Assert-VisualReviewEvidence $invalid $result } "Unverified visual evidence accepted: $case"
    }
    foreach ($case in @('wrong-source','rendering-not-passed','wrong-chart-count','only-four-rendering-checks','unreviewed-full-text','unreviewed-disclosure','wrong-table-count','wrong-header-alignment','wrong-title-alignment','wrong-vertical-alignment','missing-body-alignment','preview-unreviewed','placeholder-counted-as-passed','placeholder-exported-pass','placeholder-export-flag-string')) {
        $invalid = $review | ConvertTo-Json -Depth 8 | ConvertFrom-Json
        switch ($case) {
            'wrong-source' { $invalid.visualSource='file-existence-only' }
            'rendering-not-passed' { $invalid.rendering.status='pending' }
            'wrong-chart-count' { $invalid.rendering.charts=4 }
            'only-four-rendering-checks' { $invalid.rendering.checks=@('one','two','three','four') }
            'unreviewed-full-text' { $invalid.document.fullText='pending' }
            'unreviewed-disclosure' { $invalid.document.categoryDisclosure='pending' }
            'wrong-table-count' { $invalid.document.tables=4 }
            'wrong-header-alignment' { $invalid.document.headers='left' }
            'wrong-title-alignment' { $invalid.document.titleColumns='left' }
            'wrong-vertical-alignment' { $invalid.document.verticalAlignment='top' }
            'missing-body-alignment' { $invalid.document.bodyAlignment=' ' }
            'preview-unreviewed' { $invalid.previews[0].visualStatus='pending' }
            'placeholder-counted-as-passed' { $invalid.previews[0].artifactRole='diagnostic_placeholder'; $invalid.rendering.exportedPngVisualPass=$false }
            'placeholder-exported-pass' { $invalid.previews[0].artifactRole='diagnostic_placeholder'; $invalid.previews[0].visualStatus='not_used_for_acceptance' }
            'placeholder-export-flag-string' { $invalid.previews[0].artifactRole='diagnostic_placeholder'; $invalid.previews[0].visualStatus='not_used_for_acceptance'; $invalid.rendering.exportedPngVisualPass='false' }
        }
        Assert-Rejected { Assert-VisualReviewEvidence $invalid $result } "Incomplete or false visual evidence accepted: $case"
    }
    $alternateSource = $review | ConvertTo-Json -Depth 8 | ConvertFrom-Json
    $alternateSource.visualSource='Microsoft_Edge'
    Assert-VisualReviewEvidence $alternateSource $result
    $script:Assertions++
    $placeholder = $review | ConvertTo-Json -Depth 8 | ConvertFrom-Json
    $placeholder.rendering.exportedPngVisualPass=$false
    foreach ($entry in $placeholder.previews) { $entry.artifactRole='diagnostic_placeholder'; $entry.visualStatus='not_used_for_acceptance' }
    Assert-VisualReviewEvidence $placeholder $result
    $script:Assertions++
    $wrongResult = [pscustomobject]@{formalRevision = 644}
    Assert-Rejected { Assert-VisualReviewEvidence $review $wrongResult } 'Visual evidence accepted a different result revision'
    $firstPreview = Join-Path $previewDir '01.png'
    $savedPreview = [IO.File]::ReadAllBytes($firstPreview)
    [IO.File]::WriteAllBytes($firstPreview, [byte[]](9, 9, 9))
    Assert-Rejected { Assert-VisualReviewEvidence $review $result } 'Changed preview accepted using stale visual review'
    [IO.File]::WriteAllBytes($firstPreview, $savedPreview)
    Move-Item -LiteralPath $firstPreview -Destination ([IO.Path]::ChangeExtension($firstPreview, '.jpg'))
    Assert-VisualReviewEvidence $review $result
    $script:Assertions++
    Remove-Item -LiteralPath ([IO.Path]::ChangeExtension($firstPreview, '.jpg'))
    Assert-Rejected { Assert-VisualReviewEvidence $review $result } 'Missing preview accepted using stale visual review'

    $firstNode = [pscustomobject]@{id='node-a'; text='first chart label'; x=10}
    $secondNode = [pscustomobject]@{id='node-b'; text='second chart label'; x=20}
    $baseline = [pscustomobject]@{data=[pscustomobject]@{nodes=@($firstNode,$secondNode)}}
    foreach ($index in 1..5) {
        $baseline | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $CoverDir ('whiteboard-raw-{0:D2}.json' -f $index)) -Encoding utf8
    }
    $formalCharts = New-DocumentPayload '645'
    $formalCharts.data.document.content = ((1..5 | ForEach-Object {'<whiteboard token="fixture-{0}" />' -f $_}) -join '')
    $script:MockReadbackNodes=@($secondNode,$firstNode)
    $script:WhiteboardQueries=0
    Assert-FormalWhiteboardsUnchanged $formalCharts
    Assert-True ($script:WhiteboardQueries -eq 5) 'Whiteboard recheck did not inspect all five formal charts'
    $script:MockReadbackNodes=@($secondNode,[pscustomobject]@{id='node-a';text='changed';x=10})
    Assert-Rejected {Assert-FormalWhiteboardsUnchanged $formalCharts} 'Changed whiteboard content passed full recheck'
    $script:MockReadbackNodes=@()
    Assert-Rejected {Assert-FormalWhiteboardsUnchanged $formalCharts} 'Empty current whiteboard nodes passed recheck'
    $script:MockReadbackNodes=@($firstNode,$secondNode)
    @{data=@{nodes=@()}} | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $CoverDir 'whiteboard-raw-01.json') -Encoding utf8
    Assert-Rejected {Assert-FormalWhiteboardsUnchanged $formalCharts} 'Empty baseline whiteboard nodes passed recheck'
    foreach ($case in @('missing-nodes','null-nodes')) {
        $missingNodes = if ($case -eq 'missing-nodes') { [pscustomobject]@{data=[pscustomobject]@{}} } else { [pscustomobject]@{data=[pscustomobject]@{nodes=$null}} }
        foreach ($index in 1..5) { $missingNodes | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $CoverDir ('whiteboard-raw-{0:D2}.json' -f $index)) -Encoding utf8 }
        $script:MockRawPayloadOverride=$missingNodes
        Assert-Rejected {Assert-FormalWhiteboardsUnchanged $formalCharts} "Absent node evidence passed formal whiteboard recheck: $case"
    }
    foreach ($case in @('current-null','baseline-null','both-empty')) {
        $validNodes=[pscustomobject]@{data=[pscustomobject]@{nodes=@($firstNode,$secondNode)}}
        $nullNodes=[pscustomobject]@{data=[pscustomobject]@{nodes=$null}}
        $emptyNodes=[pscustomobject]@{data=[pscustomobject]@{nodes=@()}}
        $baselinePayload = if ($case -eq 'baseline-null') {$nullNodes} elseif ($case -eq 'both-empty') {$emptyNodes} else {$validNodes}
        foreach ($index in 1..5) { $baselinePayload | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $CoverDir ('whiteboard-raw-{0:D2}.json' -f $index)) -Encoding utf8 }
        $script:MockRawPayloadOverride = if ($case -eq 'current-null') {$nullNodes} elseif ($case -eq 'both-empty') {$emptyNodes} else {$validNodes}
        Assert-Rejected {Assert-FormalWhiteboardsUnchanged $formalCharts} "Unverifiable node evidence passed formal whiteboard recheck: $case"
    }
    $script:MockRawPayloadOverride=$null
    $invalidChartCount=New-DocumentPayload '645'
    $invalidChartCount.data.document.content='<whiteboard token="fixture-one" />'
    Assert-Rejected {Assert-FormalWhiteboardsUnchanged $invalidChartCount} 'Incomplete whiteboard count passed recheck'

    $DemoBeforeFile=Join-Path $CoverDir 'demo-before-cover.json'
    $ResultFile=Join-Path $CoverDir 'result.json'
    $ExpectedFormalTitle='fixture formal'
    $demoTitle='fixture Demo'
    $demoUrl='https://example.invalid/demo'
    $approvedDemo=New-DocumentPayload '4' 'demo-fixture'
    $script:MockDeleteConfirmed=$true
    foreach ($case in @('wrong-demo','formal-target','empty-inspected-id','empty-demo-evidence-id','empty-formal-id','wrong-resource-type')) {
        $approvedDemo=New-DocumentPayload '4' 'demo-fixture'
        $formalTarget=New-DocumentPayload '645' 'formal-fixture'
        $script:MockInspect=[pscustomobject]@{data=[pscustomobject]@{token='demo-fixture';type='docx'}}
        switch ($case) {
            'wrong-demo' {$script:MockInspect.data.token='unapproved-demo'}
            'formal-target' {$script:MockInspect.data.token='formal-fixture'; $approvedDemo.data.document.document_id='formal-fixture'}
            'empty-inspected-id' {$script:MockInspect.data.token=''}
            'empty-demo-evidence-id' {$approvedDemo.data.document.document_id=''}
            'empty-formal-id' {$formalTarget.data.document.document_id=''}
            'wrong-resource-type' {$script:MockInspect.data.type='sheet'}
        }
        $approvedDemo | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $DemoBeforeFile -Encoding utf8
        $script:DeleteCalls=0
        Assert-Rejected {Complete-DemoDeletion $formalTarget} "Unsafe deletion target accepted: $case"
        Assert-True ($script:DeleteCalls -eq 0) "Unsafe deletion reached a delete command: $case"
    }
    $approvedDemo=New-DocumentPayload '4' 'demo-fixture'
    $approvedDemo | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $DemoBeforeFile -Encoding utf8
    $formalTarget=New-DocumentPayload '645' 'formal-fixture'
    $script:MockInspect=[pscustomobject]@{data=[pscustomobject]@{token='demo-fixture';type='docx'}}
    $script:MockDeleteConfirmed=$false
    Assert-Rejected {Complete-DemoDeletion $formalTarget} 'Unconfirmed deletion was reported completed'
    Assert-True (-not (Test-Path -LiteralPath $ResultFile)) 'Failed deletion wrote completed result'
    $script:MockDeleteConfirmed=$true
    $script:DeleteCalls=0
    Complete-DemoDeletion $formalTarget | Out-Null
    $deletedResult=Get-Content -LiteralPath $ResultFile -Raw -Encoding utf8 | ConvertFrom-Json
    Assert-True ($script:DeleteCalls -eq 1 -and $deletedResult.status -eq 'completed' -and $deletedResult.demoDeleted) 'Approved Demo deletion did not produce verified completed result'
} finally {
    if ($fixtureRoot.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase) -and (Split-Path $fixtureRoot -Leaf) -like 'amda-cover-gates-*') {
        Remove-Item -LiteralPath $fixtureRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

$parameterNames = @($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
Assert-True ($parameterNames -contains 'DeferDemoDeletion') 'Publisher lacks deferred Demo deletion parameter'
Assert-True ($parameterNames -contains 'FinalizeAfterVisualReview') 'Publisher lacks finalize-after-review parameter'
$guards = @($ast.FindAll({ param($item)
    $item -is [System.Management.Automation.Language.IfStatementAst] -and
    $item.Clauses[0].Item1.Extent.Text -match '\$DeferDemoDeletion' -and
    $item.Clauses[0].Item1.Extent.Text -match '\$FinalizeAfterVisualReview' -and
    $item.Clauses[0].Item1.Extent.Text -notmatch '\$InitializeEmptyFormal'
}, $true))
Assert-True ($guards.Count -gt 0) 'Deferred and finalize modes have no mutual exclusion guard'
$DeferDemoDeletion = $true
$FinalizeAfterVisualReview = $true
Assert-Rejected { & ([scriptblock]::Create($guards[0].Extent.Text)) } 'Deferred and finalize modes were accepted together'

Import-PublisherFunction 'Get-NormalizedDocumentContent'
$finalizeContentGuard = $ast.Find({ param($item)
    $item -is [System.Management.Automation.Language.IfStatementAst] -and
    $item.Clauses[0].Item1.Extent.Text -match '\$currentAfter\.data\.document\.document_id'
}, $true)
Assert-True ($null -ne $finalizeContentGuard) 'Finalization lacks its formal target/content guard'
$contentGuard = [scriptblock]::Create($finalizeContentGuard.Extent.Text)
$savedAfter = New-DocumentPayload '33'
foreach ($revision in @('33', '38')) {
    $currentAfter = New-DocumentPayload $revision
    & $contentGuard
    $script:Assertions++
}
$currentAfter = New-DocumentPayload '32'
Assert-Rejected { & $contentGuard } 'Finalization accepted a formal revision rollback'
$currentAfter = New-DocumentPayload '38' 'another-document'
Assert-Rejected { & $contentGuard } 'Finalization accepted a different formal target'
$currentAfter = New-DocumentPayload '38'
$currentAfter.data.document.content = '<title>changed report content</title>'
Assert-Rejected { & $contentGuard } 'Finalization accepted changed formal text after revision advanced'

$baselineAssignment = $ast.Find({ param($item)
    $item -is [System.Management.Automation.Language.AssignmentStatementAst] -and
    $item.Left.Extent.Text -eq '$baselineNodes'
}, $true)
$currentAssignment = $ast.Find({ param($item)
    $item -is [System.Management.Automation.Language.AssignmentStatementAst] -and
    $item.Left.Extent.Text -eq '$currentNodes'
}, $true)
$nodeChangeGuard = $ast.Find({ param($item)
    $item -is [System.Management.Automation.Language.IfStatementAst] -and
    $item.Clauses[0].Item1.Extent.Text -match '\$baselineNodes' -and
    $item.Clauses[0].Item1.Extent.Text -match '\$currentNodes'
}, $true)
Assert-True ($null -ne $baselineAssignment -and $null -ne $currentAssignment -and $null -ne $nodeChangeGuard) 'Finalization lacks whiteboard node comparison'
$whiteboardGuard = [scriptblock]::Create(($baselineAssignment.Extent.Text, $currentAssignment.Extent.Text, $nodeChangeGuard.Extent.Text) -join [Environment]::NewLine)
$firstNode = [pscustomobject]@{id='node-a'; text='first chart label'; x=10}
$secondNode = [pscustomobject]@{id='node-b'; text='second chart label'; x=20}
$baseline = [pscustomobject]@{data=[pscustomobject]@{nodes=@($firstNode, $secondNode)}}
$current = [pscustomobject]@{data=[pscustomobject]@{nodes=@($secondNode, $firstNode)}}
$i = 1
& $whiteboardGuard
$script:Assertions++
$changedNode = [pscustomobject]@{id='node-a'; text='changed chart label'; x=10}
$current = [pscustomobject]@{data=[pscustomobject]@{nodes=@($secondNode, $changedNode)}}
Assert-Rejected { & $whiteboardGuard } 'Finalization accepted changed whiteboard node content'
$movedNode = [pscustomobject]@{id='node-a'; text='first chart label'; x=11}
$current = [pscustomobject]@{data=[pscustomobject]@{nodes=@($secondNode, $movedNode)}}
Assert-Rejected { & $whiteboardGuard } 'Finalization accepted changed whiteboard node geometry'
$current = [pscustomobject]@{data=[pscustomobject]@{nodes=@($firstNode)}}
Assert-Rejected { & $whiteboardGuard } 'Finalization accepted a removed whiteboard node'

Import-PublisherFunction 'Invoke-FormalPostChecks'
$script:CheckCalls = [Collections.Generic.List[object]]::new()
$script:FailCheck = ''
function Invoke-PowerShellCheck([string]$Name, [string]$ScriptPath, [string[]]$Arguments) {
    $script:CheckCalls.Add([pscustomobject]@{Name=$Name; Arguments=$Arguments})
    if ($Name -eq $script:FailCheck) { throw 'mock validator rejected document' }
}
function Invoke-PythonCheck([string]$Name, [string]$ScriptPath, [string[]]$Arguments) {
    $script:CheckCalls.Add([pscustomobject]@{Name=$Name; Arguments=$Arguments})
    if ($Name -eq $script:FailCheck) { throw 'mock validator rejected document' }
}
Invoke-FormalPostChecks 'formal-after-fixture.json' 'demo-before-fixture.json'
$numericAfter = @($script:CheckCalls | Where-Object Name -eq 'numeric-parity-after')
Assert-True ($numericAfter.Count -eq 1 -and $numericAfter[0].Arguments[[Array]::IndexOf($numericAfter[0].Arguments, '--demo') + 1] -eq 'formal-after-fixture.json') 'Post-cover numeric validation does not read the formal readback'
$disclosureAfter = @($script:CheckCalls | Where-Object Name -eq 'category-disclosure-after')
Assert-True ($disclosureAfter.Count -eq 1 -and $disclosureAfter[0].Arguments[[Array]::IndexOf($disclosureAfter[0].Arguments, '--document') + 1] -eq 'formal-after-fixture.json') 'Missing disclosure validation on formal readback'
$languageAfter = @($script:CheckCalls | Where-Object Name -eq 'category-language-after')
Assert-True ($languageAfter.Count -eq 1 -and $languageAfter[0].Arguments[[Array]::IndexOf($languageAfter[0].Arguments, '--document') + 1] -eq 'formal-after-fixture.json') 'Formal readback was not checked for Chinese category names'
Assert-True ($script:CheckCalls.Count -eq 9) 'Post-cover validation did not run the complete check set'
$script:FailCheck = 'numeric-parity-after'
Assert-Rejected { Invoke-FormalPostChecks 'bad-formal.json' 'good-demo.json' } 'A formal numeric validator failure was ignored'
$script:FailCheck = 'category-disclosure-after'
Assert-Rejected { Invoke-FormalPostChecks 'bad-formal.json' 'good-demo.json' } 'A formal missing-category disclosure failure was ignored'
$script:FailCheck = 'category-language-after'
Assert-Rejected { Invoke-FormalPostChecks 'bad-formal.json' 'good-demo.json' } 'A formal Chinese category language failure was ignored'
$script:FailCheck = ''

$calls = @($ast.FindAll({ param($item) $item -is [System.Management.Automation.Language.CommandAst] }, $true))
$initialGuard = $ast.Find({param($item)
    $item -is [System.Management.Automation.Language.IfStatementAst] -and
    $item.Clauses[0].Item1.Extent.Text -match '^\$InitializeEmptyFormal -and \(-not \$DeferDemoDeletion'
}, $true)
Assert-True ($null -ne $initialGuard) 'First publication has no deferred-deletion guard'
$initialGuardAction = [scriptblock]::Create($initialGuard.Extent.Text)
$InitializeEmptyFormal=$true
$DeferDemoDeletion=$false
$FinalizeAfterVisualReview=$false
$VerificationOnly=$false
Assert-Rejected {& $initialGuardAction} 'First publication accepted immediate Demo deletion'
$DeferDemoDeletion=$true
& $initialGuardAction
$script:Assertions++
$VerificationOnly=$true
Assert-Rejected {& $initialGuardAction} 'First publication accepted read-only verification mode'
$VerificationOnly=$false
$FinalizeAfterVisualReview=$true
Assert-Rejected {& $initialGuardAction} 'First publication accepted finalization mode'
$FinalizeAfterVisualReview=$false
$overwriteCalls = @($calls | Where-Object {$_.GetCommandName() -eq 'Invoke-DocsUpdate' -and $_.Extent.Text -match "'overwrite'"})
Assert-True ($overwriteCalls.Count -eq 1) 'Only the explicit empty initialization may call document overwrite'
$overwriteParent = $overwriteCalls[0].Parent
while ($null -ne $overwriteParent -and $overwriteParent -isnot [System.Management.Automation.Language.IfStatementAst]) {$overwriteParent=$overwriteParent.Parent}
Assert-True ($null -ne $overwriteParent -and $overwriteParent.Clauses[0].Item1.Extent.Text -eq '$InitializeEmptyFormal') 'Overwrite is not isolated behind the explicit initialization switch'
$emptyRecheckCalls = @($overwriteParent.FindAll({param($item) $item -is [System.Management.Automation.Language.CommandAst] -and $item.GetCommandName() -eq 'Assert-EmptyFormalTarget'},$true))
Assert-True ($emptyRecheckCalls.Count -eq 1 -and $emptyRecheckCalls[0].Extent.StartOffset -lt $overwriteCalls[0].Extent.StartOffset) 'Initialization does not freshly confirm empty target before overwrite'
Assert-True ($overwriteCalls[0].Extent.Text -match '\$formalPayload\.data\.document\.revision_id') 'Initialization does not use the checked target revision for its first write'
foreach ($functionName in @('Test-CompletedFormalResult')) {
    $functionAst=$ast.Find({param($item) $item -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $item.Name -eq $functionName}.GetNewClosure(),$true)
    Assert-True ($null -ne $functionAst -and @($functionAst.FindAll({param($item) $item -is [System.Management.Automation.Language.CommandAst] -and $item.GetCommandName() -eq 'Assert-FormalWhiteboardsUnchanged'},$true)).Count -eq 1) 'Completed result recheck does not verify formal whiteboards'
}
$finalizeAst=$ast.Find({param($item) $item -is [System.Management.Automation.Language.IfStatementAst] -and $item.Clauses[0].Item1.Extent.Text -eq '$FinalizeAfterVisualReview'},$true)
Assert-True ($null -ne $finalizeAst -and @($finalizeAst.FindAll({param($item) $item -is [System.Management.Automation.Language.CommandAst] -and $item.GetCommandName() -eq 'Assert-FormalWhiteboardsUnchanged'},$true)).Count -eq 1) 'Finalization does not verify formal whiteboards'
$disclosureBefore = @($calls | Where-Object { $_.GetCommandName() -eq 'Invoke-PythonCheck' -and $_.Extent.Text -match "'category-disclosure-before'" })
Assert-True ($disclosureBefore.Count -eq 1 -and $disclosureBefore[0].Extent.Text -match "'--document',\s*\`$DemoBeforeFile") 'Missing disclosure validation before formal write'
$postCheckCalls = @($calls | Where-Object { $_.GetCommandName() -eq 'Invoke-FormalPostChecks' -and $_.Extent.Text -match '^Invoke-FormalPostChecks\s+\$FormalAfterFile' })
$revisionCalls = @($calls | Where-Object { $_.GetCommandName() -eq 'Assert-FormalRevisionAdvanced' -and $_.Extent.Text -match '^Assert-FormalRevisionAdvanced\s+\$formalPayload\s+\$formalAfterPayload' })
$finalDeleteCall = @($calls | Where-Object { $_.GetCommandName() -eq 'Complete-DemoDeletion' -and $_.Extent.Text -match '^Complete-DemoDeletion\s+\$formalAfterPayload' })
Assert-True ($finalDeleteCall.Count -eq 1 -and $postCheckCalls.Count -eq 1 -and $postCheckCalls[0].Extent.StartOffset -lt $finalDeleteCall[0].Extent.StartOffset) 'Demo can be deleted before formal post-validation'
Assert-True ($revisionCalls.Count -eq 1 -and $revisionCalls[0].Extent.StartOffset -lt $finalDeleteCall[0].Extent.StartOffset) 'Demo can be deleted before formal revision advancement is checked'

$modeGuard = [scriptblock]::Create($guards[0].Extent.Text)
$InitializeEmptyFormal=$false
$DeferDemoDeletion=$false
$FinalizeAfterVisualReview=$false
$VerificationOnly=$false
$DryRun=$false
$RevalidatePending=$true
& $modeGuard
$script:Assertions++
foreach ($mode in @('DeferDemoDeletion','FinalizeAfterVisualReview','VerificationOnly','DryRun')) {
    Set-Variable -Name $mode -Value $true
    Assert-Rejected {& $modeGuard} "Pending read-only refresh accepted conflicting mode: $mode"
    Set-Variable -Name $mode -Value $false
}
$pendingFunctionAst=$ast.Find({param($item) $item -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $item.Name -eq 'Invoke-PendingRevalidation'},$true)
Assert-True ($null -ne $pendingFunctionAst) 'Publisher lacks the pending evidence refresh function'
$pendingCalls=@($pendingFunctionAst.FindAll({param($item) $item -is [System.Management.Automation.Language.CommandAst]},$true))
Assert-True (@($pendingCalls | Where-Object {$_.GetCommandName() -in @('Invoke-DocsUpdate','Complete-DemoDeletion')}).Count -eq 0) 'Pending refresh can reach cloud writes or Demo deletion'
$pendingCloudCalls=@($pendingCalls | Where-Object {$_.GetCommandName() -eq 'Invoke-LarkJson'})
Assert-True ($pendingCloudCalls.Count -eq 2 -and @($pendingCloudCalls | Where-Object {$_.Extent.Text -notmatch "'docs',\s*'\+fetch'"}).Count -eq 0) 'Pending refresh may issue a non-read cloud command'
Import-PublisherFunction 'Invoke-PendingRevalidation'
$pendingFixtureRoot=[IO.Path]::GetFullPath((Join-Path ([IO.Path]::GetTempPath()) ('amda-pending-gates-' + [guid]::NewGuid().ToString('N'))))
try {
    $BatchId='20261028-000000-abcd'
    $CoverDir=Join-Path $pendingFixtureRoot 'cover'
    New-Item -ItemType Directory -Force -Path $CoverDir | Out-Null
    $DemoBeforeFile=Join-Path $CoverDir 'demo-before.json'
    $FormalBeforeFile=Join-Path $CoverDir 'formal-before.json'
    $FormalAfterFile=Join-Path $CoverDir 'formal-after.json'
    $ResultFile=Join-Path $CoverDir 'result.json'
    $ExpectedFormalTitle='fixture formal title'
    $demoTitle='fixture Demo'
    $demoUrl='https://example.invalid/demo'
    $script:FormalUrl='https://example.invalid/formal'
    $DemoRegistryFile='fixture-registry.json'
    function Initialize-PendingFixture {
        $script:SavedPendingDemo=New-DocumentPayload '11' 'demo-fixture'
        $script:SavedPendingFormal=New-DocumentPayload '4'
        $script:FreshPendingDemo=New-DocumentPayload '12' 'demo-fixture'
        $script:FreshPendingDemo.data.document.content='<title>fixture</title><p align="left">updated layout</p>'
        $script:FreshPendingFormal=New-DocumentPayload '5'
        $script:FreshPendingFormal.data.document.content=$script:FreshPendingDemo.data.document.content
        $script:PendingFixture=[pscustomobject]@{status='awaiting_visual_review';batchId=$BatchId;formalTitle=$ExpectedFormalTitle;formalBeforeRevision=2;formalRevision=4;demoTitle=$demoTitle;demoDeleted=$false;updatedAt='2026-10-28T00:00:00Z'}
        Write-JsonPath $FormalBeforeFile (New-DocumentPayload '2')
        Write-JsonPath $DemoBeforeFile $script:SavedPendingDemo
        Write-JsonPath $FormalAfterFile $script:SavedPendingFormal
        Write-JsonPath $ResultFile $script:PendingFixture
        $script:PendingFetches=0
        $script:PendingBoardChecks=0
        $script:RejectPendingBoard=$false
        $script:FailCheck=''
        $script:CheckCalls.Clear()
    }
    function Invoke-LarkJson([string[]]$Arguments, [string]$OutputName) {
        if ($Arguments[0] -ne 'docs' -or $Arguments[1] -ne '+fetch') {throw 'Pending mode attempted a non-read mock cloud command'}
        $script:PendingFetches++
        $payload=if ($OutputName -eq 'demo-pending-recheck.json') {$script:FreshPendingDemo} elseif ($OutputName -eq 'formal-pending-recheck.json') {$script:FreshPendingFormal} else {throw 'Unexpected pending readback output'}
        Write-JsonPath (Join-Path $CoverDir $OutputName) $payload
        return $payload
    }
    function Assert-FormalWhiteboardsUnchanged([object]$FormalPayload) {
        $script:PendingBoardChecks++
        if ($script:RejectPendingBoard) {throw 'mock formal chart changed'}
    }
    Initialize-PendingFixture
    Invoke-PendingRevalidation | Out-Null
    $refreshedResult=Read-JsonPath $ResultFile 'refreshed result'
    $refreshedDemo=Read-JsonPath $DemoBeforeFile 'refreshed Demo'
    $refreshedFormal=Read-JsonPath $FormalAfterFile 'refreshed formal'
    Assert-True ($script:PendingFetches -eq 2 -and $script:PendingBoardChecks -eq 1) 'Pending refresh did not bind both document identities and unchanged charts'
    Assert-True ($script:CheckCalls.Count -eq 18) 'Pending refresh did not execute all nine Demo checks plus nine formal checks'
    Assert-True ($refreshedResult.status -eq 'awaiting_visual_review' -and $refreshedResult.formalRevision -eq 5 -and $refreshedResult.formalBeforeRevision -eq 2 -and $refreshedResult.demoDeleted -eq $false) 'Pending refresh incorrectly completed publication or changed the original revision'
    Assert-True ($refreshedDemo.data.document.revision_id -eq 12 -and $refreshedFormal.data.document.revision_id -eq 5) 'Pending refresh did not save the validated current readbacks'
    $backups=@(Get-ChildItem -LiteralPath $CoverDir -Directory -Filter 'evidence-before-revalidate-*')
    Assert-True ($backups.Count -eq 1 -and (Read-JsonPath (Join-Path $backups[0].FullName 'result.json') 'backup result').formalRevision -eq 4) 'Pending refresh failed to preserve previous acceptance evidence'
    foreach ($case in @('completed','wrong-batch','wrong-title','deleted-demo','nonbool-deletion','result-revision','demo-identity','formal-identity','demo-rollback','formal-rollback','revision-not-advanced','changed-board','demo-validator','formal-validator')) {
        Initialize-PendingFixture
        switch($case) {
            'completed' {$script:PendingFixture.status='completed'; Write-JsonPath $ResultFile $script:PendingFixture}
            'wrong-batch' {$script:PendingFixture.batchId='20261021-000000-abcd'; Write-JsonPath $ResultFile $script:PendingFixture}
            'wrong-title' {$script:PendingFixture.formalTitle='other title'; Write-JsonPath $ResultFile $script:PendingFixture}
            'deleted-demo' {$script:PendingFixture.demoDeleted=$true; Write-JsonPath $ResultFile $script:PendingFixture}
            'nonbool-deletion' {$script:PendingFixture.demoDeleted='false'; Write-JsonPath $ResultFile $script:PendingFixture}
            'result-revision' {$script:PendingFixture.formalRevision=9; Write-JsonPath $ResultFile $script:PendingFixture}
            'demo-identity' {$script:FreshPendingDemo.data.document.document_id='different-demo'}
            'formal-identity' {$script:FreshPendingFormal.data.document.document_id='different-formal'}
            'demo-rollback' {$script:FreshPendingDemo.data.document.revision_id='10'}
            'formal-rollback' {$script:FreshPendingFormal.data.document.revision_id='3'}
            'revision-not-advanced' {$script:FreshPendingFormal.data.document.revision_id='2'}
            'changed-board' {$script:RejectPendingBoard=$true}
            'demo-validator' {$script:FailCheck='pending-demo-numeric-parity'}
            'formal-validator' {$script:FailCheck='numeric-parity-after'}
        }
        $savedHashes=@($DemoBeforeFile,$FormalAfterFile,$ResultFile | ForEach-Object {(Get-FileHash -LiteralPath $_ -Algorithm SHA256).Hash}) -join '|'
        Assert-Rejected {Invoke-PendingRevalidation} "Pending refresh accepted unsafe evidence: $case"
        $newHashes=@($DemoBeforeFile,$FormalAfterFile,$ResultFile | ForEach-Object {(Get-FileHash -LiteralPath $_ -Algorithm SHA256).Hash}) -join '|'
        Assert-True ($savedHashes -eq $newHashes) "Rejected pending refresh changed approved local evidence: $case"
    }
} finally {
    if ($pendingFixtureRoot.StartsWith([IO.Path]::GetFullPath([IO.Path]::GetTempPath()), [StringComparison]::OrdinalIgnoreCase) -and (Split-Path $pendingFixtureRoot -Leaf) -like 'amda-pending-gates-*') {
        Remove-Item -LiteralPath $pendingFixtureRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Import-PublisherFunction 'Test-FormalBlockUnchanged'
[xml]$unchangedPair = '<root><h1 id="old-1">核心观点速读</h1><h1 id="new-9">核心观点速读</h1><p id="p1">旧正文</p><p id="p2">新正文</p><ol><li id="l1" seq="auto" seq-marker="1.">同项</li></ol><ol><li id="l2" seq="auto" seq-marker="1.">同项</li></ol></root>'
$pairNodes = @($unchangedPair.root.ChildNodes)
Assert-True (Test-FormalBlockUnchanged $pairNodes[0] $pairNodes[1]) 'Identical heading with different ids should be detected as unchanged'
Assert-True (-not (Test-FormalBlockUnchanged $pairNodes[2] $pairNodes[3])) 'Changed paragraph must not be skipped'
Assert-True (Test-FormalBlockUnchanged $pairNodes[4] $pairNodes[5]) 'Identical ordered list with different ids should be detected as unchanged'

Write-Output "AMDA_FORMAL_GATES: PASS ($script:Assertions assertions; isolated functions and guarded command contracts)"
