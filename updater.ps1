# example calls:
# .\updater.ps1 -orgName "rajbos-actions" -userName "xxx" -PAT $env:GitHubPAT
param (
    [string] $orgName,
    [string] $userName,
    [string] $PAT,
    [string] $issuesRepository,
    [string[]] $usageOwners
)

# example parameters:
#$repoUrl = "https://api.github.com/repos/rajbos-actions/test-repo"
#$orgName = "rajbos-actions"

# pull in central calls library
. $PSScriptRoot\github-calls.ps1
. $PSScriptRoot\library.ps1

# placeholder to enable testing locally
$testingLocally = $false

function FindRepoOrigin {
    param (
        [string] $repoUrl,
        [string] $userName,
        [string] $PAT
    )

    if ($repoUrl -notmatch '^https://api\.github\.com/repos/(?<repo>[A-Za-z0-9-]+/[A-Za-z0-9_.-]+)/?$') {
        throw "Unsupported fork repository URL [$repoUrl]"
    }

    $forkName = $Matches.repo
    try {
        $info = Invoke-GitHubApi -path "/repos/$forkName" -PAT $PAT
    }
    catch {
        $failure = Get-GitHubApiErrorDetail -ErrorRecord $_
        $status = if ($failure.category -eq 'not_found') { 'fork_unavailable_or_inaccessible' } else { "fork_$($failure.category)" }
        Write-Warning "Could not read fork [$forkName]: $($failure.message)"
        return [PSCustomObject]@{
            repoName = $forkName
            upstreamResolved = $false
            upstreamStatus = $status
            upstreamMessage = $failure.message
            parentId = $null
            reportedParentName = $null
            parentUrl = $null
            parentArchived = $false
            defaultBranch = $null
            forkDefaultBranch = $null
            parentDefaultBranch = $null
            lastPushRepo = $null
            lastPushParent = $null
            updateAvailable = $false
            comparisonAvailable = $false
            comparisonStatus = $null
            compareUrl = $null
            parentMoved = $false
            parentPreviousName = $null
            aheadBy = $null
            behindBy = $null
        }
    }

    if ($false -eq $info.fork) {
        Write-Error "The repo with url [$repoUrl] is not a fork"
        throw
    }

    if ($null -eq $info.parent) {
        return [PSCustomObject]@{
            repoName = $info.full_name
            upstreamResolved = $false
            upstreamStatus = 'parent_metadata_missing'
            upstreamMessage = 'GitHub did not include the fork parent in its repository response.'
            parentId = $null
            reportedParentName = $null
            parentUrl = $null
            parentArchived = $false
            defaultBranch = $null
            forkDefaultBranch = $info.default_branch
            parentDefaultBranch = $null
            lastPushRepo = $info.pushed_at
            lastPushParent = $null
            updateAvailable = $false
            comparisonAvailable = $false
            comparisonStatus = $null
            compareUrl = $null
            parentMoved = $false
            parentPreviousName = $null
            aheadBy = $null
            behindBy = $null
        }
    }

    $parentResolution = GetCanonicalParent -parent $info.parent -PAT $PAT
    if (!$parentResolution.resolved) {
        Write-Warning "Could not resolve upstream for [$($info.full_name)]: $($parentResolution.message)"
        return [PSCustomObject]@{
            repoName = $info.full_name
            upstreamResolved = $false
            upstreamStatus = $parentResolution.status
            upstreamMessage = $parentResolution.message
            parentId = $info.parent.id
            reportedParentName = $info.parent.full_name
            parentUrl = $null
            parentArchived = $false
            defaultBranch = $null
            forkDefaultBranch = $info.default_branch
            parentDefaultBranch = $null
            lastPushRepo = $info.pushed_at
            lastPushParent = $null
            updateAvailable = $false
            comparisonAvailable = $false
            comparisonStatus = $null
            compareUrl = $null
            parentMoved = $false
            parentPreviousName = $null
            aheadBy = $null
            behindBy = $null
        }
    }

    $parent = $parentResolution.repository
    $forkDefaultBranch = [string]$info.default_branch
    $parentDefaultBranch = [string]$parent.default_branch
    $compareUrl = $null
    if (![string]::IsNullOrWhiteSpace($forkDefaultBranch) -and
        ![string]::IsNullOrWhiteSpace($parentDefaultBranch)) {
        $compareUrl = "https://github.com/$($info.full_name)/compare/$([Uri]::EscapeDataString($forkDefaultBranch))...$($parent.owner.login):$([Uri]::EscapeDataString($parentDefaultBranch))"
    }

    $comparison = GetBranchComparison -fork $info.full_name -forkBranch $forkDefaultBranch `
        -parent $parent -parentBranch $parentDefaultBranch -PAT $PAT
    $parentMoved = $info.parent.full_name -ine $parent.full_name

    if (!$comparison.available) {
        Write-Warning "Could not compare [$($info.full_name)] with upstream [$($parent.full_name)]: $($comparison.message)"
    }
    else {
        Write-Host "Compared fork branch [$forkDefaultBranch] with upstream branch [$parentDefaultBranch]: upstream is ahead by [$($comparison.aheadBy)] and behind by [$($comparison.behindBy)] commits"
    }
    if ($parentMoved) {
        Write-Warning "The fork reports upstream [$($info.parent.full_name)], which resolves by repository ID [$($parent.id)] to canonical upstream [$($parent.full_name)]"
    }

    return [PSCustomObject]@{
        repoName = $info.full_name
        upstreamResolved = $true
        upstreamStatus = if ($comparison.available) { 'resolved' } else { $comparison.status }
        upstreamMessage = $comparison.message
        parentId = $parent.id
        reportedParentName = $info.parent.full_name
        parentUrl = $parent.html_url
        parentArchived = $parent.archived
        defaultBranch = $parentDefaultBranch
        forkDefaultBranch = $forkDefaultBranch
        parentDefaultBranch = $parentDefaultBranch
        lastPushRepo = $info.pushed_at
        lastPushParent = $parent.pushed_at
        updateAvailable = ($comparison.available -and $comparison.aheadBy -gt 0)
        comparisonAvailable = $comparison.available
        comparisonStatus = $comparison.comparisonStatus
        compareUrl = $compareUrl
        parentMoved = $parentMoved
        parentPreviousName = if ($parentMoved) { $info.parent.full_name } else { $null }
        aheadBy = $comparison.aheadBy
        behindBy = $comparison.behindBy
    }
}


function GetParentHasUpdatesAvailable {
    param (
        [string] $repoUrl,
        [string] $userName,
        [string] $PAT
    )

    $parent = FindRepoOrigin -repoUrl $repoUrl -userName $userName -PAT $PAT
    if ($null -eq $parent) {
        return $false
    }

    if (!$parent.upstreamResolved -or !$parent.comparisonAvailable) {
        throw "Cannot determine whether fork [$($parent.repoName)] has upstream updates: [$($parent.upstreamStatus)] $($parent.upstreamMessage)"
    }

    Write-Host "The repo is forked and the fork is from [$($parent.parentUrl)]"
    return $parent.updateAvailable
}


function CheckAllReposInOrg {
    param (
        [string] $orgName,
        [string] $userName,
        [string] $PAT,
        [string] $issuesRepository
    )

    Write-Host "Running a check on all repositories inside of organization [$orgName] with user [$userName] and a PAT that has length [$($PAT.Length)]"

    $repos = FindAllRepos -orgName $orgName -userName $userName -PAT $PAT

    # create hastable
    $reposWithUpdates = @()

    foreach ($repo in $repos) {
        if ($repo.fork -and !$repo.archived -and !$repo.disabled) {
            Write-Host "Checking repository [$($repo.full_name)]"
            
            $repoInfo = FindRepoOrigin -repoUrl $repo.url -userName $userName -PAT $PAT
            if ($repoInfo.updateAvailable -or $repoInfo.parentArchived -or $repoInfo.parentMoved -or
                !$repoInfo.upstreamResolved -or !$repoInfo.comparisonAvailable) {
                Write-Host "Found an upstream condition needing attention for [$($repo.full_name)]"
                $reposWithUpdates += $repoInfo
            } 
            else {
                Write-Host "No updates available from parent"
            }
        }
        else {
            Write-Host "Skipping repository [$($repo.full_name)] since it is not a fork or has been archived or is disabled"
        }
    }

    Write-Host "Found [$($reposWithUpdates.Count)] forks requiring upstream attention"
    if ($null -ne $env:GITHUB_STEP_SUMMARY) {
        Write-Output "Found [$($reposWithUpdates.Count)] forks requiring upstream attention" >> $env:GITHUB_STEP_SUMMARY
    }
    return $reposWithUpdates
}

function ConvertTo-CompareLinkBody {
    param (
        [string] $body,
        [string] $compareUrl
    )

    if ([string]::IsNullOrWhiteSpace($compareUrl)) { return $body }

    $startMarker = '<!-- fork-updater:compare-link:start -->'
    $endMarker = '<!-- fork-updater:compare-link:end -->'
    $startCount = [regex]::Matches($body, [regex]::Escape($startMarker)).Count
    $endCount = [regex]::Matches($body, [regex]::Escape($endMarker)).Count
    $sectionPattern = '(?s)<!-- fork-updater:compare-link:start -->.*?<!-- fork-updater:compare-link:end -->'
    if ($startCount -ne $endCount -or $startCount -gt 1 -or
        ($startCount -eq 1 -and ![regex]::IsMatch($body, $sectionPattern))) {
        throw "Malformed or duplicate compare-link markers; refusing to overwrite the issue body."
    }

    $section = "$startMarker`n### Current upstream compare`n[Compare the fork with its verified upstream]($compareUrl)`n$endMarker"
    if ($startCount -eq 1) {
        $start = $body.IndexOf($startMarker, [StringComparison]::Ordinal)
        $end = $body.IndexOf($endMarker, $start, [StringComparison]::Ordinal) + $endMarker.Length
        $current = $body.Substring($start, $end - $start)
        if ($current -ceq $section) { return $body }
        return $body.Substring(0, $start) + $section + $body.Substring($end)
    }

    $compareLink = [regex]::Match($body, '\[compare link\]\([^)]+\)')
    if ($compareLink.Success) {
        $replacement = "[compare link]($compareUrl)"
        if ($compareLink.Value -ceq $replacement) { return $body }
        return $body.Substring(0, $compareLink.Index) + $replacement +
            $body.Substring($compareLink.Index + $compareLink.Length)
    }

    return $body + "`n`n" + $section
}

function Get-StaleCompareReference {
    param (
        [object] $issues,
        [string] $canonicalOwner
    )

    foreach ($issue in $issues) {
        foreach ($link in [regex]::Matches([string]$issue.body, '\[compare link\]\((?<url>https://github\.com/[^)\s]+)\)')) {
            $reference = [regex]::Match($link.Groups['url'].Value, '\.{2,3}(?<owner>[A-Za-z0-9-]+):(?<branch>[^)]+)$')
            if ($reference.Success -and $reference.Groups['owner'].Value -ine $canonicalOwner) {
                return [PSCustomObject]@{
                    isStale = $true
                    reference = "$($reference.Groups['owner'].Value):$($reference.Groups['branch'].Value)"
                    owner = $reference.Groups['owner'].Value
                }
            }
        }
    }

    return [PSCustomObject]@{ isStale = $false; reference = $null; owner = $null }
}

function ConvertTo-UpstreamStatusBody {
    param (
        [string] $body,
        [string] $section
    )

    $pattern = '(?s)<!-- fork-updater:upstream-status:start -->.*?<!-- fork-updater:upstream-status:end -->'
    $starts = [regex]::Matches($body, '<!-- fork-updater:upstream-status:start -->').Count
    $ends = [regex]::Matches($body, '<!-- fork-updater:upstream-status:end -->').Count
    if ($starts -ne $ends -or $starts -gt 1 -or ($starts -eq 1 -and ![regex]::IsMatch($body, $pattern))) {
        throw "Malformed or duplicate upstream-status markers; refusing to overwrite the issue body."
    }
    if ([regex]::IsMatch($body, $pattern)) {
        return [regex]::Replace($body, $pattern, [System.Text.RegularExpressions.MatchEvaluator]{
            param($match)
            $null = $match
            $section
        })
    }
    return $body + "`n`n" + $section
}

function Get-UpstreamStatusMessage {
    param ([object] $repoInfo)

    $lines = @(
        '<!-- fork-updater:upstream-status:start -->'
        '### Upstream resolution status'
    )

    if (!$repoInfo.upstreamResolved) {
        $lines += "Status: **$($repoInfo.upstreamStatus)**."
        $lines += $repoInfo.upstreamMessage
        if ($repoInfo.upstreamStatus -eq 'permission_denied' -or
            $repoInfo.upstreamStatus -eq 'fork_permission_denied') {
            $lines += 'Action: ask a repository administrator to verify that the updater token can read the fork and its upstream.'
        }
        elseif ($repoInfo.upstreamStatus -eq 'unavailable_or_inaccessible' -or
            $repoInfo.upstreamStatus -eq 'fork_unavailable_or_inaccessible') {
            $lines += 'Action: verify that the recorded upstream still exists and that the updater token has read access. GitHub may return 404 for either a missing repository or one hidden from this token.'
        }
        elseif ($repoInfo.upstreamStatus -like '*rate_limited') {
            $lines += 'Action: check the token quota and retry after the rate limit resets; no replacement repository was selected.'
        }
        elseif ($repoInfo.upstreamStatus -eq 'identity_mismatch') {
            $lines += 'Action: verify the fork relationship and upstream identity manually. The updater will not use the replacement repository based only on its name.'
        }
        else {
            $lines += 'Action: verify the fork relationship, the upstream repository, and the updater token permissions.'
        }
    }
    elseif ($repoInfo.parentMoved) {
        $lines += "The fork metadata reported upstream [$($repoInfo.parentPreviousName)], but resolving its recorded repository ID [$($repoInfo.parentId)] confirmed the canonical upstream is [$($repoInfo.parentUrl)]."
        $lines += 'The canonical upstream was verified by stable repository ID; the old name was not used as an identity.'
        if ($repoInfo.compareUrl) { $lines += "Compare: [$($repoInfo.parentUrl)]($($repoInfo.parentUrl)) and [$($repoInfo.compareUrl)]($($repoInfo.compareUrl))" }
        if ($repoInfo.comparisonAvailable) {
            $lines += 'Action: review the comparison and confirm the fork still tracks the intended parent.'
        }
        else {
            $lines += "Comparison status: **$($repoInfo.upstreamStatus)**. $($repoInfo.upstreamMessage)"
            $lines += 'Action: verify branch names and token read access, then rerun the comparison.'
        }
    }
    elseif ($repoInfo.staleCompareReference -and $repoInfo.comparisonAvailable) {
        $lines += "An existing update notice linked to the old compare head [$($repoInfo.staleCompareReference)]. That text is treated only as a stale link, not as evidence of upstream identity."
        $lines += "The fork's canonical upstream was independently verified as [$($repoInfo.parentUrl)] with repository ID [$($repoInfo.parentId)]."
        if ($repoInfo.compareUrl) { $lines += "Current compare: [$($repoInfo.compareUrl)]($($repoInfo.compareUrl))" }
        $lines += 'Action: review the corrected comparison and confirm the fork relationship.'
    }
    elseif ($repoInfo.staleCompareReference) {
        $lines += "An existing update notice linked to the old compare head [$($repoInfo.staleCompareReference)]. That text is treated only as a stale link, not as evidence of upstream identity."
        $lines += "The fork's canonical upstream was independently verified as [$($repoInfo.parentUrl)] with repository ID [$($repoInfo.parentId)]."
        $lines += "Comparison status: **$($repoInfo.upstreamStatus)**. $($repoInfo.upstreamMessage)"
        $lines += 'Action: verify branch names and token read access, then rerun the comparison.'
    }
    else {
        $lines += "Status: **$($repoInfo.upstreamStatus)**."
        $lines += $repoInfo.upstreamMessage
        $lines += 'Action: verify the default branches and token read access, then rerun the updater.'
    }

    $lines += '<!-- fork-updater:upstream-status:end -->'
    return $lines -join "`n"
}

function CreateUpstreamAttentionIssue {
    param (
        [object] $repoInfo,
        [string] $issuesRepositoryName,
        [object] $existingIssues,
        [string] $PAT,
        [string] $userName
    )

    $issueTitle = "Parent repository for [$($repoInfo.repoName)] needs attention"
    $matchingIssues = @($existingIssues | Where-Object { $_.title -eq $issueTitle })
    $openIssue = $null
    foreach ($candidateIssue in $matchingIssues) {
        if ([string]$candidateIssue.state -ieq 'open') {
            $openIssue = $candidateIssue
            break
        }
    }
    if ($null -ne $openIssue) {
        $current = Invoke-GitHubApi -path "/repos/$issuesRepositoryName/issues/$($openIssue.number)" -PAT $PAT
        if ($current.state -ne 'open') { return }
        $updatedBody = ConvertTo-UpstreamStatusBody -body $current.body -section (Get-UpstreamStatusMessage -repoInfo $repoInfo)
        if ($updatedBody -cne $current.body) {
            Invoke-GitHubApi -path "/repos/$issuesRepositoryName/issues/$($openIssue.number)" -PAT $PAT `
                -method PATCH -body @{ body = $updatedBody } | Out-Null
        }
        return
    }

    if ($matchingIssues.Count -gt 0) {
        $closedIssue = $matchingIssues | Select-Object -First 1
        $updatedBody = ConvertTo-UpstreamStatusBody -body $closedIssue.body -section (Get-UpstreamStatusMessage -repoInfo $repoInfo)
        if ($updatedBody -cne $closedIssue.body) {
            Invoke-GitHubApi -path "/repos/$issuesRepositoryName/issues/$($closedIssue.number)" -PAT $PAT `
                -method PATCH -body @{ state = 'open'; body = $updatedBody } | Out-Null
        }
        else {
            Write-Host "Upstream attention issue [$issueTitle] is closed and its diagnostic has not changed; not recreating it."
        }
        return
    }

    $body = "The updater could not safely compare the fork with its recorded upstream, or an existing update notice had a stale compare link.`n`n"
    $body += Get-UpstreamStatusMessage -repoInfo $repoInfo
    CreateNewIssueForRepo -repoInfo $repoInfo -issuesRepositoryName $issuesRepositoryName `
        -title $issueTitle -body $body -PAT $PAT -userName $userName -labels ''
}

function CreateIssueFor { 
    param (
        [object] $repoInfo,
        [string] $issuesRepositoryName,
        [object] $existingIssues,
        [string] $PAT,
        [string] $userName,
        [object] $usageScan
    )

    #Write-Host "- repoName $($repoInfo.repoName)"
    #Write-Host "- parentUrl $($repoInfo.parentUrl)"
    #Write-Host "- compareUrl $($repoInfo.compareUrl)"

    $labels = ""
    if ($repoInfo.parentArchived) {
        $issueTitle = "Parent repository for [$($repoInfo.repoName)] is archived"
        $body = "The parent repository for **[$($repoInfo.repoName)](https://github.com/$($repoInfo.repoName))** is archived. `r`n### Important!`r`nConsider revisiting the usage and find alternatives.`r`nLeave this issue open or it will be recreated."
        $labels = "parent-archived"
        if ($null -ne $usageScan) {
            $section = Get-ActionUsageMessage -scan $usageScan -fork $repoInfo.repoName -parentUrl $repoInfo.parentUrl
            $body = Set-ActionUsageSection -body $body -section $section
        }
    } else {
        $body = "The parent repository for **[$($repoInfo.repoName)](https://github.com/$($repoInfo.repoName))** has updates available. `r`n### Important!`r`nClick on this [compare link]($($repoInfo.compareUrl)) to check the incoming changes before updating the fork. `r`n `r`n### To update the fork`r`nAdd the label **update-fork** to this issue to update the fork automatically."
        $issueTitle = "Parent repository for [$($repoInfo.repoName)] has updates available"
        $labels = "update-available"
    }
    $existingIssueForRepo = $existingIssues | Where-Object {$_.title -eq $issueTitle}

    if ($null -eq $existingIssueForRepo) {
        CreateNewIssueForRepo -repoInfo $repoInfo -issuesRepositoryName $issuesRepositoryName -title $issueTitle -body $body -PAT $PAT -userName $userName -labels $labels
    } 
    else {
        if ($repoInfo.parentArchived -and $null -ne $usageScan) {
            foreach ($issue in $existingIssueForRepo) {
                $updatedBody = Set-ActionUsageSection -body $issue.body -section $section
                if ($updatedBody -cne $issue.body) {
                    # Preserve edits made after the initial issues listing.
                    $current = Invoke-GitHubApi -path "/repos/$issuesRepositoryName/issues/$($issue.number)" -PAT $PAT
                    if ($current.state -ne 'open') { continue }
                    $updatedBody = Set-ActionUsageSection -body $current.body -section $section
                    Invoke-GitHubApi -path "/repos/$issuesRepositoryName/issues/$($issue.number)" -PAT $PAT -method PATCH -body @{ body = $updatedBody } | Out-Null
                }
            }
        }
        elseif (!$repoInfo.parentArchived -and $repoInfo.compareUrl) {
            foreach ($issue in $existingIssueForRepo) {
                $updatedBody = ConvertTo-CompareLinkBody -body $issue.body -compareUrl $repoInfo.compareUrl
                if ($updatedBody -cne $issue.body) {
                    $current = Invoke-GitHubApi -path "/repos/$issuesRepositoryName/issues/$($issue.number)" -PAT $PAT
                    if ($current.state -ne 'open') { continue }
                    $updatedBody = ConvertTo-CompareLinkBody -body $current.body -compareUrl $repoInfo.compareUrl
                    if ($updatedBody -cne $current.body) {
                        Invoke-GitHubApi -path "/repos/$issuesRepositoryName/issues/$($issue.number)" -PAT $PAT `
                            -method PATCH -body @{ body = $updatedBody } | Out-Null
                    }
                }
            }
        }
        Write-Host "Issue with title [$issueTitle] already exists"
    }
}

function CreateIssuesForReposWithUpdates {
    param(
         [object] $reposWithUpdates,
         [string] $issuesRepository,
         [string] $PAT,
         [string] $userName,
         [string[]] $usageOwners
    )

    $existingIssues = @(Get-OpenForkIssues -repository $issuesRepository -PAT $PAT)

    Write-Host "Found $($existingIssues.Count) existing issues in issues repository [$issuesRepository]"

    $diagnosticRepos = @($reposWithUpdates | Where-Object {
        ($_.PSObject.Properties.Name -contains 'upstreamResolved' -and !$_.upstreamResolved) -or
        ($_.PSObject.Properties.Name -contains 'comparisonAvailable' -and !$_.comparisonAvailable) -or
        ($_.PSObject.Properties.Name -contains 'parentMoved' -and $_.parentMoved)
    })
    $allIssues = $existingIssues
    $allIssuesAvailable = $true
    if ($diagnosticRepos.Count -gt 0) {
        try {
            $allIssues = @(Get-ForkIssueList -repository $issuesRepository -PAT $PAT -state all)
        }
        catch {
            $allIssuesAvailable = $false
            Write-Warning "Could not check closed upstream-attention issues in [$issuesRepository]; new diagnostics will be skipped to avoid duplicates. Existing update/archive notifications will still be processed. $_"
        }
    }

    $usageScan = $null
    if (@($reposWithUpdates | Where-Object parentArchived).Count -gt 0) {
        $usageScan = Get-ActionUsageScan -owners $usageOwners -PAT $PAT
    }
    foreach ($repo in $reposWithUpdates) {
        $canonicalOwner = $null
        if ($repo.parentUrl -match '^https://github\.com/(?<owner>[A-Za-z0-9-]+)/') {
            $canonicalOwner = $Matches.owner
        }
        if ($canonicalOwner) {
            $updateTitle = "Parent repository for [$($repo.repoName)] has updates available"
            $updateIssues = @($existingIssues | Where-Object { $_.title -eq $updateTitle })
            $staleReference = Get-StaleCompareReference -issues $updateIssues -canonicalOwner $canonicalOwner
            if ($staleReference.isStale) {
                $repo | Add-Member -NotePropertyName staleCompareReference -NotePropertyValue $staleReference.reference -Force
            }
        }
        $hasResolutionStatus = $repo.PSObject.Properties.Name -contains 'upstreamResolved'
        $hasComparisonStatus = $repo.PSObject.Properties.Name -contains 'comparisonAvailable'
        if (($hasResolutionStatus -and !$repo.upstreamResolved) -or
            ($hasComparisonStatus -and !$repo.comparisonAvailable) -or
            $repo.parentMoved -or $repo.staleCompareReference) {
            $openDiagnostic = @($existingIssues | Where-Object {
                $_.title -eq "Parent repository for [$($repo.repoName)] needs attention"
            })
            if ($allIssuesAvailable -or $openDiagnostic.Count -gt 0) {
                CreateUpstreamAttentionIssue -repoInfo $repo -issuesRepositoryName $issuesRepository `
                    -existingIssues $allIssues -PAT $PAT -userName $userName
            }
        }
        $hasUpdateStatus = $repo.PSObject.Properties.Name -contains 'updateAvailable'
        if ($repo.parentArchived -or !$hasUpdateStatus -or $repo.updateAvailable) {
            CreateIssueFor -repoInfo $repo -issuesRepositoryName $issuesRepository -existingIssues $existingIssues `
                -PAT $PAT -userName $userName -usageScan $usageScan
        }
    }
}

function TestLocally {
    param (
        [string] $orgName,
        [string] $userName,
        [string] $PAT,
        [string] $issuesRepository,
        [string[]] $usageOwners
    )

    $env:reposWithUpdates = $null
    # load the repos with updates if we don't have them available yet
    if($null -eq $env:reposWithUpdates) {
        $env:reposWithUpdates = (CheckAllReposInOrg -orgName $orgName -userName $userName -PAT $PAT -issuesRepository $issuesRepository) | ConvertTo-Json
    }

    if ($env:reposWithUpdates.Count -gt 0) {
        CreateIssuesForReposWithUpdates ($env:reposWithUpdates | ConvertFrom-Json) -issuesRepository $issuesRepository -userName $userName -PAT $PAT -usageOwners $usageOwners
    }
}

# uncomment to test locally
#$orgName = "rajbos"; $userName = "xxx"; $PAT = $env:GitHubPAT; $testingLocally = $true; $issuesRepository = "rajbos/github-fork-updater"

if ($MyInvocation.InvocationName -eq '.') { return }

if (!$usageOwners -or $usageOwners.Count -eq 0) {
    $usageOwners = @(if ($orgName) { $orgName } else { $userName })
}

if ($testingLocally) {
    TestLocally -orgName $orgName -userName $userName -PAT $PAT -issuesRepository $issuesRepository -usageOwners $usageOwners
}
else {
    # production flow:
    $reposWithUpdates = CheckAllReposInOrg -orgName $orgName -userName $userName -PAT $PAT -issuesRepository $issuesRepository

    if ($reposWithUpdates.Count -gt 0) {
        CreateIssuesForReposWithUpdates $reposWithUpdates -issuesRepository $issuesRepository -userName $userName -PAT $PAT -usageOwners $usageOwners
    }

    return $reposWithUpdates
}
