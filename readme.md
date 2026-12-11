This repository has been created to facilitate updating your forked repositories with review actions. Especially helpful when having a separate organization for all your forked GitHub Actions (as you should for security reasons). Read more on that topic [here](https://devopsjournal.io/blog/2021/02/06/GitHub-Actions-Forking-Repositories).

Process:
* Fork this repository to the organization / account you want to update your forks in.
* Configure it using the steps below.
* On a schedule, the workflow will run checking all the repositories in the organization / account
* If the repository is a fork, it will be checked for incoming updates
* If there are updates, an issue in the `GitHubForkUpdater` repository will be created.
* Validate the incoming changes using the link in the issue
* If you add the label `update-fork` to the issue, your fork will be updated
* And the issue will be closed

# Steps
Watch the demo video here:  

[![Watch the demo video here](video-image.png)](https://youtu.be/Jj033ffS1YQ)


Or follow these steps:
1. Fork this repository to your own organization.
1. Enable issue in the forked repository (issues are disabled on the fork by default, since you'd want any issues to be created on the parent repo, not the forked one).
1. Enable the workflow `check-workflow.yml` and allow the schedule to run (GitHub security feature).
1. Either add a repository secret named `PAT_GITHUB` containing a GitHub Personal Access Token with these scopes: `public_repo, read:org, read:user, repo:status, repo_deployment, issues:write` (see below on why) or use a GitHub App with `GH_AUTOMATION_ID` and `GH_AUTOMATION_PRIVATE_KEY`. Read more info on the differences [here](https://devopsjournal.io/blog/2022/01/03/GitHub-Tokens).
1. Add configuration for using a GitHub App or a PAT with the Actions variable in your repo called `USE_GITHUB_APP`, value is true or false.
1. Trigger the `check-workflow.yml` workflow manually for the first run or wait for the schedule to run.
1. Check the new issues on the forked repo for instructions on updating your forks.
1. Verify incoming changes and label the issue if you want to update the fork.
1. Use the default GitHub Notification messages to keep all your forks up to date or use the `Send notification` variable to tag a team when a new issue is created. Variables are `SEND_NOTIFICATION` and `NOTIFICATION_TEAM`.
1. Enjoy!

# Schedule runs
The scheduled runs are planned at weekdays, at 7 AM.

# check-workflow.yml
The check-workflow will iterate all repositories in the same organization (or user) and find the ones that are forks of another repository (called parent repository). For the forks it will check if there are updates available in the parent repository and if so, create new issues in this repository (GitHubForkUpdater) with a link to verify those changes. 

## Security
This workflow will run using the default `GITHUB_TOKEN`, which is enough to iterate through your own **public** repositories and check the public parents for incoming changes.

##### Note: This workflow can be triggered manually or will run on a schedule.

## Archived-parent action usage

Archived-parent notices include a **Listed action usage** section. New notices include
it immediately; subsequent runs append it to older open notices or refresh only the
marked section, preserving the rest of the issue body. Keep the notice open to avoid
recreation. Update-available notices are unchanged.

The scan uses GitHub.com's REST repository listings and Contents API, then parses
default-branch `.github/workflows/*.yml` and `*.yaml` with `powershell-yaml` **0.4.12**
(installed by the check workflow; install that version yourself for local runs).
It counts distinct consumer repositories and workflow files, not workflow executions.
Action subpaths and all refs (tags, branches, SHAs) are grouped by repository;
fork references and upstream references are shown separately. Repeated uses of the
same action in one file count once. YAML comments and shell text are not counted.
Reusable-workflow calls and indirect references through reusable workflows or composite
actions are not followed. Other branches and repositories hidden from the token are
not covered. Archived/disabled consumer repositories are included when accessible:
the counts describe references, not whether those workflows currently run.

By default, the scan covers only the owner already configured for the fork updater.
For consumers in another organization, explicitly set the repository Actions variable
`USAGE_OWNERS` to a comma-separated allowlist of owners, for example
`product-team,platform-team`. This **replaces** the default scope; it does not discover
other organizations or grant access. Locally, use `-usageOwners product-team,platform-team`.
Organization listings include only repositories available to the existing token,
including supported private/internal repositories. Personal-account listings are public
only. There is no global public code/dependents search. Do not interpret these counts
as all public usage across GitHub.

The issue includes the UTC observation time, configured owners, successful workflow
and repository coverage, and failed/unavailable reads. API failures (including
permissions, rate limits, missing/hidden workflow directories, unsupported file sizes,
malformed YAML and directory truncation) are warned about and counted as unknown,
not silently treated as unused. If no workflow could be scanned, counts say
**not available**. Even zero observed references does not prove no usage.
No token or workflow permissions are added. The existing token needs Contents read
access to each non-public consumer to include it; installations restricted to action
repositories cannot see consumers elsewhere. Issue bodies contain aggregate counts,
not private repository names or workflow contents; choose an appropriate issue
repository if those aggregate counts or configured owner names are sensitive.

### GitHub coverage and data residency

Documentation checked **2026-12-11**:

* [Repository listings](https://docs.github.com/en/rest/repos/repos#list-organization-repositories)
  and [Contents API](https://docs.github.com/en/rest/repos/contents#get-repository-content)
  are permission-scoped sources, not a global usage inventory. The Contents API
  limits directory listings to 1,000 entries and base64 content to files up to 1 MB;
  this scan reports unavailable coverage rather than assuming zero.
* [REST code search](https://docs.github.com/en/rest/search/search#search-code)
  requires authentication, caps results at 1,000 and can return incomplete results.
  This scan avoids those search-index limitations by reading configured repositories.
* [Dependency insights](https://docs.github.com/en/enterprise-cloud@latest/organizations/collaborating-with-groups-in-organizations/viewing-insights-for-dependencies-in-your-organization)
  is in maintenance mode, excludes private dependencies and is unavailable at the
  organization/enterprise level on GHE.com. The repository-level dependency graph
  remains available. This is **not** a blanket restriction on internal usage scanning
  for Enterprise Managed Users.
* [Data residency feature overview](https://docs.github.com/en/enterprise-cloud@latest/admin/data-residency/feature-overview-for-github-enterprise-cloud-with-data-residency)
  requires API calls to the enterprise's dedicated GHE.com URL. Like the existing
  updater, this implementation targets GitHub.com only; it does not scan GHE.com
  or claim that GitHub.com credentials/counts cover a data-resident enterprise.

# update-workflow.yml
The issues will have links for you to review all incoming changes from the parent repository. Please go through all those changes and review if you want to pull in the changes. Especially for GitHub Actions you use, it is very important to review the changes: otherwise you are updating code from the internet that will run in your own workflows 😱. Read more info [here](https://devopsjournal.io/blog/2021/12/11/GitHub-Actions-Maturity-Levels).

After reviewing the changes in the parent repository, you can decide to pull in those changes into your own fork. Adding the label `update-fork` on the issues will trigger the `update-workflow` to pull in the incoming changes. The issue will be updated when the workflow starts and be closed when the workflow has completed successfully. If there are merge conflicts, the workflow will fail and add a message in the issue.

Note: currently only the `default branch` will be updated, together with all Tags.

## Security 
To be able to push the incoming changes into your fork we need a GitHub Access Token used in this workflow with the name `PAT_GITHUB`. This token needs to have the following scopes: `public_repo*, read:org, read:user, repo:status*, repo_deployment*, workflow, actions: write, content: write, issues:write`. 
`*` These scopes are set by default when the `workflows` scope is set

There are two ways to create this token:
1. Use a GitHub App and get the token from it (Recommended), more info on these tokens [here](https://devopsjournal.io/blog/2022/01/03/GitHub-Tokens).
1. Use a Personal Access Token (has to much rights and is a security risk)!

You can read more information about this in this [blogpost](https://devopsjournal.io/blog/2022/01/03/GitHub-Tokens).

Git clone and push use a temporary authorization header scoped to the fork URL.
The token is not included in clone URLs, Git command arguments, or the cloned
repository's configuration. The header environment variable is restored after
each operation, including failures; upstream fetches do not receive it. This
requires Git 2.31 or later (`--config-env`), available on GitHub-hosted runners.

### GitHub App security scopes
To use a GitHub App, create a repository variable called `use_github_app` and set its value to `true`. Then create an app with the following security scopes and install it at the org level with the repositories you want to handle updates for.

** Scopes **
- Actions: read & write (needed to be able to update files in the .github/workflows folder)
- Contents: read & write (needed to be able to update the repo contents)
- Issues: read & write (needed to create and close the issues to be able to notify you of updates)
- Workflows: read & write (needed to be able to update workflows)
- Metadata: read only (default setting)

