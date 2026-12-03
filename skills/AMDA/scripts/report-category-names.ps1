$ReportCategoryNames = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\references\category-display-names.json') -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable
function Get-ReportCategoryName([string]$Name) {
    if ($ReportCategoryNames.ContainsKey($Name)) { return [string]$ReportCategoryNames[$Name] }
    return $Name
}
