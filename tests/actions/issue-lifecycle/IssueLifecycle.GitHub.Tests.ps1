BeforeAll {
    $root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
    . (Join-Path $root 'actions/issue-lifecycle/IssueLifecycle.Logic.ps1')
    . (Join-Path $root 'actions/issue-lifecycle/IssueLifecycle.GitHub.ps1')

    function Get-GhResult { param([int]$ExitCode = 0, [string]$Output = '') [pscustomobject]@{ ExitCode = $ExitCode; Output = $Output } }
}

Describe 'Invoke-GitHubApi' {
    It 'returns the output on success' {
        Mock Invoke-GhCli { Get-GhResult -Output 'ok' }
        Invoke-GitHubApi -Arguments @('api', 'x') | Should -Be 'ok'
    }

    It 'throws a <Kind> failure for "<Output>"' -ForEach @(
        @{ Kind = 'Permission'; Output = 'Resource not accessible by integration (HTTP 403)' }
        @{ Kind = 'Unavailable'; Output = "Field 'planningStatuses' doesn't exist on type 'Repository'" }
        @{ Kind = 'Unexpected'; Output = 'HTTP 500' }
    ) {
        Mock Invoke-GhCli { Get-GhResult -ExitCode 1 -Output $Output }
        $caught = $null
        try { Invoke-GitHubApi -Arguments @('api', 'x') } catch { $caught = $_.Exception }
        $caught | Should -Not -BeNullOrEmpty
        Get-ExceptionKind -Exception $caught | Should -Be $Kind
        $caught.Message | Should -Match 'GitHub API call failed'
    }
}

Describe 'Get-LifecycleIssue' {
    It 'maps the GraphQL issue and its native status' {
        Mock Invoke-GhCli { Get-GhResult -Output '{"data":{"repository":{"issueOrPullRequest":{"__typename":"Issue","id":"I_1","number":5,"state":"OPEN","status":{"name":"Todo"}}}}}' }
        $issue = Get-LifecycleIssue -Repository 'o/r' -Number 5
        $issue.Id | Should -Be 'I_1'
        $issue.Status | Should -Be 'Todo'
        $issue.State | Should -Be 'OPEN'
        Should -Invoke Invoke-GhCli -ParameterFilter { $Arguments -contains '-F' -and $Arguments -contains 'number=5' -and $Arguments -contains 'owner=o' }
    }

    It 'maps a missing status to an empty string' {
        Mock Invoke-GhCli { Get-GhResult -Output '{"data":{"repository":{"issueOrPullRequest":{"__typename":"Issue","id":"I_1","number":5,"state":"OPEN","status":null}}}}' }
        (Get-LifecycleIssue -Repository 'o/r' -Number 5).Status | Should -Be ''
    }

    It 'returns nothing for a pull request number' {
        Mock Invoke-GhCli { Get-GhResult -Output '{"data":{"repository":{"issueOrPullRequest":{"__typename":"PullRequest"}}}}' }
        Get-LifecycleIssue -Repository 'o/r' -Number 5 | Should -BeNullOrEmpty
    }

    It 'returns nothing when the number does not exist' {
        Mock Invoke-GhCli { Get-GhResult -Output '{"data":{"repository":{"issueOrPullRequest":null}}}' }
        Get-LifecycleIssue -Repository 'o/r' -Number 5 | Should -BeNullOrEmpty
    }
}

Describe 'Get-PlanningStatus' {
    It 'resolves status ids by name from the repository' {
        Mock Invoke-GhCli { Get-GhResult -Output '{"data":{"repository":{"planningStatuses":{"nodes":[{"id":"S1","name":"Todo"},{"id":"S2","name":"In progress"}]}}}}' }
        $statuses = Get-PlanningStatus -Repository 'o/r'
        ($statuses | Where-Object Name -eq 'In progress').Id | Should -Be 'S2'
        $statuses.Count | Should -Be 2
    }
}

Describe 'Invoke-IssueStatusMutation and Close-IssueAsCompleted' {
    It 'sends the setIssueStatus mutation with the ids' {
        Mock Invoke-GhCli { Get-GhResult -Output '{"data":{}}' }
        Invoke-IssueStatusMutation -IssueId 'I_1' -StatusId 'S2'
        Should -Invoke Invoke-GhCli -ParameterFilter {
            ($Arguments -join ' ') -match 'setIssueStatus' -and $Arguments -contains 'issueId=I_1' -and $Arguments -contains 'statusId=S2'
        }
    }

    It 'closes the issue as completed' {
        Mock Invoke-GhCli { Get-GhResult }
        Close-IssueAsCompleted -Repository 'o/r' -Number 9
        Should -Invoke Invoke-GhCli -ParameterFilter {
            $Arguments -contains 'repos/o/r/issues/9' -and $Arguments -contains 'state_reason=completed' -and $Arguments -contains 'PATCH'
        }
    }
}

Describe 'Branch and pull request queries' {
    It 'reads branch protection' -ForEach @(@{ Json = '{"protected":true}'; Expected = $true }, @{ Json = '{"protected":false}'; Expected = $false }) {
        Mock Invoke-GhCli { Get-GhResult -Output $Json }
        Test-BranchProtection -Repository 'o/r' -Branch 'release/1' | Should -Be $Expected
    }

    It 'lists branch names' {
        Mock Invoke-GhCli { Get-GhResult -Output "main`nfeature/1-a" }
        Get-RepositoryBranchName -Repository 'o/r' | Should -Be @('main', 'feature/1-a')
    }

    It 'converts open pull requests and flags forks and drafts' {
        $same = '{"number":1,"state":"open","draft":true,"merged_at":null,"head":{"ref":"feature/1-a","repo":{"full_name":"o/r"}}}'
        $fork = '{"number":2,"state":"open","draft":false,"merged_at":null,"head":{"ref":"feature/2-b","repo":{"full_name":"x/r"}}}'
        Mock Invoke-GhCli { Get-GhResult -Output "$same`n$fork" }
        $prs = Get-OpenPullRequest -Repository 'o/r'
        $prs.Count | Should -Be 2
        $prs[0].IsDraft | Should -BeTrue
        $prs[0].IsFork | Should -BeFalse
        $prs[1].IsFork | Should -BeTrue
        $prs[1].HeadBranch | Should -Be 'feature/2-b'
    }

    It 'reports merged pull requests of a branch' {
        Mock Invoke-GhCli { Get-GhResult -Output '{"number":3,"state":"closed","draft":false,"merged_at":"2026-01-01T00:00:00Z","head":{"ref":"feature/1-a","repo":{"full_name":"o/r"}}}' }
        $prs = Get-BranchPullRequest -Repository 'o/r' -Branch 'feature/1-a'
        $prs[0].Merged | Should -BeTrue
        $prs[0].IsOpen | Should -BeFalse
    }

    It 'treats a deleted fork repository as a fork' {
        $payload = '{"number":4,"state":"open","draft":false,"merged":false,"head":{"ref":"feature/4-a","repo":null}}' | ConvertFrom-Json
        (ConvertTo-LifecyclePullRequest -PullRequest $payload -Repository 'o/r').IsFork | Should -BeTrue
    }
}
