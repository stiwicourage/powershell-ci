BeforeAll {
    $root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
    $script:actionDir = Join-Path $root 'actions/issue-lifecycle'
    . (Join-Path $actionDir 'IssueLifecycle.Logic.ps1')
    . (Join-Path $actionDir 'IssueLifecycle.Summary.ps1')

    function Invoke-WithStubGh {
        param([string]$Message)
        $stub = Join-Path $script:bin 'gh'
        "#!/bin/sh`necho '$Message' >&2`nexit 1`n" | Set-Content -LiteralPath $stub -NoNewline
        chmod +x $stub
        $env:PATH = "$($script:bin)$([IO.Path]::PathSeparator)$env:PATH"
        $entry = Join-Path $script:actionDir 'Invoke-IssueLifecycleCI.ps1'
        # Run in-process so the entry script and the gh adapter count towards coverage.
        $exitCode = 0
        try {
            $output = & $entry -EventName create -EventPath $script:eventPath -Repository 'o/r' -SummaryPath $script:summary *>&1
        }
        catch {
            $exitCode = 1
            $output = $_.Exception.Message
        }
        [pscustomobject]@{ ExitCode = $exitCode; Output = ($output -join "`n") }
    }

    $script:results = @(
        Get-ResultRecord -Issue 123 -Outcome Updated -Transition @{ From = 'Todo'; To = 'In progress' } -Reason 'branch feature/123-x'
        Get-ResultRecord -Issue 456 -Outcome Skipped -Reason 'issue is terminal (Done)'
        Get-ResultRecord -Outcome Warning -Reason 'Branch wip/x has no issue number'
    )
}

Describe 'Format-LifecycleSummary' {
    It 'lists each association, transition and warning in Markdown' {
        $text = Format-LifecycleSummary -Results $results -EventName 'push'
        $text | Should -Match '## Issue lifecycle'
        $text | Should -Match '\| #123 \| Updated \| Todo \| In progress \|'
        $text | Should -Match '\| #456 \| Skipped \|'
        $text | Should -Match 'wip/x has no issue number'
    }

    It 'states when nothing applied' {
        Format-LifecycleSummary -Results @() -EventName 'delete' | Should -Match 'No issue lifecycle changes'
    }

    It 'escapes table separators in reasons' {
        $piped = Get-ResultRecord -Issue 1 -Outcome Skipped -Reason 'a|b'
        Format-LifecycleSummary -Results @($piped) -EventName 'push' | Should -Match 'a\\\|b'
    }
}

Describe 'Write-LifecycleAnnotation' {
    It 'emits a warning annotation per warning result only' {
        Mock Write-Host {}
        Write-LifecycleAnnotation -Results $results
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { $Object -like '::warning::*wip/x*' }
    }

    It 'encodes line breaks for workflow commands' {
        Mock Write-Host {}
        Write-LifecycleAnnotation -Results @(Get-ResultRecord -Outcome Warning -Reason "a`nb")
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { $Object -eq '::warning::a%0Ab' }
    }
}

Describe 'Invoke-IssueLifecycleCI.ps1 end to end with a stub gh' -Skip:($IsWindows) {
    BeforeEach {
        $script:bin = Join-Path $TestDrive 'bin'
        $null = New-Item -ItemType Directory -Path $bin -Force
        $script:eventPath = Join-Path $TestDrive 'event.json'
        $script:summary = Join-Path $TestDrive 'summary.md'
        '{"ref_type":"branch","ref":"feature/5-x","repository":{"default_branch":"main"}}' | Set-Content -LiteralPath $eventPath
        $script:originalPath = $env:PATH
    }

    AfterEach { $env:PATH = $script:originalPath }

    It 'warns and succeeds when the token lacks permissions' {
        $run = Invoke-WithStubGh 'Resource not accessible by integration (HTTP 403)'
        $run.ExitCode | Should -Be 0
        $run.Output | Should -Match '::warning::'
        (Get-Content -LiteralPath $summary -Raw) | Should -Match 'Warning'
    }

    It 'fails the step on an unexpected error' {
        $run = Invoke-WithStubGh 'HTTP 500 internal explosion'
        $run.ExitCode | Should -Not -Be 0
    }
}
