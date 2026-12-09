# AGENTS.md

For AI coding agents, and anyone else changing BiliFast: an unofficial Bilibili client for iPhone and iPad, written in
Flutter. `CONTRIBUTING.md` is the short version in Chinese.

## Layout

- `lib/`: the app, one folder per area (`home/`, `video/`, `player_ui/`, `danmaku/`, `live/`, `settings/`, ...).
  `lib/shared/theme.dart` holds every colour, size and duration token.
- `packages/bili_core/`: pure Dart with no Flutter import: the API client, the download engine and its local HLS
  server, danmaku, logging.
- `ios/Runner/`: native Swift (the player, the lock screen, the keychain, background downloads). `pigeons/` defines
  the Dart and Swift interfaces between them.
- `test/` and `packages/bili_core/test/`: tests. `test_ci/`: static tests of the release workflow.
- `scripts/` and `tools/`: the local gate and developer tools. `docs/`: design decisions and why.

## Commands

Flutter is pinned in `.fvmrc` and run through [fvm](https://fvm.app): always `fvm flutter ...` and `fvm dart ...`.

| What | Command |
|---|---|
| Packages | `fvm flutter pub get` |
| Analyze the app | `fvm flutter analyze --fatal-infos` |
| Analyze the core | `fvm dart analyze --fatal-infos` in `packages/bili_core` |
| App tests | `fvm flutter test` |
| Core tests | `fvm dart test` in `packages/bili_core` |
| Format | `fvm dart format lib test integration_test pigeons tool packages/bili_core` |
| All of it | `python scripts/gate.py --quick` (needs `fvm`, `uv` and `swiftc` on PATH, or it stops before it starts) |
| Run it on Windows | `fvm flutter build windows --release`, then `build\windows\x64\runner\Release\bilifast.exe --mute --fake-account` |
| Code map | `fvm dart run tool/codemap.dart outline\|find\|uses\|impact\|feature ...` (`--help` for the rest) |

The Windows build opens an iPhone-sized window with a made-up account and no account traffic: the quickest way to
see a change.

`codemap` maps the Dart code with Dart's own analyzer, for a fraction of the tokens reading files costs. Run
`outline <file>` (`--match <name>` for one member) before reading a large file, then read only the lines you need.
Use `uses <Name>` or `uses <Type>.<member>` instead of grep for callers: it resolves each candidate, keeps same-named
members, comments and strings out, and lists a member's overrides and the calls made through them. `impact <file>...`
prints the command for the near tests (within `--hops`, 2 imports) and counts the farther ones. The first run
compiles the tool (about 30 s) and the first `uses` fills a cache (about 20 s); then answers take a second or a few.

Before opening a pull request: analyze is clean, the tests pass, the code is formatted.

## Code

- Format with `dart format` at 120 columns (set in `analysis_options.yaml`). Leave code you didn't otherwise change as
  it is.
- Colours, sizes and durations come from the tokens in `lib/shared/theme.dart`, never a literal. A colour that
  changes in dark mode is a getter, `tone(day, night)`; read a token where it draws (build or paint), not into a
  static or cached value, or it misses the switch.
- Text styles read `BiliFonts.family` where they are built, never in a `const`.
- UI text is Simplified Chinese in the official app's wording. Layout and behaviour follow the official Bilibili
  iPhone app.
- A page or list that is loading shows `LoadingTv`; the small system spinner is only for loading more under a list
  and inside a button. Pull to refresh is `ReleaseRefreshControl`. Panels, sheets and dialogs are overlays in the
  page's `Stack`, not routes.
- A control wrapped in `Semantics(excludeSemantics: true)` carries its own `onTap` on the `Semantics`.
- Comments say why, and only where the code can't. No narration, no section banners, no person's name, no history
  of the code. Never a comment that excuses unbuilt work ("not built yet", "the app can't ..."): build it, or open an
  issue. A comment must stay true: when a change makes one false, fix or delete it in the same change.
- Each behaviour has a test. Tests never touch the network: use the fakes (`Fake*Api`, `FakePlayer`, ...).
- New Chinese text in code or tests needs the test fonts made again: `uv run tools/make_standin_fonts.py`, then
  commit `test/fonts`. Until then tests draw the new characters as boxes, and the check fails.
- A new Swift file is added to `ios/Runner.xcodeproj/project.pbxproj`. After editing `pigeons/`, regenerate and
  commit the generated Dart and Swift.
- Raise a new dependency or a new GitHub workflow in an issue first. No analytics, tracking or third-party SDK that
  phones home.

## Privacy and the account

- Never commit or log cookies, tokens, signed stream addresses, device ids or what a user searched for. A transport
  error's text can carry a URL: log its type or a reason, never its `toString()`.
- Go easy on Bilibili's API: no polling loops, no automatic retry after risk control (-352, -412), a gap between
  pages.
- Fixtures hold made-up data only.

## Branches, commits and pull requests

- Branch: `<type>/<what-it-is>`, lowercase with hyphens, two to four words: `feat/3x-playback`,
  `fix/sheet-pull-close`. Types: `feat`, `fix`, `perf`, `refactor`, `docs`, `chore`, `spike`.
- Commit subject: `<type>: <what changes>` in English, at most 72 characters; the body says why.
- One change per pull request. Its title takes the commit subject's form, and it fills in the template: what
  changes for a user, how it was tested, screenshots for anything on screen, `Fixes #n` for each issue it answers.
- A change a user notices adds one `- ` line to `docs/release-notes.md`, in short Chinese, with no issue number and
  no name. The maintainer adds the credits.
- Leave the version and build number, `.github/workflows/` and anything about signing alone.
- A pull request is checked automatically (analyze, tests, format) and reviewed before it is squash-merged.

## Reviews

Before opening a pull request, review your own diff against `main` and put the result in the description's
Self-review section, in the format below. An agent does this in a fresh context that has only the diff and this
file, not the conversation that wrote the code: the point is a second reading, not a summary of what you meant to
do. Review again after a push that changes behaviour, and update the section.

Scale it to the change: for a few lines, or docs only, one sentence is enough ("Read the diff again, nothing
found; not tried on a device"). A pull request is never turned away for a thin self-review; it gets the
maintainer's review either way.

The maintainer's review is posted on the pull request in the same format. Answer each finding: fixed in which
commit, or why it stands.

```markdown
## Review

**Verdict:** merge | merge after fixes | don't merge
**Reviewed:** <commit>, by <who or which tool>

### Findings
1. **[blocker | should-fix | nit] One line saying what is wrong** (`path/file.dart:123`)
   - Goes wrong when: the concrete steps or input, and what the user then sees.
   - Fix: what to change.

### Checked, no problem found
- What was read or run, and for what.

### Not checked
- What this review could not prove (a real device, the network, a part of the diff left unread).
```

- A finding names a file and line and a case that really goes wrong. No style preferences, and nothing the
  automatic check already reports.
- `blocker`: wrong behaviour, a crash, lost data, or something private in a log. `should-fix`: a real defect in a
  case that is rare or easy to live with. `nit`: optional.
- "No findings" is a fine result. Say what was checked, and what wasn't.

## Licence

BiliFast is GPL-3.0, and so is what you contribute. Add only code and assets you have the right to contribute.
