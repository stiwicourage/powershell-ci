[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$EventName,
    [Parameter(Mandatory)][string]$EventPath,
    [Parameter(Mandatory)][string]$Repository,
    [string]$SummaryPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

foreach ($part in 'Logic', 'GitHub', 'Events', 'Summary') {
    . (Join-Path $PSScriptRoot "IssueLifecycle.$part.ps1")
}

$payload = Get-Content -LiteralPath $EventPath -Raw | ConvertFrom-Json
$results = @(Invoke-IssueLifecycle -EventName $EventName -Payload $payload -Repository $Repository)
Write-LifecycleAnnotation -Results $results
if ($SummaryPath) {
    Add-Content -LiteralPath $SummaryPath -Value (Format-LifecycleSummary -Results $results -EventName $EventName)
}
