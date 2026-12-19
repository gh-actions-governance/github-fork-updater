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
        $parentNameSeparator = $parent.full_name.IndexOf('/')
        $parentOwner = $parent.full_name.Substring(0, $parentNameSeparator)
        $parentRepositoryName = $parent.full_name.Substring($parentNameSeparator + 1)
        $qualifiedParentBranch = "${parentOwner}:${parentRepositoryName}:$([Uri]::EscapeDataString($parentDefaultBranch))"
        $compareUrl = "https://github.com/$($info.full_name)/compare/$([Uri]::EscapeDataString($forkDefaultBranch))...$qualifiedParentBranch"
    }

    $comparison = GetBranchComparison -fork $info.full_name -forkBranch $forkDefaultBranch `
        -parent $parent -parentBranch $parentDefaultBranch -PAT $PAT
    $parentMoved = $info.parent.full_name -ine $parent.full_name

    if (!$comparison.available) {
        Write-Warning "Could not compare [$($info.full_name)] with upstream [$($parent.full_name)]: $($comparison.message)"
    }
    else {
        Write-Information "Compared fork branch [$forkDefaultBranch] with upstream branch [$parentDefaultBranch]: upstream is ahead by [$($comparison.aheadBy)] and behind by [$($comparison.behindBy)] commits" -InformationAction Continue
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

    Write-Information "The repo is forked and the fork is from [$($parent.parentUrl)]" -InformationAction Continue
    return $parent.updateAvailable
}


function CheckAllReposInOrg {
    param (
        [string] $orgName,
        [string] $userName,
        [string] $PAT,
        [string] $issuesRepository
    )

    Write-Information -InformationAction Continue "Running a check on all repositories inside of organization [$orgName] with user [$userName] and a PAT that has length [$($PAT.Length)]"

    $repos = FindAllRepos -orgName $orgName -userName $userName -PAT $PAT

    $checkedForks = @()

    foreach ($repo in $repos) {
        if ($repo.fork -and !$repo.disabled) {
            Write-Information "Checking repository [$($repo.full_name)]" -InformationAction Continue
            
            $repoInfo = FindRepoOrigin -repoUrl $repo.url -userName $userName -PAT $PAT
            $repoInfo | Add-Member -NotePropertyName forkArchived -NotePropertyValue ([bool]$repo.archived) -Force

            if ($repoInfo.upstreamStatus -like '*rate_limited') {
                throw "Stopping fork scan because GitHub rate limits were exhausted while checking [$($repo.full_name)]."
            }
            $transientFailure = $repoInfo.upstreamStatus -like '*transient_failure'
            $eligibleArchivedParentNotice = $repoInfo.parentArchived -and !$repoInfo.forkArchived
            $needsAttention = $eligibleArchivedParentNotice -or (!$transientFailure -and (
                ($repoInfo.updateAvailable -and !$repoInfo.forkArchived) -or $repoInfo.parentMoved -or
                !$repoInfo.upstreamResolved -or !$repoInfo.comparisonAvailable
            ))
            $repoInfo | Add-Member -NotePropertyName needsAttention -NotePropertyValue ([bool]$needsAttention) -Force
            $checkedForks += $repoInfo

            if ($transientFailure) {
                Write-Warning "Skipping comparison diagnostics for [$($repo.full_name)] after a transient GitHub API failure; a later run will retry."
            }
            elseif ($needsAttention) {
                Write-Information "Found an upstream condition needing attention for [$($repo.full_name)]" -InformationAction Continue
            }
            else {
                Write-Information "No updates available from parent" -InformationAction Continue
            }
        }
        else {
            Write-Information "Skipping repository [$($repo.full_name)] since it is not a fork or is disabled" -InformationAction Continue
        }
    }

    return $checkedForks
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
        if ([regex]::Replace($current, "\r\n?", "`n") -cne [regex]::Replace($section, "\r\n?", "`n")) {
            $body = $body.Substring(0, $start) + $section + $body.Substring($end)
        }
    }

    $linkPattern = '\[(?<label>(?i:compare link|Compare the fork with its verified upstream))\]\((?<url>[^)\s]+)\)'
    if ([regex]::IsMatch($body, $linkPattern)) {
        return [regex]::Replace($body, $linkPattern, [System.Text.RegularExpressions.MatchEvaluator]{
            param($match)
            if ($match.Groups['url'].Value -ceq $compareUrl) { return $match.Value }
            return "[$($match.Groups['label'].Value)]($compareUrl)"
        })
    }

    return $body + "`n`n" + $section
}

function Get-StaleCompareReference {
    param (
        [object] $issues,
        [string] $canonicalParent
    )

    foreach ($issue in $issues) {
        $linkPattern = '\[(?i:compare link|Compare the fork with its verified upstream)\]\((?<url>https://github\.com/[^)\s]+)\)'
        foreach ($link in [regex]::Matches([string]$issue.body, $linkPattern)) {
            $reference = [regex]::Match($link.Groups['url'].Value, '\.{2,3}(?<owner>[A-Za-z0-9-]+):(?:(?<repository>[A-Za-z0-9_.-]+):)?(?<branch>[^)]+)$')
            if ($reference.Success) {
                $owner = $reference.Groups['owner'].Value
                $repository = $reference.Groups['repository'].Value
                $reportedParent = if ($repository) { "$owner/$repository" } else { $owner }
                $stale = if ($repository) {
                    $reportedParent -ine $canonicalParent
                }
                else {
                    $owner -ine ($canonicalParent -split '/', 2)[0]
                }
                if (!$stale) { continue }
                return [PSCustomObject]@{
                    isStale = $true
                    reference = "$reportedParent`:$($reference.Groups['branch'].Value)"
                    owner = $owner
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
        $match = [regex]::Match($body, $pattern)
        if ([regex]::Replace($match.Value, "\r\n?", "`n") -ceq [regex]::Replace($section, "\r\n?", "`n")) {
            return $body
        }
        return [regex]::Replace($body, $pattern, [System.Text.RegularExpressions.MatchEvaluator]{
            param($matchedSection)
            $null = $matchedSection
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

    if ($repoInfo.diagnosticResolved) {
        $lines += 'Status: **resolved**.'
        $lines += "The fork's upstream was verified by repository ID and its default branches were compared successfully."
        $lines += 'No upstream-resolution action is currently required.'
    }
    elseif (!$repoInfo.upstreamResolved) {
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
    $openIssues = @($matchingIssues | Where-Object { [string]$_.state -ieq 'open' })
    $issuesToUpdate = $openIssues
    if ($issuesToUpdate.Count -eq 0 -and $matchingIssues.Count -gt 0) {
        $issuesToUpdate = @($matchingIssues | Select-Object -First 1)
    }

    $diagnosticSaved = $false
    foreach ($candidateIssue in $issuesToUpdate) {
        try {
            # Re-read before changing or reopening so maintainer edits made after
            # the listing are retained.
            $current = Invoke-GitHubApi -path "/repos/$issuesRepositoryName/issues/$($candidateIssue.number)" -PAT $PAT
            $updatedBody = ConvertTo-UpstreamStatusBody -body $current.body -section (Get-UpstreamStatusMessage -repoInfo $repoInfo)
            if ($current.state -ieq 'open') {
                if ($updatedBody -cne $current.body) {
                    Invoke-GitHubApi -path "/repos/$issuesRepositoryName/issues/$($candidateIssue.number)" -PAT $PAT `
                        -method PATCH -body @{ body = $updatedBody } | Out-Null
                }
                $diagnosticSaved = $true
                continue
            }

            if ($current.state -ieq 'closed' -and $repoInfo.diagnosticResolved) {
                if ($updatedBody -cne $current.body) {
                    Invoke-GitHubApi -path "/repos/$issuesRepositoryName/issues/$($candidateIssue.number)" -PAT $PAT `
                        -method PATCH -body @{ body = $updatedBody } | Out-Null
                }
                $diagnosticSaved = $true
                continue
            }

            if ($current.state -ieq 'closed' -and $updatedBody -cne $current.body) {
                Invoke-GitHubApi -path "/repos/$issuesRepositoryName/issues/$($candidateIssue.number)" -PAT $PAT `
                    -method PATCH -body @{ state = 'open'; body = $updatedBody } | Out-Null
                $diagnosticSaved = $true
            }
            elseif ($current.state -ieq 'closed') {
                Write-Information "Upstream attention issue [$issueTitle] is closed and its diagnostic has not changed; not recreating it." -InformationAction Continue
                $diagnosticSaved = $true
            }
        }
        catch {
            Write-Warning "Could not update upstream attention issue #$($candidateIssue.number) for [$($repoInfo.repoName)]; leaving it unchanged. $_"
        }
    }

    if ($matchingIssues.Count -gt 0) { return $diagnosticSaved }
    if ($repoInfo.diagnosticResolved) { return $false }

    $body = "The updater could not safely compare the fork with its recorded upstream, or an existing update notice had a stale compare link.`n`n"
    $body += Get-UpstreamStatusMessage -repoInfo $repoInfo
    CreateNewIssueForRepo -repoInfo $repoInfo -issuesRepositoryName $issuesRepositoryName `
        -title $issueTitle -body $body -PAT $PAT -userName $userName -labels ''
    return $true
}

function UpdateExistingUpdateIssueCompareLink {
    param (
        [object] $repoInfo,
        [string] $issuesRepositoryName,
        [object] $existingIssues,
        [string] $PAT
    )

    if (!$repoInfo.upstreamResolved -or [string]::IsNullOrWhiteSpace($repoInfo.compareUrl)) { return }

    $issueTitle = "Parent repository for [$($repoInfo.repoName)] has updates available"
    foreach ($issue in @($existingIssues | Where-Object { $_.title -eq $issueTitle -and [string]$_.state -ieq 'open' })) {
        try {
            $updatedBody = ConvertTo-CompareLinkBody -body $issue.body -compareUrl $repoInfo.compareUrl
        }
        catch {
            Write-Warning "Could not repair compare link in issue #$($issue.number) for [$($repoInfo.repoName)]; leaving the issue unchanged. $_"
            continue
        }
        if ($updatedBody -ceq $issue.body) { continue }

        try {
            $current = Invoke-GitHubApi -path "/repos/$issuesRepositoryName/issues/$($issue.number)" -PAT $PAT
            if ($current.state -ine 'open') { continue }
            $updatedCurrentBody = ConvertTo-CompareLinkBody -body $current.body -compareUrl $repoInfo.compareUrl
            if ($updatedCurrentBody -cne $current.body) {
                Invoke-GitHubApi -path "/repos/$issuesRepositoryName/issues/$($issue.number)" -PAT $PAT `
                    -method PATCH -body @{ body = $updatedCurrentBody } | Out-Null
            }
        }
        catch {
            Write-Warning "Could not refresh compare link in issue #$($issue.number) for [$($repoInfo.repoName)]; leaving the issue unchanged. $_"
        }
    }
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

    #Write-Information -InformationAction Continue "- repoName $($repoInfo.repoName)"
    #Write-Information -InformationAction Continue "- parentUrl $($repoInfo.parentUrl)"
    #Write-Information -InformationAction Continue "- compareUrl $($repoInfo.compareUrl)"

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
                try {
                    $updatedBody = Set-ActionUsageSection -body $issue.body -section $section
                    if ($updatedBody -cne $issue.body) {
                        # Preserve edits made after the initial issues listing.
                        $current = Invoke-GitHubApi -path "/repos/$issuesRepositoryName/issues/$($issue.number)" -PAT $PAT
                        if ($current.state -ne 'open') { continue }
                        $updatedBody = Set-ActionUsageSection -body $current.body -section $section
                        Invoke-GitHubApi -path "/repos/$issuesRepositoryName/issues/$($issue.number)" -PAT $PAT -method PATCH -body @{ body = $updatedBody } | Out-Null
                    }
                }
                catch {
                    Write-Warning "Could not update archived notice #$($issue.number) for [$($repoInfo.repoName)]; leaving it unchanged. $_"
                }
            }
        }
        Write-Information "Issue with title [$issueTitle] already exists" -InformationAction Continue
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

    Write-Information -InformationAction Continue "Found $($existingIssues.Count) existing issues in issues repository [$issuesRepository]"

    foreach ($repo in $reposWithUpdates) {
            $canonicalParent = $null
            if ($repo.parentUrl -match '^https://github\.com/(?<name>[A-Za-z0-9-]+/[A-Za-z0-9_.-]+)/?$') {
                $canonicalParent = $Matches.name
        }
            if ($canonicalParent) {
            $updateTitle = "Parent repository for [$($repo.repoName)] has updates available"
                $updateIssues = @($existingIssues | Where-Object { $_.title -eq $updateTitle -and [string]$_.state -ieq 'open' })
                $staleReference = Get-StaleCompareReference -issues $updateIssues -canonicalParent $canonicalParent
            if ($staleReference.isStale) {
                $repo | Add-Member -NotePropertyName staleCompareReference -NotePropertyValue $staleReference.reference -Force
                if ($repo.upstreamStatus -notlike '*transient_failure') {
                    $repo | Add-Member -NotePropertyName needsAttention -NotePropertyValue $true -Force
                }
            }
        }
    }

    $diagnosticRepos = @($reposWithUpdates | Where-Object {
        $transientFailure = $_.upstreamStatus -like '*transient_failure'
        !$transientFailure -and (
            ($_.PSObject.Properties.Name -contains 'upstreamResolved' -and !$_.upstreamResolved) -or
            ($_.PSObject.Properties.Name -contains 'comparisonAvailable' -and !$_.comparisonAvailable) -or
            ($_.PSObject.Properties.Name -contains 'parentMoved' -and $_.parentMoved) -or
            ($_.PSObject.Properties.Name -contains 'staleCompareReference' -and $_.staleCompareReference)
        )
    })
    $allIssues = $existingIssues
    $allIssuesAvailable = $true
    $healthyRepos = @($reposWithUpdates | Where-Object { $_.upstreamResolved -and $_.comparisonAvailable })
    if ($diagnosticRepos.Count -gt 0 -or $healthyRepos.Count -gt 0) {
        try {
            $allIssues = @(Get-ForkIssueList -repository $issuesRepository -PAT $PAT -state all)
        }
        catch {
            $allIssuesAvailable = $false
            Write-Warning "Could not check closed upstream-attention issues in [$issuesRepository]; new diagnostics will be skipped to avoid duplicates. Existing update/archive notifications will still be processed. $_"
        }
    }

    $usageScan = $null
    if (@($reposWithUpdates | Where-Object { $_.parentArchived -and !$_.forkArchived }).Count -gt 0) {
        $usageScan = Get-ActionUsageScan -owners $usageOwners -PAT $PAT
    }
    foreach ($repo in $reposWithUpdates) {
        $issueTitle = "Parent repository for [$($repo.repoName)] needs attention"
        $openDiagnostic = @($existingIssues | Where-Object {
            $_.title -eq $issueTitle -and [string]$_.state -ieq 'open'
        })
        $hasResolutionStatus = $repo.PSObject.Properties.Name -contains 'upstreamResolved'
        $hasComparisonStatus = $repo.PSObject.Properties.Name -contains 'comparisonAvailable'
        $transientFailure = $repo.upstreamStatus -like '*transient_failure'
        $needsDiagnostic = !$transientFailure -and (
            ($hasResolutionStatus -and !$repo.upstreamResolved) -or
            ($hasComparisonStatus -and !$repo.comparisonAvailable) -or
            $repo.parentMoved -or $repo.staleCompareReference
        )
        $hasHealthyComparison = $repo.upstreamResolved -and $repo.comparisonAvailable -and
            !$repo.parentMoved -and !$repo.staleCompareReference
        $matchingDiagnostics = @($allIssues | Where-Object { $_.title -eq $issueTitle })
        if ($matchingDiagnostics.Count -gt 0 -and $hasHealthyComparison -and !$transientFailure) {
            $repo | Add-Member -NotePropertyName diagnosticResolved -NotePropertyValue $true -Force
        }
        $diagnosticSaved = $false
        if ($needsDiagnostic -or ($matchingDiagnostics.Count -gt 0 -and $hasHealthyComparison -and !$transientFailure)) {
            $diagnosticIssues = if ($allIssuesAvailable) { $allIssues } else { $existingIssues }
            if ($allIssuesAvailable -or $openDiagnostic.Count -gt 0) {
                $diagnosticSaved = CreateUpstreamAttentionIssue -repoInfo $repo -issuesRepositoryName $issuesRepository `
                    -existingIssues $diagnosticIssues -PAT $PAT -userName $userName
            }
        }
        $deferStaleLinkRepair = $repo.staleCompareReference -and !$diagnosticSaved
        if ($repo.upstreamResolved -and $repo.compareUrl -and !$deferStaleLinkRepair) {
            $issuesForLinkRepair = if ($allIssuesAvailable) { $allIssues } else { $existingIssues }
            UpdateExistingUpdateIssueCompareLink -repoInfo $repo -issuesRepositoryName $issuesRepository `
                -existingIssues $issuesForLinkRepair -PAT $PAT
        }
        $hasUpdateStatus = $repo.PSObject.Properties.Name -contains 'updateAvailable'
        if (($repo.parentArchived -and !$repo.forkArchived) -or (!$repo.forkArchived -and (!$hasUpdateStatus -or $repo.updateAvailable))) {
            CreateIssueFor -repoInfo $repo -issuesRepositoryName $issuesRepository -existingIssues $existingIssues `
                -PAT $PAT -userName $userName -usageScan $usageScan
        }
    }

    $attentionCount = @($reposWithUpdates | Where-Object needsAttention).Count
    Write-Information "Found [$attentionCount] forks requiring upstream attention" -InformationAction Continue
    if ($null -ne $env:GITHUB_STEP_SUMMARY) {
        Write-Output "Found [$attentionCount] forks requiring upstream attention" >> $env:GITHUB_STEP_SUMMARY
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

    if (@($reposWithUpdates).Count -gt 0) {
        CreateIssuesForReposWithUpdates $reposWithUpdates -issuesRepository $issuesRepository -userName $userName -PAT $PAT -usageOwners $usageOwners
    }

    return @($reposWithUpdates | Where-Object needsAttention)
}
