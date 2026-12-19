# pull in central calls library
. $PSScriptRoot\github-calls.ps1

function Get-WorkflowActionReferences {
    param ([string] $content)

    $workflow = ConvertFrom-Yaml -Yaml $content -ErrorAction Stop
    if ($null -eq $workflow) { return }
    if ($workflow -isnot [System.Collections.IDictionary]) {
        throw "Workflow is not a YAML mapping"
    }
    if ($null -eq $workflow.jobs) { return }
    if ($workflow.jobs -isnot [System.Collections.IDictionary]) {
        throw "Workflow jobs is not a YAML mapping"
    }
    foreach ($job in $workflow.jobs.Values) {
        foreach ($step in $job.steps) {
            if ($step.uses -is [string] -and
                $step.uses -match '^(?<repository>[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+)(?:/[^@\s]+)?@[^@\s]+$') {
                $Matches.repository.ToLowerInvariant()
            }
        }
    }
}

function Get-ActionUsageScan {
    param (
        [string[]] $owners,
        [string] $PAT
    )

    $scan = [PSCustomObject]@{
        date = [DateTime]::UtcNow.ToString('yyyy-MM-dd HH:mm:ss') + ' UTC'
        owners = @($owners | Sort-Object -Unique)
        repositories = 0
        workflows = 0
        failures = 0
        references = @()
    }
    try {
        Import-Module powershell-yaml -RequiredVersion 0.4.12 -ErrorAction Stop
    }
    catch {
        Write-Warning "Action usage unavailable: powershell-yaml 0.4.12 could not be loaded."
        $scan.failures++
        return $scan
    }
    foreach ($owner in $scan.owners) {
        try {
            $repositories = @(Get-UsageRepositories -owner $owner -PAT $PAT)
        }
        catch {
            Write-Warning "Action usage repository listing failed for [$owner]: $_"
            $scan.failures++
            if ($_.Exception.Data['StopUsageScan']) { return $scan }
            continue
        }
        foreach ($repository in $repositories) {
            try {
                $files = @(Invoke-GitHubApi -path "/repos/$($repository.full_name)/contents/.github/workflows" -PAT $PAT)
                if ($files.Count -ge 1000) { throw "Workflow directory may exceed the Contents API limit" }
                $scan.repositories++
                foreach ($file in $files) {
                    if ($file.type -ne 'file' -or $file.name -notmatch '\.ya?ml$') { continue }
                    try {
                        $encodedPath = ($file.path.Split('/') | ForEach-Object { [Uri]::EscapeDataString($_) }) -join '/'
                        $data = Invoke-GitHubApi -path "/repos/$($repository.full_name)/contents/$encodedPath" -PAT $PAT
                        if ($data.encoding -ne 'base64') { throw "Workflow content is not available as base64" }
                        $content = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($data.content))
                        $references = @(Get-WorkflowActionReferences -content $content | Sort-Object -Unique)
                        foreach ($reference in $references) {
                            $scan.references += [PSCustomObject]@{
                                action = $reference
                                repository = $repository.full_name
                                workflow = $file.path
                                visibility = if ($repository.visibility -eq 'public' -or $repository.private -eq $false) { 'public' } else { 'non-public' }
                            }
                        }
                        $scan.workflows++
                    }
                    catch {
                        Write-Warning "Action usage workflow scan failed in [$($repository.full_name)]: $_"
                        $scan.failures++
                        if ($_.Exception.Data['StopUsageScan']) { return $scan }
                    }
                }
            }
            catch {
                # A 404 can mean a missing directory OR hidden contents; never count it as zero usage.
                Write-Warning "Action usage workflow directory unavailable in [$($repository.full_name)]: $_"
                $scan.failures++
                if ($_.Exception.Data['StopUsageScan']) { return $scan }
            }
        }
    }
    return $scan
}

function Get-ActionUsageMessage {
    param (
        [object] $scan,
        [string] $fork,
        [string] $parentUrl
    )

    $lines = @(
        '<!-- fork-updater:action-usage:start -->'
        '### Listed action usage'
        "Observed: $($scan.date). Source: GitHub.com REST repository listings and workflow contents, parsed as YAML."
        "Scope (owners): $($scan.owners -join ', '). Read $($scan.workflows) workflow files; inspected workflow directories in $($scan.repositories) repositories; unavailable/failed reads: $($scan.failures)."
        ''
        '| Action repository | Public consumer repositories | Accessible private/internal consumer repositories | Matching workflow files |'
        '| --- | ---: | ---: | ---: |'
    )
    $targets = @($fork)
    if ($parentUrl -match '^https://github\.com/([A-Za-z0-9-]+/[A-Za-z0-9_.-]+)/?$') {
        $targets += $Matches[1]
    }
    foreach ($target in ($targets | Select-Object -Unique)) {
        $found = @($scan.references | Where-Object { $_.action -eq $target })
        $public = @($found | Where-Object visibility -EQ 'public' | Select-Object -ExpandProperty repository -Unique).Count
        $internal = @($found | Where-Object visibility -EQ 'non-public' | Select-Object -ExpandProperty repository -Unique).Count
        $counts = if ($scan.workflows -eq 0) { 'not available | not available | not available' } else { "$public | $internal | $($found.Count)" }
        $lines += "| $target | $counts |"
    }
    $lines += @(
        ''
        'These are observed references, not executions or a complete usage inventory. Only listed, token-accessible repositories in the configured owners are covered (personal-account listings are public only). No global public search is performed. Private/internal usage requires existing repository access; permissions are not expanded.'
        'Only default-branch .github/workflows/*.yml and *.yaml step uses references are counted, including subpaths and any tag, branch or SHA. Fork and upstream names are counted separately; repeated references in a workflow count once per action repository. Reusable-workflow calls, indirect/composite dependencies, other branches and inaccessible repositories are not covered. Zero observed references does not prove no usage; unavailable data is unknown.'
        '<!-- fork-updater:action-usage:end -->'
    )
    return $lines -join "`n"
}

function Set-ActionUsageSection {
    param (
        [string] $body,
        [string] $section
    )

    $pattern = '(?s)<!-- fork-updater:action-usage:start -->.*?<!-- fork-updater:action-usage:end -->'
    $starts = [regex]::Matches($body, '<!-- fork-updater:action-usage:start -->').Count
    $ends = [regex]::Matches($body, '<!-- fork-updater:action-usage:end -->').Count
    if ($starts -ne $ends -or $starts -gt 1 -or ($starts -eq 1 -and ![regex]::IsMatch($body, $pattern))) {
        throw "Malformed or duplicate action usage markers; refusing to overwrite the issue body."
    }
    if ([regex]::IsMatch($body, $pattern)) {
        return [regex]::Replace($body, $pattern, [System.Text.RegularExpressions.MatchEvaluator]{ param($match) $section })
    }
    return $body + "`n`n" + $section
}

function FindAllRepos {
    param (
        [string] $orgName,
        [string] $userName,
        [string] $PAT
    )

    Write-Debug "Finding all repos with orgName: [$orgName], userName: [$userName], PAT lenght: [$($PAT.length)]"
    $actionsLocation = $orgName
    if ($null -ne $orgName -And $orgName.Length -ne 0) { 
        Write-Debug "Finding all repos for org with name [$orgName]"      
        $url = "https://api.github.com/orgs/$orgName/repos?per_page=100"
        $info = CallWebRequest -url $url -userName $userName -PAT $PAT

        Write-Debug "Found [$($info.Count)] repositories in [$actionsLocation]"
        Write-Debug "info.GetType: [$($info.GetType())]"
        if ($info.GetType().ToString() -ne "System.Object[]")
        {
            $actionsLocation = $userName
            Write-Warning "Error loading information from org with name [$orgName], trying with user based repository list"
            $url = "https://api.github.com/users/$orgName/repos"
            $info = CallWebRequest -url $url -userName $userName -PAT $PAT
        }
    }
    else {
        $actionsLocation = $userName
        Write-Debug "Finding all repos for user with name [$userName]"
        $url = "https://api.github.com/users/$userName/repos"
        $info = CallWebRequest -url $url -userName $userName -PAT $PAT
    }

    Write-Information -InformationAction Continue "Found [$($info.Count)] repositories in [$actionsLocation]"
    Write-Debug "info.GetType: [$($info.GetType())]"
    return $info
}