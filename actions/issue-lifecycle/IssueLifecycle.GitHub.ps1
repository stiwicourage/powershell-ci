Set-StrictMode -Version Latest

# Thin GitHub API adapter. Tests mock these functions (or Invoke-GhCli) instead of calling GitHub.

function Invoke-GhCli {
    param([string[]]$Arguments)

    $output = & gh @Arguments 2>&1
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($output -join "`n") }
}

function Get-FailureException {
    param([string]$Kind, [string]$Message)

    $exception = [System.InvalidOperationException]::new($Message)
    $exception.Data['Kind'] = $Kind
    return $exception
}

function Get-ExceptionKind {
    param([Parameter(Mandatory)][System.Exception]$Exception)

    if ($Exception.Data.Contains('Kind')) {
        return [string]$Exception.Data['Kind']
    }
    return 'Unexpected'
}

function Invoke-GitHubApi {
    param([string[]]$Arguments)

    $result = Invoke-GhCli -Arguments $Arguments
    if ($result.ExitCode -ne 0) {
        throw (Get-FailureException -Kind (Get-ApiFailureKind -Text $result.Output) -Message "GitHub API call failed: $($result.Output)")
    }
    return $result.Output
}

function Invoke-GitHubGraphQl {
    param([string]$Query, [hashtable]$Variables = @{})

    $arguments = @('api', 'graphql', '-f', "query=$Query")
    foreach ($name in $Variables.Keys) {
        $flag = if ($Variables[$name] -is [int]) { '-F' } else { '-f' }
        $arguments += @($flag, "$name=$($Variables[$name])")
    }
    return (Invoke-GitHubApi -Arguments $arguments) | ConvertFrom-Json
}

function Split-Repository {
    param([string]$Repository)

    $owner, $name = $Repository -split '/', 2
    return [pscustomobject]@{ Owner = $owner; Name = $name }
}

function Test-BranchProtection {
    param([string]$Repository, [string]$Branch)

    $path = "repos/$Repository/branches/$([uri]::EscapeDataString($Branch))"
    $branchInfo = Invoke-GitHubApi -Arguments @('api', $path) | ConvertFrom-Json
    return [bool]$branchInfo.protected
}

function Get-RepositoryBranchName {
    param([string]$Repository)

    $text = Invoke-GitHubApi -Arguments @('api', "repos/$Repository/branches?per_page=100", '--paginate', '--jq', '.[].name')
    return @($text -split '\r?\n' | Where-Object { $_ })
}

function ConvertTo-LifecyclePullRequest {
    param($PullRequest, [string]$Repository)

    $headRepo = Get-OptionalValue -Object $PullRequest.head -Name 'repo'
    $headName = if ($headRepo) { $headRepo.full_name } else { '' }
    $merged = (Get-OptionalValue -Object $PullRequest -Name 'merged') -or (Get-OptionalValue -Object $PullRequest -Name 'merged_at')
    return [pscustomobject]@{
        Number = [int]$PullRequest.number
        HeadBranch = [string]$PullRequest.head.ref
        IsDraft = [bool](Get-OptionalValue -Object $PullRequest -Name 'draft')
        IsFork = $headName -ne $Repository
        IsOpen = $PullRequest.state -eq 'open'
        Merged = [bool]$merged
    }
}

function Read-PullRequestLine {
    param([string]$Text, [string]$Repository)

    return @($Text -split '\r?\n' | Where-Object { $_ } | ForEach-Object {
            ConvertTo-LifecyclePullRequest -PullRequest ($_ | ConvertFrom-Json) -Repository $Repository
        })
}

function Get-OpenPullRequest {
    param([string]$Repository)

    $text = Invoke-GitHubApi -Arguments @('api', "repos/$Repository/pulls?state=open&per_page=100", '--paginate', '--jq', '.[] | tojson')
    return Read-PullRequestLine -Text $text -Repository $Repository
}

function Get-BranchPullRequest {
    param([string]$Repository, [string]$Branch)

    $owner = (Split-Repository -Repository $Repository).Owner
    $head = [uri]::EscapeDataString("${owner}:$Branch")
    $text = Invoke-GitHubApi -Arguments @('api', "repos/$Repository/pulls?state=all&head=$head&per_page=100", '--paginate', '--jq', '.[] | tojson')
    return Read-PullRequestLine -Text $text -Repository $Repository
}

function Get-LifecycleIssue {
    param([string]$Repository, [int]$Number)

    $parts = Split-Repository -Repository $Repository
    $query = 'query($owner:String!,$name:String!,$number:Int!){repository(owner:$owner,name:$name){issueOrPullRequest(number:$number){__typename ... on Issue{id number state status{name}}}}}'
    $response = Invoke-GitHubGraphQl -Query $query -Variables @{ owner = $parts.Owner; name = $parts.Name; number = $Number }
    $node = $response.data.repository.issueOrPullRequest
    if (-not $node -or $node.__typename -ne 'Issue') {
        return $null
    }
    $status = if ($node.status) { [string]$node.status.name } else { '' }
    return [pscustomobject]@{ Id = [string]$node.id; Number = [int]$node.number; State = [string]$node.state; Status = $status }
}

function Get-PlanningStatus {
    param([string]$Repository)

    $parts = Split-Repository -Repository $Repository
    $query = 'query($owner:String!,$name:String!){repository(owner:$owner,name:$name){planningStatuses(first:50){nodes{id name}}}}'
    $response = Invoke-GitHubGraphQl -Query $query -Variables @{ owner = $parts.Owner; name = $parts.Name }
    return @($response.data.repository.planningStatuses.nodes | ForEach-Object { [pscustomobject]@{ Id = [string]$_.id; Name = [string]$_.name } })
}

function Invoke-IssueStatusMutation {
    param([string]$IssueId, [string]$StatusId)

    $query = 'mutation($issueId:ID!,$statusId:ID!){setIssueStatus(input:{issueId:$issueId,statusId:$statusId}){clientMutationId}}'
    $null = Invoke-GitHubGraphQl -Query $query -Variables @{ issueId = $IssueId; statusId = $StatusId }
}

function Close-IssueAsCompleted {
    param([string]$Repository, [int]$Number)

    $null = Invoke-GitHubApi -Arguments @('api', '--method', 'PATCH', "repos/$Repository/issues/$Number", '-f', 'state=closed', '-f', 'state_reason=completed')
}
