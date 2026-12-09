---
name: running-a-slice
description: Use before any feature-sized work in BiliFast, when KaiC says to start a slice or approves a slice plan, and for a smaller change to see how it is built, checked and landed.
---

# Running a slice

KaiC's words: efficiency and speed. Every build and every check is done by parallel agents. Claude plans, writes the
shared pieces, merges and ships. Building a slice alone in the main session is the failure this skill prevents
(slice 3 was built solo and had to be redone this way).

## Smaller than a slice

A fix or a small feature that one agent can build (a few files, no shared piece, nothing two builders would both
touch) skips the plan screen, the worktrees and the rounds. It keeps every check:

1. Say in a line what will change, and ask only what is truly KaiC's (a product choice, a missing screenshot).
2. One builder with an exact brief (the files, the behaviour, the tests), working in the main checkout, one writer at
   a time; a change of a few lines the lead makes itself. A widget test per behaviour.
3. Press every control it touched on Windows (step 5's Windows run), or say why Windows can't reach it.
4. One fresh, read-only review agent on the diff after it lands locally; fix what it verifies.
5. `python scripts/gate.py`, then push, the release-notes line, and its entry in `local/notes/held-unreleased.md`
   (step 7.2).
6. His phone (`mac.py phone`) when the change needs the device or the account; otherwise it rides the next build.

When it turns out to need a second builder or a shared piece, stop and plan it as a slice.

## 1. Plan: KaiC's only stop

Read what CLAUDE.md points to for this slice: the record of any feature it touches (held or shipped), the rule files
of the areas it touches, the known limits and what was learnt before. Then the spec or issue the slice comes from, PiliPlus through `docs/reference/piliplus-map.md` for the APIs and behaviour (GPL: read
only), and for anything on screen the official app's screenshots in `local/official-app-reference/iphone/` (iPhone
17 Pro Max at 3×: 440×956 pt portrait, 956×440 landscape). KaiC wants the layout identical to them, and they are the only source of layout:
PiliPlus gives APIs, behaviour and assets, never layout. `local/` is
gitignored: never copy, commit or embed them. For every icon or picture the slice draws, look in the official APK
first (`uv run tools/apk_asset.py find <words>`, CLAUDE.md's Art rule), then PiliPlus's assets, before planning to
draw one; extract them into the shared pieces.

Rename every screenshot or recording KaiC adds, unasked, the moment you first open it (here and at any later point
of the slice), to the format of its folder's other files: lowercase, hyphens, the extension as it came.
- `local/official-app-reference/iphone/` and `ipad/`: the next free number in that folder, then what it shows
  (`100-watch-later-empty.png`).
- `local/differences/`: the next free number, `official` or `ours`, then what it shows; an official and ours pair
  share one number (`26-official-reload-violet.PNG`, `26-ours-reload-violet.PNG`). A clip of a bug he says is fixed
  ends in `-fixed`.

Refer to them by the new name from then on, and list the renames in your reply. Show one screen:

1. **Done:** the numbered phone test steps.
2. **Shared pieces** Claude commits first (step 2).
3. **Agent table:** agent | builds | owns (files) | tests. No file appears in two rows.
4. **Rounds:** only where this slice differs from steps 3-7 (for example, no Windows run when Windows can't show it).
5. **Only the phone can prove:** what KaiC should watch for.
6. **Screenshots needed:** every screen or state the slice draws that the references don't show. KaiC takes them
   from the official app before the build starts; never fill a gap from PiliPlus or the Swift app.
7. **Decisions for KaiC:** anything only he can settle (a spec rule that clashes with CLAUDE.md, a product choice),
   each with your recommendation. He answers them with the go.
8. **Lands:** straight on main, or on its own branch as a pull request, with one line of why (the rule below).
9. **Release:** held for the next release, unless KaiC says ship (then the build number: the last shipped plus
   one).

Where a slice lands is your call, shown in the plan; KaiC can turn it the other way with his go.
- **A pull request** when any of these holds: other work is being built at the same time (another session or
  branch), so main must stay shippable and the pieces must merge in an order he picks; it changes a core everything
  rests on (playback, the engine, the session, native Swift, signing or the workflow); it is large (about four
  builders or more) or may be dropped after the phone test; it answers someone's GitHub issues, which the pull
  request then closes.
- **Straight on main** when it is the only work in flight, small, and every commit is one he would ship: a few
  simple features or fixes. A pull request there is ceremony with nothing behind it.

On a branch, "main" in steps 2 to 6 means that branch: cut it from main before the contracts commit, named as below,
merge the builders into it, and leave main where it was pushed.

**Names others see** (KaiC, 2026-12-04: the repo is public, so a name says what the work is, never which tool or
session made it). Every branch that is pushed, a slice's or not, is `<type>/<what-it-is>`: lowercase English,
hyphens, two to four words.
- Types: `feat` (something new), `fix` (a bug), `perf`, `refactor`, `docs`, `chore` (scripts, the workflow,
  housekeeping), `spike` (an experiment that never merges).
- `feat/3x-playback`, `fix/sheet-pull-close`, `feat/liquid-glass-bar`. No `claude`, no session or agent name, no
  generated words, no issue numbers (the pull request's `Fixes #n` links them).
- A session the app started in its own worktree comes with a generated branch (`<prefix>/<random-words>`): rename it
  before its first push (`git branch -m <type>/<what-it-is>`). One already pushed with a pull request open stays as
  it is; it goes when the pull request merges.
- Agent worktree branches (`worktree-agent-*`) are never pushed, and their names stay out of history: each is merged
  with a message of its own (step 4).
- A commit's subject is `<type>: <what changes>` in English, 72 characters at most, with the same types
  (`feat: 3.0X plays every frame on iPhone`); the why and the detail go in the body. A pull request's title takes
  the same form, since a squash merge makes it the commit. No tool's name in either.

Size the table by files, not features: one agent per set of files that can change without the others. A file every
piece needs (such as `playback_controller.dart`) gets one owner; the others build against its new signatures, stubbed
in the contracts commit. Up to about 8 builders.

Wait for his go. After it, run straight through to the phone dev build (step 7); ask him only for a decision that is
truly his. The public IPA (and TestFlight, opt-in) waits for his word to ship (2026-11-16: people download every release, so each
gathers several features).

## 2. Shared pieces (the contracts commit)

Before any agent starts, commit on main (the slice's branch when it lands by pull request): interfaces and signatures, route arguments, theme tokens, stubs of new
files, pubspec changes, and anything two agents would both touch. That includes:
- the `project.pbxproj` entries for every new Swift file (agents never edit pbxproj);
- Pigeon definitions with their generated Dart and Swift;
- `Info.plist` keys (load the ios-testflight skill first);
- `AppDelegate.swift` registrations.

Analyze and tests green. Every brief names this commit.

## 3. Build round

All builders in ONE message: `subagent_type: "slice-builder"` (`.claude/agents/slice-builder.md`), `isolation:
"worktree"`, background, one agent per independent piece (as many as there are pieces). The type runs on Opus, gets
only the tools a builder uses, and already carries what every builder needs: the start steps (the ff-only merge onto
the contracts commit, then `pub get`), the standing rules, the code map (`tool/codemap.dart`), formatting, the test
command (its own tests only, failures only: several agents running the whole suite at once swamp the PC, the lead
runs it once per merge) and the report's shape. Don't repeat any of that in a brief, and don't tell an agent to read
CLAUDE.md: it is in every agent's context from the start, and a second copy is paid for on every call. A brief holds
only what is this piece's own, in order:

1. The contracts commit's id.
2. The job, with its Swift and PiliPlus references (PiliPlus for APIs, behaviour and assets only, never layout), and
   for UI the reference screenshots it must match (by file name), measured in pt (px/3). Name the official art
   already extracted for it; an agent that needs more art uses `tools/apk_asset.py` before drawing its own.
3. **Your files:** the full list. For a shared file such as `theme.dart`, name the exact spot to insert.
4. What this piece needs beyond the type's rules: a trap you know of, and a rule of its area when it matters before
   the agent opens that area's files (a rule file reaches an agent by itself once it reads a matching file, in a
   worktree too).

A session started before a type file existed doesn't know the type: use a general agent on `model: "opus"` and put
the type file's text at the top of the brief.

## 4. Merge

Merge each branch as it finishes (`git merge -m "Merge <the piece it built>" <branch>`: the default message would put
the agent branch's name into public history); don't wait for all of them. Apply the agents'
"needs outside my files", then analyze and run the whole suite.

## 5. Check round

All in ONE message, background, as `subagent_type: "slice-checker"` (`.claude/agents/slice-checker.md`: it reports
verified findings only, in `AGENTS.md`'s review format, and leaves the tree as it found it). Each prompt gives the
diff range, the area and what to look for. Leave out a checker with nothing to check in this slice, but
never thin the round to save usage: the checks are where the quality comes from.

- Code review: the player and lifecycle side.
- Code review: UI against the Swift app and KaiC's taste.
- Silent failures, including secrets in logs.
- Test gaps, with sketch tests run against the code.
- Spec and phone checklist.
- Comments against KaiC's comment style.
- Structure, only when the slice is large or changes a core (both as the plan's landing rule has them): the checker
  reads the global `thermo-nuclear-code-quality-review` skill's `SKILL.md` (under `~/.claude/skills/`) as its rubric
  and holds the slice's diff to it, never the whole tree: one rule spread over several places, an event kept as
  state, one state kept in loose booleans, branches bolted onto a busy flow, a file pushed past 1,000 lines. Each
  finding names the simpler shape, what it deletes, and any behaviour it would change. A restructure too big for the
  fix round goes to KaiC with the report and is not started. Where the skill isn't installed, leave this checker out
  and say so.
- Look-alike check, for every screen the slice touches: render ours at the phone's size and safe areas (a widget test
  at 440×956 or 956×440, 3×, fake data, PNGs to the scratchpad, never committed) and compare each with its reference
  screenshot, by eye and with `tools/screen_diff.py`. Render under the system font, as the phone draws by default:
  `BiliFonts.family = BiliFonts.system` with `test/support/stand_in_fonts.dart` loaded, and `look_alike.dart`'s `showAsPhone` and
  `saveShot`. A verdict per screen: PASS when the layout matches (positions, sizes, icons, colours,
  fonts, text; the video frame itself differs), FAIL with every difference listed.
- Swift review of every Swift change (only when Swift changed).
- The Mac (CLAUDE.md "How to test"): `python scripts/mac.py sim` builds the
  committed HEAD for the iOS simulator with the real SF and PingFang, fake account and muted, launches it and saves a
  screenshot. Use it on every slice: it compiles the real Swift (the PC only parses it) and catches what Windows and
  the stand-in fonts can't. It can't be touched, so anything behind a tap waits for the phone. A Mac that runs no
  simulator refuses it (the global mac-mini skill's "Now"): skip it and say so; the phone build compiles the Swift.
- Windows run, as `subagent_type: "windows-runner"` (`.claude/agents/windows-runner.md`: the ghosthand rules, always
  `--mute --background`, at most 3 live video opens, nothing on the clipboard, idle CPU measured). Its brief lists
  every button and control the slice added or touched and the folder for screenshots; each is operated and its effect
  confirmed from a fresh screenshot or read, reported as a table (control | worked | evidence). Nothing ships
  untested (KaiC): a control that fails is a finding, and one ghosthand can't reach is listed with why.

## 6. Fix round

Group the findings by file. Run one fix agent per group in worktrees, as `slice-builder` with a brief of the same
shape (and a contracts commit if fixers share anything). Merge each as it lands. Run the look-alike check again on every screen that failed; repeat
until each passes, or report the screens still failing and why.

Then, in parallel, run:
- a final seam review of how the merged branches fit;
- a Swift review of the final Swift;
- a second Windows run.

Fix small findings directly.

## 7. Phone, then ship only on KaiC's word

1. A dev build on KaiC's phone, when he's on the Mac's Wi-Fi: `python scripts/mac.py phone` (about 3 minutes,
   his login kept), then his numbered steps. If his phone can't be reached, stop and tell him.
2. Add any new folder to `local/notes/layout.md`. Remove the slice's worktrees and branches (step 6 below). Add the
   slice's user-facing line(s) to `docs/release-notes.md` (short native Chinese, what a user notices; nothing for a
   change no user sees) in the same commit: the file always lists everything on main since the last shipped build,
   so it builds up across held slices and is ready when KaiC says ship (2026-11-19). Writing it releases nothing.
   Its format never varies: `- ` lines with no issue number and no name in them, then, when someone outside reported
   or contributed, one blank line and a single last line `感谢 @name 的反馈（#5 #7）和 @name 的贡献（#15）`, which shows on
   the release page only. A slice that answers an issue or lands someone's pull request adds them to that line in
   this commit. `scripts/testflight.py`'s `notes_problems` holds the rules; the gate checks the file against them.
   Held (the default): add the slice's entry to `local/notes/held-unreleased.md` as on main, not released, push
   main, report and stop here. The rest of this section runs only when KaiC says ship; the build's entry in
   `local/notes/status.md` is written then, covering every held slice (CLAUDE.md's Status names the new build), and `docs/release-notes.md` is only read over and trimmed: against its format, and against what
   main holds since the last release (a line per thing a user notices, nobody missing from the 感谢 line); show KaiC
   the final text before starting the release.
   By pull request instead: run `python scripts/gate.py` on the branch first (ours is always checked locally
   before it is pushed; GitHub's check is on top, never instead), push it and open the pull request against main
   with the template filled in (what changed, how it was tested, `Fixes #n` for each issue it answers). Then run one
   review agent that is given only the pull request's diff and the rules, none of the slice's own reasoning: a fresh
   reader catches what the builders and their checkers took for granted. It reports in `AGENTS.md`'s review format;
   fix what it verifies on the branch, and put its result, with each finding's answer, in the description's
   Self-review section. If the check on GitHub fails, read its log once and fix it; ask KaiC to turn Auto-fix on
   rather than polling. Then merge it yourself (KaiC, 2026-12-07) once the review's findings are fixed and answered,
   the gate passes on the merged tree and GitHub's check passes, as CLAUDE.md's Shipping section has it; KaiC can
   still hold one back. Until then record it in `local/notes/held-unreleased.md` as in a pull request, not merged.
   Never leave it open long enough to drift from main (merge main into it when another pull request lands first).
3. Run `python scripts/gate.py` on the committed tree.
4. Push main, then `python scripts/testflight.py start` (the GitHub release and public IPA); add `--testflight`
   only when KaiC asks for TestFlight too (opt-in since 2026-11-19: he installs `mac.py phone` builds).
5. Track the run with one background command, `gh run watch <id> --interval 15 --exit-status`: it ends when the run
   does, so the result arrives within seconds. Then `python scripts/testflight.py status` once; on a failure,
   `gh run view <id> --log-failed` at once. One watch at a time, never the default 3 s interval (that, on many runs
   at once, tripped the rate limit), no fixed sleep, and nothing else polls. Once the release is out, put it on
   KaiC's phone under its own number, every release (KaiC, 2026-12-05): `python scripts/mac.py phone --build <n>` on
   the released commit, so the phone shows the version others have and no longer a dev build's clock number.
6. Once the slice is merged (held or shipped), remove its worktrees and branches (each agent leaves a worktree of ~200 MB):
   `git worktree remove -f -f` each one under `.claude/worktrees/`, `git worktree prune`, then `git branch -D` every
   `worktree-agent-*` branch. Check first that each branch is merged into main (`git branch --no-merged main`); one
   that isn't, ask KaiC before deleting it.
7. Start `uv run tools/logserver.py` in the background unless it's already running (`NonUniqueNameException` means it
   is).
8. Report: the build number, what changed, how it works, the numbered phone steps from the plan, and what to watch.
9. Where a usage report is at hand, run it over the slice's span and read its costliest agents and largest reads:
   an agent that read whole files it could have outlined, or a brief that sent it looking, is fixed in the next plan.

## Common mistakes

| Mistake | Fix |
|---|---|
| Building a piece yourself "because it's small" | A piece with its own files and tests goes to an agent; a change of a few lines the lead makes itself ("Smaller than a slice") |
| Launching a round across several messages | One message per round |
| Two agents editing one file | Move it into the contracts commit or give it one owner |
| An agent working on an old base | The ff-only line opens every brief |
| Waiting for every agent before merging | Merge each as it lands |
| Extra GitHub runs to check something | Gate locally; one run per round |
| Asking KaiC between rounds | He approves the plan; then run through |
| A pull request for a two-line fix, or a big slice on main beside other work | Judge where it lands in the plan (step 1) |
| Pushing `claude/…` or a generated branch name | `<type>/<what-it-is>`, renamed before the first push (step 1) |
| Running the whole plan for a two-file fix | "Smaller than a slice": one builder, every check kept |
| Builders each running the whole test suite | Their own test files at `--concurrency=4`; the lead runs the suite once per merge |
| A brief that repeats the agent type's rules, or says "read CLAUDE.md" | The type carries them and CLAUDE.md is already loaded; a brief holds the piece's own facts |
| Reading a whole file to find one method, grepping for callers | `tool/codemap.dart outline`, then the lines needed; `uses` for callers; `impact` for the tests |
| Running a clear, specified job in the lead session | An Opus agent with an exact brief, when the job repays the agent's start; the lead keeps the judgement |
| Waiting on GitHub's check to find what the gate would | Gate locally first; the check is for what only Linux shows |
