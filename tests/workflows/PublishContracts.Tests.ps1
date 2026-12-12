BeforeAll {
    $root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
    $script:publishSource = Get-Content (Join-Path $root '.github/workflows/publish.yml') -Raw
    function Invoke-NovaRelease {
        param($Repository, $ApiKey, [switch]$SkipTests, [switch]$ContinuousIntegration)
        throw "Unmocked release for $Repository (key supplied=$([bool]$ApiKey), skip=$SkipTests, CI=$ContinuousIntegration)."
    }
    function Get-NovaProjectInfo { param([switch]$Version) if ($Version) { '1.2.3' } }
    function Move-UnreleasedChangelog { param($Path = './CHANGELOG.md', $Version) @{ TagMessageText = "$Path $Version" } }
    function Test-NovaBuild { 'integration' }
    function Get-PublishStep {
        param([string]$Name)
        $pattern = '(?ms)^      - name: ' + [regex]::Escape($Name) + '\r?\n.*?(?=^      - name: |\z)'
        return [regex]::Match($script:publish, $pattern).Value
    }
}

Describe 'Existing publish commands and branch guards (<LineEnding>)' -ForEach @(
    @{ LineEnding = 'LF'; NewLine = "`n" }
    @{ LineEnding = 'CRLF'; NewLine = "`r`n" }
) {
    BeforeAll { $script:publish = $script:publishSource -replace '\r?\n', $NewLine }

    BeforeEach {
        $script:environment = @{}
        foreach ($name in @('GITHUB_OUTPUT', 'PSGALLERY_API', 'RELEASE_REPOSITORY', 'RELEASE_CI', 'POWERSHELL_CI_BOOTSTRAP', 'PESTER_REQUIRED_VERSION', 'RUNNER_TEMP')) {
            $environment[$name] = [Environment]::GetEnvironmentVariable($name)
        }
        $env:GITHUB_OUTPUT = Join-Path $TestDrive 'release-output.txt'
        $env:PSGALLERY_API = 'fixture-not-an-api-key'
        $env:RELEASE_REPOSITORY = 'PSGallery'
        $env:POWERSHELL_CI_BOOTSTRAP = ''
        $env:PESTER_REQUIRED_VERSION = ''
        $env:RUNNER_TEMP = Join-Path $TestDrive 'runner-temp'
        $null = New-Item -ItemType Directory -Path $env:RUNNER_TEMP -Force
        $script:projectDirectory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $projectDirectory
        'fixture' | Set-Content -LiteralPath (Join-Path $projectDirectory 'RELEASE_NOTE.md')
        Push-Location $projectDirectory
        Mock Invoke-NovaRelease {}
        Mock Move-UnreleasedChangelog { @{ TagMessageText = 'fixture release'; ReleaseNotesBody = "### Added`n`n- Fixture" } }
    }

    AfterEach {
        Pop-Location
        foreach ($name in $environment.Keys) {
            [Environment]::SetEnvironmentVariable($name, $environment[$name])
        }
    }

    It 'preserves stable release arguments and both release files (CI=<CI>)' -ForEach @(
        @{ CI = 'true'; ExpectedCI = $true }
        @{ CI = 'false'; ExpectedCI = $false }
    ) {
        $env:RELEASE_CI = $CI
        $run = (Get-PublishStep -Name 'Run release') -split '        run: \|\r?\n', 2
        & ([scriptblock]::Create($run[1]))
        Should -Invoke Invoke-NovaRelease -Exactly -Times 1 -ParameterFilter { $SkipTests -and [bool]$ContinuousIntegration -eq $ExpectedCI }
        Should -Invoke Move-UnreleasedChangelog -Exactly -Times 1 -ParameterFilter { -not $Path -and $Version -eq '1.2.3' }
        Should -Invoke Move-UnreleasedChangelog -Exactly -Times 1 -ParameterFilter { $Path -eq './RELEASE_NOTE.md' -and $Version -eq '1.2.3' }
    }

    It 'writes the released RELEASE_NOTE.md section to a notes file for the GitHub release' {
        $env:RELEASE_CI = 'false'
        $run = (Get-PublishStep -Name 'Run release') -split '        run: \|\r?\n', 2
        & ([scriptblock]::Create($run[1]))
        $notesPath = [regex]::Match((Get-Content $env:GITHUB_OUTPUT -Raw), '(?m)^notes_path=(.+?)\r?$').Groups[1].Value
        $notesPath | Should -BeExactly (Join-Path $env:RUNNER_TEMP 'release-notes.md')
        (Get-Content -LiteralPath $notesPath -Raw).Trim() | Should -BeExactly "### Added`n`n- Fixture"
    }

    It 'leaves the promoted release files with exactly one trailing newline' {
        $env:RELEASE_CI = 'false'
        Mock Move-UnreleasedChangelog {
            $file = if ($Path) { $Path } else { './CHANGELOG.md' }
            [System.IO.File]::WriteAllText((Join-Path $PWD $file), "# Promoted`n`n")
            @{ TagMessageText = 'fixture release'; ReleaseNotesBody = '- Fixture' }
        }
        $run = (Get-PublishStep -Name 'Run release') -split '        run: \|\r?\n', 2
        & ([scriptblock]::Create($run[1]))
        foreach ($file in 'CHANGELOG.md', 'RELEASE_NOTE.md') {
            [System.IO.File]::ReadAllText((Join-Path $projectDirectory $file)) | Should -BeExactly "# Promoted`n"
        }
    }

    It 'releases without RELEASE_NOTE.md and leaves the notes path empty' {
        $env:RELEASE_CI = 'false'
        Remove-Item -LiteralPath './RELEASE_NOTE.md'
        $run = (Get-PublishStep -Name 'Run release') -split '        run: \|\r?\n', 2
        & ([scriptblock]::Create($run[1]))
        Should -Invoke Move-UnreleasedChangelog -Exactly -Times 1 -ParameterFilter { -not $Path -and $Version -eq '1.2.3' }
        Should -Invoke Move-UnreleasedChangelog -Exactly -Times 0 -ParameterFilter { $Path -eq './RELEASE_NOTE.md' }
        Get-Content $env:GITHUB_OUTPUT | Should -Contain 'notes_path='
    }

    It 'creates the GitHub release after the annotated tag from the release notes' {
        $publish.IndexOf('- name: Create GitHub release') | Should -BeGreaterThan $publish.IndexOf('- name: Create annotated release tag')
        $step = Get-PublishStep -Name 'Create GitHub release'
        $step | Should -Match "steps.commit_release.outputs.has-changes == 'true'"
        $step | Should -Match 'uses: \./\.powershell-ci/actions/create-github-release\r?\n'
        $step | Should -Match 'tag-name: \$\{\{ steps.release.outputs.release_version \}\}'
        $step | Should -Match 'notes-file: \$\{\{ steps.release.outputs.notes_path \}\}'
    }

    It 'routes the existing Test-NovaBuild override without introducing another publish API' {
        $run = (Get-PublishStep -Name 'Run Pester tests') -split '        run: \|\r?\n', 2
        $command = $run[1].Replace('${{ inputs.test-command }}', 'Test-NovaBuild')
        & ([scriptblock]::Create($command)) | Should -BeExactly 'integration'
    }

    It 'retains stable and prerelease branch guards and release-loop prevention' {
        Get-PublishStep -Name 'Run release' | Should -Match 'github.ref_name == inputs.release-branch'
        Get-PublishStep -Name 'Publish develop prerelease' | Should -Match 'github.ref_name == inputs.develop-branch'
        $publish | Should -Match "startsWith\(github.event.head_commit.message \|\| '', 'chore\(release\): '\)"
        $publish | Should -Not -Match 'dry-run'
    }
}

Describe 'Publish workflow ruleset bypass' {
    BeforeAll { $script:publish = $script:publishSource -replace '\r?\n', "`n" }

    It 'declares the optional app private key secret' {
        $publish | Should -Match '(?ms)secrets:\n      PSGALLERY_API:.*?RELEASE_APP_PRIVATE_KEY:.*?required: false'
    }

    It 'creates a pinned GitHub App token only when RELEASE_APP_CLIENT_ID is configured' {
        $step = Get-PublishStep -Name 'Create release app token'
        $step | Should -Match 'id: app_token'
        $step | Should -Match "if: \$\{\{ vars\.RELEASE_APP_CLIENT_ID != '' \}\}"
        $step | Should -Match 'actions/create-github-app-token@[0-9a-f]{40} # v'
        $step | Should -Match 'client-id: \$\{\{ vars\.RELEASE_APP_CLIENT_ID \}\}'
        $step | Should -Match 'private-key: \$\{\{ secrets\.RELEASE_APP_PRIVATE_KEY \}\}'
        $publish.IndexOf('- name: Create release app token') | Should -BeLessThan $publish.IndexOf('- name: Push verified release commit')
    }

    It 'pushes every branch update with the app token and falls back to GITHUB_TOKEN' {
        foreach ($name in 'Push verified release commit', 'Push verified develop prerelease commit', 'Push verified develop commit') {
            Get-PublishStep -Name $name | Should -Match 'token: \$\{\{ steps\.app_token\.outputs\.token \|\| github\.token \}\}'
        }
    }
}
