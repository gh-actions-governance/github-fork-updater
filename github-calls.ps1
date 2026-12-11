
# placeholder for caching headers
$CentralHeaders
function Invoke-GitHubApi {
    param (
        [string] $path,
        [string] $PAT,
        [ValidateSet('GET', 'PATCH')]
        [string] $method = 'GET',
        [object] $body
    )

    if ($path -notmatch '^/(users|orgs|repos)/') {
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
    try {
        Invoke-RestMethod @parameters
    }
    catch {
        $response = $_.Exception.Response
        $exhausted = $response -and $response.Headers.Contains('X-RateLimit-Remaining') -and
            (@($response.Headers.GetValues('X-RateLimit-Remaining'))[0] -eq '0')
        if ([int]$response.StatusCode -in 401, 429 -or $exhausted) {
            $_.Exception.Data['StopUsageScan'] = $true
        }
        throw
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

function Get-OpenForkIssues {
    param (
        [string] $repository,
        [string] $PAT
    )

    for ($page = 1; ; $page++) {
        $issues = @(Invoke-GitHubApi -path "/repos/$repository/issues?state=open&per_page=100&page=$page" -PAT $PAT)
        $issues | Where-Object { !$_.pull_request }
        if ($issues.Count -lt 100) { break }
    }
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
        
        Write-Host "  StatusCode: $($result.StatusCode)"
        Write-Host "  RateLimit-Limit: $($result.Headers["X-RateLimit-Limit"])"
        Write-Host "  RateLimit-Remaining: $($result.Headers["X-RateLimit-Remaining"])"
        Write-Host "  RateLimit-Reset: $($result.Headers["X-RateLimit-Reset"])"
        Write-Host "  RateLimit-Used: $($result.Headers["x-ratelimit-used"])"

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
                    #     Write-Host "Loading next page of data, where at [$($currentResultCount)] of max [$maxResultCount]"
                    # }
                    # # and get the results
                    # if ($maxResultCount -ne 0) {
                    #     # check if we need to stop getting more pages
                    #     if ($currentResultCount -gt $maxResultCount) {
                    #         Write-Host "Stopping with [$($currentResultCount)] results, which is more then the max result count [$maxResultCount]"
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
        Write-Host "Error calling api at [$url]: $($_.Exception)"
        Write-Host "  StatusCode: $($_.Exception.Response.StatusCode)"
        if ($_.Exception.Response.Headers) {
            Write-Host "  RateLimit-Limit: $($_.Exception.Response.Headers.GetValues("X-RateLimit-Limit"))"
            Write-Host "  RateLimit-Remaining: $($_.Exception.Response.Headers.GetValues("X-RateLimit-Remaining"))"
            Write-Host "  RateLimit-Reset: $($_.Exception.Response.Headers.GetValues("X-RateLimit-Reset"))"
            Write-Host "  RateLimit-Used: $($_.Exception.Response.Headers.GetValues("x-ratelimit-used"))"
        }

        $messageData = $_.ErrorDetails.Message | ConvertFrom-Json
        Write-Host "$($_.ErrorDetails.Message)"
        if ($messageData.message.StartsWith("API rate limit exceeded")) {
            Write-Error "Rate limit exceeded. Halting execution"
            throw
        }

        if ($messageData.message -eq "Not Found") {
            Write-Warning "Call to GitHub Api [$url] had [not found] result with documentation url [$($messageData.documentation_url)]"
            return $messageData.documentation_url
        }
        
        Write-Host "$messageData"
    }

    return $info
}

function GetForkCloneUrl {
    param (
        [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$')]
        [string] $fork
    )
    Write-Host "Generate the forkUrl for [$fork]"
    return "https://github.com/$fork.git"
}

function GetParentInfo {
    param (
        [string] $fork,
        [string] $PAT
    )

    $repoUrl = "https://api.github.com/repos/$fork"
    $info = CallWebRequest -url $repoUrl -userName $userName -PAT $PAT

    if ($false -eq $info.fork) {
        Write-Error "Repo [$fork] is not a fork"
        throw
    }

    return [PSCustomObject]@{
        parentUrl = $info.parent.html_url
        parentDefaultBranch = $info.parent.default_branch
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

    Write-Host "Closing issue with number [$number] in repository [$issuesRepositoryName]"
    $result = CallWebRequest -url $url -verbToUse "POST" -body $data -PAT $PAT -userName $userName

    Write-Host "Issue has been closed and can be found at this url: ($($result.html_url))"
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

    $url = "https://api.github.com/repos/$issuesRepositoryName/issues"

    $labelsArray = $labels -split ','
    $labelsJson = $labelsArray | ConvertTo-Json

    $data = [PSCustomObject]@{
        title = $title
        body = $body
        labels = $labelsArray
    }

    Write-Host "Creating a new issue with title [$title] in repository [$issuesRepositoryName]"
    $result = CallWebRequest -url $url -verbToUse "POST" -body $data -PAT $PAT -userName $userName

    Write-Host "Issue has been created and can be found at this url: ($($result.html_url))"
}
