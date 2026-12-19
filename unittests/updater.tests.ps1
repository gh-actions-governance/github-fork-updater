
BeforeAll {
    # Import the script containing the function to test
    . $PSScriptRoot\..\library.ps1
    . $PSScriptRoot\..\updater.ps1
    Import-Module powershell-yaml -RequiredVersion 0.4.12 -ErrorAction Stop
    # set logging to debug  
    $DebugPreference = "Continue"
}

Describe "Fork upstream resolution and comparison" {
    BeforeEach {
        $script:forkResponse = [PSCustomObject]@{
            id = 11
            full_name = 'forks/action'
            fork = $true
            default_branch = 'develop'
            pushed_at = '2026-12-10T00:00:00Z'
            parent = [PSCustomObject]@{
                id = 22
                full_name = 'old-owner/action'
                html_url = 'https://github.com/old-owner/action'
                default_branch = 'main'
                owner = [PSCustomObject]@{ login = 'old-owner' }
            }
        }
        $script:canonicalParent = [PSCustomObject]@{
            id = 22
            full_name = 'new-owner/action'
            html_url = 'https://github.com/new-owner/action'
            default_branch = 'main'
            pushed_at = '2026-12-01T00:00:00Z'
            archived = $false
            owner = [PSCustomObject]@{ login = 'new-owner' }
        }
        $script:upstreamSha = '0123456789abcdef0123456789abcdef01234567'
        Mock Invoke-GitHubApi {
            if ($path -eq '/repos/forks/action') { return $script:forkResponse }
            if ($path -eq '/repositories/22') { return $script:canonicalParent }
            if ($path -eq '/repos/new-owner/action/branches/main') {
                return [PSCustomObject]@{ commit = [PSCustomObject]@{ sha = $script:upstreamSha } }
            }
            if ($path -eq "/repos/forks/action/compare/develop...$script:upstreamSha") {
                return [PSCustomObject]@{ status = 'ahead'; ahead_by = 2; behind_by = 0 }
            }
            throw "Unexpected GitHub API path [$path]"
        }
        Mock GetBranchInfo { '2026-12-01T00:00:00Z' }
    }

    It "resolves a moved parent by stable ID and compares actual default branches" {
        $result = FindRepoOrigin -repoUrl 'https://api.github.com/repos/forks/action' -userName user -PAT fake
        $result.upstreamResolved | Should -BeTrue
        $result.parentMoved | Should -BeTrue
        $result.parentId | Should -Be 22
        $result.parentUrl | Should -Be 'https://github.com/new-owner/action'
        $result.updateAvailable | Should -BeTrue
        $result.aheadBy | Should -Be 2
        $result.compareUrl | Should -Be 'https://github.com/forks/action/compare/develop...new-owner:action:main'
        Should -Invoke Invoke-GitHubApi -Times 1 -Exactly -ParameterFilter {
            $path -eq "/repos/new-owner/action/branches/main"
        }
        Should -Invoke Invoke-GitHubApi -Times 1 -Exactly -ParameterFilter {
            $path -eq "/repos/forks/action/compare/develop...$script:upstreamSha"
        }
        Should -Invoke GetBranchInfo -Times 0 -Exactly
    }

    It "resolves the recorded ID without consulting a replacement at the reported name" {
        $script:replacementParent = [PSCustomObject]@{
            id = 99
            full_name = 'old-owner/action'
            html_url = 'https://github.com/old-owner/action'
            default_branch = 'main'
            owner = [PSCustomObject]@{ login = 'old-owner' }
        }
        Mock Invoke-GitHubApi {
            if ($path -eq '/repos/forks/action') { return $script:forkResponse }
            if ($path -eq '/repositories/22') { return $script:canonicalParent }
            if ($path -eq '/repos/old-owner/action') { return $script:replacementParent }
            if ($path -eq '/repos/new-owner/action/branches/main') {
                return [PSCustomObject]@{ commit = [PSCustomObject]@{ sha = $script:upstreamSha } }
            }
            if ($path -eq "/repos/forks/action/compare/develop...$script:upstreamSha") {
                return [PSCustomObject]@{ status = 'ahead'; ahead_by = 2; behind_by = 0 }
            }
            throw "Unexpected GitHub API path [$path]"
        }
        $result = FindRepoOrigin -repoUrl 'https://api.github.com/repos/forks/action' -userName user -PAT fake
        $result.upstreamResolved | Should -BeTrue
        $result.parentId | Should -Be 22
        $result.parentUrl | Should -Be 'https://github.com/new-owner/action'
        Should -Invoke Invoke-GitHubApi -Times 1 -Exactly -ParameterFilter { $path -eq '/repositories/22' }
        Should -Invoke Invoke-GitHubApi -Times 0 -Exactly -ParameterFilter { $path -eq '/repos/old-owner/action' }
    }

    It "rejects a response whose stable-ID endpoint mismatches the recorded parent ID" {
        $script:canonicalParent.id = 99
        $result = FindRepoOrigin -repoUrl 'https://api.github.com/repos/forks/action' -userName user -PAT fake
        $result.upstreamResolved | Should -BeFalse
        $result.upstreamStatus | Should -Be 'identity_mismatch'
        $result.updateAvailable | Should -BeFalse
        Should -Invoke Invoke-GitHubApi -Times 0 -Exactly -ParameterFilter {
            $path -like '/repos/forks/action/compare/*'
        }
    }

    It "distinguishes upstream permission failures from unavailable repositories" {
        Mock Invoke-GitHubApi {
            if ($path -eq '/repos/forks/action') { return $script:forkResponse }
            $response = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::Forbidden)
            throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('forbidden', $response)
        } -ParameterFilter { $path -eq '/repositories/22' }
        $denied = FindRepoOrigin -repoUrl 'https://api.github.com/repos/forks/action' -userName user -PAT fake
        $denied.upstreamResolved | Should -BeFalse
        $denied.upstreamStatus | Should -Be 'permission_denied'

        Mock Invoke-GitHubApi {
            if ($path -eq '/repos/forks/action') { return $script:forkResponse }
            $response = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::NotFound)
            throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('missing', $response)
        } -ParameterFilter { $path -eq '/repositories/22' }
        $missing = FindRepoOrigin -repoUrl 'https://api.github.com/repos/forks/action' -userName user -PAT fake
        $missing.upstreamResolved | Should -BeFalse
        $missing.upstreamStatus | Should -Be 'unavailable_or_inaccessible'
        $missing.upstreamMessage | Should -Match 'may have been deleted, moved|hidden'
    }

    It "reports comparison failures separately while retaining the verified upstream" {
        Mock Invoke-GitHubApi {
            if ($path -eq '/repos/forks/action') { return $script:forkResponse }
            if ($path -eq '/repositories/22') { return $script:canonicalParent }
            if ($path -eq '/repos/new-owner/action/branches/main') {
                return [PSCustomObject]@{ commit = [PSCustomObject]@{ sha = $script:upstreamSha } }
            }
            $response = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::Forbidden)
            throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('forbidden', $response)
        } -ParameterFilter { $path -like '/repos/forks/action/compare/*' }
        $result = FindRepoOrigin -repoUrl 'https://api.github.com/repos/forks/action' -userName user -PAT fake
        $result.upstreamResolved | Should -BeTrue
        $result.comparisonAvailable | Should -BeFalse
        $result.upstreamStatus | Should -Be 'permission_denied'
        $result.parentUrl | Should -Be 'https://github.com/new-owner/action'
    }

    It "rejects an invalid upstream branch commit without attempting a comparison" {
        Mock Invoke-GitHubApi { @{ commit = @{ sha = 'not-a-commit' } } } -ParameterFilter {
            $path -eq '/repos/new-owner/action/branches/main'
        }
        $result = FindRepoOrigin -repoUrl 'https://api.github.com/repos/forks/action' -userName user -PAT fake
        $result.comparisonAvailable | Should -BeFalse
        $result.upstreamStatus | Should -Be 'invalid_upstream_branch_response'
        Should -Invoke Invoke-GitHubApi -Times 0 -Exactly -ParameterFilter { $path -like '/repos/forks/action/compare/*' }
    }

    It "reports an unavailable upstream branch separately" {
        Mock Invoke-GitHubApi {
            $response = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::NotFound)
            throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('missing', $response)
        } -ParameterFilter { $path -eq '/repos/new-owner/action/branches/main' }
        $result = FindRepoOrigin -repoUrl 'https://api.github.com/repos/forks/action' -userName user -PAT fake
        $result.comparisonAvailable | Should -BeFalse
        $result.upstreamStatus | Should -Be 'upstream_branch_unavailable'
        Should -Invoke Invoke-GitHubApi -Times 0 -Exactly -ParameterFilter { $path -like '/repos/forks/action/compare/*' }
    }
}

Describe "Fork scan availability and notification behavior" {
    It "stops scanning when GitHub reports exhausted rate limits" {
        Mock FindAllRepos {
            @(
                @{ fork = $true; archived = $false; disabled = $false; full_name = 'forks/first'; url = 'https://api.github.com/repos/forks/first' }
                @{ fork = $true; archived = $false; disabled = $false; full_name = 'forks/second'; url = 'https://api.github.com/repos/forks/second' }
            )
        }
        Mock FindRepoOrigin {
            [PSCustomObject]@{ repoName = 'forks/first'; upstreamStatus = 'rate_limited' }
        }

        { CheckAllReposInOrg -orgName forks -userName user -PAT fake -issuesRepository owners/notices } |
            Should -Throw '*rate limits were exhausted*'
        Should -Invoke FindRepoOrigin -Times 1 -Exactly
    }

    It "does not turn a transient outage into a persistent per-fork notice" {
        Mock FindAllRepos {
            @(@{ fork = $true; archived = $true; disabled = $false; full_name = 'forks/action'; url = 'https://api.github.com/repos/forks/action' })
        }
        Mock FindRepoOrigin {
            [PSCustomObject]@{
                repoName = 'forks/action'
                upstreamStatus = 'transient_failure'
                upstreamResolved = $false
                comparisonAvailable = $false
                updateAvailable = $false
                parentArchived = $false
                parentMoved = $false
            }
        }
        $checked = @(CheckAllReposInOrg -orgName forks -userName user -PAT fake -issuesRepository owners/notices -InformationAction SilentlyContinue)
        $checked.Count | Should -Be 1
        $checked[0].forkArchived | Should -BeTrue
        $checked[0].needsAttention | Should -BeFalse

        Mock Get-OpenForkIssues { @() }
        Mock CreateUpstreamAttentionIssue {}
        Mock CreateIssueFor {}
        CreateIssuesForReposWithUpdates -reposWithUpdates $checked -issuesRepository owners/notices -PAT fake -usageOwners @()
        Should -Invoke CreateUpstreamAttentionIssue -Times 0 -Exactly
        Should -Invoke CreateIssueFor -Times 0 -Exactly
    }

    It "excludes archived child forks from archived-parent attention counts" {
        Mock FindAllRepos {
            @(@{ fork = $true; archived = $true; disabled = $false; full_name = 'forks/action'; url = 'https://api.github.com/repos/forks/action' })
        }
        Mock FindRepoOrigin {
            [PSCustomObject]@{
                repoName = 'forks/action'
                upstreamStatus = 'resolved'
                upstreamResolved = $true
                comparisonAvailable = $true
                updateAvailable = $false
                parentArchived = $true
                parentMoved = $false
            }
        }
        $checked = @(CheckAllReposInOrg -orgName forks -userName user -PAT fake -issuesRepository owners/notices -InformationAction SilentlyContinue)
        $checked[0].needsAttention | Should -BeFalse
    }

    It "retains archived-parent attention when comparison fails transiently" {
        Mock FindAllRepos {
            @(@{ fork = $true; archived = $false; disabled = $false; full_name = 'forks/action'; url = 'https://api.github.com/repos/forks/action' })
        }
        Mock FindRepoOrigin {
            [PSCustomObject]@{
                repoName = 'forks/action'; upstreamStatus = 'transient_failure'
                upstreamResolved = $true; comparisonAvailable = $false; updateAvailable = $false
                parentArchived = $true; parentMoved = $false
            }
        }
        $checked = @(CheckAllReposInOrg -orgName forks -userName user -PAT fake -issuesRepository owners/notices -WarningAction SilentlyContinue)
        $checked[0].needsAttention | Should -BeTrue
        Mock Get-OpenForkIssues { @() }
        Mock Get-ActionUsageScan {}
        Mock CreateIssueFor {}
        Mock CreateUpstreamAttentionIssue {}
        CreateIssuesForReposWithUpdates -reposWithUpdates $checked -issuesRepository owners/notices -PAT fake -usageOwners @()
        Should -Invoke CreateIssueFor -Times 1 -Exactly
        Should -Invoke CreateUpstreamAttentionIssue -Times 0 -Exactly
    }
}

Describe "Action usage parsing" {
    It "reads real YAML steps including flow syntax, aliases, quoted values, subpaths and refs" {
        $yaml = @'
jobs:
  test:
    steps:
      - &action { uses: 'Example/Action/sub/path@refs/tags/v1' }
      - *action
      - uses: example/action@123abc
      - uses: example/action-extra@main
      - uses: other/action@v1
      - uses: ./local
      - uses: docker://alpine:3
      - run: |
          uses: false/positive@v1
  reusable:
    uses: example/workflow/.github/workflows/test.yml@main
'@
        $found = @(Get-WorkflowActionReferences -content $yaml)
        @($found | Where-Object { $_ -eq 'example/action' }).Count | Should -Be 3
        $found | Should -Contain 'example/action-extra'
        $found | Should -Contain 'other/action'
        $found | Should -Not -Contain 'false/positive'
        $found | Should -Not -Contain 'example/workflow'
        $found.Count | Should -Be 5
    }

    It "rejects malformed YAML instead of reporting zero" {
        { Get-WorkflowActionReferences -content 'jobs: [' } | Should -Throw
    }
}

Describe "Action usage API boundaries" {
    It "paginates organization repositories and never broadens the owner" {
        Mock Invoke-GitHubApi {
            if ($path -eq '/users/consumers') { return @{ type = 'Organization' } }
            if ($path -like '*page=1') {
                return @(1..100 | ForEach-Object { @{ full_name = "consumers/repo$_" } })
            }
            if ($path -like '*page=2') { return @{ full_name = 'consumers/last' } }
            throw "Unexpected request $path"
        }
        @(Get-UsageRepositories -owner consumers -PAT fake).Count | Should -Be 101
        Should -Invoke Invoke-GitHubApi -Times 1 -Exactly -ParameterFilter {
            $path -eq '/orgs/consumers/repos?type=all&per_page=100&page=2'
        }
    }

    It "uses a public-only listing for personal accounts" {
        Mock Invoke-GitHubApi {
            if ($path -eq '/users/person') { return @{ type = 'User' } }
            return @()
        }
        Get-UsageRepositories -owner person -PAT fake
        Should -Invoke Invoke-GitHubApi -Times 1 -Exactly -ParameterFilter {
            $path -eq '/users/person/repos?type=owner&per_page=100&page=1'
        }
    }

    It "rejects owners that could change the request scope" {
        { Get-UsageRepositories -owner '../unrelated' -PAT fake } | Should -Throw
    }

    It "rejects repositories outside the configured owner" {
        Mock Invoke-GitHubApi {
            if ($path -eq '/users/consumers') { return @{ type = 'Organization' } }
            return @{ full_name = 'unrelated/repo' }
        }
        { Get-UsageRepositories -owner consumers -PAT fake } | Should -Throw
    }

    It "paginates issues and excludes pull requests to preserve issue deduplication" {
        Mock Invoke-GitHubApi {
            if ($path -like '*page=1') { return @(1..100 | ForEach-Object { @{ number = $_; pull_request = @{} } }) }
            return @{ number = 101; title = 'archived' }
        }
        $found = @(Get-OpenForkIssues -repository owners/notices -PAT fake)
        $found.Count | Should -Be 1
        $found[0].number | Should -Be 101
    }

    It "propagates issue-listing errors instead of creating duplicates" {
        Mock Invoke-GitHubApi { throw '403' }
        { Get-OpenForkIssues -repository owners/notices -PAT fake } | Should -Throw
    }

    It "sends PATCH bodies without altering user backslashes or dollar signs" {
        Mock Invoke-RestMethod {
            param($Body)
            $decoded = [Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json
            $decoded.body | Should -Be 'Keep C:\notes\file and $1'
        }
        Invoke-GitHubApi -path '/repos/owner/notices/issues/1' -PAT fake -method PATCH -body @{ body = 'Keep C:\notes\file and $1' }
        Should -Invoke Invoke-RestMethod -Times 1 -Exactly
    }

    It "allows stable-ID repository lookups" {
        Mock Invoke-RestMethod { @{ id = 22 } }
        (Invoke-GitHubApi -path '/repositories/22' -PAT fake).id | Should -Be 22
        Should -Invoke Invoke-RestMethod -Times 1 -Exactly
    }

    It "retries transient GET failures but does not retry writes" {
        $script:requestAttempts = 0
        Mock Start-Sleep {}
        Mock Invoke-RestMethod {
            $script:requestAttempts++
            if ($script:requestAttempts -lt 3) {
                $response = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::ServiceUnavailable)
                throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('temporarily unavailable', $response)
            }
            return @{ id = 22 }
        }
        (Invoke-GitHubApi -path '/repositories/22' -PAT fake).id | Should -Be 22
        $script:requestAttempts | Should -Be 3

        $script:requestAttempts = 0
        { Invoke-GitHubApi -path '/repositories/22' -PAT fake -method PATCH -body @{ body = 'test' } } | Should -Throw
        $script:requestAttempts | Should -Be 1
        Should -Invoke Start-Sleep -Times 2 -Exactly
    }

    It "marks rate-limited requests to stop further scanning" {
        Mock Invoke-RestMethod {
            $response = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::Forbidden)
            $response.Headers.Add('X-RateLimit-Remaining', '0')
            throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('rate limited', $response)
        }
        try {
            Invoke-GitHubApi -path '/users/consumers' -PAT fake
            throw 'Expected request to fail'
        }
        catch {
            $_.Exception.Data['StopUsageScan'] | Should -BeTrue
        }
    }
}

Describe "Action usage scanning" {
    BeforeEach {
        Mock Get-UsageRepositories {
            @(
                @{ full_name = 'consumers/public'; visibility = 'public'; private = $false }
                @{ full_name = 'consumers/internal'; visibility = 'internal'; private = $true }
            )
        }
        Mock Invoke-GitHubApi {
            if ($path -like '*/contents/.github/workflows') {
                return @(
                    @{ type = 'file'; name = 'ci.yaml'; path = '.github/workflows/ci.yaml' }
                    @{ type = 'file'; name = 'readme.md'; path = '.github/workflows/readme.md' }
                )
            }
            $yaml = "jobs:`n  test:`n    steps:`n      - uses: forks/action/path@main`n      - uses: forks/action@sha`n      - uses: upstream/action@v1"
            return @{ encoding = 'base64'; content = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($yaml)) }
        }
    }

    It "scans once per owner, separates visibility and counts a workflow only once per target" {
        $scan = Get-ActionUsageScan -owners consumers,consumers -PAT fake
        $scan.repositories | Should -Be 2
        $scan.workflows | Should -Be 2
        $scan.references.Count | Should -Be 4
        $scan.failures | Should -Be 0
        $text = Get-ActionUsageMessage -scan $scan -fork forks/action -parentUrl https://github.com/upstream/action
        $text | Should -Match '\| forks/action \| 1 \| 1 \| 2 \|'
        $text | Should -Match '\| upstream/action \| 1 \| 1 \| 2 \|'
        Should -Invoke Get-UsageRepositories -Times 1 -Exactly
    }

    It "reports inaccessible directories as unknown rather than unused" {
        Mock Invoke-GitHubApi { throw '404' }
        $scan = Get-ActionUsageScan -owners consumers -PAT fake -WarningAction SilentlyContinue
        $scan.failures | Should -Be 2
        $text = Get-ActionUsageMessage -scan $scan -fork forks/action
        $text | Should -Match '\| forks/action \| not available \| not available \| not available \|'
        $text | Should -Not -Match '\| 0 \| 0 \| 0 \|'
    }

    It "preserves successful observations when another workflow fails to load" {
        Mock Invoke-GitHubApi { throw '403' } -ParameterFilter { $path -like '/repos/consumers/internal/*' }
        $scan = Get-ActionUsageScan -owners consumers -PAT fake -WarningAction SilentlyContinue
        $scan.workflows | Should -Be 1
        $scan.failures | Should -Be 1
        $scan.references.Count | Should -Be 2
    }

    It "reports a failed owner listing explicitly" {
        Mock Get-UsageRepositories { throw 'rate limited' }
        $scan = Get-ActionUsageScan -owners consumers -PAT fake -WarningAction SilentlyContinue
        $scan.failures | Should -Be 1
        $scan.repositories | Should -Be 0
    }

    It "stops rather than flooding the API after authentication failure or rate exhaustion" {
        Mock Invoke-GitHubApi {
            $exception = [System.Exception]::new('rate limited')
            $exception.Data['StopUsageScan'] = $true
            throw $exception
        }
        $scan = Get-ActionUsageScan -owners consumers -PAT fake -WarningAction SilentlyContinue
        $scan.failures | Should -Be 1
        Should -Invoke Invoke-GitHubApi -Times 1 -Exactly
    }

    It "reports invalid workflow YAML as failed coverage" {
        Mock Invoke-GitHubApi {
            @{ encoding = 'base64'; content = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('jobs: [')) }
        } -ParameterFilter { $path -like '*/ci.yaml' }
        $scan = Get-ActionUsageScan -owners consumers -PAT fake -WarningAction SilentlyContinue
        $scan.failures | Should -Be 2
        $scan.workflows | Should -Be 0
    }

    It "does not silently accept the Contents API directory cap" {
        Mock Invoke-GitHubApi { @(1..1000 | ForEach-Object { @{ type = 'file'; name = "$_.yml" } }) }
        $scan = Get-ActionUsageScan -owners consumers -PAT fake -WarningAction SilentlyContinue
        $scan.failures | Should -Be 2
        $scan.workflows | Should -Be 0
    }

    It "does not silently treat missing parser dependencies as zero usage" {
        Mock Import-Module { throw 'missing' }
        $scan = Get-ActionUsageScan -owners consumers -PAT fake -WarningAction SilentlyContinue
        $scan.failures | Should -Be 1
        Should -Invoke Get-UsageRepositories -Times 0 -Exactly
    }
}

Describe "Action usage archived notices" {
    BeforeEach {
        $script:repoInfo = @{ repoName = 'forks/action'; parentArchived = $true; parentUrl = 'https://github.com/upstream/action' }
        $script:scan = @{ date = '2026-12-11 UTC'; owners = @('consumers'); repositories = 1; workflows = 1; failures = 0; references = @() }
        $script:title = 'Parent repository for [forks/action] is archived'
        Mock CreateNewIssueForRepo {}
        Mock Invoke-GitHubApi {}
    }

    It "adds usage to a new archived notice" {
        CreateIssueFor -repoInfo $repoInfo -issuesRepositoryName owners/notices -existingIssues @() -PAT fake -usageScan $scan
        Should -Invoke CreateNewIssueForRepo -Times 1 -Exactly -ParameterFilter {
            $issuesRepositoryName -eq 'owners/notices' -and $labels -eq 'parent-archived' -and
            $body -match 'Leave this issue open' -and $body -match 'Listed action usage'
        }
    }

    It "upgrades a legacy notice without overwriting user-written content or creating a duplicate" {
        $issue = @{ number = 7; title = $title; state = 'open'; body = 'My notes: C:\notes $1' }
        Mock Invoke-GitHubApi { $issue } -ParameterFilter { $method -ne 'PATCH' }
        CreateIssueFor -repoInfo $repoInfo -issuesRepositoryName owners/notices -existingIssues @($issue) -PAT fake -usageScan $scan
        Should -Invoke CreateNewIssueForRepo -Times 0 -Exactly
        Should -Invoke Invoke-GitHubApi -Times 1 -Exactly -ParameterFilter {
            $method -eq 'PATCH' -and $body.body.StartsWith('My notes: C:\notes $1') -and $body.body -match 'Listed action usage'
        }
    }

    It "replaces only the managed section and is idempotent for the same scan" {
        $section = Get-ActionUsageMessage -scan $scan -fork forks/action
        $original = "Before`r`n<!-- fork-updater:action-usage:start -->old<!-- fork-updater:action-usage:end -->`r`nAfter"
        $updated = Set-ActionUsageSection -body $original -section $section
        $updated | Should -Be ("Before`r`n" + $section + "`r`nAfter")
        Set-ActionUsageSection -body $updated -section $section | Should -Be $updated
    }

    It "preserves user content added after the issues listing" {
        $listed = @{ number = 7; title = $title; body = 'Old notes' }
        Mock Invoke-GitHubApi { @{ state = 'open'; body = 'New notes' } } -ParameterFilter { $method -ne 'PATCH' }
        CreateIssueFor -repoInfo $repoInfo -issuesRepositoryName owners/notices -existingIssues @($listed) -PAT fake -usageScan $scan
        Should -Invoke Invoke-GitHubApi -Times 1 -Exactly -ParameterFilter {
            $method -eq 'PATCH' -and $body.body.StartsWith('New notes')
        }
    }

    It "refuses malformed usage markers instead of deleting user content" {
        { Set-ActionUsageSection -body 'Notes <!-- fork-updater:action-usage:start --> Keep this' -section 'new' } | Should -Throw '*refusing to overwrite*'
    }

    It "continues updating other archived notices when one marker is malformed" {
        $malformed = @{ number = 7; title = $title; state = 'open'; body = '<!-- fork-updater:action-usage:start -->broken' }
        $valid = @{ number = 8; title = $title; state = 'open'; body = 'Maintainer notes' }
        $script:patchedArchivedIssue = $null
        Mock Invoke-GitHubApi {
            if ($method -eq 'PATCH') {
                $script:patchedArchivedIssue = $path
            }
            else {
                return @{ state = 'open'; body = 'Maintainer notes' }
            }
        }

        CreateIssueFor -repoInfo $repoInfo -issuesRepositoryName owners/notices -existingIssues @($malformed, $valid) `
            -PAT fake -usageScan $scan -WarningAction SilentlyContinue

        $script:patchedArchivedIssue | Should -Be '/repos/owners/notices/issues/8'
    }

    It "does not patch an issue closed after the listing" {
        $listed = @{ number = 7; title = $title; body = 'notes' }
        Mock Invoke-GitHubApi { @{ state = 'closed'; body = 'notes' } } -ParameterFilter { $method -ne 'PATCH' }
        CreateIssueFor -repoInfo $repoInfo -issuesRepositoryName owners/notices -existingIssues @($listed) -PAT fake -usageScan $scan
        Should -Invoke Invoke-GitHubApi -Times 0 -Exactly -ParameterFilter { $method -eq 'PATCH' }
    }

    It "leaves existing update-available notices unchanged" {
        $repoInfo.parentArchived = $false
        $issue = @{ number = 7; title = 'Parent repository for [forks/action] has updates available'; body = '[compare link](https://github.com/forks/action/compare/main...upstream:action:main)' }
        CreateIssueFor -repoInfo $repoInfo -issuesRepositoryName owners/notices -existingIssues @($issue) -PAT fake -usageScan $scan
        Should -Invoke Invoke-GitHubApi -Times 0 -Exactly
        Should -Invoke CreateNewIssueForRepo -Times 0 -Exactly
    }

    It "repairs a stale compare link without overwriting other issue text" {
        $repoInfo.parentArchived = $false
        $repoInfo.upstreamResolved = $true
        $repoInfo.compareUrl = 'https://github.com/forks/action/compare/main...canonical:action:main'
        $script:currentIssue = @{
            number = 7
            title = 'Parent repository for [forks/action] has updates available'
            state = 'open'
            body = 'Reviewer notes stay here.' + "`n" + '[compare link](https://github.com/forks/action/compare/main..old:action:main)'
        }
        Mock Invoke-GitHubApi {
            if ($method -eq 'PATCH') {
                $script:currentIssue.body = $body.body
                return $script:currentIssue
            }
            return $script:currentIssue
        }
        $existing = @($script:currentIssue)
        UpdateExistingUpdateIssueCompareLink -repoInfo $repoInfo -issuesRepositoryName owners/notices -existingIssues $existing -PAT fake
        $script:currentIssue.body | Should -Match 'Reviewer notes stay here'
        $script:currentIssue.body | Should -Match '\[compare link\]\(https://github.com/forks/action/compare/main\.\.\.canonical:action:main\)'
        UpdateExistingUpdateIssueCompareLink -repoInfo $repoInfo -issuesRepositoryName owners/notices -existingIssues @($script:currentIssue) -PAT fake
        Should -Invoke Invoke-GitHubApi -Times 1 -Exactly -ParameterFilter { $method -eq 'PATCH' }
    }

    It "repairs all recognized compare labels while preserving notes and is idempotent" {
        $url = 'https://github.com/forks/action/compare/main...canonical:action:main'
        $old = 'https://github.com/forks/action/compare/main...old:main'
        $body = "Notes`n[Compare Link]($old)`n[COMPARE THE FORK WITH ITS VERIFIED UPSTREAM]($old)`n" +
            '<!-- fork-updater:compare-link:start -->' + "`n### Current upstream compare`n" +
            "[Compare the fork with its verified upstream]($url)`n" + '<!-- fork-updater:compare-link:end -->'
        $updated = ConvertTo-CompareLinkBody -body $body -compareUrl $url
        $updated | Should -Match '\[Compare Link\]\(https://github.com/forks/action/compare/main\.\.\.canonical:action:main\)'
        $updated | Should -Match '\[COMPARE THE FORK WITH ITS VERIFIED UPSTREAM\]\(https://github.com/forks/action/compare/main\.\.\.canonical:action:main\)'
        $updated | Should -Not -Match ([regex]::Escape($old))
        $updated | Should -Match '^Notes'
        (Get-StaleCompareReference -issues @(@{ body = $updated }) -canonicalParent 'canonical/action').isStale | Should -BeFalse
        (ConvertTo-CompareLinkBody -body $updated -compareUrl $url) | Should -BeExactly $updated
    }

    It "keeps identical managed compare sections unchanged across CRLF and LF" {
        $repoInfo.compareUrl = 'https://github.com/forks/action/compare/main...canonical:action:main'
        $sectionBody = ConvertTo-CompareLinkBody -body 'Maintainer notes' -compareUrl $repoInfo.compareUrl
        $crlfBody = $sectionBody -replace "`n", "`r`n"
        (ConvertTo-CompareLinkBody -body $crlfBody -compareUrl $repoInfo.compareUrl) | Should -Be $crlfBody
        $statusSection = Get-UpstreamStatusMessage -repoInfo $repoInfo
        $statusBody = "Maintainer notes`n$statusSection"
        $crlfStatusBody = $statusBody -replace "`n", "`r`n"
        (ConvertTo-UpstreamStatusBody -body $crlfStatusBody -section $statusSection) | Should -Be $crlfStatusBody
    }

    It "does not repair a closed update issue" {
        $repoInfo.parentArchived = $false
        $repoInfo.upstreamResolved = $true
        $repoInfo.compareUrl = 'https://github.com/forks/action/compare/main...canonical:action:main'
        $issue = @{
            number = 7
            title = 'Parent repository for [forks/action] has updates available'
            state = 'closed'
            body = '[compare link](https://github.com/forks/action/compare/main..old:action:main)'
        }
        UpdateExistingUpdateIssueCompareLink -repoInfo $repoInfo -issuesRepositoryName owners/notices -existingIssues @($issue) -PAT fake
        Should -Invoke Invoke-GitHubApi -Times 0 -Exactly
    }

    It "aborts if issue listing fails before scanning or writing" {
        Mock Get-OpenForkIssues { throw '403' }
        Mock Get-ActionUsageScan {}
        { CreateIssuesForReposWithUpdates -reposWithUpdates @($repoInfo) -issuesRepository owners/notices -PAT fake -usageOwners consumers } | Should -Throw
        Should -Invoke Get-ActionUsageScan -Times 0 -Exactly
        Should -Invoke CreateNewIssueForRepo -Times 0 -Exactly
    }

    It "scans only once for multiple archived notices" {
        Mock Get-OpenForkIssues { @() }
        Mock Get-ActionUsageScan { $scan }
        CreateIssuesForReposWithUpdates -reposWithUpdates @($repoInfo, $repoInfo) -issuesRepository owners/notices -PAT fake -usageOwners consumers
        Should -Invoke Get-ActionUsageScan -Times 1 -Exactly -ParameterFilter { $owners -contains 'consumers' }
    }

    It "does not scan usage or create archived notices for archived child forks" {
        $repoInfo | Add-Member -NotePropertyName forkArchived -NotePropertyValue $true -Force
        $repoInfo | Add-Member -NotePropertyName upstreamResolved -NotePropertyValue $true -Force
        $repoInfo | Add-Member -NotePropertyName comparisonAvailable -NotePropertyValue $true -Force
        $repoInfo | Add-Member -NotePropertyName updateAvailable -NotePropertyValue $false -Force
        Mock Get-OpenForkIssues { @() }
        Mock Get-ActionUsageScan {}
        Mock CreateIssueFor {}
        CreateIssuesForReposWithUpdates -reposWithUpdates @($repoInfo) -issuesRepository owners/notices -PAT fake -usageOwners consumers
        Should -Invoke Get-ActionUsageScan -Times 0 -Exactly
        Should -Invoke CreateIssueFor -Times 0 -Exactly
    }

    It "does not scan consumers for ordinary update notices" {
        $repoInfo.parentArchived = $false
        Mock Get-OpenForkIssues { @() }
        Mock Get-ActionUsageScan {}
        CreateIssuesForReposWithUpdates -reposWithUpdates @($repoInfo) -issuesRepository owners/notices -PAT fake -usageOwners consumers
        Should -Invoke Get-ActionUsageScan -Times 0 -Exactly
    }
}

Describe "Issue creation failure safety" {
    BeforeEach {
        $script:repo = [PSCustomObject]@{
            repoName = 'forks/action'; forkArchived = $false; parentArchived = $false
            parentUrl = 'https://github.com/new-owner/action'
            compareUrl = 'https://github.com/forks/action/compare/main...new-owner:action:main'
            upstreamResolved = $true; upstreamStatus = 'resolved'
            comparisonAvailable = $true; updateAvailable = $false; parentMoved = $false
        }
        $script:staleIssue = @{
            number = 7; title = 'Parent repository for [forks/action] has updates available'; state = 'open'
            body = '[Compare Link](https://github.com/forks/action/compare/main...old-owner:main)'
        }
        Mock Get-OpenForkIssues { @($script:staleIssue) }
        Mock Get-ForkIssueList { @($script:staleIssue) }
        Mock UpdateExistingUpdateIssueCompareLink {}
        Mock CreateIssueFor {}
    }

    It "propagates HTTP <status> on diagnostic creation without repairing the stale link" -ForEach @(
        @{ status = 403 }
        @{ status = 422 }
    ) {
        Mock Invoke-RestMethod {
            $response = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]$status)
            throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('creation failed', $response)
        }
        { CreateIssuesForReposWithUpdates -reposWithUpdates @($script:repo) -issuesRepository owners/notices -PAT fake -usageOwners @() } |
            Should -Throw '*creation failed*'
        Should -Invoke Invoke-RestMethod -Times 1 -Exactly
        Should -Invoke UpdateExistingUpdateIssueCompareLink -Times 0 -Exactly
        $script:staleIssue.body | Should -Match 'old-owner'
    }

    It "rejects a successful response without an issue number before repairing" {
        Mock Invoke-RestMethod { @{ html_url = 'https://github.com/owners/notices/issues/9' } }
        { CreateIssuesForReposWithUpdates -reposWithUpdates @($script:repo) -issuesRepository owners/notices -PAT fake -usageOwners @() } |
            Should -Throw '*valid issue number*'
        Should -Invoke UpdateExistingUpdateIssueCompareLink -Times 0 -Exactly
    }

    It "creates an issue with UTF-8 JSON and permits repair after a verified response" {
        $script:post = $null
        Mock Invoke-RestMethod {
            param($Body, $Method, $Uri)
            $script:post = @{ method = $Method; uri = $Uri; body = ([Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json) }
            return @{ number = 9; html_url = 'https://github.com/owners/notices/issues/9' }
        }
        CreateIssuesForReposWithUpdates -reposWithUpdates @($script:repo) -issuesRepository owners/notices -PAT fake -usageOwners @()
        $script:post.method | Should -Be 'POST'
        $script:post.uri | Should -Be 'https://api.github.com/repos/owners/notices/issues'
        $script:post.body.title | Should -Be 'Parent repository for [forks/action] needs attention'
        $script:post.body.body | Should -Match 'old-owner'
        Should -Invoke UpdateExistingUpdateIssueCompareLink -Times 1 -Exactly
    }
}

Describe "Upstream attention notices" {
    BeforeEach {
        $script:repoInfo = [PSCustomObject]@{
            repoName = 'forks/action'
            upstreamResolved = $false
            upstreamStatus = 'permission_denied'
            upstreamMessage = 'GitHub API request failed with HTTP status [403] (permission_denied).'
            parentId = 22
            parentUrl = $null
            parentMoved = $false
            staleCompareReference = $null
        }
        $script:issueTitle = 'Parent repository for [forks/action] needs attention'
        $script:createdIssue = $null
        Mock CreateNewIssueForRepo {
            $script:createdIssue = @{
                title = $title
                body = $body
                state = 'open'
                number = 9
            }
        }
    }

    It "creates an actionable diagnostic once and leaves an identical open notice unchanged" {
        CreateUpstreamAttentionIssue -repoInfo $repoInfo -issuesRepositoryName owners/notices -existingIssues @() -PAT fake -userName user
        $createdIssue.title | Should -Be $issueTitle
        $createdIssue.body | Should -Match 'permission_denied'
        $createdIssue.body | Should -Match 'repository administrator'
        $script:diagnosticIssue = [PSCustomObject]@{
            number = 9
            title = $createdIssue.title
            body = $createdIssue.body
            state = [string]$createdIssue.state
        }
        $diagnosticIssue.state | Should -Be 'open'
        Mock Invoke-GitHubApi { return $script:diagnosticIssue }
        CreateUpstreamAttentionIssue -repoInfo $repoInfo -issuesRepositoryName owners/notices -existingIssues @($script:diagnosticIssue) -PAT fake -userName user
        Should -Invoke CreateNewIssueForRepo -Times 1 -Exactly
        Should -Invoke Invoke-GitHubApi -Times 1 -Exactly -ParameterFilter {
            $path -eq '/repos/owners/notices/issues/9'
        }
        Should -Invoke Invoke-GitHubApi -Times 0 -Exactly -ParameterFilter { $method -eq 'PATCH' }
    }

    It "does not recreate a diagnostic issue that a maintainer closed" {
        $closedBody = "The updater could not safely compare the fork with its recorded upstream, or an existing update notice had a stale compare link.`n`n"
        $closedBody += Get-UpstreamStatusMessage -repoInfo $repoInfo
        $script:closedDiagnostic = @{ title = $issueTitle; state = 'closed'; number = 9; body = $closedBody }
        Mock Invoke-GitHubApi { $script:closedDiagnostic }
        CreateUpstreamAttentionIssue -repoInfo $repoInfo -issuesRepositoryName owners/notices -existingIssues @($script:closedDiagnostic) -PAT fake -userName user
        Should -Invoke CreateNewIssueForRepo -Times 0 -Exactly
        Should -Invoke Invoke-GitHubApi -Times 1 -Exactly -ParameterFilter { $method -ne 'PATCH' }
        Should -Invoke Invoke-GitHubApi -Times 0 -Exactly -ParameterFilter { $method -eq 'PATCH' }
    }

    It "reopens a closed diagnostic only when the status materially changes" {
        $closedBody = "The updater could not safely compare the fork with its recorded upstream, or an existing update notice had a stale compare link.`n`n"
        $closedBody += Get-UpstreamStatusMessage -repoInfo $repoInfo
        $script:currentDiagnostic = @{ title = $issueTitle; state = 'closed'; number = 9; body = "$closedBody`nMaintainer note: preserve this text." }
        $repoInfo.upstreamStatus = 'unavailable_or_inaccessible'
        $repoInfo.upstreamMessage = 'GitHub returned 404 for the reported parent.'
        Mock Invoke-GitHubApi {
            if ($method -eq 'PATCH') {
                $script:reopenedIssueBody = $body.body
                $script:reopenedIssueState = $body.state
            }
            else {
                return $script:currentDiagnostic
            }
        }
        CreateUpstreamAttentionIssue -repoInfo $repoInfo -issuesRepositoryName owners/notices -existingIssues @($script:currentDiagnostic) -PAT fake -userName user
        $reopenedIssueBody | Should -Match 'unavailable_or_inaccessible'
        $reopenedIssueBody | Should -Match 'Maintainer note: preserve this text.'
        $reopenedIssueState | Should -Be 'open'
        Should -Invoke CreateNewIssueForRepo -Times 0 -Exactly
        Should -Invoke Invoke-GitHubApi -Times 1 -Exactly -ParameterFilter {
            $method -eq 'PATCH' -and $body.state -eq 'open'
        }
    }

    It "identifies old compare owners as stale references, not upstream identities" {
        $issue = @{
            title = 'Parent repository for [forks/action] has updates available'
            state = 'open'
            body = '[compare link](https://github.com/forks/action/compare/main..old-owner:action:main)'
        }
        $reference = Get-StaleCompareReference -issues @($issue) -canonicalParent 'new-owner/action'
        $reference.isStale | Should -BeTrue
        $reference.reference | Should -Be 'old-owner/action:main'
        $sameOwnerDifferentRepo = Get-StaleCompareReference -issues @(
            @{ state = 'open'; body = '[Compare the fork with its verified upstream](https://github.com/forks/action/compare/develop...new-owner:other:main)' }
        ) -canonicalParent 'new-owner/action'
        $sameOwnerDifferentRepo.isStale | Should -BeTrue
        $canonical = Get-StaleCompareReference -issues @(
            @{ state = 'open'; body = '[Compare the fork with its verified upstream](https://github.com/forks/action/compare/develop...new-owner:action:main)' }
        ) -canonicalParent 'new-owner/action'
        $canonical.isStale | Should -BeFalse
    }

    It "repairs stale links on synchronized archived forks and checks closed issues before diagnostics" {
        $repo = [PSCustomObject]@{
            repoName = 'forks/action'
            forkArchived = $true
            parentArchived = $false
            parentUrl = 'https://github.com/new-owner/action'
            compareUrl = 'https://github.com/forks/action/compare/develop...new-owner:action:main'
            upstreamResolved = $true
            upstreamStatus = 'resolved'
            comparisonAvailable = $true
            updateAvailable = $false
            parentMoved = $false
        }
        $script:staleUpdateIssue = @{
            number = 4
            title = 'Parent repository for [forks/action] has updates available'
            state = 'open'
            body = '[compare link](https://github.com/forks/action/compare/develop..old-owner:action:main)'
        }
        $script:currentIssueBody = $script:staleUpdateIssue.body
        Mock Get-OpenForkIssues { @($script:staleUpdateIssue) }
        Mock Get-ForkIssueList {
            @($script:staleUpdateIssue, @{ number = 5; title = 'Parent repository for [forks/action] needs attention'; state = 'closed'; body = 'closed diagnostic' })
        }
        Mock CreateUpstreamAttentionIssue { $true }
        Mock CreateIssueFor {}
        Mock Invoke-GitHubApi {
            if ($method -eq 'PATCH') {
                $script:currentIssueBody = $body.body
                return @{ state = 'open'; body = $body.body }
            }
            return @{ state = 'open'; body = $script:currentIssueBody }
        }

        CreateIssuesForReposWithUpdates -reposWithUpdates @($repo) -issuesRepository owners/notices -PAT fake -usageOwners @()

        $script:currentIssueBody | Should -Match '\[compare link\]\(https://github.com/forks/action/compare/develop\.\.\.new-owner:action:main\)'
        $repo.needsAttention | Should -BeTrue
        Should -Invoke Get-ForkIssueList -Times 1 -Exactly -ParameterFilter { $state -eq 'all' }
        Should -Invoke CreateUpstreamAttentionIssue -Times 1 -Exactly
        Should -Invoke CreateIssueFor -Times 0 -Exactly
        Should -Invoke Invoke-GitHubApi -Times 1 -Exactly -ParameterFilter { $method -eq 'PATCH' }
    }

    It "continues past a malformed diagnostic marker and updates other issues" {
        $repoInfo.upstreamResolved = $false
        $malformed = @{ number = 9; title = $issueTitle; state = 'open'; body = '<!-- fork-updater:upstream-status:start -->unclosed' }
        $valid = @{ number = 10; title = $issueTitle; state = 'open'; body = 'Maintainer notes' }
        $script:patchedIssues = @()
        Mock Invoke-GitHubApi {
            if ($method -eq 'PATCH') {
                $script:patchedIssues += $path
            }
            elseif ($path -match '/issues/10$') {
                return $valid
            }
            else {
                return $malformed
            }
        }

        CreateUpstreamAttentionIssue -repoInfo $repoInfo -issuesRepositoryName owners/notices `
            -existingIssues @($malformed, $valid) -PAT fake -userName user -WarningAction SilentlyContinue

        $script:patchedIssues | Should -Contain '/repos/owners/notices/issues/10'
        $script:patchedIssues | Should -Not -Contain '/repos/owners/notices/issues/9'
    }

    It "prefers an open diagnostic over a closed matching issue" {
        $closed = @{ number = 8; title = $issueTitle; state = 'closed'; body = 'closed note' }
        $open = @{ number = 9; title = $issueTitle; state = 'open'; body = 'Maintainer notes' }
        $script:readIssuePaths = @()
        Mock Invoke-GitHubApi {
            $script:readIssuePaths += $path
            if ($method -eq 'PATCH') { return }
            return $open
        }
        CreateUpstreamAttentionIssue -repoInfo $repoInfo -issuesRepositoryName owners/notices `
            -existingIssues @($closed, $open) -PAT fake -userName user
        $script:readIssuePaths | Should -Contain '/repos/owners/notices/issues/9'
        $script:readIssuePaths | Should -Not -Contain '/repos/owners/notices/issues/8'
        Should -Invoke CreateNewIssueForRepo -Times 0 -Exactly
    }

    It "marks an existing diagnostic resolved after a healthy scan without closing it" {
        $resolvedRepo = [PSCustomObject]@{
            repoName = 'forks/action'
            forkArchived = $false
            parentArchived = $false
            parentUrl = 'https://github.com/new-owner/action'
            compareUrl = 'https://github.com/forks/action/compare/main...new-owner:action:main'
            upstreamResolved = $true
            upstreamStatus = 'resolved'
            comparisonAvailable = $true
            updateAvailable = $false
            parentMoved = $false
        }
        $issue = @{
            number = 9
            title = $issueTitle
            state = 'open'
            body = "Old diagnostic`n<!-- fork-updater:upstream-status:start -->old<!-- fork-updater:upstream-status:end -->"
        }
        $script:patchedDiagnostic = $null
        Mock Get-OpenForkIssues { @($issue) }
        Mock Get-ForkIssueList { @($issue) }
        Mock Invoke-GitHubApi {
            if ($method -eq 'PATCH') {
                $script:patchedDiagnostic = $body
                return
            }
            return $issue
        }
        Mock CreateIssueFor {}
        CreateIssuesForReposWithUpdates -reposWithUpdates @($resolvedRepo) -issuesRepository owners/notices -PAT fake -usageOwners @()
        $script:patchedDiagnostic.body | Should -Match 'Status: \*\*resolved\*\*'
        $script:patchedDiagnostic.state | Should -BeNullOrEmpty
        Should -Invoke Get-ForkIssueList -Times 1 -Exactly -ParameterFilter { $state -eq 'all' }
    }

    It "records recovery on a closed notice and reopens it when the same error recurs" {
        $issue = @{
            number = 9; title = $issueTitle; state = 'closed'
            body = "Notes`n" + (Get-UpstreamStatusMessage -repoInfo $repoInfo)
        }
        $healthy = [PSCustomObject]@{
            repoName = 'forks/action'; forkArchived = $false; parentArchived = $false
            parentUrl = 'https://github.com/new-owner/action'; compareUrl = $null
            upstreamResolved = $true; upstreamStatus = 'resolved'
            comparisonAvailable = $true; updateAvailable = $false; parentMoved = $false
        }
        Mock Get-OpenForkIssues { @() }
        Mock Get-ForkIssueList { @($issue) }
        Mock Invoke-GitHubApi {
            if ($method -eq 'PATCH') {
                $issue.body = $body.body
                if ($body.state) { $issue.state = $body.state }
                return
            }
            return $issue
        }
        Mock CreateIssueFor {}
        CreateIssuesForReposWithUpdates -reposWithUpdates @($healthy) -issuesRepository owners/notices -PAT fake -usageOwners @()
        $issue.body | Should -Match 'Status: \*\*resolved\*\*'
        $issue.state | Should -Be 'closed'
        CreateUpstreamAttentionIssue -repoInfo $repoInfo -issuesRepositoryName owners/notices -existingIssues @($issue) -PAT fake -userName user | Out-Null
        $issue.state | Should -Be 'open'
        $issue.body | Should -Match 'permission_denied'
        Should -Invoke CreateNewIssueForRepo -Times 0 -Exactly
    }

    It "retains stale-link evidence when a diagnostic update fails" {
        $repo = [PSCustomObject]@{
            repoName = 'forks/action'; forkArchived = $false; parentArchived = $false
            parentUrl = 'https://github.com/new-owner/action'
            compareUrl = 'https://github.com/forks/action/compare/main...new-owner:action:main'
            upstreamResolved = $true; upstreamStatus = 'resolved'
            comparisonAvailable = $true; updateAvailable = $false; parentMoved = $false
        }
        $stale = @{ number = 7; title = 'Parent repository for [forks/action] has updates available'; state = 'open'; body = '[compare link](https://github.com/forks/action/compare/main...old-owner:main)' }
        $diagnostic = @{ number = 9; title = $issueTitle; state = 'open'; body = 'notes' }
        Mock Get-OpenForkIssues { @($stale, $diagnostic) }
        Mock Get-ForkIssueList { @($stale, $diagnostic) }
        Mock Invoke-GitHubApi { throw 'issue update failed' }
        Mock UpdateExistingUpdateIssueCompareLink {}
        CreateIssuesForReposWithUpdates -reposWithUpdates @($repo) -issuesRepository owners/notices -PAT fake -usageOwners @() -WarningAction SilentlyContinue
        Should -Invoke UpdateExistingUpdateIssueCompareLink -Times 0 -Exactly
    }

    It "defers stale-link repair when closed-issue lookup fails and no open diagnostic exists" {
        $repo = [PSCustomObject]@{
            repoName = 'forks/action'
            forkArchived = $false
            parentArchived = $false
            parentUrl = 'https://github.com/new-owner/action'
            compareUrl = 'https://github.com/forks/action/compare/main...new-owner:action:main'
            upstreamResolved = $true
            upstreamStatus = 'resolved'
            comparisonAvailable = $true
            updateAvailable = $false
            parentMoved = $false
        }
        $staleIssue = @{
            number = 7
            title = 'Parent repository for [forks/action] has updates available'
            state = 'open'
            body = '[Compare the fork with its verified upstream](https://github.com/forks/action/compare/main...old-owner:action:main)'
        }
        Mock Get-OpenForkIssues { @($staleIssue) }
        Mock Get-ForkIssueList { throw 'issue listing unavailable' }
        Mock UpdateExistingUpdateIssueCompareLink {}
        Mock CreateUpstreamAttentionIssue {}
        Mock CreateIssueFor {}
        CreateIssuesForReposWithUpdates -reposWithUpdates @($repo) -issuesRepository owners/notices -PAT fake `
            -usageOwners @() -WarningAction SilentlyContinue
        Should -Invoke UpdateExistingUpdateIssueCompareLink -Times 0 -Exactly
        Should -Invoke CreateUpstreamAttentionIssue -Times 0 -Exactly
    }

    It "reports stale references in the step summary without marking transient failures" {
        $repos = @(
            [PSCustomObject]@{ repoName = 'forks/action'; parentUrl = 'https://github.com/new-owner/action'; upstreamResolved = $true; upstreamStatus = 'resolved'; comparisonAvailable = $true; updateAvailable = $false; parentMoved = $false; parentArchived = $false; forkArchived = $false; needsAttention = $false }
            [PSCustomObject]@{ repoName = 'forks/other'; parentUrl = 'https://github.com/new-owner/other'; upstreamResolved = $true; upstreamStatus = 'transient_failure'; comparisonAvailable = $false; updateAvailable = $false; parentMoved = $false; parentArchived = $false; forkArchived = $false; needsAttention = $false }
        )
        $issues = @(
            @{ number = 1; state = 'open'; title = 'Parent repository for [forks/action] has updates available'; body = '[compare link](https://github.com/forks/action/compare/main...old:main)' }
            @{ number = 2; state = 'open'; title = 'Parent repository for [forks/other] has updates available'; body = '[compare link](https://github.com/forks/other/compare/main...old:main)' }
        )
        Mock Get-OpenForkIssues { $issues }
        Mock Get-ForkIssueList { $issues }
        Mock CreateUpstreamAttentionIssue { $true }
        Mock CreateIssueFor {}
        $previousSummary = $env:GITHUB_STEP_SUMMARY
        try {
            $env:GITHUB_STEP_SUMMARY = Join-Path $TestDrive 'summary.txt'
            CreateIssuesForReposWithUpdates -reposWithUpdates $repos -issuesRepository owners/notices -PAT fake -usageOwners @()
            $repos[0].needsAttention | Should -BeTrue
            $repos[1].needsAttention | Should -BeFalse
            Get-Content $env:GITHUB_STEP_SUMMARY | Should -Be 'Found [1] forks requiring upstream attention'
        }
        finally {
            $env:GITHUB_STEP_SUMMARY = $previousSummary
        }
    }

    It "reports a moved parent without creating a false update-available issue" {
        $movedRepo = [PSCustomObject]@{
            repoName = 'forks/action'
            parentArchived = $false
            parentUrl = 'https://github.com/new-owner/action'
            compareUrl = 'https://github.com/forks/action/compare/main...new-owner:main'
            upstreamResolved = $true
            upstreamStatus = 'resolved'
            comparisonAvailable = $true
            updateAvailable = $false
            parentMoved = $true
            parentPreviousName = 'old-owner/action'
            parentId = 22
            aheadBy = 0
            behindBy = 0
        }
        Mock Get-OpenForkIssues { @() }
        Mock Get-ForkIssueList { @() }
        Mock CreateUpstreamAttentionIssue {}
        Mock CreateIssueFor {}
        CreateIssuesForReposWithUpdates -reposWithUpdates @($movedRepo) -issuesRepository owners/notices -PAT fake -usageOwners @()
        Should -Invoke CreateUpstreamAttentionIssue -Times 1 -Exactly
        Should -Invoke CreateIssueFor -Times 0 -Exactly
        Should -Invoke Get-ForkIssueList -Times 1 -Exactly -ParameterFilter { $state -eq 'all' }
    }

    It "continues existing update notifications if diagnostic deduplication lookup fails" {
        $movedRepo = [PSCustomObject]@{
            repoName = 'forks/action'
            parentArchived = $false
            parentUrl = 'https://github.com/new-owner/action'
            compareUrl = 'https://github.com/forks/action/compare/main...new-owner:main'
            upstreamResolved = $true
            upstreamStatus = 'resolved'
            comparisonAvailable = $true
            updateAvailable = $true
            parentMoved = $true
            parentPreviousName = 'old-owner/action'
            parentId = 22
        }
        Mock Get-OpenForkIssues { @() }
        Mock Get-ForkIssueList { throw 'issues unavailable' }
        Mock CreateUpstreamAttentionIssue {}
        Mock CreateIssueFor {}
        CreateIssuesForReposWithUpdates -reposWithUpdates @($movedRepo) -issuesRepository owners/notices -PAT fake `
            -usageOwners @() -WarningAction SilentlyContinue
        Should -Invoke CreateUpstreamAttentionIssue -Times 0 -Exactly
        Should -Invoke CreateIssueFor -Times 1 -Exactly
    }
}

AfterAll {
    # reset logging to normal
    $DebugPreference = "SilentlyContinue"
}

Describe "FindAllRepos" {
    # It "returns more than 30 repositories for the user 'rajbos'" {
    #     # making sure that pagination works
    #     $result = FindAllRepos -userName 'rajbos' -PAT '$env:GITHUB_TOKEN'
    #     $result.Count | Should -BeGreaterThan 30
    # }

    It "returns more than repositories for the org 'devops-actions'" {
        # making sure that pagination works
        $result = FindAllRepos -org 'devops-actions' -PAT '$env:GITHUB_TOKEN'
        $result.Count | Should -BeGreaterThan 5
    }
}