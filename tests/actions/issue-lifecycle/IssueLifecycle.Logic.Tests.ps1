BeforeAll {
    $root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
    . (Join-Path $root 'actions/issue-lifecycle/IssueLifecycle.Logic.ps1')
}

Describe 'Get-BranchIssueNumber' {
    It 'extracts the issue from <Branch>' -ForEach @(
        @{ Branch = 'feature/123-automatic-status'; Expected = 123 }
        @{ Branch = 'fix/7-typo'; Expected = 7 }
        @{ Branch = 'bugfix/8-a'; Expected = 8 }
        @{ Branch = 'hotfix/9-a'; Expected = 9 }
        @{ Branch = 'chore/10-a'; Expected = 10 }
        @{ Branch = 'docs/11-a'; Expected = 11 }
        @{ Branch = 'refactor/12-a'; Expected = 12 }
        @{ Branch = 'test/13-a'; Expected = 13 }
        @{ Branch = 'refs/heads/feature/14-from-ref'; Expected = 14 }
    ) {
        Get-BranchIssueNumber -Branch $Branch | Should -Be $Expected
    }

    It 'returns nothing for malformed branch <Branch>' -ForEach @(
        @{ Branch = 'feature/abc-description' }
        @{ Branch = 'feature/123' }
        @{ Branch = 'feature/123-' }
        @{ Branch = 'feature/0-zero' }
        @{ Branch = 'release/5-x' }
        @{ Branch = 'main' }
        @{ Branch = '' }
        @{ Branch = 'xfeature/5-x' }
    ) {
        Get-BranchIssueNumber -Branch $Branch | Should -BeNullOrEmpty
    }
}

Describe 'Get-CommitIssueNumber' {
    It 'reads the Conventional Commit scope' {
        Get-CommitIssueNumber -Message 'feat(#123): add validation' | Should -Be @(123)
    }

    It 'reads a breaking scope' {
        Get-CommitIssueNumber -Message 'feat(#123)!: add validation' | Should -Be @(123)
    }

    It 'reads Refs lines from the body in addition to the scope' {
        $message = "feat(#123): add validation`n`nBody text.`n`nRefs #456`nRefs #789, #12"
        Get-CommitIssueNumber -Message $message | Should -Be @(123, 456, 789, 12)
    }

    It 'reads the scope when a commit hook prefixes the subject with the branch issue number' {
        Get-CommitIssueNumber -Message "#292 fix(#293): add validation`n`nRefs #294" | Should -Be @(293, 294)
    }

    It 'returns each issue once' {
        Get-CommitIssueNumber -Message "fix(#5): x`n`nRefs #5" | Should -Be @(5)
    }

    It 'ignores free-form mentions and scopes without an issue' -ForEach @(
        @{ Message = 'feat(api): add validation' }
        @{ Message = 'feat: mention #123 in subject' }
        @{ Message = "feat: x`n`nsee #44 and Closes #55" }
        @{ Message = 'feat(#abc): bad' }
        @{ Message = '' }
    ) {
        @(Get-CommitIssueNumber -Message $Message).Count | Should -Be 0
    }
}

Describe 'Test-MergeCommitMessage' {
    It 'detects <Message>' -ForEach @(
        @{ Message = 'Merge pull request #5 from o/feature/1-x'; Expected = $true }
        @{ Message = "Merge branch 'main' into feature/1-x"; Expected = $true }
        @{ Message = 'feat(#1): merge strategy docs'; Expected = $false }
    ) {
        Test-MergeCommitMessage -Message $Message | Should -Be $Expected
    }
}

Describe 'Get-AggregatedStatus' {
    BeforeAll {
        function Get-PrRecord { param([int]$Number, [string]$Branch, [bool]$Draft) [pscustomobject]@{ Number = $Number; HeadBranch = $Branch; IsDraft = $Draft } }
    }

    It 'is Todo without active work' {
        Get-AggregatedStatus -IssueNumber 1 -Branches @('feature/2-other') -PullRequests @() | Should -Be 'Todo'
    }

    It 'is In progress for an active branch' {
        Get-AggregatedStatus -IssueNumber 1 -Branches @('feature/1-a') | Should -Be 'In progress'
    }

    It 'is In progress for a draft pull request only' {
        Get-AggregatedStatus -IssueNumber 1 -PullRequests @(Get-PrRecord -Number 4 -Branch 'feature/1-a' -Draft $true) | Should -Be 'In progress'
    }

    It 'is In review when any pull request is ready, regardless of order' {
        $prs = @((Get-PrRecord -Number 4 -Branch 'feature/1-a' -Draft $true), (Get-PrRecord -Number 5 -Branch 'fix/1-b' -Draft $false))
        Get-AggregatedStatus -IssueNumber 1 -Branches @('feature/1-a') -PullRequests $prs | Should -Be 'In review'
    }

    It 'ignores pull requests of other issues' {
        Get-AggregatedStatus -IssueNumber 1 -PullRequests @(Get-PrRecord -Number 4 -Branch 'feature/2-a' -Draft $false) | Should -Be 'Todo'
    }
}

Describe 'Get-StatusDecision' {
    It 'skips terminal status <Status>' -ForEach @(@{ Status = 'Done' }, @{ Status = 'Not planned' }, @{ Status = 'Duplicate' }) {
        $issue = [pscustomobject]@{ State = 'OPEN'; Status = $Status }
        (Get-StatusDecision -Issue $issue -Target 'In progress').Outcome | Should -Be 'Skipped'
    }

    It 'updates an open issue already in Done when the target is Done so it can still be closed' {
        $issue = [pscustomobject]@{ State = 'OPEN'; Status = 'Done' }
        (Get-StatusDecision -Issue $issue -Target 'Done').Outcome | Should -Be 'Update'
    }

    It 'skips a closed issue in Done even when the target is Done' {
        $issue = [pscustomobject]@{ State = 'CLOSED'; Status = 'Done' }
        (Get-StatusDecision -Issue $issue -Target 'Done').Outcome | Should -Be 'Skipped'
    }

    It 'skips closed issues' {
        $issue = [pscustomobject]@{ State = 'CLOSED'; Status = 'Todo' }
        (Get-StatusDecision -Issue $issue -Target 'In progress').Outcome | Should -Be 'Skipped'
    }

    It 'is unchanged when the status already matches' {
        $issue = [pscustomobject]@{ State = 'OPEN'; Status = 'In progress' }
        (Get-StatusDecision -Issue $issue -Target 'In progress').Outcome | Should -Be 'Unchanged'
    }

    It 'updates open issues <Status>' -ForEach @(@{ Status = '' }, @{ Status = 'Todo' }, @{ Status = 'Backlog' }, @{ Status = 'In review' }) {
        $issue = [pscustomobject]@{ State = 'OPEN'; Status = $Status }
        (Get-StatusDecision -Issue $issue -Target 'In progress').Outcome | Should -Be 'Update'
    }
}

Describe 'Merge-ActiveWork' {
    BeforeAll {
        $script:work = [pscustomobject]@{
            Branches = @('feature/1-a', 'feature/2-b')
            PullRequests = @([pscustomobject]@{ Number = 4; HeadBranch = 'feature/1-a'; IsDraft = $true; IsOpen = $true })
        }
    }

    It 'adds an included and removes an excluded branch' {
        $merged = Merge-ActiveWork -Work $work -IncludeBranch 'fix/3-c' -ExcludeBranch 'feature/2-b'
        $merged.Branches | Should -Be @('feature/1-a', 'fix/3-c')
    }

    It 'replaces the event pull request with its current state' {
        $changed = [pscustomobject]@{ Number = 4; HeadBranch = 'feature/1-a'; IsDraft = $false; IsOpen = $true }
        $merged = Merge-ActiveWork -Work $work -EventPullRequest $changed
        $merged.PullRequests.Count | Should -Be 1
        $merged.PullRequests[0].IsDraft | Should -BeFalse
    }

    It 'drops a closed event pull request' {
        $closed = [pscustomobject]@{ Number = 4; HeadBranch = 'feature/1-a'; IsDraft = $false; IsOpen = $false }
        @((Merge-ActiveWork -Work $work -EventPullRequest $closed).PullRequests).Count | Should -Be 0
    }
}

Describe 'Get-ApiFailureKind' {
    It 'classifies "<Text>" as <Kind>' -ForEach @(
        @{ Text = 'gh: Resource not accessible by integration (HTTP 403)'; Kind = 'Permission' }
        @{ Text = 'HTTP 401: Bad credentials'; Kind = 'Permission' }
        @{ Text = "Field 'planningStatuses' doesn't exist on type 'Repository'"; Kind = 'Unavailable' }
        @{ Text = 'Cannot query field "status" on type "Issue"'; Kind = 'Unavailable' }
        @{ Text = 'HTTP 500: server exploded'; Kind = 'Unexpected' }
        @{ Text = ''; Kind = 'Unexpected' }
    ) {
        Get-ApiFailureKind -Text $Text | Should -Be $Kind
    }
}
