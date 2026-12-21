BeforeAll {
    $root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
    $script:action = Get-Content -LiteralPath (Join-Path $root 'actions/issue-lifecycle/action.yml') -Raw
    $script:example = Get-Content -LiteralPath (Join-Path $root 'examples/IssueLifecycle.yml') -Raw
}

Describe 'issue-lifecycle action contract' {
    It 'is a composite action that runs a PowerShell file with the caller token' {
        $action | Should -Match '(?m)^\s+using: composite'
        $action | Should -Match 'github-token:\s+description:[^\n]+\s+required: false\s+default: \$\{\{ github\.token \}\}'
        $action | Should -Match 'GH_TOKEN: \$\{\{ inputs\.github-token \}\}'
        $action | Should -Match 'Invoke-IssueLifecycleCI\.ps1'
        $action | Should -Match 'GITHUB_STEP_SUMMARY'
    }

    It 'never checks out or executes pull request code' {
        $action | Should -Not -Match 'actions/checkout'
        $action | Should -Not -Match 'head\.sha|head\.ref'
    }

    It 'keeps the workflow YAML free of long inline scripts' {
        @($action -split '\r?\n').Count | Should -BeLessThan 45
    }

    It 'passes untrusted event data only through the event file, not through expressions' {
        $action | Should -Not -Match 'github\.event\.(pull_request|head_commit|ref)'
    }
}

Describe 'issue-lifecycle example caller' {
    It 'uses least-privilege permissions' {
        $example | Should -Match '(?ms)^permissions:\s+contents: read\s+issues: write\s+pull-requests: read'
        $example | Should -Not -Match 'contents: write'
    }

    It 'subscribes to the supported events, using pull_request_target for pull requests' {
        $example | Should -Match '(?m)^\s+push:'
        $example | Should -Match '(?m)^\s+create:'
        $example | Should -Match '(?m)^\s+delete:'
        $example | Should -Match '(?m)^\s+pull_request_target:'
        foreach ($type in 'opened', 'ready_for_review', 'converted_to_draft', 'reopened', 'closed', 'synchronize') {
            $example | Should -Match "(?m)^\s+- $type\s*$"
        }
    }

    It 'does not check out code and never cancels queued runs' {
        $example | Should -Not -Match 'actions/checkout'
        $example | Should -Match 'concurrency:'
        $example | Should -Match 'cancel-in-progress: false'
    }

    It 'scopes the concurrency group per subject so a closed pull request run is not replaced by unrelated events' {
        $example | Should -Match 'group: issue-lifecycle-\$\{\{ github\.repository \}\}-\$\{\{ github\.event\.pull_request\.number \|\| github\.event\.ref \|\| github\.ref \}\}'
        $example | Should -Not -Match 'group: issue-lifecycle-\$\{\{ github\.repository \}\}\s*$'
    }

    It 'ignores pushes to main and develop' {
        $example | Should -Match '(?ms)branches-ignore:\s*\n\s+- main\s*\n\s+- develop\s*\n'
    }

    It 'intentionally follows the develop branch so fixes apply without a release' {
        $example | Should -Match 'uses: stiwicourage/powershell-ci/actions/issue-lifecycle@develop\s*$'
    }
}
