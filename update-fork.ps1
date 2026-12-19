# example calls:
# .\update-fork.ps1 -orgName "rajbos-actions" -userName "xxx" -PAT $env:GitHubPAT $issueTitle "Parent repository for [rajbos/azure-docs] has updates available"

param (
    [string] $orgName,
    [string] $userName,
    [string] $PAT,
    [string] $issuesRepository,
    [string] $issueTitle,
    [int] $issueId,
    [string] $repoName
)

# include local library code
. $PSScriptRoot\github-calls.ps1

function ParseIssueTitle {
    param (
        [string] $issueTitle
    )

    $start = $issueTitle.IndexOf("[")+1;
    $end =  $issueTitle.IndexOf("]");

    $fork = $issueTitle.Substring($start, $end-$start)
    Write-Information -InformationAction Continue "Found fork repo name to update [$fork]"
    return $fork
}

$sourceDirectory = "source"

function InvokeAuthenticatedForkGit {
    param (
        [string] $forkUrl,
        [string] $PAT,
        [string[]] $gitArguments
    )

    if ([string]::IsNullOrWhiteSpace($PAT)) {
        throw "A token is required to authenticate Git operations on the fork."
    }

    $previousHeader = [Environment]::GetEnvironmentVariable("GITHUB_FORK_AUTHORIZATION_HEADER", "Process")
    try {
        $encodedCredentials = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("x-access-token:$PAT"))
        [Environment]::SetEnvironmentVariable("GITHUB_FORK_AUTHORIZATION_HEADER", "Authorization: Basic $encodedCredentials", "Process")
        # Only the fork receives this header; the token is never a Git argument or persisted configuration.
        git -c credential.helper= --config-env="http.$forkUrl.extraHeader=GITHUB_FORK_AUTHORIZATION_HEADER" @gitArguments
        if ($LASTEXITCODE -ne 0) {
            throw "Authenticated Git operation failed with exit code [$LASTEXITCODE]."
        }
    }
    finally {
        [Environment]::SetEnvironmentVariable("GITHUB_FORK_AUTHORIZATION_HEADER", $previousHeader, "Process")
    }
}

function InvokeForkUpdateGit {
    param ([string[]] $gitArguments)

    git @gitArguments
    if ($LASTEXITCODE -ne 0) {
        throw "Git operation [$($gitArguments -join ' ')] failed with exit code [$LASTEXITCODE]."
    }
}

function UpdateFork {
    param (
        [string] $fork,
        [string] $PAT
    )

    $forkUrl = GetForkCloneUrl -fork $fork

    # set user settings
    InvokeForkUpdateGit -gitArguments @("config", "--global", "user.email", "noreply@githubupdater.com")
    InvokeForkUpdateGit -gitArguments @("config", "--global", "user.name", "GitHub Fork Updater")

    # create new temp dir to hold the fork
    New-Item -ItemType Directory $sourceDirectory
    Set-Location $sourceDirectory
    Write-Information "Clone fork from url [$forkUrl]" -InformationAction Continue
    InvokeAuthenticatedForkGit -forkUrl $forkUrl -PAT $PAT -gitArguments @("clone", "--", $forkUrl, ".")

    $parent = GetParentInfo -fork $fork -PAT $PAT
    Write-Information -InformationAction Continue "Found forks parent with url [$($parent.parentUrl)] and verified repository ID [$($parent.parentId)]"

    # add remote to the parent
    InvokeForkUpdateGit -gitArguments @("remote", "add", "github", $parent.parentUrl)

    # fetch the changes from the parent
    Write-Information -InformationAction Continue "Fetching changes from parent repo"
    InvokeForkUpdateGit -gitArguments @("fetch", "github", $parent.parentDefaultBranch, "--tags", "--force")

    # make sure you are on the right branch
    Write-Information -InformationAction Continue "Pulling all changes from parent branch [$($parent.parentDefaultBranch)] into fork branch [$($parent.forkDefaultBranch)]"
    InvokeForkUpdateGit -gitArguments @("checkout", $parent.forkDefaultBranch)

    # merge in any changes from the branch
    Write-Information -InformationAction Continue "Merging changes from parent repo"
    git merge "github/$($parent.parentDefaultBranch)" --ff
    if ($LASTEXITCODE -ne 0) {
        Write-Information -InformationAction Continue "The upstream merge failed, aborting the update"
        git merge --abort
        if ($LASTEXITCODE -ne 0) {
            Write-Warning "Git could not abort the failed merge cleanly."
        }
        return 1
    }

    # Refuse to push if Git reports any unresolved conflict, including add/add.
    $gitStatus = git status --porcelain
    if ($LASTEXITCODE -ne 0) {
        throw "Git status failed after merging the upstream branch with exit code [$LASTEXITCODE]."
    }
    $mergeConflict = $gitStatus | Select-String '^(AA|AU|UA|DD|DU|UD|UU)\s'
    if ($mergeConflict) {
        Write-Information -InformationAction Continue "Found merge conflicts, aborting the update"
        git merge --abort
        if ($LASTEXITCODE -ne 0) {
            Write-Warning "Git could not abort the conflicting merge cleanly."
        }
        return 1
    }

    # push the changes back to your repo
    Write-Information -InformationAction Continue "Pushing changes back to fork"
    InvokeAuthenticatedForkGit -forkUrl $forkUrl -PAT $PAT -gitArguments @("push", "origin", $parent.forkDefaultBranch)
    InvokeAuthenticatedForkGit -forkUrl $forkUrl -PAT $PAT -gitArguments @("push", "origin", "--tags")

    Write-Information -InformationAction Continue "Completed fork update"
}

function Main {
    param (
        [string] $issueTitle,
        [string] $PAT,
        [int] $issueId,
        [string] $issuesRepository
    )

    Write-Information -InformationAction Continue "Starting the update for issue with title [$issueTitle] having number [$issueId] on repository [$issuesRepository] and a PAT that has length [$($PAT.Length)]"

    $workflowRunUrl = "$($env:GITHUB_SERVER_URL)/$($env:GITHUB_REPOSITORY)/actions/runs/$($env:GITHUB_RUN_ID)"
    Write-Information -InformationAction Continue "Found workflowRunUrl: [$workflowRunUrl]"

    $fork = ParseIssueTitle -issueTitle $issueTitle
    AddCommentToIssue -number $issueId -message "Updating the fork with the incoming changes from the parent repository through [update-workflow]($workflowRunUrl)." -repoName $issuesRepository -PAT $PAT
    $forkResult = UpdateFork -fork $fork -PAT $PAT
    if ($forkResult -eq 1) {
        Write-Information -InformationAction Continue "Error with the update of the fork, halting execution"
        AddCommentToIssue -number $issueId -message ":warning: The upstream merge failed or has conflicts. The update was aborted; check the workflow log." -repoName $issuesRepository -PAT $PAT
        return 1
    }

    Write-Information -InformationAction Continue "Cleaning up"
    Set-Location ..
    Remove-Item -Force -Recurse $sourceDirectory

    # make sure we are back where we started (for easier local testing)
    Set-Location $PSScriptRoot

    AddCommentToIssue -number $issueId -message "Fork has been updated" -repoName $issuesRepository -PAT $PAT
    CloseIssue -number $issueId -issuesRepositoryName $issuesRepository -PAT $PAT
}

# uncomment for local testing
#$issueTitle = "Parent repository for [rajbos/pickles] has updates available"; $PAT=$env:GitHubPAT; $repoName = "rajbos/github-fork-updater"; $issueId = 24

if ($MyInvocation.InvocationName -ne '.') {
    $result = Main -issueTitle $issueTitle -PAT $PAT -issueId $issueId -issuesRepository $issuesRepository
    if ($result -eq 1) {
        Write-Information -InformationAction Continue "Error with the update of the fork, returning with failure"
        exit 1
    }
}
