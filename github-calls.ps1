
# placeholder for caching headers
$CentralHeaders
function Invoke-GitHubApi {
    param (
        [string] $path,
        [string] $PAT,
        [ValidateSet('GET', 'POST', 'PATCH')]
        [string] $method = 'GET',
        [object] $body
    )

    if ($path -notmatch '^/(users|orgs|repos|repositories)/') {
        throw "Unsupported GitHub API path"
    }
    $parameters = @{
        Uri = "https://api.github.com$path"
        Headers = @{ Authorization = "Bearer $PAT"; Accept = 'application/vnd.github+json' }
        Method = $method
        ErrorAction = 'Stop'
    }
    if ($PSBoundParameters.ContainsKey('body')) {
        $parameters.ContentType = 'application/json; charset=utf-8'
        $parameters.Body = [System.Text.Encoding]::UTF8.GetBytes(($body | ConvertTo-Json -Depth 20))
    }
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            return Invoke-RestMethod @parameters
        }
        catch {
            $response = $_.Exception.Response
            $statusCode = if ($null -ne $response -and $null -ne $response.StatusCode) {
                [int]$response.StatusCode
            }
            else {
                $null
            }
            $exhausted = $response -and $response.Headers.Contains('X-RateLimit-Remaining') -and
                (@($response.Headers.GetValues('X-RateLimit-Remaining'))[0] -eq '0')
            $rateLimited = $_.ErrorDetails.Message -match '(?i)rate limit'
            if ($statusCode -eq 401 -or $statusCode -eq 429 -or $exhausted -or $rateLimited) {
                $_.Exception.Data['StopUsageScan'] = $true
            }

            $transientFailure = $null -eq $statusCode -or ($statusCode -ge 500 -and $statusCode -le 599)
            if ($method -eq 'GET' -and $transientFailure -and !$exhausted -and !$rateLimited -and $attempt -lt 3) {
                Start-Sleep -Seconds $attempt
                continue
            }
            throw
        }
    }
}

function Get-GitHubApiErrorDetail {
    param ([object] $ErrorRecord)

    $statusCode = $null
    if ($null -ne $ErrorRecord.Exception.Response -and $null -ne $ErrorRecord.Exception.Response.StatusCode) {
        $statusCode = [int]$ErrorRecord.Exception.Response.StatusCode
    }

    $category = if ($null -eq $statusCode -or ($statusCode -ge 500 -and $statusCode -le 599)) {
        'transient_failure'
    }
    else {
        switch ($statusCode) {
        401 { 'permission_denied'; break }
        403 {
            if ($ErrorRecord.Exception.Data['StopUsageScan']) { 'rate_limited' } else { 'permission_denied' }
            break
        }
        404 { 'not_found'; break }
        429 { 'rate_limited'; break }
        default { 'request_failed' }
        }
    }
    $statusText = if ($null -eq $statusCode) { 'without an HTTP status' } else { "with HTTP status [$statusCode]" }

    return [PSCustomObject]@{
        statusCode = $statusCode
        category = $category
        message = "GitHub API request failed $statusText ($category)."
    }
}

function GetCanonicalParent {
    param (
        [object] $parent,
        [string] $PAT
    )

    if ($null -eq $parent -or [string]$parent.id -notmatch '^\d+$') {
        return [PSCustomObject]@{
            resolved = $false
            status = 'invalid_parent_metadata'
            httpStatus = $null
            message = 'The fork API response did not contain a valid stable parent repository ID.'
            repository = $null
        }
    }

    try {
        $repository = Invoke-GitHubApi -path "/repositories/$($parent.id)" -PAT $PAT
    }
    catch {
        $failure = Get-GitHubApiErrorDetail -ErrorRecord $_
        $status = if ($failure.category -eq 'not_found') { 'unavailable_or_inaccessible' } else { $failure.category }
        $message = $failure.message
        if ($status -eq 'unavailable_or_inaccessible') {
            $message = "GitHub returned 404 for the fork's recorded parent repository ID. It may have been deleted or hidden because the token lacks access."
        }
        return [PSCustomObject]@{
            resolved = $false
            status = $status
            httpStatus = $failure.statusCode
            message = $message
            repository = $null
        }
    }

    if ($null -eq $repository -or !$repository.id) {
        return [PSCustomObject]@{
            resolved = $false
            status = 'invalid_repository_response'
            httpStatus = $null
            message = 'GitHub did not return a repository ID for the reported parent.'
            repository = $null
        }
    }

    if ([string]$repository.id -ne [string]$parent.id) {
        return [PSCustomObject]@{
            resolved = $false
            status = 'identity_mismatch'
            httpStatus = $null
            message = "The recorded parent repository ID [$($parent.id)] resolved to repository ID [$($repository.id)]. The mismatched repository was not trusted."
            repository = $repository
        }
    }

    if ($repository.full_name -notmatch '^[A-Za-z0-9-]+/[A-Za-z0-9_.-]+$' -or
        $repository.html_url -cne "https://github.com/$($repository.full_name)") {
        return [PSCustomObject]@{
            resolved = $false
            status = 'invalid_repository_response'
            httpStatus = $null
            message = 'The stable-ID lookup did not return a canonical GitHub repository URL.'
            repository = $repository
        }
    }

    return [PSCustomObject]@{
        resolved = $true
        status = 'resolved'
        httpStatus = $null
        message = $null
        repository = $repository
    }
}

function GetBranchComparison {
    param (
        [string] $fork,
        [string] $forkBranch,
        [object] $parent,
        [string] $parentBranch,
        [string] $PAT
    )

    if ($fork -notmatch '^[A-Za-z0-9-]+/[A-Za-z0-9_.-]+$' -or
        $parent.full_name -notmatch '^[A-Za-z0-9-]+/[A-Za-z0-9_.-]+$' -or
        [string]::IsNullOrWhiteSpace($forkBranch) -or
        [string]::IsNullOrWhiteSpace($parentBranch)) {
        return [PSCustomObject]@{
            available = $false
            status = 'invalid_comparison_metadata'
            httpStatus = $null
            message = 'The fork or upstream default branch could not be determined.'
            aheadBy = $null
            behindBy = $null
            comparisonStatus = $null
        }
    }

    $base = [Uri]::EscapeDataString($forkBranch)
    try {
        $upstreamBranch = Invoke-GitHubApi -path "/repos/$($parent.full_name)/branches/$([Uri]::EscapeDataString($parentBranch))" -PAT $PAT
    }
    catch {
        $failure = Get-GitHubApiErrorDetail -ErrorRecord $_
        $status = if ($failure.category -eq 'not_found') { 'upstream_branch_unavailable' } else { $failure.category }
        return [PSCustomObject]@{
            available = $false
            status = $status
            httpStatus = $failure.statusCode
            message = "Could not resolve upstream branch [$($parent.full_name):$parentBranch] to a commit: $($failure.message)"
            aheadBy = $null
            behindBy = $null
            comparisonStatus = $null
        }
    }

    $head = [string]$upstreamBranch.commit.sha
    if ($head -notmatch '^(?i:[0-9a-f]{40}|[0-9a-f]{64})$') {
        return [PSCustomObject]@{
            available = $false
            status = 'invalid_upstream_branch_response'
            httpStatus = $null
            message = "GitHub did not return a valid commit ID for upstream branch [$($parent.full_name):$parentBranch]."
            aheadBy = $null
            behindBy = $null
            comparisonStatus = $null
        }
    }

    try {
        $comparison = Invoke-GitHubApi -path "/repos/$fork/compare/$base...$head" -PAT $PAT
    }
    catch {
        $failure = Get-GitHubApiErrorDetail -ErrorRecord $_
        $status = $failure.category
        $message = $failure.message
        if ($status -eq 'not_found') {
            $status = 'comparison_unavailable'
            $message = 'GitHub returned 404 for the branch comparison. A default branch may be missing, or the fork or upstream may be hidden from this token.'
        }
        return [PSCustomObject]@{
            available = $false
            status = $status
            httpStatus = $failure.statusCode
            message = $message
            aheadBy = $null
            behindBy = $null
            comparisonStatus = $null
        }
    }

    if ($null -eq $comparison.ahead_by -or $null -eq $comparison.behind_by -or
        [string]::IsNullOrWhiteSpace($comparison.status)) {
        return [PSCustomObject]@{
            available = $false
            status = 'invalid_comparison_response'
            httpStatus = $null
            message = 'GitHub returned a comparison response without the expected status and ahead/behind counts.'
            aheadBy = $null
            behindBy = $null
            comparisonStatus = $null
        }
    }

    return [PSCustomObject]@{
        available = $true
        status = 'resolved'
        httpStatus = $null
        message = $null
        aheadBy = [int]$comparison.ahead_by
        behindBy = [int]$comparison.behind_by
        comparisonStatus = [string]$comparison.status
    }
}

function Get-UsageRepositories {
    param (
        [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9-]*$')]
        [string] $owner,
        [string] $PAT
    )

    $account = Invoke-GitHubApi -path "/users/$owner" -PAT $PAT
    if ($account.type -eq 'Organization') {
        $route = "/orgs/$owner/repos?type=all"
    }
    elseif ($account.type -eq 'User') {
        # This endpoint lists public personal repositories, not private ones.
        $route = "/users/$owner/repos?type=owner"
    }
    else {
        throw "Unrecognized account type for usage owner [$owner]"
    }
    for ($page = 1; ; $page++) {
        $repositories = @(Invoke-GitHubApi -path "$route&per_page=100&page=$page" -PAT $PAT)
        foreach ($repository in $repositories) {
            if ($repository.full_name -notmatch "^(?i:$([regex]::Escape($owner)))/[A-Za-z0-9_.-]+$") {
                throw "Repository listing returned an unexpected owner or repository"
            }
            $repository
        }
        if ($repositories.Count -lt 100) { break }
    }
}

function Get-ForkIssueList {
    param (
        [string] $repository,
        [string] $PAT,
        [ValidateSet('open', 'all')]
        [string] $state = 'open'
    )

    for ($page = 1; ; $page++) {
        $issues = @(Invoke-GitHubApi -path "/repos/$repository/issues?state=$state&per_page=100&page=$page" -PAT $PAT)
        $issues | Where-Object { !$_.pull_request }
        if ($issues.Count -lt 100) { break }
    }
}

function Get-OpenForkIssues {
    param (
        [string] $repository,
        [string] $PAT
    )

    Get-ForkIssueList -repository $repository -PAT $PAT -state open
}

function Get-Headers {
    param (        
        [string] $userName,
        [string] $PAT
    )

    if ($null -ne $CentralHeaders) {
        return $CentralHeaders
    }

    $pair = "$($userName):$($PAT)"
    $encodedCreds = [System.Convert]::ToBase64String([System.Text.Encoding]::ASCII.GetBytes($pair))
    $basicAuthValue = "Basic $encodedCreds"

    $CentralHeaders = @{
        Authorization = $basicAuthValue
    }

    return $CentralHeaders
}

function CallWebRequest {
    param (
        [string] $url,
        [string] $userName,
        [string] $PAT,
        [string] $verbToUse = "Get",
        [object] $body
    )

    $Headers = Get-Headers -userName $userName -PAT $PAT

    try {

        $bodyContent = ($body | ConvertTo-Json) -replace '\\', '\'
        $result = Invoke-WebRequest -Uri $url -Headers $Headers -Method $verbToUse -Body $bodyContent -ErrorAction Stop -ContentType "application/json"
        
        Write-Information -InformationAction Continue "  StatusCode: $($result.StatusCode)"
        Write-Information -InformationAction Continue "  RateLimit-Limit: $($result.Headers["X-RateLimit-Limit"])"
        Write-Information -InformationAction Continue "  RateLimit-Remaining: $($result.Headers["X-RateLimit-Remaining"])"
        Write-Information -InformationAction Continue "  RateLimit-Reset: $($result.Headers["X-RateLimit-Reset"])"
        Write-Information -InformationAction Continue "  RateLimit-Used: $($result.Headers["x-ratelimit-used"])"

        # convert the response json content
        $info = ($result.Content | ConvertFrom-Json)

        if ($result.Headers["Link"]) {
            Write-Debug "Found pagination link: $($result.Headers["Link"])"
            # load next link from header

            $result.Headers["Link"].Split(',') | ForEach-Object {
                # search for the 'next' link in this list
                $link = $_.Split(';')[0].Trim()
                if ($_.Split(';')[1].Contains("next")) {
                    $nextUrl = $link.Substring(1, $link.Length - 2)

                    # $currentResultCount = $currentResultCount + $info.Count
                    # if ($maxResultCount -ne 0) {
                    #     Write-Information -InformationAction Continue "Loading next page of data, where at [$($currentResultCount)] of max [$maxResultCount]"
                    # }
                    # # and get the results
                    # if ($maxResultCount -ne 0) {
                    #     # check if we need to stop getting more pages
                    #     if ($currentResultCount -gt $maxResultCount) {
                    #         Write-Information -InformationAction Continue "Stopping with [$($currentResultCount)] results, which is more then the max result count [$maxResultCount]"
                    #         return $response
                    #     }
                    # }

                    # continue fetching next page
                    $nextResult = CallWebRequest -url $nextUrl -userName $userName -PAT $PAT -verbToUse $verbToUse -body $body
                    $info += $nextResult
                }
            }
        }

    }
    catch {
        Write-Information -InformationAction Continue "Error calling api at [$url]: $($_.Exception)"
        Write-Information -InformationAction Continue "  StatusCode: $($_.Exception.Response.StatusCode)"
        if ($_.Exception.Response.Headers) {
            Write-Information -InformationAction Continue "  RateLimit-Limit: $($_.Exception.Response.Headers.GetValues("X-RateLimit-Limit"))"
            Write-Information -InformationAction Continue "  RateLimit-Remaining: $($_.Exception.Response.Headers.GetValues("X-RateLimit-Remaining"))"
            Write-Information -InformationAction Continue "  RateLimit-Reset: $($_.Exception.Response.Headers.GetValues("X-RateLimit-Reset"))"
            Write-Information -InformationAction Continue "  RateLimit-Used: $($_.Exception.Response.Headers.GetValues("x-ratelimit-used"))"
        }

        $messageData = $_.ErrorDetails.Message | ConvertFrom-Json
        Write-Information -InformationAction Continue "$($_.ErrorDetails.Message)"
        if ($messageData.message.StartsWith("API rate limit exceeded")) {
            Write-Error "Rate limit exceeded. Halting execution"
            throw
        }

        if ($messageData.message -eq "Not Found") {
            Write-Warning "Call to GitHub Api [$url] had [not found] result with documentation url [$($messageData.documentation_url)]"
            return $messageData.documentation_url
        }
        
        Write-Information -InformationAction Continue "$messageData"
    }

    return $info
}

function GetForkCloneUrl {
    param (
        [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$')]
        [string] $fork
    )
    Write-Information -InformationAction Continue "Generate the forkUrl for [$fork]"
    return "https://github.com/$fork.git"
}

function GetParentInfo {
    param (
        [string] $fork,
        [string] $PAT
    )

    $info = Invoke-GitHubApi -path "/repos/$fork" -PAT $PAT

    if ($false -eq $info.fork) {
        throw "Repo [$fork] is not a fork."
    }
    if ($null -eq $info.parent) {
        throw "Repo [$fork] does not have a recorded parent repository."
    }

    $parentResolution = GetCanonicalParent -parent $info.parent -PAT $PAT
    if (!$parentResolution.resolved) {
        throw "Refusing to update fork [$fork]: its recorded upstream could not be verified ($($parentResolution.status)): $($parentResolution.message)"
    }

    $parent = $parentResolution.repository
    if ([string]::IsNullOrWhiteSpace($info.default_branch) -or
        [string]::IsNullOrWhiteSpace($parent.default_branch)) {
        throw "Refusing to update fork [$fork]: a default branch is missing."
    }

    return [PSCustomObject]@{
        parentId = $parent.id
        parentUrl = $parent.html_url
        forkDefaultBranch = $info.default_branch
        parentDefaultBranch = $parent.default_branch
    }

}

function GetBranchInfo {
    param (
        [string] $parent,
        [string] $PAT,
        [string] $branchName
    )

    $repoUrl = "https://api.github.com/repos/$parent/branches/$branchName"
    $info = CallWebRequest -url $repoUrl -userName $userName -PAT $PAT

    return $info.commit.commit.author.date
}

function AddCommentToIssue {
    param (
        [string] $repoName,
        [string] $message,
        [int] $number,
        [string] $userName,
        [string] $PAT
    )

    $url = "https://api.github.com/repos/$repoName/issues/$number/comments"

    $body = [PSCustomObject]@{
        body = $message
    }

    CallWebRequest -url $url -userName $userName -PAT $PAT -body $body -verbToUse "POST"
}


function CloseIssue {
    param (
        [string] $issuesRepositoryName,
        [int] $number,
        [string] $userName,
        [string] $PAT
    )    

    $url = "https://api.github.com/repos/$issuesRepositoryName/issues/$number"

    $data = [PSCustomObject]@{       
        state = "closed"
    }

    Write-Information -InformationAction Continue "Closing issue with number [$number] in repository [$issuesRepositoryName]"
    $result = CallWebRequest -url $url -verbToUse "POST" -body $data -PAT $PAT -userName $userName

    Write-Information -InformationAction Continue "Issue has been closed and can be found at this url: ($($result.html_url))"
}


function CreateNewIssueForRepo { 
    param (
        [Object] $repoInfo,
        [string] $issuesRepositoryName,
        [string] $title,
        [string] $body,
        [string] $PAT,
        [string] $userName,
        [string] $labels
    )

    $labelsArray = @()
    if (![string]::IsNullOrWhiteSpace($labels)) {
        $labelsArray = @($labels -split ',')
    }

    $data = [PSCustomObject]@{
        title = $title
        body = $body
        labels = $labelsArray
    }

    Write-Information -InformationAction Continue "Creating a new issue with title [$title] in repository [$issuesRepositoryName]"
    $result = Invoke-GitHubApi -path "/repos/$issuesRepositoryName/issues" -method POST -body $data -PAT $PAT
    if ([string]$result.number -notmatch '^[1-9]\d*$') {
        throw "GitHub did not return a valid issue number when creating [$title] in [$issuesRepositoryName]."
    }

    Write-Information -InformationAction Continue "Issue has been created and can be found at this url: ($($result.html_url))"
}
