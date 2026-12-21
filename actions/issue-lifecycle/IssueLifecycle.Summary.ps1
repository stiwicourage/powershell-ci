Set-StrictMode -Version Latest

function ConvertTo-TableCell {
    param([string]$Text)

    return ($Text -replace '\|', '\|') -replace '\r?\n', ' '
}

function Format-LifecycleRow {
    param([Parameter(Mandatory)]$Result)

    $issue = if ($Result.Issue -gt 0) { "#$($Result.Issue)" } else { '-' }
    $cells = @($issue, $Result.Outcome, $Result.From, $Result.To, (ConvertTo-TableCell -Text $Result.Reason))
    return '| ' + ($cells -join ' | ') + ' |'
}

function Format-LifecycleSummary {
    param($Results = @(), [string]$EventName)

    $lines = @("## Issue lifecycle ($EventName)", '')
    if (@($Results).Count -eq 0) {
        return ($lines + 'No issue lifecycle changes for this event.') -join "`n"
    }
    $lines += '| Issue | Outcome | From | To | Detail |', '| --- | --- | --- | --- | --- |'
    $lines += @($Results | ForEach-Object { Format-LifecycleRow -Result $_ })
    return $lines -join "`n"
}

function Write-LifecycleAnnotation {
    param($Results = @())

    foreach ($result in @($Results | Where-Object Outcome -eq 'Warning')) {
        $encoded = $result.Reason -replace '%', '%25' -replace "`r", '%0D' -replace "`n", '%0A'
        Write-Host "::warning::$encoded"
    }
}
