BeforeAll {
    . $PSScriptRoot\..\update-fork.ps1
}

Describe "Fork Git authentication" {
    BeforeEach {
        $script:previousHeader = [Environment]::GetEnvironmentVariable("GITHUB_FORK_AUTHORIZATION_HEADER", "Process")
        [Environment]::SetEnvironmentVariable("GITHUB_FORK_AUTHORIZATION_HEADER", $null, "Process")
        $script:token = "dummy-token-for-tests"
        $script:forkUrl = "https://github.com/example/fork.git"
        $script:gitCalls = @()
        Mock git {
            $script:gitCalls += [PSCustomObject]@{
                Arguments = @($args)
                Header = [Environment]::GetEnvironmentVariable("GITHUB_FORK_AUTHORIZATION_HEADER", "Process")
            }
            $global:LASTEXITCODE = 0
        }
    }

    AfterEach {
        [Environment]::SetEnvironmentVariable("GITHUB_FORK_AUTHORIZATION_HEADER", $script:previousHeader, "Process")
    }

    It "does not expose credentials in clone URLs or logging" {
        $output = GetForkCloneUrl -fork "example/fork" *>&1
        $output[-1] | Should -Be $script:forkUrl
        ($output | Out-String) | Should -Not -Match "https://[^/]*@"
    }

    It "rejects a fork name that could change the authenticated destination" {
        { GetForkCloneUrl -fork "example/fork@evil.invalid/path" } | Should -Throw
    }

    It "authenticates <operation> without putting credentials in Git arguments" -ForEach @(
        @{ operation = "clone"; gitArguments = @("clone", "--", "https://github.com/example/fork.git", ".") }
        @{ operation = "push"; gitArguments = @("push", "origin", "main") }
    ) {
        InvokeAuthenticatedForkGit -forkUrl $script:forkUrl -PAT $script:token -gitArguments $gitArguments
        $call = $script:gitCalls[0]
        $expected = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("x-access-token:$script:token"))
        $call.Header | Should -Be "Authorization: Basic $expected"
        $call.Arguments | Should -Contain "--config-env=http.$script:forkUrl.extraHeader=GITHUB_FORK_AUTHORIZATION_HEADER"
        $call.Arguments | Should -Contain "credential.helper="
        ($call.Arguments -join " ") | Should -Not -Match ([regex]::Escape($script:token))
        ($call.Arguments -join " ") | Should -Not -Match ([regex]::Escape($expected))
        [Environment]::GetEnvironmentVariable("GITHUB_FORK_AUTHORIZATION_HEADER", "Process") | Should -BeNullOrEmpty
    }

    It "restores an existing environment value" {
        [Environment]::SetEnvironmentVariable("GITHUB_FORK_AUTHORIZATION_HEADER", "previous-value", "Process")
        InvokeAuthenticatedForkGit -forkUrl $script:forkUrl -PAT $script:token -gitArguments @("clone", "--", $script:forkUrl, ".")
        [Environment]::GetEnvironmentVariable("GITHUB_FORK_AUTHORIZATION_HEADER", "Process") | Should -Be "previous-value"
    }

    It "reports Git failures and restores authentication state" {
        Mock git { $global:LASTEXITCODE = 128 }
        [Environment]::SetEnvironmentVariable("GITHUB_FORK_AUTHORIZATION_HEADER", "previous-value", "Process")
        { InvokeAuthenticatedForkGit -forkUrl $script:forkUrl -PAT $script:token -gitArguments @("push", "origin", "main") } | Should -Throw "*exit code *128*"
        [Environment]::GetEnvironmentVariable("GITHUB_FORK_AUTHORIZATION_HEADER", "Process") | Should -Be "previous-value"
    }

    It "clears authentication state when Git throws" {
        Mock git { throw "Git could not be started" }
        { InvokeAuthenticatedForkGit -forkUrl $script:forkUrl -PAT $script:token -gitArguments @("clone", "--", $script:forkUrl, ".") } | Should -Throw "*could not be started*"
        [Environment]::GetEnvironmentVariable("GITHUB_FORK_AUTHORIZATION_HEADER", "Process") | Should -BeNullOrEmpty
    }

    It "rejects an empty token before invoking Git" {
        { InvokeAuthenticatedForkGit -forkUrl $script:forkUrl -PAT "" -gitArguments @("push", "origin", "main") } | Should -Throw "*token is required*"
        Should -Invoke git -Times 0 -Exactly
    }

    It "does not expose the token in updater output or upstream Git operations" {
        Mock New-Item {}
        Mock Set-Location {}
        Mock GetParentInfo {
            [PSCustomObject]@{
                parentId = 22
                parentUrl = "https://github.com/example/upstream"
                parentDefaultBranch = "main"
                forkDefaultBranch = "main"
            }
        }
        $output = UpdateFork -fork "example/fork" -PAT $script:token *>&1
        ($output | Out-String) | Should -Not -Match ([regex]::Escape($script:token))
        ($output | Out-String) | Should -Not -Match "https://[^/]*@"
        ($output | Out-String) | Should -Match ([regex]::Escape($script:forkUrl))
        $authenticated = @($script:gitCalls | Where-Object Header)
        $authenticated.Count | Should -Be 3
        @($authenticated[0].Arguments) | Should -Contain "clone"
        @($authenticated[1].Arguments) | Should -Contain "push"
        $upstreamFetch = @($script:gitCalls | Where-Object { $_.Arguments -contains "fetch" })
        $upstreamFetch.Count | Should -Be 1
        $upstreamFetch[0].Header | Should -BeNullOrEmpty
    }

    It "merges the upstream branch into the fork default branch" {
        Mock New-Item {}
        Mock Set-Location {}
        Mock GetParentInfo {
            [PSCustomObject]@{
                parentId = 22
                parentUrl = "https://github.com/example/upstream"
                parentDefaultBranch = "main"
                forkDefaultBranch = "develop"
            }
        }

        UpdateFork -fork "example/fork" -PAT $script:token | Out-Null
        ($script:gitCalls | ForEach-Object { $_.Arguments -join " " }) | Should -Contain "remote add github https://github.com/example/upstream"
        ($script:gitCalls | ForEach-Object { $_.Arguments -join " " }) | Should -Contain "fetch github main --tags --force"
        ($script:gitCalls | ForEach-Object { $_.Arguments -join " " }) | Should -Contain "checkout develop"
        ($script:gitCalls | ForEach-Object { $_.Arguments -join " " }) | Should -Contain "merge github/main --ff"
        ($script:gitCalls | ForEach-Object { $_.Arguments -join " " }) -join "`n" | Should -Match 'push origin develop'
        ($script:gitCalls | ForEach-Object { $_.Arguments -join " " }) -join "`n" | Should -Match 'push origin --tags'
        ($script:gitCalls | Where-Object { $_.Arguments -contains "push" } | ForEach-Object { $_.Arguments -join " " }) -join "`n" | Should -Not -Match -- '--force'
    }

    It "aborts a failed merge without pushing" {
        Mock New-Item {}
        Mock Set-Location {}
        Mock GetParentInfo { @{ parentId = 22; parentUrl = "https://github.com/example/upstream"; parentDefaultBranch = "main"; forkDefaultBranch = "develop" } }
        Mock git {
            $script:gitCalls += [PSCustomObject]@{ Arguments = @($args) }
            if ($args -contains 'merge' -and $args -notcontains '--abort') { $global:LASTEXITCODE = 1 }
            else { $global:LASTEXITCODE = 0 }
        }
        $result = UpdateFork -fork "example/fork" -PAT $script:token
        $result | Should -Be 1
        ($script:gitCalls | ForEach-Object { $_.Arguments -join " " }) | Should -Contain 'merge --abort'
        Should -Invoke git -Times 0 -Exactly -ParameterFilter { $args -contains 'push' }
    }

    It "aborts an unresolved add-add conflict without pushing" {
        Mock New-Item {}
        Mock Set-Location {}
        Mock GetParentInfo { @{ parentId = 22; parentUrl = "https://github.com/example/upstream"; parentDefaultBranch = "main"; forkDefaultBranch = "develop" } }
        Mock git {
            $global:LASTEXITCODE = 0
            if ($args -contains 'status') { return 'AA conflicted-file' }
        }
        $result = UpdateFork -fork "example/fork" -PAT $script:token
        $result | Should -Be 1
        Should -Invoke git -Times 0 -Exactly -ParameterFilter { $args -contains 'push' }
    }

    It "resolves the fork parent by recorded ID before setting the upstream remote" {
        Mock Invoke-GitHubApi {
            if ($path -eq "/repos/example/fork") {
                return @{
                    fork = $true
                    default_branch = "develop"
                    parent = @{ id = 22; full_name = "old-owner/fork" }
                }
            }
            if ($path -eq "/repositories/22") {
                return @{
                    id = 22
                    full_name = "new-owner/upstream"
                    html_url = "https://github.com/new-owner/upstream"
                    default_branch = "main"
                }
            }
            throw "Unexpected GitHub API path [$path]"
        }

        $parent = GetParentInfo -fork "example/fork" -PAT $script:token
        $parent.parentId | Should -Be 22
        $parent.parentUrl | Should -Be "https://github.com/new-owner/upstream"
        $parent.forkDefaultBranch | Should -Be "develop"
        $parent.parentDefaultBranch | Should -Be "main"
        Should -Invoke Invoke-GitHubApi -Times 1 -Exactly -ParameterFilter { $path -eq "/repositories/22" }
    }

    It "does not fetch an upstream that fails stable-ID verification" {
        Mock New-Item {}
        Mock Set-Location {}
        Mock GetParentInfo { throw "upstream ID could not be verified" }
        { UpdateFork -fork "example/fork" -PAT $script:token } | Should -Throw "*could not be verified*"
        Should -Invoke git -Times 0 -Exactly -ParameterFilter { $args -contains "fetch" }
    }

    It "uses a transient header only for the matching fork in real Git" {
        $git = (Get-Command git -CommandType Application | Select-Object -First 1).Source
        $directory = Join-Path $TestDrive "repository"
        & $git init --quiet $directory
        $LASTEXITCODE | Should -Be 0
        Push-Location $directory
        try {
            [Environment]::SetEnvironmentVariable("GITHUB_FORK_AUTHORIZATION_HEADER", "Authorization: Basic dummy", "Process")
            $configArgument = "--config-env=http.$script:forkUrl.extraHeader=GITHUB_FORK_AUTHORIZATION_HEADER"
            & $git $configArgument config --get-urlmatch http.extraHeader $script:forkUrl | Should -Be "Authorization: Basic dummy"
            & $git $configArgument config --get-urlmatch http.extraHeader "https://github.com/example/upstream.git" | Should -BeNullOrEmpty
            & $git config --local --get-regexp "http.*extraHeader" | Should -BeNullOrEmpty
            (Get-Content .git\config | Out-String) | Should -Not -Match "Authorization|dummy"
        }
        finally {
            Pop-Location
        }
    }
}
