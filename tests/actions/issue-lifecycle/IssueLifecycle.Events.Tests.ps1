BeforeAll {
    $root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
    $dir = Join-Path $root 'actions/issue-lifecycle'
    . (Join-Path $dir 'IssueLifecycle.Logic.ps1')
    . (Join-Path $dir 'IssueLifecycle.GitHub.ps1')
    . (Join-Path $dir 'IssueLifecycle.Events.ps1')

    function ConvertTo-Payload { param($Data) $Data | ConvertTo-Json -Depth 10 | ConvertFrom-Json }

    function Get-PrPayload {
        param([string]$Action, [string]$Branch = 'feature/123-x', [bool]$Draft = $false, [bool]$Merged = $false, [string]$Base = 'main', [string]$HeadRepo = 'o/r')
        $state = if ($Action -eq 'closed') { 'closed' } else { 'open' }
        ConvertTo-Payload @{
            action = $Action
            repository = @{ default_branch = 'main' }
            pull_request = @{
                number = 50; state = $state; draft = $Draft; merged = $Merged
                head = @{ ref = $Branch; repo = @{ full_name = $HeadRepo } }
                base = @{ ref = $Base }
            }
        }
    }

    function Get-PushPayload {
        param([string]$Ref, [string[]]$Messages = @(), [bool]$Deleted = $false)
        ConvertTo-Payload @{
            ref = $Ref; deleted = $Deleted; repository = @{ default_branch = 'main' }
            commits = @($Messages | ForEach-Object { @{ message = $_ } })
        }
    }

    function Get-RefPayload {
        param([string]$RefType, [string]$Ref)
        ConvertTo-Payload @{ ref_type = $RefType; ref = $Ref; repository = @{ default_branch = 'main' } }
    }

    function Invoke-Event {
        param([string]$Name, $Payload)
        @(Invoke-IssueLifecycle -EventName $Name -Payload $Payload -Repository 'o/r')
    }

    function Add-Issue {
        param([int]$Number, [string]$Status = 'Todo', [string]$State = 'OPEN')
        $script:issues[$Number] = [pscustomobject]@{ Id = "I_$Number"; Number = $Number; State = $State; Status = $Status }
    }

    function Get-ActivePr {
        param([int]$Number, [string]$Branch, [bool]$Draft)
        [pscustomobject]@{ Number = $Number; HeadBranch = $Branch; IsDraft = $Draft; IsFork = $false; IsOpen = $true; Merged = $false }
    }

    function Invoke-ApiError {
        param([string]$Kind)
        throw (Get-FailureException -Kind $Kind -Message "simulated $Kind")
    }

    function Assert-StatusSet {
        param([string]$Status, [string]$ExpectedIssue = '', [int]$Times = 1)
        $script:wantedStatusId = "S-$Status"
        $script:wantedIssueId = $ExpectedIssue
        Should -Invoke Invoke-IssueStatusMutation -Times $Times -Exactly -ParameterFilter {
            $StatusId -eq $script:wantedStatusId -and (-not $script:wantedIssueId -or $IssueId -eq $script:wantedIssueId)
        }
    }

    function Assert-NoStatusChange {
        Should -Invoke Invoke-IssueStatusMutation -Times 0 -Exactly
    }
}

Describe 'Invoke-IssueLifecycle' {
    BeforeEach {
        $script:issues = @{}
        $script:branches = @()
        $script:openPrs = @()
        $script:branchPrs = @()
        $script:protected = @{}
        Mock Get-RepositoryBranchName { $script:branches }
        Mock Get-OpenPullRequest { $script:openPrs }
        Mock Get-BranchPullRequest { $script:branchPrs }
        Mock Test-BranchProtection { [bool]$script:protected[$Branch] }
        Mock Get-LifecycleIssue { $script:issues[$Number] }
        Mock Get-PlanningStatus { 'Draft', 'Backlog', 'Todo', 'In progress', 'In review', 'Done', 'Not planned', 'Duplicate' | ForEach-Object { [pscustomobject]@{ Id = "S-$_"; Name = $_ } } }
        Mock Invoke-IssueStatusMutation {}
        Mock Close-IssueAsCompleted {}
    }

    Describe 'branch created' {
        It 'sets an associated issue to In progress' {
            Add-Issue -Number 123 -Status 'Todo'
            $results = Invoke-Event -Name 'create' -Payload (Get-RefPayload -RefType 'branch' -Ref 'feature/123-automatic-status')
            Should -Invoke Invoke-IssueStatusMutation -Times 1 -Exactly -ParameterFilter { $IssueId -eq 'I_123' -and $StatusId -eq 'S-In progress' }
            $results[0].Outcome | Should -Be 'Updated'
            $results[0].From | Should -Be 'Todo'
            $results[0].To | Should -Be 'In progress'
        }

        It 'moves an issue without a status directly to In progress' {
            Add-Issue -Number 123 -Status ''
            Invoke-Event -Name 'create' -Payload (Get-RefPayload -RefType 'branch' -Ref 'feature/123-x') | Out-Null
            Assert-StatusSet -Status 'In progress'
        }

        It 'is idempotent for repeated events' {
            Add-Issue -Number 123 -Status 'In progress'
            $results = Invoke-Event -Name 'create' -Payload (Get-RefPayload -RefType 'branch' -Ref 'feature/123-x')
            Assert-NoStatusChange
            $results[0].Outcome | Should -Be 'Unchanged'
        }

        It 'never alters terminal status <Status>' -ForEach @(@{ Status = 'Done' }, @{ Status = 'Not planned' }, @{ Status = 'Duplicate' }) {
            Add-Issue -Number 123 -Status $Status
            $results = Invoke-Event -Name 'create' -Payload (Get-RefPayload -RefType 'branch' -Ref 'feature/123-x')
            Assert-NoStatusChange
            $results[0].Outcome | Should -Be 'Skipped'
        }

        It 'never alters a closed issue' {
            Add-Issue -Number 123 -Status 'Todo' -State 'CLOSED'
            (Invoke-Event -Name 'create' -Payload (Get-RefPayload -RefType 'branch' -Ref 'feature/123-x'))[0].Outcome | Should -Be 'Skipped'
            Assert-NoStatusChange
        }

        It 'reports a branch without an issue association as Info, not a warning' {
            $results = Invoke-Event -Name 'create' -Payload (Get-RefPayload -RefType 'branch' -Ref 'wip/no-issue')
            $results[0].Outcome | Should -Be 'Info'
            $results[0].Reason | Should -Match 'wip/no-issue'
            Should -Invoke Get-LifecycleIssue -Times 0 -Exactly
        }

        It 'ignores tag creation' {
            Invoke-Event -Name 'create' -Payload (Get-RefPayload -RefType 'tag' -Ref 'feature/123-x') | Should -BeNullOrEmpty
            Should -Invoke Get-LifecycleIssue -Times 0 -Exactly
        }

        It 'warns when the issue does not exist in this repository' {
            $results = Invoke-Event -Name 'create' -Payload (Get-RefPayload -RefType 'branch' -Ref 'feature/999-x')
            $results[0].Outcome | Should -Be 'Warning'
            Assert-NoStatusChange
        }

        It 'does not downgrade an issue that already has a ready pull request' {
            Add-Issue -Number 123 -Status 'In review'
            $script:openPrs = @(Get-ActivePr -Number 9 -Branch 'fix/123-other' -Draft $false)
            (Invoke-Event -Name 'create' -Payload (Get-RefPayload -RefType 'branch' -Ref 'feature/123-x'))[0].Outcome | Should -Be 'Unchanged'
            Assert-NoStatusChange
        }

        It 'resolves planning status ids once per run' {
            Add-Issue -Number 123 -Status 'Todo'
            Invoke-Event -Name 'create' -Payload (Get-RefPayload -RefType 'branch' -Ref 'feature/123-x') | Out-Null
            Should -Invoke Get-PlanningStatus -Times 1 -Exactly
        }
    }

    Describe 'push' {
        It 'self-heals the branch issue and every commit reference' {
            Add-Issue -Number 123 -Status 'Todo'
            Add-Issue -Number 456 -Status 'Backlog'
            Add-Issue -Number 789 -Status 'Todo'
            $messages = @('feat(#456): add validation', "fix: tweak`n`nRefs #789")
            $results = Invoke-Event -Name 'push' -Payload (Get-PushPayload -Ref 'refs/heads/feature/123-x' -Messages $messages)
            Assert-StatusSet -Status 'In progress' -Times 3
            Should -Invoke Get-PlanningStatus -Times 1 -Exactly
            @($results | Where-Object Outcome -eq 'Updated').Count | Should -Be 3
        }

        It 'ignores references in merge commits' {
            Add-Issue -Number 123 -Status 'Todo'
            Add-Issue -Number 999 -Status 'Todo'
            $messages = @("Merge branch 'main' into feature/123-x`n`nRefs #999")
            Invoke-Event -Name 'push' -Payload (Get-PushPayload -Ref 'refs/heads/feature/123-x' -Messages $messages) | Out-Null
            Should -Invoke Get-LifecycleIssue -Times 0 -Exactly -ParameterFilter { $Number -eq 999 }
            Assert-StatusSet -Status 'In progress'
        }

        It 'ignores direct commits to the default branch' {
            Add-Issue -Number 456 -Status 'Todo'
            $results = Invoke-Event -Name 'push' -Payload (Get-PushPayload -Ref 'refs/heads/main' -Messages @('feat(#456): direct'))
            Should -Invoke Get-LifecycleIssue -Times 0 -Exactly
            $results[0].Outcome | Should -Be 'Info'
        }

        It 'ignores direct commits to another protected branch' {
            Add-Issue -Number 456 -Status 'Todo'
            $script:protected['release/1'] = $true
            Invoke-Event -Name 'push' -Payload (Get-PushPayload -Ref 'refs/heads/release/1' -Messages @('feat(#456): direct')) | Out-Null
            Should -Invoke Get-LifecycleIssue -Times 0 -Exactly
        }

        It 'processes unprotected branches without an association via commit references' {
            Add-Issue -Number 456 -Status 'Todo'
            Invoke-Event -Name 'push' -Payload (Get-PushPayload -Ref 'refs/heads/develop' -Messages @('feat(#456): x')) | Out-Null
            Assert-StatusSet -Status 'In progress' -ExpectedIssue 'I_456'
        }

        It 'reports Info when neither branch nor commits reference an issue' {
            $results = Invoke-Event -Name 'push' -Payload (Get-PushPayload -Ref 'refs/heads/dev' -Messages @('chore: x'))
            $results[0].Outcome | Should -Be 'Info'
        }

        It 'ignores tag pushes and branch deletion pushes' {
            Invoke-Event -Name 'push' -Payload (Get-PushPayload -Ref 'refs/tags/1.0.0') | Should -BeNullOrEmpty
            Invoke-Event -Name 'push' -Payload (Get-PushPayload -Ref 'refs/heads/feature/123-x' -Deleted $true) | Should -BeNullOrEmpty
            Should -Invoke Get-LifecycleIssue -Times 0 -Exactly
        }

        It 'keeps In review when a ready pull request exists for the issue' {
            Add-Issue -Number 123 -Status 'In review'
            $script:openPrs = @(Get-ActivePr -Number 9 -Branch 'feature/123-x' -Draft $false)
            Invoke-Event -Name 'push' -Payload (Get-PushPayload -Ref 'refs/heads/feature/123-x' -Messages @('feat(#123): more')) | Out-Null
            Assert-NoStatusChange
        }

        It 'skips terminal issues but still updates the others' {
            Add-Issue -Number 123 -Status 'Done'
            Add-Issue -Number 456 -Status 'Todo'
            $results = Invoke-Event -Name 'push' -Payload (Get-PushPayload -Ref 'refs/heads/feature/123-x' -Messages @('feat(#456): x'))
            Should -Invoke Invoke-IssueStatusMutation -Times 1 -Exactly -ParameterFilter { $IssueId -eq 'I_456' }
            ($results | Where-Object Issue -eq 123).Outcome | Should -Be 'Skipped'
        }
    }

    Describe 'branch deleted' {
        It 'sets Todo when nothing else is active' {
            Add-Issue -Number 123 -Status 'In progress'
            Invoke-Event -Name 'delete' -Payload (Get-RefPayload -RefType 'branch' -Ref 'feature/123-x') | Out-Null
            Assert-StatusSet -Status 'Todo'
        }

        It 'excludes the deleted branch even when the API still lists it' {
            Add-Issue -Number 123 -Status 'In progress'
            $script:branches = @('feature/123-x')
            Invoke-Event -Name 'delete' -Payload (Get-RefPayload -RefType 'branch' -Ref 'feature/123-x') | Out-Null
            Assert-StatusSet -Status 'Todo'
        }

        It 'makes no change after a merged pull request' {
            Add-Issue -Number 123 -Status 'In progress'
            $script:branchPrs = @([pscustomobject]@{ Number = 3; IsOpen = $false; Merged = $true })
            Invoke-Event -Name 'delete' -Payload (Get-RefPayload -RefType 'branch' -Ref 'feature/123-x') | Out-Null
            Assert-NoStatusChange
        }

        It 'cannot move a completed issue back to Todo' {
            Add-Issue -Number 123 -Status 'Done' -State 'CLOSED'
            $results = Invoke-Event -Name 'delete' -Payload (Get-RefPayload -RefType 'branch' -Ref 'feature/123-x')
            Assert-NoStatusChange
            $results | Where-Object Outcome -eq 'Updated' | Should -BeNullOrEmpty
        }

        It 'recalculates from another active branch instead of using Todo' {
            Add-Issue -Number 123 -Status 'In review'
            $script:branches = @('fix/123-other')
            Invoke-Event -Name 'delete' -Payload (Get-RefPayload -RefType 'branch' -Ref 'feature/123-x') | Out-Null
            Assert-StatusSet -Status 'In progress'
        }

        It 'keeps In review while another ready pull request is open' {
            Add-Issue -Number 123 -Status 'In review'
            $script:openPrs = @(Get-ActivePr -Number 9 -Branch 'fix/123-other' -Draft $false)
            Invoke-Event -Name 'delete' -Payload (Get-RefPayload -RefType 'branch' -Ref 'feature/123-x') | Out-Null
            Assert-NoStatusChange
        }

        It 'reports Info for a branch without an association and ignores tags' {
            (Invoke-Event -Name 'delete' -Payload (Get-RefPayload -RefType 'branch' -Ref 'misc'))[0].Outcome | Should -Be 'Info'
            Invoke-Event -Name 'delete' -Payload (Get-RefPayload -RefType 'tag' -Ref 'feature/1-x') | Should -BeNullOrEmpty
        }
    }

    Describe 'pull request events' -ForEach @(@{ EventName = 'pull_request' }, @{ EventName = 'pull_request_target' }) {
        It 'sets a draft pull request to In progress (<EventName>)' {
            Add-Issue -Number 123 -Status 'Todo'
            Invoke-Event -Name $EventName -Payload (Get-PrPayload -Action 'opened' -Draft $true) | Out-Null
            Assert-StatusSet -Status 'In progress'
        }

        It 'sets a ready pull request to In review (<EventName>)' {
            Add-Issue -Number 123 -Status 'In progress'
            Invoke-Event -Name $EventName -Payload (Get-PrPayload -Action 'ready_for_review') | Out-Null
            Assert-StatusSet -Status 'In review'
        }
    }

    Describe 'pull request lifecycle' {
        It 'recalculates a reopened ready pull request' {
            Add-Issue -Number 123 -Status 'Todo'
            Invoke-Event -Name 'pull_request' -Payload (Get-PrPayload -Action 'reopened') | Out-Null
            Assert-StatusSet -Status 'In review'
        }

        It 'recalculates a reopened draft pull request' {
            Add-Issue -Number 123 -Status 'Todo'
            Invoke-Event -Name 'pull_request' -Payload (Get-PrPayload -Action 'reopened' -Draft $true) | Out-Null
            Assert-StatusSet -Status 'In progress'
        }

        It 'keeps In review on conversion to draft while another ready pull request exists' {
            Add-Issue -Number 123 -Status 'In review'
            $script:openPrs = @(Get-ActivePr -Number 9 -Branch 'fix/123-other' -Draft $false)
            Invoke-Event -Name 'pull_request' -Payload (Get-PrPayload -Action 'converted_to_draft' -Draft $true) | Out-Null
            Assert-NoStatusChange
        }

        It 'moves back to In progress on conversion to draft when nothing else is ready' {
            Add-Issue -Number 123 -Status 'In review'
            Invoke-Event -Name 'pull_request' -Payload (Get-PrPayload -Action 'converted_to_draft' -Draft $true) | Out-Null
            Assert-StatusSet -Status 'In progress'
        }

        It 'is idempotent on synchronize' {
            Add-Issue -Number 123 -Status 'In review'
            $results = Invoke-Event -Name 'pull_request' -Payload (Get-PrPayload -Action 'synchronize')
            Assert-NoStatusChange
            $results[0].Outcome | Should -Be 'Unchanged'
        }

        It 'closing without merge keeps In progress while the branch remains' {
            Add-Issue -Number 123 -Status 'In review'
            $script:branches = @('feature/123-x')
            Invoke-Event -Name 'pull_request' -Payload (Get-PrPayload -Action 'closed') | Out-Null
            Assert-StatusSet -Status 'In progress'
        }

        It 'closing without merge returns to Todo when nothing remains' {
            Add-Issue -Number 123 -Status 'In review'
            Invoke-Event -Name 'pull_request' -Payload (Get-PrPayload -Action 'closed') | Out-Null
            Assert-StatusSet -Status 'Todo'
        }

        It 'closing without merge keeps In review when another ready pull request remains' {
            Add-Issue -Number 123 -Status 'In review'
            $script:openPrs = @((Get-ActivePr -Number 50 -Branch 'feature/123-x' -Draft $false), (Get-ActivePr -Number 9 -Branch 'fix/123-other' -Draft $false))
            Invoke-Event -Name 'pull_request' -Payload (Get-PrPayload -Action 'closed') | Out-Null
            Assert-NoStatusChange
        }

        It 'completes an open issue already in Done when the merge is replayed after a failed close' {
            Add-Issue -Number 123 -Status 'Done'
            $results = Invoke-Event -Name 'pull_request' -Payload (Get-PrPayload -Action 'closed' -Merged $true)
            Should -Invoke Close-IssueAsCompleted -Times 1 -Exactly
            Assert-NoStatusChange
            $results[0].Outcome | Should -Be 'Updated'
            $results[0].To | Should -Be 'Done'
        }

        It 'does not close an open Done issue for a non-Done target' {
            Add-Issue -Number 123 -Status 'Done'
            Invoke-Event -Name 'create' -Payload (Get-RefPayload -RefType 'branch' -Ref 'feature/123-x') | Out-Null
            Should -Invoke Close-IssueAsCompleted -Times 0 -Exactly
        }

        It 'merging into a protected target closes the issue as Done' {
            Add-Issue -Number 123 -Status 'In review'
            $results = Invoke-Event -Name 'pull_request' -Payload (Get-PrPayload -Action 'closed' -Merged $true)
            Should -Invoke Invoke-IssueStatusMutation -Times 1 -Exactly -ParameterFilter { $StatusId -eq 'S-Done' -and $IssueId -eq 'I_123' }
            Should -Invoke Close-IssueAsCompleted -Times 1 -Exactly -ParameterFilter { $Number -eq 123 -and $Repository -eq 'o/r' }
            $results[0].To | Should -Be 'Done'
        }

        It 'merging into a non-default protected branch also completes the issue' {
            Add-Issue -Number 123 -Status 'In review'
            $script:protected['release/1'] = $true
            Invoke-Event -Name 'pull_request' -Payload (Get-PrPayload -Action 'closed' -Merged $true -Base 'release/1') | Out-Null
            Should -Invoke Close-IssueAsCompleted -Times 1 -Exactly
        }

        It 'merging into an unprotected target sets In progress without closing' {
            Add-Issue -Number 123 -Status 'In review'
            Invoke-Event -Name 'pull_request' -Payload (Get-PrPayload -Action 'closed' -Merged $true -Base 'develop') | Out-Null
            Assert-StatusSet -Status 'In progress'
            Should -Invoke Close-IssueAsCompleted -Times 0 -Exactly
        }

        It 'merging into an unprotected target retains In progress' {
            Add-Issue -Number 123 -Status 'In progress'
            Invoke-Event -Name 'pull_request' -Payload (Get-PrPayload -Action 'closed' -Merged $true -Base 'develop') | Out-Null
            Assert-NoStatusChange
        }

        It 'does not touch a terminal issue when merging into a protected target' {
            Add-Issue -Number 123 -Status 'Done' -State 'CLOSED'
            $results = Invoke-Event -Name 'pull_request' -Payload (Get-PrPayload -Action 'closed' -Merged $true)
            Should -Invoke Close-IssueAsCompleted -Times 0 -Exactly
            $results[0].Outcome | Should -Be 'Skipped'
        }

        It 'only completes the branch-associated issue, not other referenced issues' {
            Add-Issue -Number 123 -Status 'In review'
            Add-Issue -Number 456 -Status 'In progress'
            Invoke-Event -Name 'pull_request' -Payload (Get-PrPayload -Action 'closed' -Merged $true) | Out-Null
            Should -Invoke Get-LifecycleIssue -Times 0 -Exactly -ParameterFilter { $Number -eq 456 }
        }

        It 'reports Info for a pull request branch without an association' {
            $results = Invoke-Event -Name 'pull_request' -Payload (Get-PrPayload -Action 'opened' -Branch 'patch-1')
            $results[0].Outcome | Should -Be 'Info'
            $results[0].Reason | Should -Match 'patch-1'
        }

        It 'ignores unrelated actions' {
            Invoke-Event -Name 'pull_request' -Payload (Get-PrPayload -Action 'labeled') | Should -BeNullOrEmpty
            Should -Invoke Get-LifecycleIssue -Times 0 -Exactly
        }

        It 'checks protection of the merge target before applying merge rules' {
            Add-Issue -Number 123 -Status 'In review'
            Invoke-Event -Name 'pull_request' -Payload (Get-PrPayload -Action 'closed' -Merged $true -Base 'develop') | Out-Null
            Should -Invoke Test-BranchProtection -Times 1 -Exactly -ParameterFilter { $Branch -eq 'develop' }
        }
    }

    Describe 'fork pull requests' {
        It 'ignores <Action> fork pull request events with an Info outcome' -ForEach @(
            @{ Action = 'opened'; Merged = $false }, @{ Action = 'ready_for_review'; Merged = $false },
            @{ Action = 'converted_to_draft'; Merged = $false }, @{ Action = 'closed'; Merged = $false }
        ) {
            Add-Issue -Number 123 -Status 'In progress'
            $results = Invoke-Event -Name 'pull_request_target' -Payload (Get-PrPayload -Action $Action -HeadRepo 'fork/r')
            $results[0].Outcome | Should -Be 'Info'
            $results[0].Reason | Should -Match 'fork'
            Assert-NoStatusChange
            Should -Invoke Get-LifecycleIssue -Times 0 -Exactly
        }

        It 'does not count an open fork pull request as active work for the same issue' {
            Add-Issue -Number 123 -Status 'In progress'
            $fork = Get-ActivePr -Number 77 -Branch 'feature/123-x' -Draft $false
            $fork.IsFork = $true
            $script:openPrs = @($fork)
            $script:branches = @('feature/123-x')
            Invoke-Event -Name 'create' -Payload (Get-RefPayload -RefType 'branch' -Ref 'feature/123-x') | Out-Null
            Assert-NoStatusChange
        }

        It 'completes the issue when a fork pull request merges into a protected target' {
            Add-Issue -Number 123 -Status 'In review'
            Invoke-Event -Name 'pull_request_target' -Payload (Get-PrPayload -Action 'closed' -Merged $true -HeadRepo 'fork/r') | Out-Null
            Should -Invoke Close-IssueAsCompleted -Times 1 -Exactly
        }
    }

    Describe 'multiple active branches and pull requests' {
        It 'keeps In progress when one of several pull requests closes and a draft remains' {
            Add-Issue -Number 123 -Status 'In review'
            $script:openPrs = @((Get-ActivePr -Number 50 -Branch 'feature/123-x' -Draft $false), (Get-ActivePr -Number 9 -Branch 'fix/123-other' -Draft $true))
            Invoke-Event -Name 'pull_request' -Payload (Get-PrPayload -Action 'closed') | Out-Null
            Assert-StatusSet -Status 'In progress'
        }

        It 'does not let a draft event downgrade another ready pull request' {
            Add-Issue -Number 123 -Status 'In review'
            $script:openPrs = @((Get-ActivePr -Number 50 -Branch 'feature/123-x' -Draft $true), (Get-ActivePr -Number 9 -Branch 'fix/123-other' -Draft $false))
            Invoke-Event -Name 'pull_request' -Payload (Get-PrPayload -Action 'synchronize' -Draft $true) | Out-Null
            Assert-NoStatusChange
        }
    }

    Describe 'API failures' {
        It 'warns instead of failing on missing permissions' {
            Add-Issue -Number 123 -Status 'Todo'
            Mock Invoke-IssueStatusMutation { Invoke-ApiError -Kind 'Permission' }
            $results = Invoke-Event -Name 'create' -Payload (Get-RefPayload -RefType 'branch' -Ref 'feature/123-x')
            $results[0].Outcome | Should -Be 'Warning'
            $results[0].Reason | Should -Match 'simulated Permission'
        }

        It 'warns when issue status functionality is unavailable' {
            Add-Issue -Number 123 -Status 'Todo'
            Mock Get-PlanningStatus { Invoke-ApiError -Kind 'Unavailable' }
            (Invoke-Event -Name 'create' -Payload (Get-RefPayload -RefType 'branch' -Ref 'feature/123-x'))[0].Outcome | Should -Be 'Warning'
        }

        It 'warns when the repository lacks the required status' {
            Add-Issue -Number 123 -Status 'Todo'
            Mock Get-PlanningStatus { [pscustomobject]@{ Id = 'S1'; Name = 'Todo' } }
            $results = Invoke-Event -Name 'create' -Payload (Get-RefPayload -RefType 'branch' -Ref 'feature/123-x')
            $results[0].Outcome | Should -Be 'Warning'
            $results[0].Reason | Should -Match 'In progress'
        }

        It 'continues with other issues after a warning' {
            Add-Issue -Number 123 -Status 'Todo'
            Add-Issue -Number 456 -Status 'Todo'
            Mock Get-LifecycleIssue { if ($Number -eq 123) { Invoke-ApiError -Kind 'Permission' } else { $script:issues[$Number] } }
            $results = Invoke-Event -Name 'push' -Payload (Get-PushPayload -Ref 'refs/heads/feature/123-x' -Messages @('feat(#456): x'))
            ($results | Where-Object Issue -eq 123).Outcome | Should -Be 'Warning'
            ($results | Where-Object Issue -eq 456).Outcome | Should -Be 'Updated'
        }

        It 'warns when branch protection cannot be read' {
            Mock Test-BranchProtection { Invoke-ApiError -Kind 'Permission' }
            $results = Invoke-Event -Name 'pull_request' -Payload (Get-PrPayload -Action 'closed' -Merged $true -Base 'develop')
            $results[0].Outcome | Should -Be 'Warning'
        }

        It 'fails explicitly on unexpected errors' {
            Add-Issue -Number 123 -Status 'Todo'
            Mock Invoke-IssueStatusMutation { Invoke-ApiError -Kind 'Unexpected' }
            { Invoke-Event -Name 'create' -Payload (Get-RefPayload -RefType 'branch' -Ref 'feature/123-x') } | Should -Throw '*simulated Unexpected*'
        }

        It 'fails explicitly on unexpected listing errors' {
            Mock Get-RepositoryBranchName { throw 'boom' }
            { Invoke-Event -Name 'create' -Payload (Get-RefPayload -RefType 'branch' -Ref 'feature/123-x') } | Should -Throw '*boom*'
        }
    }

    Describe 'unsupported events' {
        It 'ignores <Name>' -ForEach @(@{ Name = 'issues' }, @{ Name = 'workflow_dispatch' }) {
            Invoke-Event -Name $Name -Payload (Get-RefPayload -RefType 'branch' -Ref 'feature/123-x') | Should -BeNullOrEmpty
        }
    }
}
