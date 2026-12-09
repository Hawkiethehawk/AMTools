param(
    [Parameter(Mandatory = $true)]
    [string]$InputDir
)

$ErrorActionPreference = 'Stop'
$culture = [System.Globalization.CultureInfo]::InvariantCulture
$contractPath = Join-Path $PSScriptRoot '..\references\chart-layout-contract.json'
$contract = Get-Content -LiteralPath $contractPath -Raw -Encoding UTF8 | ConvertFrom-Json
$categoryScopePath = Join-Path $PSScriptRoot '..\..\..\packages\contracts\amdc-category-scope.json'
$categoryScope = Get-Content -LiteralPath $categoryScopePath -Raw -Encoding UTF8 | ConvertFrom-Json
. (Join-Path $PSScriptRoot 'report-category-names.ps1')
$CategoryLabels = @($categoryScope.categories | ForEach-Object { Get-ReportCategoryName ([string]$_.label) })
if ($CategoryLabels.Count -ne 7) { throw 'AMDC 品类契约必须包含七个标签' }
$tolerance = 0.001
$expectedFiles = @(
    '01-global.svg',
    '02-trend.svg',
    '03-category.svg',
    '04-countries.svg',
    '05-regions.svg'
)
$errors = [System.Collections.Generic.List[string]]::new()

# SVG trees are read-only during validation. Reference-keyed, per-file caches
# cannot confuse duplicate/missing SVG ids or nodes from different documents.
$childrenCache = [Collections.Generic.Dictionary[object,object]]::new([Collections.Generic.ReferenceEqualityComparer]::Instance)
$positionCache = [Collections.Generic.Dictionary[object,object]]::new([Collections.Generic.ReferenceEqualityComparer]::Instance)
$textCache = [Collections.Generic.Dictionary[object,object]]::new([Collections.Generic.ReferenceEqualityComparer]::Instance)
$labelCache = [Collections.Generic.Dictionary[object,object]]::new([Collections.Generic.ReferenceEqualityComparer]::Instance)
$shapeCache = [Collections.Generic.Dictionary[object,object]]::new([Collections.Generic.ReferenceEqualityComparer]::Instance)

function Add-CheckError {
    param([string]$Message)

    [void]$script:errors.Add($Message)
}

function Get-ElementChildren {
    param([System.Xml.XmlNode]$Node)

    if (-not $childrenCache.ContainsKey($Node)) {
        $childrenCache[$Node] = @(foreach ($child in $Node.ChildNodes) {
            if ($child.NodeType -eq [System.Xml.XmlNodeType]::Element) { $child }
        })
    }
    return $childrenCache[$Node]
}

function Get-Translate {
    param([System.Xml.XmlElement]$Node)

    $value = $Node.GetAttribute('transform')
    if ($value -notmatch '^translate\(\s*([-+0-9.eE]+)[,\s]+([-+0-9.eE]+)\s*\)$') {
        throw "Unsupported transform '$value' on node $($Node.GetAttribute('id'))"
    }

    return @(
        [double]::Parse($Matches[1], $culture),
        [double]::Parse($Matches[2], $culture)
    )
}

function Get-AbsolutePosition {
    param(
        [System.Xml.XmlElement]$Node,
        [System.Xml.XmlElement]$Root
    )

    if ($positionCache.ContainsKey($Node)) {
        $cached = $positionCache[$Node]
        if ([object]::ReferenceEquals($cached.Root, $Root)) { return $cached.Position }
    }
    $x = 0.0
    $y = 0.0
    $current = $Node
    while ($null -ne $current -and $current -ne $Root) {
        if ($current.NodeType -eq 'Element' -and $current.HasAttribute('transform')) {
            $position = Get-Translate $current
            $x += $position[0]
            $y += $position[1]
        }
        $current = $current.ParentNode
    }

    if ($current -ne $Root) {
        throw "Root ancestor not found for node $($Node.GetAttribute('id'))"
    }

    # Cache only the complete result: retain the original leaf-to-root addition
    # order (and transform/ancestor errors), rather than regrouping doubles.
    $position = @($x, $y)
    $positionCache[$Node] = @{ Root = $Root; Position = $position }
    return $position
}

function Get-TextNode {
    param([System.Xml.XmlElement]$Node)

    if (-not $textCache.ContainsKey($Node)) {
        $textCache[$Node] = $Node.SelectSingleNode(".//*[local-name()='text']")
    }
    return $textCache[$Node]
}

function Get-TextLabel {
    param([System.Xml.XmlElement]$Node)

    if (-not $labelCache.ContainsKey($Node)) {
        $labelCache[$Node] = (($Node.InnerText -replace '\s+', ' ').Trim())
    }
    return $labelCache[$Node]
}

function Get-EstimatedTextWidth {
    param([System.Xml.XmlElement]$Node)

    $textNode = Get-TextNode $Node
    if ($null -eq $textNode) {
        throw "Text node not found on node $($Node.GetAttribute('id'))"
    }
    $fontSize = [double]::Parse($textNode.GetAttribute('font-size'), $culture)
    $width = 0.0
    foreach ($character in (Get-TextLabel $Node).ToCharArray()) {
        $codePoint = [int][char]$character
        $width += if ($codePoint -ge 0x2E80 -and $codePoint -le 0x9FFF) {
            $fontSize
        }
        else {
            $fontSize * 0.6
        }
    }
    return $width
}

function Get-NodeHorizontalBounds {
    param(
        [System.Xml.XmlElement]$Node,
        [System.Xml.XmlElement]$Root
    )

    $position = Get-AbsolutePosition $Node $Root
    $rect = (Get-ChildShape $Node 'rect')
    if ($null -ne $rect) {
        $x = if ($rect.HasAttribute('x')) { [double]::Parse($rect.GetAttribute('x'), $culture) } else { 0.0 }
        $width = [double]::Parse($rect.GetAttribute('width'), $culture)
        return [pscustomobject]@{
            Left = $position[0] + $x
            Right = $position[0] + $x + $width
        }
    }

    $ellipse = $Node.SelectSingleNode('./*[local-name()="ellipse" or local-name()="circle"]')
    if ($null -ne $ellipse) {
        $center = [double]::Parse($ellipse.GetAttribute('cx'), $culture)
        $radius = if ($ellipse.LocalName -eq 'circle') {
            [double]::Parse($ellipse.GetAttribute('r'), $culture)
        }
        else {
            [double]::Parse($ellipse.GetAttribute('rx'), $culture)
        }
        return [pscustomobject]@{
            Left = $position[0] + $center - $radius
            Right = $position[0] + $center + $radius
        }
    }

    $path = (Get-ChildShape $Node 'path')
    if ($null -ne $path -and $path.GetAttribute('d') -match 'M\s*0\s*0\s*L\s*([-+0-9.eE]+)\s*0') {
        $endX = [double]::Parse($Matches[1], $culture)
        return [pscustomobject]@{
            Left = $position[0] + [math]::Min(0, $endX)
            Right = $position[0] + [math]::Max(0, $endX)
        }
    }

    $text = Get-TextNode $Node
    if ($null -ne $text) {
        $textX = if ($text.HasAttribute('x')) { [double]::Parse($text.GetAttribute('x'), $culture) } else { 0.0 }
        $width = Get-EstimatedTextWidth $Node
        $anchor = $text.GetAttribute('text-anchor')
        if ($anchor -eq 'middle') {
            return [pscustomobject]@{
                Left = $position[0] + $textX - ($width / 2)
                Right = $position[0] + $textX + ($width / 2)
            }
        }
        if ($anchor -eq 'end') {
            return [pscustomobject]@{
                Left = $position[0] + $textX - $width
                Right = $position[0] + $textX
            }
        }
        return [pscustomobject]@{
            Left = $position[0] + $textX
            Right = $position[0] + $textX + $width
        }
    }

    throw "Cannot estimate horizontal bounds for $($Node.GetAttribute('id'))"
}

function New-LegendItem {
    param(
        [System.Xml.XmlElement[]]$Nodes,
        [System.Xml.XmlElement]$Root
    )

    $left = [double]::PositiveInfinity
    $right = [double]::NegativeInfinity
    $count = 0
    foreach ($node in @($Nodes)) {
        $bounds = Get-NodeHorizontalBounds $node $Root
        $left = [math]::Min($left, $bounds.Left)
        $right = [math]::Max($right, $bounds.Right)
        $count++
    }
    if ($count -eq 0) {
        throw 'Legend item must contain at least one element'
    }
    return [pscustomobject]@{ Left = $left; Right = $right }
}

function Assert-LegendLayout {
    param(
        [object[]]$Items,
        [double]$ExpectedCenter,
        [string]$Label
    )

    if (@($Items).Count -eq 0) {
        Add-CheckError "$Label has no legend items"
        return
    }
    $orderedItems = @($Items | Sort-Object Left)
    $left = [double]::PositiveInfinity
    $right = [double]::NegativeInfinity
    foreach ($item in $orderedItems) {
        $left = [math]::Min($left, $item.Left)
        $right = [math]::Max($right, $item.Right)
    }
    Assert-Approx (($left + $right) / 2) $ExpectedCenter "$Label overall center"

    $minimumGap = [double]$contract.spacing.minimumElementGap
    for ($index = 0; $index -lt ($orderedItems.Count - 1); $index++) {
        $current = $orderedItems[$index]
        $next = $orderedItems[$index + 1]
        $actualGap = $next.Left - $current.Right
        if ($actualGap + $tolerance -lt $minimumGap) {
            Add-CheckError (
                "$Label gap {0} is {1:0.####}, below minimum {2:0.####}" -f
                    ($index + 1), $actualGap, $minimumGap
            )
        }
    }
}

# First direct child by local name, in document order, exactly as ./ * XPath
# (without the space). Missing shapes are cached as well.
function Get-ChildShape {
    param([System.Xml.XmlElement]$Node, [string]$LocalName)

    if (-not $shapeCache.ContainsKey($Node)) {
        $shapes = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
        foreach ($child in $Node.ChildNodes) {
            if ($child.NodeType -eq [System.Xml.XmlNodeType]::Element -and -not $shapes.ContainsKey($child.LocalName)) {
                $shapes[$child.LocalName] = $child
            }
        }
        $shapeCache[$Node] = $shapes
    }
    $shape = $null
    if ($shapeCache[$Node].TryGetValue($LocalName, [ref]$shape)) { return $shape }
}

function Get-PathNode {
    param([System.Xml.XmlElement]$Node)

    return (Get-ChildShape $Node 'path')
}

function Assert-Approx {
    param(
        [double]$Actual,
        [double]$Expected,
        [string]$Label
    )

    if ([math]::Abs($Actual - $Expected) -gt $tolerance) {
        Add-CheckError ("{0}: expected {1:0.####}, got {2:0.####}" -f $Label, $Expected, $Actual)
    }
}

function Get-TextBaseline {
    param([System.Xml.XmlElement]$Node)

    $text = Get-TextNode $Node
    $span = $text.SelectSingleNode(".//*[local-name()='tspan'][@y]")
    if ($null -eq $span) {
        throw "Text baseline not found on node $($Node.GetAttribute('id'))"
    }

    return [double]::Parse($span.GetAttribute('y'), $culture)
}

function Assert-Header {
    param(
        [System.Xml.XmlElement]$Main,
        [System.Xml.XmlElement]$Root,
        [string]$FileName
    )

    $children = Get-ElementChildren $Main
    if ($children.Count -lt 3) {
        Add-CheckError "${FileName}: header nodes are missing"
        return
    }

    $title = $children[0]
    $subtitle = $children[1]
    $rule = $children[2]
    $titlePosition = Get-AbsolutePosition $title $Root
    $subtitlePosition = Get-AbsolutePosition $subtitle $Root
    $rulePosition = Get-AbsolutePosition $rule $Root
    $titleText = Get-TextNode $title
    $subtitleText = Get-TextNode $subtitle
    $rulePath = Get-PathNode $rule

    Assert-Approx $titlePosition[0] 50 "$FileName title left edge"
    Assert-Approx $subtitlePosition[0] 50 "$FileName subtitle left edge"
    Assert-Approx $rulePosition[0] 50 "$FileName top divider left edge"
    Assert-Approx ($titlePosition[1] + (Get-TextBaseline $title)) 82.589 "$FileName title lower anchor"
    Assert-Approx $subtitlePosition[1] 148.589 "$FileName subtitle center"
    Assert-Approx $rulePosition[1] 214.589 "$FileName top divider Y"
    Assert-Approx ($subtitlePosition[1] - ($titlePosition[1] + (Get-TextBaseline $title))) 66 "$FileName title-to-subtitle gap"
    Assert-Approx ($rulePosition[1] - $subtitlePosition[1]) 66 "$FileName subtitle-to-divider gap"

    if ($titleText.GetAttribute('font-size') -ne '56') {
        Add-CheckError "$FileName title font size is not 56"
    }
    if ($subtitleText.GetAttribute('font-size') -ne '24') {
        Add-CheckError "$FileName subtitle font size is not 24"
    }
    if ($subtitleText.GetAttribute('dominant-baseline') -ne 'middle') {
        Add-CheckError "$FileName subtitle is not vertically centered"
    }
    if ($null -eq $rulePath) {
        Add-CheckError "$FileName top divider path is missing"
    }
}

function Get-ShapeCenterY {
    param(
        [System.Xml.XmlElement]$Shape,
        [System.Xml.XmlElement]$Root
    )

    $position = Get-AbsolutePosition $Shape $Root
    if ($Shape.LocalName -in @('circle', 'ellipse')) {
        $center = [double]$Shape.GetAttribute('cy')
    }
    else {
        $y = if ($Shape.HasAttribute('y')) { [double]$Shape.GetAttribute('y') } else { 0 }
        $height = [double]$Shape.GetAttribute('height')
        $center = $y + ($height / 2)
    }

    return $position[1] + $center
}

function Assert-TopContentAnchor {
    param(
        [System.Xml.XmlElement]$Main,
        [System.Xml.XmlElement]$Root,
        [string]$FileName
    )

    $children = Get-ElementChildren $Main
    $rulePosition = Get-AbsolutePosition $children[2] $Root
    $anchorY = $null

    switch ($FileName) {
        '01-global.svg' {
            $legend = $children.Where({ (Get-TextLabel $_) -eq 'UST1T2T3其他' }) | Select-Object -First 1
            if ($null -ne $legend) {
                $shape = $legend.SelectSingleNode(".//*[local-name()='rect'][@width <= 20]")
                if ($null -ne $shape) { $anchorY = Get-ShapeCenterY $shape $Root }
            }
        }
        '03-category.svg' {
            $legend = $children.Where({ (Get-TextLabel $_) -eq '下载T2+T3收入US+T1' }) | Select-Object -First 1
            if ($null -ne $legend) {
                $shape = $legend.SelectSingleNode(".//*[local-name()='rect'][@width <= 20]")
                if ($null -ne $shape) { $anchorY = Get-ShapeCenterY $shape $Root }
            }
        }
        '02-trend.svg' {
            $anchor = $children.Where({
                $path = Get-PathNode $_
                $null -ne $path -and $path.GetAttribute('d') -eq 'M 0 0 L 28.08 0'
            }) | Select-Object -First 1
            if ($null -ne $anchor) { $anchorY = (Get-AbsolutePosition $anchor $Root)[1] }
        }
        '04-countries.svg' {
            $anchor = $children.Where({
                $shape = (Get-ChildShape $_ 'rect')
                $null -ne $shape -and [double]$shape.GetAttribute('width') -eq 17.6 -and [double]$shape.GetAttribute('height') -eq 17.6
            }) | Select-Object -First 1
            if ($null -ne $anchor) {
                $shape = (Get-ChildShape $anchor 'rect')
                $anchorY = Get-ShapeCenterY $shape $Root
            }
        }
        '05-regions.svg' {
            $anchor = $children.Where({
                $shape = $_.SelectSingleNode("./*[local-name()='ellipse' or local-name()='circle']")
                $null -ne $shape -and $shape.GetAttribute('fill') -eq '#2f67e8'
            }) | Select-Object -First 1
            if ($null -ne $anchor) {
                $shape = $anchor.SelectSingleNode("./*[local-name()='ellipse' or local-name()='circle']")
                $anchorY = Get-ShapeCenterY $shape $Root
            }
        }
    }

    if ($null -eq $anchorY) {
        Add-CheckError "$FileName first content anchor is missing"
    }
    else {
        Assert-Approx $anchorY ($rulePosition[1] + 49) "$FileName divider-to-content gap"
    }
}

function Assert-CategoryCountryRows {
    param(
        [System.Xml.XmlElement]$Main,
        [System.Xml.XmlElement]$Root
    )

    $children = Get-ElementChildren $Main
    $expectedNames = $CategoryLabels
    $nameNodes = @($children.Where({ (Get-TextLabel $_) -in $expectedNames }))
    if ($nameNodes.Count -ne 7) {
        Add-CheckError "04-countries.svg must contain seven category labels, got $($nameNodes.Count)"
    }
    foreach ($name in $expectedNames) {
        if (@($nameNodes.Where({ (Get-TextLabel $_) -eq $name })).Count -ne 1) {
            Add-CheckError "04-countries.svg category label is missing or duplicated: $name"
        }
    }

    $legendLabels = @($children.Where({ (Get-TextLabel $_) -match '^[A-Z]{2}$' }) | ForEach-Object { Get-TextLabel $_ } | Sort-Object -Unique)
    if ($legendLabels.Count -lt 5) {
        Add-CheckError '04-countries.svg must contain at least five country-code legend labels'
    }
    $legendMarkers = @($children.Where({
        $rect = (Get-ChildShape $_ 'rect')
        $null -ne $rect -and [double]$rect.GetAttribute('width') -eq 17.6 -and [double]$rect.GetAttribute('height') -eq 17.6
    }))
    if ($legendMarkers.Count -ne $legendLabels.Count) {
        Add-CheckError "04-countries.svg legend marker count must match labels, got $($legendMarkers.Count) markers and $($legendLabels.Count) labels"
    }
    $legendItems = @($legendMarkers | Sort-Object { [double](Get-ChildShape $_ 'rect').GetAttribute('x') })
    $previousRight = $null
    $legendLeft = $null
    $legendRight = $null
    foreach ($item in $legendItems) {
        $rect = (Get-ChildShape $item 'rect')
        $label = $item.SelectSingleNode('./*[local-name()="text"]')
        $tspan = if ($null -ne $label) { $label.SelectSingleNode('./*[local-name()="tspan"]') } else { $null }
        if ($null -eq $tspan -or (Get-TextLabel $item) -notmatch '^[A-Z]{2}$') {
            Add-CheckError '04-countries.svg legend item must contain one positioned country label'
            continue
        }
        $left = [double]$rect.GetAttribute('x')
        $textX = [double]$tspan.GetAttribute('x')
        $fontSize = [double]$label.GetAttribute('font-size')
        $right = $textX + ($fontSize * (Get-TextLabel $item).Length)
        if ($textX -lt ($left + [double]$rect.GetAttribute('width'))) {
            Add-CheckError '04-countries.svg legend label overlaps its marker'
        }
        if ($null -ne $previousRight -and ($left - $previousRight) -lt ([double]$contract.spacing.minimumElementGap - $tolerance)) {
            Add-CheckError '04-countries.svg legend items are too close together'
        }
        if ($null -eq $legendLeft) { $legendLeft = $left }
        $legendRight = $right
        $previousRight = $right
    }
    if ($null -ne $legendLeft -and $null -ne $legendRight) {
        if ($legendLeft -lt -$tolerance -or $legendRight -gt ([double]$contract.categoryCountries.noteDividerWidth + $tolerance)) {
            Add-CheckError '04-countries.svg legend extends beyond the chart content width'
        }
        Assert-Approx (($legendLeft + $legendRight) / 2) ([double]$contract.categoryCountries.legendCenterX) '04-countries.svg legend center'
    }

    $bars = @($children.Where({
        $_.LocalName -eq 'rect' -and
        [double]$_.GetAttribute('height') -eq 44 -and
        [double]$_.GetAttribute('width') -gt 0
    }))
    if ($bars.Count -lt 35 -or $bars.Count -gt 42) {
        Add-CheckError "04-countries.svg must contain five country bars plus an optional other segment per row, got $($bars.Count)"
        return
    }
    $rowYs = @($bars | ForEach-Object { [math]::Round([double]$_.GetAttribute('y'), 3) } | Sort-Object -Unique)
    if ($rowYs.Count -ne 7) {
        Add-CheckError "04-countries.svg must contain seven bar rows, got $($rowYs.Count)"
    }
    foreach ($rowY in $rowYs) {
        $rowBars = @($bars.Where({ [math]::Abs([double]$_.GetAttribute('y') - $rowY) -le $tolerance }) | Sort-Object { [double]$_.GetAttribute('x') })
        if ($rowBars.Count -lt 5 -or $rowBars.Count -gt 6) {
            Add-CheckError "04-countries.svg row at y=$rowY must contain five country bars plus at most one other segment, got $($rowBars.Count)"
            continue
        }
        $left = [double]$rowBars[0].GetAttribute('x')
        $right = [double]$rowBars[-1].GetAttribute('x') + [double]$rowBars[-1].GetAttribute('width')
        Assert-Approx $left 230 '04-countries first bar left edge'
        if ([math]::Abs($right - 1430) -gt 0.2) {
            Add-CheckError "04-countries last bar right edge must be within 0.2 of 1430, got $right"
        }
        if ($rowBars.Count -eq 6) {
            $otherBars = @($rowBars.Where({ $_.GetAttribute('fill') -eq '#e4e7ec' }))
            if ($otherBars.Count -ne 1) {
                Add-CheckError "04-countries row at y=$rowY must have one #e4e7ec other segment"
            }
        }
    }

    $noteDivider = $children.Where({ $_.GetAttribute('id') -eq 'note-divider' }) | Select-Object -First 1
    if ($null -eq $noteDivider) {
        Add-CheckError '04-countries.svg note divider is missing'
    }
    else {
        $path = Get-PathNode $noteDivider
        if ($null -eq $path -or $path.GetAttribute('d') -ne 'M 0 0 L 1491 0') {
            Add-CheckError '04-countries.svg note divider width is not 1491'
        }
    }
    $notes = @($children.Where({ (Get-TextLabel $_) -match '^每个品类展示下载侧T2/T3范围内Top5重点国家' }))
    if ($notes.Count -ne 1) {
        Add-CheckError '04-countries.svg note is missing'
    }
    elseif ($null -ne $noteDivider) {
        $notePosition = Get-AbsolutePosition $notes[0] $Root
        $dividerPosition = Get-AbsolutePosition $noteDivider $Root
        $noteText = if ($notes[0].LocalName -eq 'text') { $notes[0] } else { Get-TextNode $notes[0] }
        $noteSpan = $noteText.SelectSingleNode(".//*[local-name()='tspan'][@y]")
        $baselineY = $notePosition[1] + $(if ($null -ne $noteSpan) { [double]$noteSpan.GetAttribute('y') } else { [double]$noteText.GetAttribute('y') })
        $noteFontSize = [double]$noteText.GetAttribute('font-size')
        if (($baselineY - $noteFontSize - $dividerPosition[1]) -lt 36) {
            Add-CheckError '04-countries.svg note must reserve 36px beyond its full glyph height for whiteboard baseline normalization'
        }
    }
}

function Assert-TextRules {
    param(
        [System.Xml.XmlElement]$Main,
        [string]$FileName
    )

    $texts = $Main.SelectNodes(".//*[local-name()='text']")
    $textContent = [Text.StringBuilder]::new()
    foreach ($text in $texts) {
        [void]$textContent.Append($text.InnerText)
        $size = [double]$text.GetAttribute('font-size')
        if ($size -lt 24) {
            Add-CheckError "$FileName has visible text below 24px"
        }
        if ($size -eq 24 -and $text.GetAttribute('fill') -eq '#ffffff' -and $text.GetAttribute('font-weight') -eq 'bold') {
            Add-CheckError "$FileName has bold white bar data"
        }
    }

    if ((@($Main.SelectNodes(".//*[local-name()='text']") | ForEach-Object { $_.InnerText }) -join '') -match '100%堆叠') {
        Add-CheckError "$FileName still contains forbidden 100% stacked label"
    }
}

function Assert-GlobalChart {
    param(
        [System.Xml.XmlElement]$Main,
        [System.Xml.XmlElement]$Root
    )

    $children = Get-ElementChildren $Main
    $legend = $children.Where({ (Get-TextLabel $_) -eq 'UST1T2T3其他' }) | Select-Object -First 1
    if ($null -eq $legend) {
        Add-CheckError '01-global.svg legend is missing'
    }
    else {
        $legendLabels = @(
            $legend.SelectNodes('.//*[local-name()="text"]') |
                ForEach-Object { $_.InnerText.Trim() }
        )
        $expectedLabels = @('US', 'T1', 'T2', 'T3', '其他')
        if ($legendLabels.Count -ne 5 -or (@($expectedLabels.Where({ $legendLabels -notcontains $_ })).Count -gt 0)) {
            Add-CheckError '01-global.svg legend must contain US, T1, T2, T3 and 其他'
        }
        $markers = @($legend.SelectNodes('.//*[local-name()="rect"][@width="17.6"]'))
        if ($markers.Count -ne 5) {
            Add-CheckError '01-global.svg legend markers are incomplete'
        }
        $legendChildren = Get-ElementChildren $legend
        if ($legendChildren.Count -ne 10) {
            Add-CheckError '01-global.svg legend marker-text pairs are incomplete'
        }
        else {
            $legendItems = @()
            for ($index = 0; $index -lt 5; $index++) {
                $legendItems += New-LegendItem @(
                    $legendChildren[$index * 2],
                    $legendChildren[($index * 2) + 1]
                ) $Root
            }
            $mainPosition = Get-AbsolutePosition $Main $Root
            Assert-LegendLayout $legendItems ($mainPosition[0] + [double]$contract.global.legendCenterX) '01-global.svg legend'
        }
    }

    $fills = @('#5b5ce2', '#20a7a0', '#63bce3', '#3867b9', '#cbd5e1')
    $segments = @($children.Where({
        $rect = Get-PathNode $_
        $rect = (Get-ChildShape $_ 'rect')
        $null -ne $rect -and $rect.GetAttribute('width') -eq '220' -and $fills -contains $rect.GetAttribute('fill')
    }))
    if ($segments.Count -ne 10) {
        Add-CheckError '01-global.svg main segment count is not ten'
        return
    }

    foreach ($side in @(
        @{ Name = 'download'; X = 352; MinX = 0; MaxX = 800 },
        @{ Name = 'income'; X = 968; MinX = 800; MaxX = 2000 }
    )) {
        $sideSegments = @($segments.Where({ (Get-AbsolutePosition $_ $Root)[0] -eq ((Get-AbsolutePosition $Main $Root)[0] + $side.X) }))
        if ($sideSegments.Count -ne 5) {
            Add-CheckError "01-global.svg $($side.Name) segment count is not five"
            continue
        }
        $outsideLabels = @()
        foreach ($code in @('US', 'T1', 'T2', 'T3')) {
            $label = $children.Where({
                $text = Get-TextLabel $_
                $position = Get-AbsolutePosition $_ $Root
                $text -match "^$code\s" -and $position[0] -ge ((Get-AbsolutePosition $Main $Root)[0] + $side.MinX) -and $position[0] -lt ((Get-AbsolutePosition $Main $Root)[0] + $side.MaxX)
            }) | Select-Object -First 1
            if ($null -eq $label) {
                Add-CheckError "01-global.svg $($side.Name) label $code is missing"
                continue
            }
            $labelPosition = Get-AbsolutePosition $label $Root
            $segment = $sideSegments.Where({
                $rect = (Get-ChildShape $_ 'rect')
                $color = switch ($code) {
                    'US' { '#5b5ce2' }
                    'T1' { '#20a7a0' }
                    'T2' { '#63bce3' }
                    'T3' { '#3867b9' }
                }
                $rect.GetAttribute('fill') -eq $color
            }) | Select-Object -First 1
            $segmentPosition = Get-AbsolutePosition $segment $Root
            $rect = (Get-ChildShape $segment 'rect')
            $fontSize = [double](Get-TextNode $label).GetAttribute('font-size')
            $segmentCenterY = $segmentPosition[1] + ([double]$rect.GetAttribute('height') / 2)
            $needsOutside = [double]$rect.GetAttribute('height') -lt ($fontSize + 12) -or (Get-EstimatedTextWidth $label) + 24 -gt [double]$rect.GetAttribute('width')
            if ($needsOutside) {
                $outsideLabels += $label
                $text = Get-TextNode $label
                if ($label.GetAttribute('data-amda-placement') -ne 'outside' -or $text.GetAttribute('fill') -ne '#182230' -or $text.GetAttribute('text-anchor') -ne 'start') {
                    Add-CheckError "01-global.svg $($side.Name) $code short segment requires a dark external value label"
                }
                Assert-Approx $labelPosition[0] ($segmentPosition[0] + [double]$rect.GetAttribute('width') + 33) "01-global.svg $($side.Name) $code external label gap"
                $leader = @($children.Where({ $_.GetAttribute('data-amda-global-leader') -eq "$($side.Name).$code" }))
                if ($leader.Count -ne 1) {
                    Add-CheckError "01-global.svg $($side.Name) $code external label must have one leader"
                } else {
                    $leaderPosition = Get-AbsolutePosition $leader[0] $Root
                    Assert-Approx $leaderPosition[0] ($segmentPosition[0] + [double]$rect.GetAttribute('width')) "01-global.svg leader source X"
                    Assert-Approx $leaderPosition[1] $segmentCenterY '01-global.svg leader source Y'
                    $leaderPath = Get-PathNode $leader[0]
                    if ($null -eq $leaderPath -or $leaderPath.GetAttribute('d') -notmatch '^M 0 0 L 11 0 L 22 ([-+0-9.eE]+)$') {
                        Add-CheckError '01-global.svg external value leader path is invalid'
                    } else {
                        Assert-Approx ([double]::Parse($Matches[1], $culture)) ($labelPosition[1] - $segmentCenterY) '01-global.svg leader label endpoint'
                    }
                }
            } else {
                Assert-Approx $labelPosition[0] ($segmentPosition[0] + ([double]$rect.GetAttribute('width') / 2)) "01-global.svg $($side.Name) $code horizontal center"
                Assert-Approx $labelPosition[1] $segmentCenterY "01-global.svg $($side.Name) $code vertical center"
                if ((Get-TextNode $label).GetAttribute('fill') -ne '#ffffff') {
                    Add-CheckError "01-global.svg $($side.Name) $code fitting segment must retain its white inside label"
                }
            }
            if ((Get-TextNode $label).GetAttribute('font-weight') -eq 'bold') {
                Add-CheckError "01-global.svg $($side.Name) $code data is bold"
            }
        }

        $sideTitles = @($children.Where({
            (Get-TextLabel $_) -eq $(if ($side.Name -eq 'download') { '下载侧' } else { '收入侧' })
        }) | Sort-Object { (Get-AbsolutePosition $_ $Root)[1] })
        if ($sideTitles.Count -ne 2) {
            Add-CheckError "01-global.svg $($side.Name) must have upper and lower titles"
            continue
        }
        $top = ($sideSegments | ForEach-Object { (Get-AbsolutePosition $_ $Root)[1] } | Measure-Object -Minimum).Minimum
        $bottom = ($sideSegments | ForEach-Object {
            $position = Get-AbsolutePosition $_ $Root
            $rect = (Get-ChildShape $_ 'rect')
            $position[1] + [double]$rect.GetAttribute('height')
        } | Measure-Object -Maximum).Maximum
        $annotationY = $top
        $annotationFont = 24.0
        foreach ($label in @($outsideLabels | Sort-Object { (Get-AbsolutePosition $_ $Root)[1] })) {
            $position = Get-AbsolutePosition $label $Root
            $labelFont = [double](Get-TextNode $label).GetAttribute('font-size')
            if ($position[1] - $annotationY -lt (($annotationFont + $labelFont) / 2) + 11.9 -or $position[1] -gt $bottom + 0.1) {
                Add-CheckError "01-global.svg $($side.Name) external value labels overlap or leave the bar annotation range"
            }
            $annotationY = $position[1]
            $annotationFont = $labelFont
        }
        $fontSize = [double](Get-TextNode $sideTitles[0]).GetAttribute('font-size')
        $topGap = $top - ((Get-AbsolutePosition $sideTitles[0] $Root)[1] + ($fontSize / 2))
        $bottomGap = ((Get-AbsolutePosition $sideTitles[1] $Root)[1] - ($fontSize / 2)) - $bottom
        Assert-Approx $topGap $bottomGap "01-global.svg $($side.Name) title-to-bar gaps"
    }
}

function Assert-NoteGeometry {
    param(
        [System.Xml.XmlElement]$Main,
        [System.Xml.XmlElement]$Root,
        [string]$FileName,
        [string]$NotePattern,
        [double]$ExpectedDividerWidth
    )

    $children = Get-ElementChildren $Main
    $note = $children.Where({ (Get-TextLabel $_) -match $NotePattern }) | Select-Object -First 1
    if ($null -eq $note) {
        Add-CheckError "$FileName note is missing"
        return
    }

    $notePosition = Get-AbsolutePosition $note $Root
    $noteText = Get-TextNode $note
    $fontSize = [double]$noteText.GetAttribute('font-size')
    $divider = $children.Where({
            $path = Get-PathNode $_
            $position = Get-AbsolutePosition $_ $Root
            $null -ne $path -and
            $position[1] -lt $notePosition[1] -and
            $position[1] -gt 800 -and
            $path.GetAttribute('d') -eq ([string]::Format($culture, 'M 0 0 L {0:0.####} 0', $ExpectedDividerWidth))
        }) |
        Sort-Object { (Get-AbsolutePosition $_ $Root)[1] } -Descending |
        Select-Object -First 1
    if ($null -eq $divider) {
        Add-CheckError "$FileName note divider is missing"
    }
    else {
        $dividerY = (Get-AbsolutePosition $divider $Root)[1]
        Assert-Approx ($notePosition[1] - $dividerY) 18.0348 "$FileName divider-to-note gap"
    }
    Assert-Approx ($notePosition[1] + $fontSize) 932 "$FileName note bottom anchor"
}

function Assert-TrendLegendSpacing {
    param(
        [System.Xml.XmlElement]$Main,
        [System.Xml.XmlElement]$Root
    )

    $children = Get-ElementChildren $Main
    $legendDefinitions = @(
        @{ Stroke = '#2f67e8'; Label = '下载侧T3' },
        @{ Stroke = '#f05a00'; Label = '收入侧US+T1' },
        @{ Stroke = '#0f766e'; Label = '收入数据覆盖率' }
    )
    $legendItems = @()
    foreach ($definition in $legendDefinitions) {
        $line = $children.Where({
            $path = Get-PathNode $_
            $null -ne $path -and
            $path.GetAttribute('stroke') -eq $definition.Stroke -and
            $path.GetAttribute('d') -eq 'M 0 0 L 28.08 0'
        }) | Select-Object -First 1
        $text = $children.Where({ (Get-TextLabel $_) -eq $definition.Label }) | Select-Object -First 1
        if ($null -eq $line -or $null -eq $text) {
            Add-CheckError "02-trend.svg legend item is missing for $($definition.Label)"
            continue
        }

        $legendItems += New-LegendItem @($line, $text) $Root
    }

    if ($legendItems.Count -lt 2) {
        return
    }

    $mainPosition = Get-AbsolutePosition $Main $Root
    Assert-LegendLayout $legendItems ($mainPosition[0] + [double]$contract.trend.legendCenterX) '02-trend.svg legend'
}

function Assert-TrendRows {
    param(
        [System.Xml.XmlElement]$Main,
        [System.Xml.XmlElement]$Root
    )

    $children = Get-ElementChildren $Main
    Assert-TrendLegendSpacing $Main $Root
    $note = $children.Where({ (Get-TextLabel $_) -match '^口径：' }) |
        Select-Object -First 1
    if ($null -eq $note) {
        Add-CheckError '02-trend.svg note is missing for row check'
        return
    }

    $noteLabel = Get-TextLabel $note
    if ($noteLabel -notmatch '收入数据覆盖率表示.*收入国Top5信息.*应用×周.*覆盖率偏低.*方向性观察') {
        Add-CheckError '02-trend.svg note does not explain coverage rate'
    }

    $notePosition = Get-AbsolutePosition $note $Root
    $noteDivider = $children.Where({
            $path = Get-PathNode $_
            $position = Get-AbsolutePosition $_ $Root
            $null -ne $path -and
            $position[1] -lt $notePosition[1] -and
            $path.GetAttribute('d') -eq 'M 0 0 L 1468.8 0'
        }) |
        Sort-Object { (Get-AbsolutePosition $_ $Root)[1] } -Descending |
        Select-Object -First 1
    $plotBottom = $children.Where({
            $path = Get-PathNode $_
            $position = Get-AbsolutePosition $_ $Root
            $null -ne $path -and
            $null -ne $noteDivider -and
            $position[1] -lt (Get-AbsolutePosition $noteDivider $Root)[1] -and
            $path.GetAttribute('d') -eq 'M 0 0 L 1296 0'
        }) |
        Sort-Object { (Get-AbsolutePosition $_ $Root)[1] } -Descending |
        Select-Object -First 1
    if ($null -eq $noteDivider -or $null -eq $plotBottom) {
        Add-CheckError '02-trend.svg row boundary lines are missing'
        return
    }

    $dateLabels = @(
        $children.Where({ (Get-TextLabel $_) -match '^(?:\d{4}/)?\d{2}/\d{2}$' }) |
            Sort-Object { (Get-AbsolutePosition $_ $Root)[0] }
    )
    $endpointLabels = @(
        $children.Where({
            $label = Get-TextLabel $_
            $label -match '^下载侧T3 \d' -or
            $label -match '^收入侧US\+T1 \d' -or
            $label -match '^收入数据覆盖率\d'
        })
    )
    if ($dateLabels.Count -eq 0 -or $endpointLabels.Count -ne 3) {
        Add-CheckError '02-trend.svg date or endpoint labels are missing'
        return
    }

    $plotBottomY = (Get-AbsolutePosition $plotBottom $Root)[1]
    $noteDividerY = (Get-AbsolutePosition $noteDivider $Root)[1]
    $dateCenter = $plotBottomY + (($noteDividerY - $plotBottomY) / 4)
    $dateFontSize = [double]::Parse(
        (Get-TextNode $dateLabels[0]).GetAttribute('font-size'),
        $culture
    )
    $endpointCenter = (($dateCenter + $noteDividerY) / 2) + ($dateFontSize / 4)

    $dateCenter = (Get-AbsolutePosition $dateLabels[0] $Root)[1]
    foreach ($dateLabel in $dateLabels) {
        $position = Get-AbsolutePosition $dateLabel $Root
        Assert-Approx $position[1] $dateCenter '02-trend date row equal center'
        $text = Get-TextNode $dateLabel
        if ($text.GetAttribute('dominant-baseline') -ne 'middle') {
            Add-CheckError '02-trend date labels are not vertically centered'
        }
    }
    Assert-Approx $dateCenter ($plotBottomY + (($noteDividerY - $plotBottomY) / 4)) '02-trend date row center'

    $endpointPatterns = @(
        '^下载侧T3 \d',
        '^收入侧US\+T1 \d',
        '^收入数据覆盖率\d'
    )
    $endpointCenter = $null
    for ($index = 0; $index -lt $endpointPatterns.Count; $index++) {
        $label = $endpointLabels.Where({ (Get-TextLabel $_) -match $endpointPatterns[$index] }) | Select-Object -First 1
        if ($null -eq $label) {
            Add-CheckError "02-trend endpoint row $($index + 1) is missing"
            continue
        }
        $position = Get-AbsolutePosition $label $Root
        if ($null -eq $endpointCenter) {
            $endpointCenter = $position[1]
        }
        Assert-Approx $position[1] $endpointCenter "02-trend endpoint labels equal center"
        Assert-Approx $position[1] $endpointCenter "02-trend endpoint row center"
        $text = Get-TextNode $label
        if ($text.GetAttribute('dominant-baseline') -ne 'middle' -or $text.GetAttribute('text-anchor') -ne 'middle') {
            Add-CheckError "02-trend endpoint row $($index + 1) is not horizontally or vertically centered"
        }
    }

    $downloadEndpoint = $endpointLabels.Where({ (Get-TextLabel $_) -match '^下载侧T3 \d' }) |
        Select-Object -First 1
    $endpointFontSize = [double]::Parse(
        (Get-TextNode $downloadEndpoint).GetAttribute('font-size'),
        $culture
    )
    $visibleDateToEndpointGap =
        $endpointCenter - ($endpointFontSize / 2) - ($dateCenter + ($dateFontSize / 2))
    $visibleEndpointToDividerGap =
        $noteDividerY - ($endpointCenter + ($endpointFontSize / 2))
    Assert-Approx $visibleDateToEndpointGap $visibleEndpointToDividerGap '02-trend visible vertical gaps'
}

function Assert-CategoryRows {
    param(
        [System.Xml.XmlElement]$Main,
        [System.Xml.XmlElement]$Root
    )

    $children = Get-ElementChildren $Main
    $legend = $children.Where({ (Get-TextLabel $_) -eq '下载T2+T3收入US+T1' }) | Select-Object -First 1
    if ($null -eq $legend) {
        Add-CheckError '03-category.svg legend is missing'
    }
    else {
        $legendChildren = Get-ElementChildren $legend
        if ($legendChildren.Count -ne 4) {
            Add-CheckError '03-category.svg legend marker-text pairs are incomplete'
        }
        else {
            $legendItems = @(
                (New-LegendItem @($legendChildren[0], $legendChildren[1]) $Root)
                (New-LegendItem @($legendChildren[2], $legendChildren[3]) $Root)
            )
            $mainPosition = Get-AbsolutePosition $Main $Root
            Assert-LegendLayout $legendItems ($mainPosition[0] + [double]$contract.category.legendCenterX) '03-category.svg legend'
        }
    }
    $bars = @($children.Where({
        $rect = (Get-ChildShape $_ 'rect')
        $null -ne $rect -and $rect.GetAttribute('height') -eq '18.9' -and $rect.GetAttribute('fill') -in @('#3867b9', '#93c5fd')
    }) | Sort-Object { (Get-AbsolutePosition $_ $Root)[1] })
    if ($bars.Count -ne 14) {
        Add-CheckError "03-category.svg does not contain 14 category bars"
        return
    }

    $expectedAxisWidth = [string]::Format($culture, '{0:0.####}', [double]$contract.category.barWidthAt100)
    $boundaries = @($children.Where({
        $path = Get-PathNode $_
        $position = Get-AbsolutePosition $_ $Root
        $null -ne $path -and
        $_.GetAttribute('id') -ne 'category-bottom-boundary' -and
        $path.GetAttribute('d') -match "^M 0 0 L (?:1491|$([regex]::Escape($expectedAxisWidth))) 0$" -and
        $position[1] -ge 300 -and
        $position[1] -lt 850
    }) | Sort-Object { (Get-AbsolutePosition $_ $Root)[1] })
    if ($boundaries.Count -ne 8) {
        Add-CheckError "03-category.svg does not contain eight row boundaries"
        return
    }

    $rowHeights = @()
    for ($index = 0; $index -lt 7; $index++) {
        $top = (Get-AbsolutePosition $boundaries[$index] $Root)[1]
        $bottom = (Get-AbsolutePosition $boundaries[$index + 1] $Root)[1]
        $rowHeights += ($bottom - $top)
    }
    foreach ($height in $rowHeights) {
        Assert-Approx $height $rowHeights[0] '03-category equal row height'
    }

    $bottomBoundary = $children.Where({ $_.GetAttribute('id') -eq 'category-bottom-boundary' }) | Select-Object -First 1
    if ($null -eq $bottomBoundary) {
        Add-CheckError '03-category bottom boundary is missing'
    }
    else {
        Assert-Approx ((Get-AbsolutePosition $bottomBoundary $Root)[1]) ((Get-AbsolutePosition $boundaries[-1] $Root)[1]) '03-category bottom boundary Y'
    }

    $categoryLabels = @('品类') + $CategoryLabels
    $mainPosition = Get-AbsolutePosition $Main $Root
    $expectedCategoryX = $mainPosition[0] + [double]$contract.category.categoryCenterX
    $expectedCoverageX = $mainPosition[0] + [double]$contract.category.coverageCenterX

    foreach ($node in @($children.Where({ $categoryLabels -contains (Get-TextLabel $_) }))) {
        $position = Get-AbsolutePosition $node $Root
        Assert-Approx $position[0] $expectedCategoryX '03-category category column center'
        $text = Get-TextNode $node
        if ($text.GetAttribute('text-anchor') -ne 'middle') {
            Add-CheckError '03-category category labels are not horizontally centered'
        }
    }

    $categoryNodes = @(
        $children.Where({ $categoryLabels -contains (Get-TextLabel $_) -and (Get-TextLabel $_) -ne '品类' }) |
            Sort-Object { (Get-AbsolutePosition $_ $Root)[1] }
    )
    for ($index = 0; $index -lt $categoryNodes.Count; $index++) {
        $expectedY = ((Get-AbsolutePosition $boundaries[$index] $Root)[1] + (Get-AbsolutePosition $boundaries[$index + 1] $Root)[1]) / 2
        Assert-Approx (Get-AbsolutePosition $categoryNodes[$index] $Root)[1] $expectedY '03-category category row center'
    }

    $coverageNodes = @($children.Where({
        $label = Get-TextLabel $_
        $position = Get-AbsolutePosition $_ $Root
        $label -match '^\d+(?:\.\d+)?%$' -and
        [math]::Abs($position[0] - $expectedCoverageX) -lt 1 -and
        $position[1] -gt 300 -and
        $position[1] -lt 800
    }))
    if ($coverageNodes.Count -ne 7) {
        Add-CheckError '03-category coverage values are missing'
    }
    foreach ($node in $coverageNodes) {
        $position = Get-AbsolutePosition $node $Root
        Assert-Approx $position[0] $expectedCoverageX '03-category coverage column center'
        $text = Get-TextNode $node
        if ($text.GetAttribute('text-anchor') -ne 'middle') {
            Add-CheckError '03-category coverage values are not horizontally centered'
        }
    }
    for ($index = 0; $index -lt $coverageNodes.Count; $index++) {
        $expectedY = ((Get-AbsolutePosition $boundaries[$index] $Root)[1] + (Get-AbsolutePosition $boundaries[$index + 1] $Root)[1]) / 2
        Assert-Approx (Get-AbsolutePosition $coverageNodes[$index] $Root)[1] $expectedY '03-category coverage row center'
    }

    $coverageHeader = $children.Where({ (Get-TextLabel $_) -eq '收入覆盖率' }) | Select-Object -First 1
    if ($null -eq $coverageHeader) {
        Add-CheckError '03-category coverage header is missing'
    }
    else {
        Assert-Approx ((Get-AbsolutePosition $coverageHeader $Root)[0]) $expectedCoverageX '03-category coverage header center'
        if ((Get-TextNode $coverageHeader).GetAttribute('text-anchor') -ne 'middle') {
            Add-CheckError '03-category coverage header is not horizontally centered'
        }
    }
}

function Assert-RegionRows {
    param(
        [System.Xml.XmlElement]$Main,
        [System.Xml.XmlElement]$Root
    )

    $children = Get-ElementChildren $Main
    $legendItems = @()
    foreach ($definition in @(
        @{ Fill = '#2f67e8'; Label = '下载侧' },
        @{ Fill = '#f05a00'; Label = '收入侧' }
    )) {
        $marker = $children.Where({
            $shape = $_.SelectSingleNode('./*[local-name()="ellipse" or local-name()="circle"]')
            $null -ne $shape -and $shape.GetAttribute('fill') -eq $definition.Fill
        }) | Select-Object -First 1
        $text = $children.Where({ (Get-TextLabel $_) -eq $definition.Label }) | Select-Object -First 1
        if ($null -eq $marker -or $null -eq $text) {
            Add-CheckError "05-regions.svg legend item is missing for $($definition.Label)"
            continue
        }
        $legendItems += New-LegendItem @($marker, $text) $Root
    }
    if ($legendItems.Count -eq 2) {
        $mainPosition = Get-AbsolutePosition $Main $Root
        Assert-LegendLayout $legendItems ($mainPosition[0] + [double]$contract.regions.legendCenterX) '05-regions.svg legend'
    }
    $downloadBars = @($children.Where({
        $rect = (Get-ChildShape $_ 'rect')
        $null -ne $rect -and $rect.GetAttribute('fill') -eq '#2f67e8' -and $rect.GetAttribute('height') -eq '48.4'
    }) | Sort-Object { (Get-AbsolutePosition $_ $Root)[1] })
    $incomeBars = @($children.Where({
        $rect = (Get-ChildShape $_ 'rect')
        $null -ne $rect -and $rect.GetAttribute('fill') -eq '#f05a00' -and $rect.GetAttribute('height') -eq '48.4'
    }) | Sort-Object { (Get-AbsolutePosition $_ $Root)[1] })
    if ($downloadBars.Count -ne 4 -or $incomeBars.Count -ne 4) {
        Add-CheckError '05-regions.svg does not contain four bars per side'
        return
    }

    $centers = @()
    foreach ($bar in $downloadBars) {
        $position = Get-AbsolutePosition $bar $Root
        $rect = (Get-ChildShape $bar 'rect')
        $centers += $position[1] + ([double]$rect.GetAttribute('height') / 2)
    }
    $step = ($centers[-1] - $centers[0]) / 3
    for ($index = 1; $index -lt 4; $index++) {
        Assert-Approx ($centers[$index] - $centers[$index - 1]) $step '05-regions equal row spacing'
    }

    $noteDivider = $children.Where({ $_.GetAttribute('id') -eq 'region-note-divider' }) | Select-Object -First 1
    if ($null -eq $noteDivider) {
        Add-CheckError '05-regions note divider is missing'
    }
    else {
        $dividerY = (Get-AbsolutePosition $noteDivider $Root)[1]
        Assert-Approx ($centers[-1] + ($step / 2)) $dividerY '05-regions last row to note divider alignment'
    }

    foreach ($node in @($children.Where({ (Get-TextLabel $_) -in @('US', 'IN', '拉美', '东南亚') }))) {
        $text = Get-TextNode $node
        if ($text.GetAttribute('text-anchor') -ne 'middle' -or $text.GetAttribute('dominant-baseline') -ne 'middle') {
            Add-CheckError '05-regions names are not centered'
        }
        Assert-Approx (Get-AbsolutePosition $node $Root)[0] ((Get-AbsolutePosition $Main $Root)[0] + 770) '05-regions name column center'
    }

    $downloadLabels = @($children.Where({
        $text = Get-TextNode $_
        (Get-TextLabel $_) -match '^\d+(?:\.\d+)?%$' -and
        $null -ne $text -and ($text.GetAttribute('fill') -eq '#ffffff' -or $_.GetAttribute('data-amda-region-value') -in @('download', 'income')) -and
        (Get-AbsolutePosition $_ $Root)[0] -lt ((Get-AbsolutePosition $Main $Root)[0] + 800)
    }) | Sort-Object { (Get-AbsolutePosition $_ $Root)[1] })
    $incomeLabels = @($children.Where({
        $text = Get-TextNode $_
        (Get-TextLabel $_) -match '^\d+(?:\.\d+)?%$' -and
        $null -ne $text -and ($text.GetAttribute('fill') -eq '#ffffff' -or $_.GetAttribute('data-amda-region-value') -in @('download', 'income')) -and
        (Get-AbsolutePosition $_ $Root)[0] -ge ((Get-AbsolutePosition $Main $Root)[0] + 800)
    }) | Sort-Object { (Get-AbsolutePosition $_ $Root)[1] })
    if ($downloadLabels.Count -ne 4 -or $incomeLabels.Count -ne 4) {
        Add-CheckError '05-regions must contain four value labels per side'
        return
    }
    for ($index = 0; $index -lt 4; $index++) {
        foreach ($pair in @(@{ Bar = $downloadBars[$index]; Label = $downloadLabels[$index]; Left = $true }, @{ Bar = $incomeBars[$index]; Label = $incomeLabels[$index]; Left = $false })) {
            $rect = (Get-ChildShape $pair.Bar 'rect')
            $width = [double]$rect.GetAttribute('width')
            $barPosition = Get-AbsolutePosition $pair.Bar $Root
            $labelPosition = Get-AbsolutePosition $pair.Label $Root
            $text = Get-TextNode $pair.Label
            $shortBar = $width -lt ((Get-EstimatedTextWidth $pair.Label) + 34)
            $expectedX = if ($shortBar) {
                if ($pair.Left) { $barPosition[0] - 12 } else { $barPosition[0] + $width + 12 }
            } else {
                if ($pair.Left) { $barPosition[0] + $width - 17 } else { $barPosition[0] + 17 }
            }
            Assert-Approx $labelPosition[0] $expectedX '05-regions value label far-end gap or original inset'
            Assert-Approx $labelPosition[1] ($barPosition[1] + ([double]$rect.GetAttribute('height') / 2)) '05-regions value row center'
            $expectedAnchor = if ($pair.Left) { 'end' } else { 'start' }
            if ($text.GetAttribute('text-anchor') -ne $expectedAnchor) { Add-CheckError '05-regions value label anchor is incorrect' }
            if ($shortBar -and ($text.GetAttribute('fill') -ne '#182230' -or $pair.Label.GetAttribute('data-amda-placement') -ne 'outside')) {
                Add-CheckError '05-regions short bar values require complete dark external labels'
            }
            if (-not $shortBar -and $text.GetAttribute('fill') -ne '#ffffff') {
                Add-CheckError '05-regions fitting bar values must retain white inside labels'
            }
        }
    }
}

foreach ($fileName in $expectedFiles) {
    $path = Join-Path $InputDir $fileName
    if (-not (Test-Path -LiteralPath $path)) {
        Add-CheckError "Missing $fileName"
        continue
    }

    $childrenCache.Clear()
    $positionCache.Clear()
    $textCache.Clear()
    $labelCache.Clear()
    $shapeCache.Clear()
    [xml]$svg = Get-Content -LiteralPath $path -Raw -Encoding UTF8
    $root = $svg.DocumentElement
    if ($root.GetAttribute('width') -ne '1640' -or $root.GetAttribute('height') -ne '1020' -or $root.GetAttribute('viewBox') -ne '-20 -20 1640 1020') {
        Add-CheckError "$fileName root canvas is not fixed"
    }
    $background = $root.SelectSingleNode("./*[local-name()='g'][1]/*[local-name()='rect']")
    if ($null -eq $background -or $background.GetAttribute('width') -ne '1600' -or $background.GetAttribute('height') -ne '980') {
        Add-CheckError "$fileName white canvas is not 1600x980"
    }

    $groups = Get-ElementChildren $root
    if ($groups.Count -lt 2) {
        Add-CheckError "$fileName main group is missing"
        continue
    }
    $main = $groups[1]
    Assert-Header $main $root $fileName
    Assert-TopContentAnchor $main $root $fileName
    Assert-TextRules $main $fileName

    switch ($fileName) {
        '01-global.svg' {
            Assert-GlobalChart $main $root
        }
        '02-trend.svg' {
            Assert-NoteGeometry $main $root $fileName '^口径：' 1468.8
            Assert-TrendRows $main $root
        }
        '03-category.svg' {
            Assert-CategoryRows $main $root
            Assert-NoteGeometry $main $root $fileName '^同一品类中' 1491
        }
        '04-countries.svg' {
            Assert-CategoryCountryRows $main $root
        }
        '05-regions.svg' {
            Assert-RegionRows $main $root
            Assert-NoteGeometry $main $root $fileName '^IN、拉美、东南亚' 1491
        }
    }
}

if ($errors.Count -gt 0) {
    Write-Output 'CHART_LAYOUT_CHECK: FAIL'
    $errors | ForEach-Object { Write-Output ("- $_") }
    exit 1
}

Write-Output 'CHART_LAYOUT_CHECK: PASS'
