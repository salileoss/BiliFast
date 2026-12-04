# Upstream sync for salileoss/BiliFast

The fork follows [published stable releases from KaiC5504/BiliFast](https://github.com/KaiC5504/BiliFast/releases). `Upstream sync` asks GitHub for the latest stable release, fetches the exact tag, and resolves it to its commit. Unreleased commits on upstream `main` are outside this policy. The first local preview found release `v1.5.0-4` at `a235bc17` and fork `main` at `1a5a6f9b`.

The workflow runs daily at 15:23 UTC (7:23 a.m. Pacific Standard Time, 8:23 a.m. Pacific Daylight Time). It reads the fork's current default branch and skips a release whose commit is already in that branch's history. Otherwise, it merges the default branch, any existing `automation/upstream-sync` branch, and the release commit. It uses fast-forward pushes to the sync branch and opens or updates a single PR to the default branch. Use **Create a merge commit** when accepting the PR so future runs can recognize the upstream commits. The workflow leaves the merge to the maintainer.

## Fork branches and iOS checks

The fork's default branch is `main`. At setup it was an ancestor of the latest upstream release and carried zero fork-only commits. Dark mode, Auto CDN routing, account switching, feed tiles, and other local changes are on separate feature and IPA branches. Merge the fork work you want on `main` through its own PRs. Syncs preserve the commits already on the default and sync branches.

The fork's successful `Sideload IPA` builds came from `build/ipa-feed-tiles`. That branch's workflow runs on pushes to that branch and on manual dispatch. The `testflight.yml` on `main` is a separate manual release workflow. `Sideload IPA (upstream sync)` brings the fork's unsigned iOS build and IPA checks to sync PRs, using the same pinned Xcode and Flutter from the PR's `.fvmrc`. It checks the PR merge result and attaches the unsigned IPA and manifest to the run. Sync PRs link to these checks and the sync run.

The sync merge includes tracked Pigeon definitions and their generated Dart and Swift files, Flutter's Windows plugin registrants, and `pubspec.lock` files. Resolve conflicts in those files together with their source definitions and review the generated changes before merging. Local build output, ignored Flutter configuration, and signing material stay outside the sync.

## GitHub setup

1. Land the automation files and CI test changes on the fork's `main` in a setup PR. In this checkout `origin` points to `KaiC5504/BiliFast`, so use `salileoss/BiliFast` as the destination.
2. In the fork's **Settings → General → Features**, enable **Issues**. Issues were disabled when inspected. Verify that `salileoss` still has write access and can be assigned issues.
3. [Create a GitHub App](https://docs.github.com/en/apps/creating-github-apps/registering-a-github-app/registering-a-github-app) and install it on **only** `salileoss/BiliFast`. Give it repository **Contents**, **Issues**, **Pull requests**, and **Workflows** write permissions. The Workflows permission lets it push merge commits that carry upstream changes under `.github/workflows/`. The App is the PR author so GitHub can request review from `salileoss`. App installation token events also start the PR build automatically. [GitHub Actions trigger behavior](https://docs.github.com/en/actions/how-tos/write-workflows/choose-when-workflows-run/trigger-a-workflow)
4. In **Settings → Environments**, create `upstream-sync` and restrict deployment branches to `main`. Add the App's Client ID as the environment variable `UPSTREAM_SYNC_APP_CLIENT_ID` and its PEM private key as the environment secret `UPSTREAM_SYNC_APP_PRIVATE_KEY`. Use a branch restriction that allows the default branch to run on schedule. If you rename the default branch, update this environment restriction. [Using an App installation token in Actions](https://github.com/actions/create-github-app-token)
5. In **Settings → Actions → General**, allow the pinned actions used by the workflows. Actions were enabled with all actions allowed when inspected. The repository's read default for `GITHUB_TOKEN` and its disabled setting for Actions creating and approving pull requests can stay in place because writes use the App token. Keep merge commits enabled in the repository's pull-request settings. If using a ruleset, allow the App to create and fast-forward `automation/upstream-sync` and use the PR to protect `main`.
6. As `salileoss`, choose **On GitHub** and/or **Email** under **Settings → Notifications → Participating**. A new PR's review request uses those preferences. For email, check that the selected address is verified. [GitHub notification preferences](https://docs.github.com/en/account-and-profile/managing-subscriptions-and-notifications-on-github/setting-up-notifications/configuring-notifications)

## Preview, run, and resolve conflicts

In **Actions → Upstream sync → Run workflow**, select `main` and leave **Preview without pushing or updating GitHub** checked. The run summary reports the release, sync branch, PR action, or conflict. You can also run a local preview with `python scripts/upstream_sync.py` using Git 2.40 or newer, Python, and an authenticated `gh`. The script fetches into a temporary repository and uses read-only GitHub API calls in preview mode.

```sh
gh workflow run upstream-sync.yml -R salileoss/BiliFast --ref main -f dry_run=true
```

After you review the preview and configure the App, clear the preview checkbox or dispatch with `-f dry_run=false`. With a pending upstream release, open the sync PR to confirm `salileoss` is listed under **Reviewers** and **Checks** shows **Build unsigned iPhone IPA**. Confirm the review request in the GitHub inbox or selected email channel. To check the CI run from the CLI, use `gh run list -R salileoss/BiliFast --workflow upstream-sync-ci.yml --event pull_request --limit 5`. A successful run confirms the event triggered CI and the merge result built on the hosted Mac runner.

On a conflict, the sync run fails and opens or updates one issue assigned to `salileoss` with the release, commit, conflicting files, and run link. Another run with the same commit and conflicting files reuses that alert without editing it, even if you closed it. A changed conflict updates the same issue and reopens it if needed. A later successful sync closes the issue. To resolve a conflict, start from the existing sync branch if present, incorporate the fork's current default branch and the upstream tag, resolve the conflicts, and push to `automation/upstream-sync`. Rerun the sync to continue the PR process.

## Verification

Local validation covered the read-only preview against GitHub, workflow lint, and the `test_ci` suite on a simulated merge of the first release into the fork with these changes installed. Unit tests cover commit preservation, already integrated releases, conflict deduplication, and review retries. The App installation token, PR event delivery, hosted iOS build, issue assignment, and notification delivery require a live run on the configured fork.
