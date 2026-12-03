# Fit new category names within the existing label columns without shrinking text.
function Set-FittedCategoryLabels {
    param([System.Xml.XmlDocument]$Svg, [string[]]$Labels, [double]$MaximumWidth = 210)
    $invariant = [Globalization.CultureInfo]::InvariantCulture
    foreach ($text in @($Svg.SelectNodes(".//*[local-name()='text']"))) {
        $label = ($text.InnerText -replace '\s+', ' ').Trim()
        if ($label -notin $Labels) { continue }
        $fontSize = [double]::Parse($text.GetAttribute('font-size'), $invariant)
        $lines = [Collections.Generic.List[string]]::new()
        $line = ''
        foreach ($word in ($label -split ' ')) {
            $candidate = if ($line) { "$line $word" } else { $word }
            $width = 0.0
            foreach ($character in $candidate.ToCharArray()) {
                $width += if ([int][char]$character -ge 0x2E80) { $fontSize } else { $fontSize * 0.6 }
            }
            if ($width -gt $MaximumWidth -and $line) { $lines.Add($line); $line = $word }
            else { $line = $candidate }
        }
        $lines.Add($line)
        # These Chinese names have no spaces and exceed the existing label column.
        # Keep their semantic parts together rather than letting them reach the bars.
        $preferredBreaks = @{
            'PDF编辑与电子签名' = @('PDF编辑与', '电子签名')
            '浏览器与搜索引擎' = @('浏览器与', '搜索引擎')
        }
        if ($preferredBreaks.ContainsKey($label)) {
            $lines.Clear()
            foreach ($part in $preferredBreaks[$label]) { $lines.Add($part) }
        }
        if ($lines.Count -le 1) { continue }
        if ($lines.Count -gt 2) { throw "Category label requires more than two lines: $label" }
        $span = $text.SelectSingleNode(".//*[local-name()='tspan'][@x and @y]")
        if ($null -eq $span) { throw "Category label has no position: $label" }
        $x = [double]::Parse($span.GetAttribute('x'), $invariant)
        $centerY = if ($text.HasAttribute('data-amda-label-center-y')) {
            [double]::Parse($text.GetAttribute('data-amda-label-center-y'), $invariant)
        } else { [double]::Parse($span.GetAttribute('y'), $invariant) }
        $text.SetAttribute('data-amda-category-label', $label)
        $text.SetAttribute('data-amda-label-center-y', $centerY.ToString($invariant))
        foreach ($node in @($text.ChildNodes)) { [void]$text.RemoveChild($node) }
        for ($index = 0; $index -lt $lines.Count; $index++) {
            $span = $Svg.CreateElement('tspan', $Svg.DocumentElement.NamespaceURI)
            $span.SetAttribute('x', $x.ToString($invariant))
            $span.SetAttribute('y', ($centerY + (($index - ($lines.Count - 1) / 2) * 26)).ToString($invariant))
            $span.SetAttribute('text-anchor', 'middle')
            $span.InnerText = $lines[$index] + $(if ($index -lt $lines.Count - 1 -and -not $preferredBreaks.ContainsKey($label)) { ' ' } else { '' })
            [void]$text.AppendChild($span)
        }
    }
}
