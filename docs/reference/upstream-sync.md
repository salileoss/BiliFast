# Upstream sync for salileoss/BiliFast

The fork follows [published stable releases from KaiC5504/BiliFast](https://github.com/KaiC5504/BiliFast/releases). `Upstream sync` asks GitHub for the latest stable release, fetches the exact tag, and resolves it to its commit. Unreleased commits on upstream `main` are outside this policy. The first local preview found release `v1.5.0-4` at `a235bc17` and fork `main` at `1a5a6f9b`.

The workflow runs daily at 15:23 UTC (7:23 a.m. Pacific Standard Time, 8:23 a.m. Pacific Daylight Time). It reads the fork's current default branch and skips a release whose commit is already in that branch's history. Otherwise, it merges the default branch, any existing `automation/upstream-sync` branch, and the release commit. It uses fast-forward pushes to the sync branch, opens or updates one PR, and requests `salileoss`'s review when a new PR opens. It explicitly dispatches Sideload IPA on the exact sync commit using `workflow_dispatch`. GitHub merges the PR with a merge commit after the required IPA build passes and the branch is up to date. The review request is for notification. A failed build leaves the PR open for inspection.

## Fork branches and iOS checks

The fork's default branch is `main`. At setup it was an ancestor of the latest upstream release and carried zero fork-only commits. Dark mode, Auto CDN routing, account switching, feed tiles, and other local changes are on separate feature and IPA branches. Merge the fork work you want on `main` through its own PRs. Syncs preserve the commits already on the default and sync branches.

The fork's successful `Sideload IPA` builds came from `build/ipa-feed-tiles`. That branch's workflow runs on pushes to that branch and on manual dispatch. `Sideload IPA (upstream sync)` uses the same pinned Xcode and Flutter from the PR's `.fvmrc` to build the sync commit without signing. A separate job reports the required commit status after the build because GitHub excludes job checks from `workflow_dispatch` runs from PR merge requirements. Download the IPA and manifest from **Actions → Sideload IPA (upstream sync) → Artifacts** for seven days. The sync uses Actions artifacts only. People signed into GitHub with read access to this public fork can download them. [Required checks](https://docs.github.com/en/pull-requests/how-tos/merge-and-close-pull-requests/troubleshooting-required-status-checks#checks-from-some-workflow-jobs-are-not-evaluated) · [GitHub artifact access](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/download-workflow-artifacts)

The sync merge includes tracked Pigeon definitions and their generated Dart and Swift files, Flutter's Windows plugin registrants, and `pubspec.lock` files. Resolve conflicts in those files together with their source definitions and review the generated changes before merging. Local build output, ignored Flutter configuration, and signing material stay outside the sync.

## GitHub setup

1. In the fork's **Settings → General**, enable **Issues**, **Allow auto-merge** and **Allow merge commits**. Under **Settings → Actions → General → Workflow permissions**, enable **Allow GitHub Actions to create and approve pull requests**. The sync job uses the built-in `GITHUB_TOKEN` to open the PR and request review. Its Actions write permission lets it dispatch the IPA build directly. [GitHub Actions trigger behavior](https://docs.github.com/en/actions/how-tos/write-workflows/choose-when-workflows-run/trigger-a-workflow)
2. In **Settings → Rules → Rulesets**, use an active branch ruleset targeting the default branch. Add **Require status checks to pass**, require **Build unsigned iPhone IPA** from **GitHub Actions**, and enable **Require branches to be up to date before merging**. Other PRs into `main` get a passing status indicating that the sync IPA build does not apply, and those PRs must still be up to date. [GitHub ruleset requirements](https://docs.github.com/en/repositories/configuring-branches-and-merges-in-your-repository/managing-rulesets/available-rules-for-rulesets)
3. Under **Settings → Environments**, restrict `upstream-sync` to `main`. No custom credential is required. If you rename the default branch, update the environment restriction.
4. To receive review requests and assigned conflict alerts as `salileoss`, choose **On GitHub** and/or **Email** under **Settings → Notifications → Participating**. GitHub uses its normal repository watch preferences for other repository activity. [GitHub notification preferences](https://docs.github.com/en/account-and-profile/managing-subscriptions-and-notifications-on-github/setting-up-notifications/configuring-notifications)

## Preview, run, and resolve conflicts

In **Actions → Upstream sync → Run workflow**, select `main` and leave **Preview without pushing or updating GitHub** checked. The run summary reports the release, sync branch, PR action, or conflict. You can also run a local preview with `python scripts/upstream_sync.py` using Git 2.40 or newer, Python, and an authenticated `gh`. The script fetches into a temporary repository and uses read-only GitHub API calls in preview mode.

```sh
gh workflow run upstream-sync.yml -R salileoss/BiliFast --ref main -f dry_run=true
```

After enabling Actions to create PRs and configuring the required check, clear the preview checkbox or dispatch with `-f dry_run=false`. The sync run links to the PR. Check that the PR lists `salileoss` under **Reviewers**, the workflow dispatch builds the expected commit, and GitHub merges the PR after the build succeeds. To find the run from the CLI, use `gh run list -R salileoss/BiliFast --workflow upstream-sync-ci.yml --event workflow_dispatch --limit 5`.

On a conflict, the sync run fails and opens or updates one issue assigned to `salileoss` with the release, commit, conflicting files, and run link. Another run with the same commit and conflicting files reuses that alert without editing it, even if you closed it. A changed conflict updates the same issue and reopens it if needed. A later successful sync closes the issue. To resolve a conflict, start from the existing sync branch if present, incorporate the fork's current default branch and the upstream tag, resolve the conflicts, and push to `automation/upstream-sync`. Rerun the sync to continue the PR process.

If a release changes files under `.github/workflows/`, the preview lists the paths and the live run logs GitHub's push rejection. The built-in `GITHUB_TOKEN` cannot write those workflow updates. A maintainer can push the merged commit to `automation/upstream-sync` using their own workflow-authorized GitHub credentials, then run the sync again. The built-in token can then open the PR, request review, and dispatch the build. [Workflow file permissions](https://github.github.io/gh-aw/reference/safe-outputs-pull-requests/#allowing-workflow-file-changes-with-allow-workflows)

## Verification

Tests cover commit preservation, already integrated releases, conflict deduplication, review requests, explicit dispatch, and the required Actions check before enabling auto-merge. Verify the built-in token's live push, review request, build dispatch, and auto-merge on the configured fork.
