Set-StrictMode -Version Latest

# Pure parsing and decision logic. No GitHub API calls and no console output live here.

$script:BranchPattern = '^(?:refs/heads/)?(?:feature|fix|bugfix|hotfix|chore|docs|refactor|test)/(?<issue>[1-9]\d*)-[^\s/]\S*$'
$script:TerminalStatuses = @('Done', 'Not planned', 'Duplicate')
$script:StatusRank = @{ 'Todo' = 0; 'In progress' = 1; 'In review' = 2 }

function Get-OptionalValue {
    param($Object, [string]$Name)

    $property = $Object.PSObject.Properties[$Name]
    if ($property) {
        return $property.Value
    }
    return $null
}

function Get-BranchIssueNumber {
    param([string]$Branch)

    $match = [regex]::Match($Branch, $script:BranchPattern)
    if (-not $match.Success) {
        return $null
    }
    return [int]$match.Groups['issue'].Value
}

function Get-ScopeIssueNumber {
    param([string]$Subject)

    $match = [regex]::Match($Subject, '^(?:#[1-9]\d*[ \t]+)?[a-zA-Z]+\([^)\r\n]*?#(?<issue>[1-9]\d*)[^)\r\n]*\)!?:')
    if ($match.Success) {
        return [int]$match.Groups['issue'].Value
    }
    return $null
}

function Get-RefsIssueNumber {
    param([string]$Message)

    $numbers = foreach ($line in [regex]::Matches($Message, '(?im)^Refs:?[ \t]+(#[1-9]\d*(?:[ \t]*,[ \t]*#[1-9]\d*)*)')) {
        foreach ($number in [regex]::Matches($line.Groups[1].Value, '#([1-9]\d*)')) {
            [int]$number.Groups[1].Value
        }
    }
    return @($numbers)
}

function Get-CommitIssueNumber {
    param([string]$Message)

    $subject = ($Message -split '\r?\n', 2)[0]
    $all = @(Get-ScopeIssueNumber -Subject $subject) + @(Get-RefsIssueNumber -Message $Message)
    return @($all | Where-Object { $null -ne $_ } | Select-Object -Unique)
}

function Test-MergeCommitMessage {
    param([string]$Message)

    return $Message -match '^Merge (?:pull request|branch|remote-tracking branch|commit) '
}

function Test-TerminalIssue {
    param([Parameter(Mandatory)]$Issue)

    return $Issue.State -ne 'OPEN' -or $Issue.Status -in $script:TerminalStatuses
}

function Test-PendingClose {
    param([Parameter(Mandatory)]$Issue, [Parameter(Mandatory)][string]$Target)

    return $Target -eq 'Done' -and $Issue.State -eq 'OPEN' -and $Issue.Status -eq 'Done'
}

function Get-HigherStatus {
    param([string]$Left, [string]$Right)

    if ($script:StatusRank[$Right] -gt $script:StatusRank[$Left]) {
        return $Right
    }
    return $Left
}

function Get-AggregatedStatus {
    param(
        [Parameter(Mandatory)][int]$IssueNumber,
        [string[]]$Branches = @(),
        $PullRequests = @()
    )

    $prs = @($PullRequests | Where-Object { (Get-BranchIssueNumber -Branch $_.HeadBranch) -eq $IssueNumber })
    if ($prs | Where-Object { -not $_.IsDraft }) {
        return 'In review'
    }
    $hasBranch = @($Branches | Where-Object { (Get-BranchIssueNumber -Branch $_) -eq $IssueNumber }).Count -gt 0
    if ($prs.Count -gt 0 -or $hasBranch) {
        return 'In progress'
    }
    return 'Todo'
}

function Get-StatusDecision {
    param(
        [Parameter(Mandatory)]$Issue,
        [Parameter(Mandatory)][string]$Target
    )

    if (Test-PendingClose -Issue $Issue -Target $Target) {
        return [pscustomobject]@{ Outcome = 'Update'; Reason = 'open issue already in Done; closing it' }
    }
    if (Test-TerminalIssue -Issue $Issue) {
        $label = if ($Issue.State -ne 'OPEN') { 'closed' } else { $Issue.Status }
        return [pscustomobject]@{ Outcome = 'Skipped'; Reason = "issue is terminal ($label)" }
    }
    if ($Issue.Status -eq $Target) {
        return [pscustomobject]@{ Outcome = 'Unchanged'; Reason = "already '$Target'" }
    }
    return [pscustomobject]@{ Outcome = 'Update'; Reason = '' }
}

function Merge-ActiveWork {
    param(
        [Parameter(Mandatory)]$Work,
        [string]$IncludeBranch,
        [string]$ExcludeBranch,
        $EventPullRequest
    )

    $branches = @($Work.Branches | Where-Object { $_ -ne $ExcludeBranch })
    if ($IncludeBranch -and $IncludeBranch -notin $branches) {
        $branches += $IncludeBranch
    }
    $prs = @($Work.PullRequests)
    if ($EventPullRequest) {
        $prs = @($prs | Where-Object { $_.Number -ne $EventPullRequest.Number })
        if ($EventPullRequest.IsOpen) {
            $prs += $EventPullRequest
        }
    }
    return [pscustomobject]@{ Branches = $branches; PullRequests = $prs }
}

function Get-ResultRecord {
    param(
        [int]$Issue = 0,
        [Parameter(Mandatory)][ValidateSet('Updated', 'Unchanged', 'Skipped', 'Warning', 'Info')][string]$Outcome,
        [hashtable]$Transition = @{},
        [string]$Reason = ''
    )

    return [pscustomobject]@{
        Issue = $Issue
        Outcome = $Outcome
        From = [string]$Transition['From']
        To = [string]$Transition['To']
        Reason = $Reason
    }
}

function Get-IntentRecord {
    param([Parameter(Mandatory)][int]$Issue, [Parameter(Mandatory)][string]$Target, [string]$Source = '')

    return [pscustomobject]@{ Issue = $Issue; Target = $Target; Source = $Source }
}

function Get-ApiFailureKind {
    param([string]$Text)

    if ($Text -match 'Resource not accessible|HTTP 40[13]|Forbidden|must have (?:admin|push|write)|insufficient|Bad credentials') {
        return 'Permission'
    }
    if ($Text -match "doesn't exist on type|Cannot query field|Field '(?:planningStatuses|status)'|setIssueStatus|Unknown (?:field|type)") {
        return 'Unavailable'
    }
    return 'Unexpected'
}
