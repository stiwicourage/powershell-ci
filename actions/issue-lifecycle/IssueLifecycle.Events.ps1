Set-StrictMode -Version Latest

# Event handling: turns a GitHub event into status intents (plans) and applies them through the adapter.

$script:PlanningStatuses = $null
$script:ProgressStatus = 'In progress'

function Get-PlanRecord {
    param($Intents = @(), $Results = @())

    return [pscustomobject]@{ Intents = @($Intents); Results = @($Results) }
}

function Get-ContextRecord {
    param([string]$Repository, $Payload)

    return [pscustomobject]@{
        Repository = $Repository
        Payload = $Payload
        DefaultBranch = [string]$Payload.repository.default_branch
    }
}

function Get-ActiveWork {
    param([Parameter(Mandatory)]$Context)

    return [pscustomobject]@{
        Branches = @(Get-RepositoryBranchName -Repository $Context.Repository)
        PullRequests = @(Get-OpenPullRequest -Repository $Context.Repository | Where-Object { -not $_.IsFork })
    }
}

function Test-ProtectedBranch {
    param([Parameter(Mandatory)]$Context, [string]$Branch)

    if ($Branch -eq $Context.DefaultBranch) {
        return $true
    }
    return Test-BranchProtection -Repository $Context.Repository -Branch $Branch
}

function Get-MissingAssociationPlan {
    param([string]$Subject)

    $reason = "$Subject does not match '<type>/<issue-number>-<description>'; no issue association."
    return Get-PlanRecord -Results (Get-ResultRecord -Outcome Info -Reason $reason)
}

function Get-ForkPullRequestPlan {
    param($PullRequest)

    $reason = "Pull request #$($PullRequest.Number) comes from a fork; only a merge is processed."
    return Get-PlanRecord -Results (Get-ResultRecord -Outcome Info -Reason $reason)
}

function Get-ActiveIntent {
    param([int]$Issue, $Work, [string]$Source)

    $aggregated = Get-AggregatedStatus -IssueNumber $Issue -Branches $Work.Branches -PullRequests $Work.PullRequests
    $target = Get-HigherStatus -Left $aggregated -Right $script:ProgressStatus
    return Get-IntentRecord -Issue $Issue -Target $target -Source $Source
}

function Get-CreatePlan {
    param([Parameter(Mandatory)]$Context)

    $branch = [string]$Context.Payload.ref
    if ($Context.Payload.ref_type -ne 'branch') {
        return Get-PlanRecord
    }
    $issue = Get-BranchIssueNumber -Branch $branch
    if (-not $issue) {
        return Get-MissingAssociationPlan -Subject "Branch '$branch'"
    }
    $work = Merge-ActiveWork -Work (Get-ActiveWork -Context $Context) -IncludeBranch $branch
    return Get-PlanRecord -Intents (Get-ActiveIntent -Issue $issue -Work $work -Source "branch $branch created")
}

function Get-PushIssueNumber {
    param([string]$Branch, $Payload)

    $commits = @(Get-OptionalValue -Object $Payload -Name 'commits' | Where-Object { $_ -and -not (Test-MergeCommitMessage -Message $_.message) })
    $fromCommits = @($commits | ForEach-Object { Get-CommitIssueNumber -Message $_.message })
    return @(@(Get-BranchIssueNumber -Branch $Branch) + $fromCommits | Where-Object { $_ } | Select-Object -Unique)
}

function Get-PushPlan {
    param([Parameter(Mandatory)]$Context)

    $ref = [string]$Context.Payload.ref
    if (-not $ref.StartsWith('refs/heads/') -or $Context.Payload.deleted) {
        return Get-PlanRecord
    }
    $branch = $ref.Substring('refs/heads/'.Length)
    if (Test-ProtectedBranch -Context $Context -Branch $branch) {
        return Get-PlanRecord -Results (Get-ResultRecord -Outcome Info -Reason "Direct push to protected branch '$branch' ignored.")
    }
    $issues = @(Get-PushIssueNumber -Branch $branch -Payload $Context.Payload)
    if ($issues.Count -eq 0) {
        return Get-MissingAssociationPlan -Subject "Branch '$branch' and its commits"
    }
    $work = Merge-ActiveWork -Work (Get-ActiveWork -Context $Context) -IncludeBranch $branch
    return Get-PlanRecord -Intents @($issues | ForEach-Object { Get-ActiveIntent -Issue $_ -Work $work -Source "push to $branch" })
}

function Get-DeletePlan {
    param([Parameter(Mandatory)]$Context)

    $branch = [string]$Context.Payload.ref
    if ($Context.Payload.ref_type -ne 'branch') {
        return Get-PlanRecord
    }
    $issue = Get-BranchIssueNumber -Branch $branch
    if (-not $issue) {
        return Get-MissingAssociationPlan -Subject "Deleted branch '$branch'"
    }
    if (@(Get-BranchPullRequest -Repository $Context.Repository -Branch $branch | Where-Object Merged).Count -gt 0) {
        return Get-PlanRecord -Results (Get-ResultRecord -Issue $issue -Outcome Info -Reason "Branch '$branch' was merged; no status change.")
    }
    $work = Merge-ActiveWork -Work (Get-ActiveWork -Context $Context) -ExcludeBranch $branch
    $target = Get-AggregatedStatus -IssueNumber $issue -Branches $work.Branches -PullRequests $work.PullRequests
    return Get-PlanRecord -Intents (Get-IntentRecord -Issue $issue -Target $target -Source "branch $branch deleted without merge")
}

function Get-MergedPullRequestPlan {
    param([Parameter(Mandatory)]$Context, $PullRequest, [int]$Issue)

    $base = [string]$Context.Payload.pull_request.base.ref
    $source = "pull request #$($PullRequest.Number) merged into $base"
    if (Test-ProtectedBranch -Context $Context -Branch $base) {
        return Get-PlanRecord -Intents (Get-IntentRecord -Issue $Issue -Target 'Done' -Source $source)
    }
    $work = Merge-ActiveWork -Work (Get-ActiveWork -Context $Context) -EventPullRequest $PullRequest
    return Get-PlanRecord -Intents (Get-ActiveIntent -Issue $Issue -Work $work -Source $source)
}

function Test-MergedPullRequest {
    param($PullRequest)

    return $PullRequest.Merged -and -not $PullRequest.IsOpen
}

function Test-IgnoredForkPullRequest {
    param($PullRequest)

    if (-not $PullRequest.IsFork) {
        return $false
    }
    return -not (Test-MergedPullRequest -PullRequest $PullRequest)
}

function Get-PullRequestPlan {
    param([Parameter(Mandatory)]$Context)

    $supported = 'opened', 'ready_for_review', 'converted_to_draft', 'reopened', 'closed', 'synchronize'
    if ($Context.Payload.action -notin $supported) {
        return Get-PlanRecord
    }
    $pr = ConvertTo-LifecyclePullRequest -PullRequest $Context.Payload.pull_request -Repository $Context.Repository
    if (Test-IgnoredForkPullRequest -PullRequest $pr) {
        return Get-ForkPullRequestPlan -PullRequest $pr
    }
    $issue = Get-BranchIssueNumber -Branch $pr.HeadBranch
    if (-not $issue) {
        return Get-MissingAssociationPlan -Subject "Pull request #$($pr.Number) branch '$($pr.HeadBranch)'"
    }
    if (Test-MergedPullRequest -PullRequest $pr) {
        return Get-MergedPullRequestPlan -Context $Context -PullRequest $pr -Issue $issue
    }
    $work = Merge-ActiveWork -Work (Get-ActiveWork -Context $Context) -EventPullRequest $pr
    $target = Get-AggregatedStatus -IssueNumber $issue -Branches $work.Branches -PullRequests $work.PullRequests
    $source = "pull request #$($pr.Number) $($Context.Payload.action)"
    return Get-PlanRecord -Intents (Get-IntentRecord -Issue $issue -Target $target -Source $source)
}

function Get-PlanningStatusId {
    param([string]$Repository, [string]$Name)

    if ($null -eq $script:PlanningStatuses) {
        $script:PlanningStatuses = @(Get-PlanningStatus -Repository $Repository)
    }
    $status = $script:PlanningStatuses | Where-Object Name -eq $Name | Select-Object -First 1
    if (-not $status) {
        throw (Get-FailureException -Kind 'Unavailable' -Message "Status '$Name' does not exist in repository $Repository.")
    }
    return $status.Id
}

function Invoke-IssueTargetUpdate {
    param([string]$Repository, $Issue, [string]$Target)

    if ($Issue.Status -ne $Target) {
        Invoke-IssueStatusMutation -IssueId $Issue.Id -StatusId (Get-PlanningStatusId -Repository $Repository -Name $Target)
    }
    if ($Target -eq 'Done') {
        Close-IssueAsCompleted -Repository $Repository -Number $Issue.Number
    }
}

function Invoke-LifecycleIntentUnguarded {
    param([string]$Repository, $Intent)

    $issue = Get-LifecycleIssue -Repository $Repository -Number $Intent.Issue
    if (-not $issue) {
        return Get-ResultRecord -Issue $Intent.Issue -Outcome Warning -Reason "#$($Intent.Issue) is not an issue in $Repository."
    }
    $decision = Get-StatusDecision -Issue $issue -Target $Intent.Target
    if ($decision.Outcome -ne 'Update') {
        return Get-ResultRecord -Issue $Intent.Issue -Outcome $decision.Outcome -Transition @{ From = $issue.Status } -Reason $decision.Reason
    }
    Invoke-IssueTargetUpdate -Repository $Repository -Issue $issue -Target $Intent.Target
    return Get-ResultRecord -Issue $Intent.Issue -Outcome Updated -Transition @{ From = $issue.Status; To = $Intent.Target } -Reason $Intent.Source
}

function Invoke-LifecycleIntent {
    param([string]$Repository, $Intent)

    try {
        return Invoke-LifecycleIntentUnguarded -Repository $Repository -Intent $Intent
    }
    catch {
        if ((Get-ExceptionKind -Exception $_.Exception) -eq 'Unexpected') {
            throw
        }
        return Get-ResultRecord -Issue $Intent.Issue -Outcome Warning -Reason $_.Exception.Message
    }
}

function Get-LifecyclePlan {
    param([Parameter(Mandatory)]$Context, [string]$EventName)

    switch ($EventName) {
        'create' { return Get-CreatePlan -Context $Context }
        'delete' { return Get-DeletePlan -Context $Context }
        'push' { return Get-PushPlan -Context $Context }
        { $_ -in 'pull_request', 'pull_request_target' } { return Get-PullRequestPlan -Context $Context }
        default { return Get-PlanRecord }
    }
}

function Invoke-IssueLifecycle {
    param([string]$EventName, $Payload, [string]$Repository)

    $script:PlanningStatuses = $null
    $context = Get-ContextRecord -Repository $Repository -Payload $Payload
    try {
        $plan = Get-LifecyclePlan -Context $context -EventName $EventName
    }
    catch {
        if ((Get-ExceptionKind -Exception $_.Exception) -eq 'Unexpected') {
            throw
        }
        return @(Get-ResultRecord -Outcome Warning -Reason $_.Exception.Message)
    }
    $applied = @($plan.Intents | Group-Object Issue | ForEach-Object { Invoke-LifecycleIntent -Repository $Repository -Intent $_.Group[0] })
    return @($plan.Results) + $applied
}
