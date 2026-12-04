# Upstream sync for salileoss/BiliFast

The fork follows [published stable releases from KaiC5504/BiliFast](https://github.com/KaiC5504/BiliFast/releases). `Upstream sync` asks GitHub for the latest stable release, fetches the exact tag, and resolves it to its commit. Unreleased commits on upstream `main` are outside this policy. The first local preview found release `v1.5.0-4` at `a235bc17` and fork `main` at `1a5a6f9b`.

The workflow runs daily at 15:23 UTC (7:23 a.m. Pacific Standard Time, 8:23 a.m. Pacific Daylight Time). It reads the fork's current default branch and skips a release whose commit is already in that branch's history. Otherwise, it merges the default branch, any existing `automation/upstream-sync` branch, and the release commit. It uses fast-forward pushes to the sync branch and opens or updates a single PR to the default branch. GitHub merges the PR with a merge commit after the required unsigned IPA build passes against the current default branch. A failed build leaves the PR open for inspection. Clean syncs proceed without review requests.

## Fork branches and iOS checks

The fork's default branch is `main`. At setup it was an ancestor of the latest upstream release and carried zero fork-only commits. Dark mode, Auto CDN routing, account switching, feed tiles, and other local changes are on separate feature and IPA branches. Merge the fork work you want on `main` through its own PRs. Syncs preserve the commits already on the default and sync branches.

The fork's successful `Sideload IPA` builds came from `build/ipa-feed-tiles`. That branch's workflow runs on pushes to that branch and on manual dispatch. `Sideload IPA (upstream sync)` uses the same pinned Xcode and Flutter from the PR's `.fvmrc` to build the PR merge result without signing. Download the IPA and manifest from **Actions → Sideload IPA (upstream sync) → Artifacts** for seven days. The sync uses Actions artifacts only. People signed into GitHub with read access to this public fork can download them. [GitHub artifact access](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/download-workflow-artifacts)

The sync merge includes tracked Pigeon definitions and their generated Dart and Swift files, Flutter's Windows plugin registrants, and `pubspec.lock` files. Resolve conflicts in those files together with their source definitions and review the generated changes before merging. Local build output, ignored Flutter configuration, and signing material stay outside the sync.

## GitHub setup

1. In the fork's **Settings → General**, enable **Issues**, **Allow auto-merge** and **Allow merge commits**. Keep the scheduled workflow and the pinned actions allowed under **Settings → Actions → General**.
2. In **Settings → Rules → Rulesets**, use an active branch ruleset targeting the default branch. Add **Require status checks to pass**, require **Build unsigned iPhone IPA** from **GitHub Actions**, and enable **Require branches to be up to date before merging**. Keep the sync App and its roles out of the bypass list. The status check also appears on other PRs into `main`, where the iOS job is skipped. Those PRs must still be up to date. [GitHub ruleset requirements](https://docs.github.com/en/repositories/configuring-branches-and-merges-in-your-repository/managing-rulesets/available-rules-for-rulesets)
3. [Create a GitHub App](https://docs.github.com/en/apps/creating-github-apps/registering-a-github-app/registering-a-github-app) and install it on **only** `salileoss/BiliFast`. Give it repository **Contents**, **Issues**, **Pull requests**, and **Workflows** write permissions. The App can push upstream workflow updates, open the sync PR, trigger the IPA build, and arm GitHub's auto-merge. [GitHub Actions trigger behavior](https://docs.github.com/en/actions/how-tos/write-workflows/choose-when-workflows-run/trigger-a-workflow)
4. In **Settings → Environments**, create `upstream-sync` and restrict deployment branches to `main`. Add the App's PEM private key as the environment secret `UPSTREAM_SYNC_APP_PRIVATE_KEY` and set the App's Client ID as the environment variable `UPSTREAM_SYNC_APP_CLIENT_ID` once the rest of setup is complete. If you rename the default branch, update the environment restriction. [Using an App installation token in Actions](https://github.com/actions/create-github-app-token)
5. To receive conflict alerts as `salileoss`, choose **On GitHub** and/or **Email** under **Settings → Notifications → Participating**. GitHub uses its normal repository watch preferences for other repository activity. [GitHub notification preferences](https://docs.github.com/en/account-and-profile/managing-subscriptions-and-notifications-on-github/setting-up-notifications/configuring-notifications)

## Preview, run, and resolve conflicts

In **Actions → Upstream sync → Run workflow**, select `main` and leave **Preview without pushing or updating GitHub** checked. The run summary reports the release, sync branch, PR action, or conflict. You can also run a local preview with `python scripts/upstream_sync.py` using Git 2.40 or newer, Python, and an authenticated `gh`. The script fetches into a temporary repository and uses read-only GitHub API calls in preview mode.

```sh
gh workflow run upstream-sync.yml -R salileoss/BiliFast --ref main -f dry_run=true
```

After you configure the App and the required check, clear the preview checkbox or dispatch with `-f dry_run=false`. With a pending release, the PR should show auto-merge enabled while **Build unsigned iPhone IPA** runs. Check that GitHub merges the PR after the build succeeds and that the build's run has the IPA artifact. To find the run from the CLI, use `gh run list -R salileoss/BiliFast --workflow upstream-sync-ci.yml --event pull_request --limit 5`.

On a conflict, the sync run fails and opens or updates one issue assigned to `salileoss` with the release, commit, conflicting files, and run link. Another run with the same commit and conflicting files reuses that alert without editing it, even if you closed it. A changed conflict updates the same issue and reopens it if needed. A later successful sync closes the issue. To resolve a conflict, start from the existing sync branch if present, incorporate the fork's current default branch and the upstream tag, resolve the conflicts, and push to `automation/upstream-sync`. Rerun the sync to continue the PR process.

## Verification

Tests cover commit preservation, already integrated releases, conflict deduplication, and the required Actions check before enabling auto-merge. Verify App authentication, auto-merge, the hosted iOS build, issue assignment, and conflict notification with a live run on the configured fork.
