#!/usr/bin/env python3
"""Build on a Mac over SSH (the `mac` host in ~/.ssh/config) and run the result on an iPhone or a simulator.

    python scripts/mac.py phone [--build N]         # build HEAD, install on the iPhone over Wi-Fi
    python scripts/mac.py sim [--pad] [--wait 8] [--name shot] [--dark] [--glass]
                                                    # build HEAD for the simulator, launch it, screenshot
    python scripts/mac.py stop                      # shut the simulators down
    python scripts/mac.py drive Measure/testDrags [--env VIDEOS=BV1bXsh6vE1m --env MODES=portrait]
                                                    # run a tools/phone_drive UI test on the iPhone

Everything runs headless: nothing opens on the Mac's screen. HEAD is pushed to the Mac's own repo
(the `mac` remote), never through GitHub, so uncommitted changes are left out. Each script goes through the Mac's
own `~/.mac-dev/bin/mac-run`, which every project shares: it sets up that Mac's tools and signing values
(`~/.mac-dev/env.sh`), refuses `sim` and `stop` where ~/.mac-dev/NO_SIMULATOR is and any build on battery below 30%,
and keeps the Mac awake for the run. Only BiliFast's own steps are here.

The phone build is development-signed, release mode, with DEV_INSTALL so its profile doesn't count as a
sideload; it replaces the TestFlight install and keeps its login and data. The simulator build is debug
with FAKE_ACCOUNT and MUTE: no account traffic and no sound from the Mac's speakers.

Everything signing needs stays on the Mac, outside the repo: the shared values in `~/.mac-dev/signing/signing.env`,
the app's development profile in `~/.mac-dev/bilifast/profiles/`. The signing keychain is off the search list, so
the app is built unsigned and signed afterwards with that keychain named.

`drive` builds tools/phone_drive (XcodeGen, a UI-test bundle with no app of its own) and runs one of its tests on the
iPhone, which drives the official app (or ours) with exact touches; its runner has its own development profile in
`~/.mac-dev/bilifast/drive-profiles/`. The phone must be unlocked and left alone for the run. Each `--env K=V` reaches
the test as DRIVE_K. The run's result bundle is deleted afterwards: only the printed `drive:` lines are kept.
"""

from __future__ import annotations

import argparse
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SHOTS = ROOT / "build" / "mac-shots"
BUNDLE_ID = "com.kaichuan.bilifast"
SIMULATORS = {
    "phone": ("BiliFast iPhone", "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro-Max"),
    "pad": ("BiliFast iPad", "com.apple.CoreSimulator.SimDeviceType.iPad-Pro-11-inch-M5-12GB"),
}

PREPARE = r"""
set -euo pipefail
export PATH="$TOOLS/flutter-3.47.7/bin:$PATH"
HERE=~/.mac-dev/bilifast
LOGS=$HERE/logs
mkdir -p "$LOGS"
cd $HERE/BiliFast
git fetch -q origin build
git checkout -q -f --detach FETCH_HEAD
git log --oneline -1
# Every phone build's number makes a new ~125 MB folder here that nothing reuses; keep the last three builds'.
{ ls -dt .dart_tool/flutter_build/*/ 2>/dev/null || true; } | tail -n +7 | while read -r old; do rm -rf "$old"; done
"""

PHONE = r"""
# A build number from the clock (yymmddHHMM), so the phone shows which install it runs; a release's own number when
# the phone is given that release (--build).
build={build}
if ! nice -n 10 flutter build ios --release --no-codesign --build-number="$build" --dart-define=DEV_INSTALL=true \
    > "$LOGS/build.log" 2>&1; then
  # pipefail would end the script here, silently, when nothing matches.
  grep -iE "error" "$LOGS/build.log" | head -20 || true
  echo "build failed: $LOGS/build.log on the Mac"
  exit 1
fi
echo "built"
app=build/ios/iphoneos/Runner.app
profile=$(ls "$HERE"/profiles/*.mobileprovision | head -1)
cp "$profile" "$app/embedded.mobileprovision"
security cms -D -i "$profile" > build/profile.plist
plutil -extract Entitlements xml1 -o build/entitlements.plist build/profile.plist
rm build/profile.plist
# Xcode signed these builds without the profile's wildcard keychain-access-groups; keeping it out keeps the app's
# keychain group (and the login stored in it) as before.
plutil -remove keychain-access-groups build/entitlements.plist
sign() { mac-sign "$@" >> "$LOGS/sign.log" 2>&1; }
: > "$LOGS/sign.log"
for item in "$app"/Frameworks/*; do
  sign "$item" || { tail -5 "$LOGS/sign.log"; exit 1; }
done
sign --entitlements build/entitlements.plist "$app" || { tail -5 "$LOGS/sign.log"; exit 1; }
codesign --verify --strict "$app" >> "$LOGS/sign.log" 2>&1 || { tail -5 "$LOGS/sign.log"; exit 1; }
echo "signed"
xcrun devicectl device install app --device "$PHONE_UDID" "$app" \
  > "$LOGS/install.log" 2>&1 || { tail -5 "$LOGS/install.log"; exit 1; }
installed=$(xcrun devicectl device info apps --device "$PHONE_UDID" --bundle-id com.kaichuan.bilifast 2>/dev/null \
  | grep -oE "[0-9]+\.[0-9]+\.[0-9]+ +[0-9]+" | head -1)
echo "installed on the iPhone: $installed (this build: $build)"
"""

SIM = r"""
name="{name}"; type="{type}"
# simctl boots the device without Simulator.app, so nothing shows on the Mac's screen or in its Dock; a window or Dock
# icon that appears anyway is closed again, unless the app was already open before this run.
gui_before=$(pgrep -x Simulator || true)
udid=$(xcrun simctl list devices available | sed -nE "s/^ *$name \(([0-9A-F-]+)\).*/\1/p" | head -1)
if [ -z "$udid" ]; then
  runtime=$(xcrun simctl list runtimes | sed -nE 's/^iOS .* - (com\.apple\.CoreSimulator\.SimRuntime\.iOS-[0-9-]+)$/\1/p' | tail -1)
  udid=$(xcrun simctl create "$name" "$type" "$runtime")
fi
xcrun simctl bootstatus "$udid" -b > /dev/null
xcrun simctl status_bar "$udid" override --time 9:41 --batteryLevel 100 --batteryState charged \
  --cellularBars 4 --wifiBars 3 > /dev/null 2>&1 || true
if ! nice -n 10 flutter build ios --simulator --debug --dart-define=FAKE_ACCOUNT=true --dart-define=MUTE=true \
    --dart-define=DEV_INSTALL=true --dart-define=DARK={dark} --dart-define=GLASS_BAR={glass} > "$LOGS/build.log" 2>&1; then
  grep -iE "error" "$LOGS/build.log" | head -20 || true
  echo "build failed: $LOGS/build.log on the Mac"
  exit 1
fi
echo "built"
xcrun simctl terminate "$udid" {bundle} > /dev/null 2>&1 || true
xcrun simctl install "$udid" build/ios/iphonesimulator/Runner.app
xcrun simctl launch "$udid" {bundle} > /dev/null
sleep {wait}
mkdir -p "$HERE/shots"
xcrun simctl io "$udid" screenshot "$HERE/shots/{shot}.png" > /dev/null 2>&1
# Muted already (MUTE), but nothing is left running that could make a sound.
xcrun simctl terminate "$udid" {bundle} > /dev/null 2>&1 || true
if [ -z "$gui_before" ] && pgrep -x Simulator > /dev/null; then
  killall Simulator > /dev/null 2>&1 || true
  echo "warning: Simulator.app opened on the Mac's screen during the run; closed it"
fi
echo "ran on $name"
"""

DRIVE = r"""
shopt -s nullglob
WORK=$HERE/drive
mkdir -p "$WORK"
rm -rf "$WORK/DriveTests"
cp -R tools/phone_drive/project.yml tools/phone_drive/DriveTests "$WORK/"
cd "$WORK"
~/.mac-dev/tools/xcodegen-2.46.0/bin/xcodegen generate --quiet > /dev/null
rm -rf dd/Build/Products
nice -n 10 xcodebuild build-for-testing -project PhoneDrive.xcodeproj -scheme PhoneDrive -destination generic/platform=iOS \
  -derivedDataPath dd CODE_SIGNING_ALLOWED=NO DEVELOPMENT_TEAM= > build.log 2>&1 \
  || { grep -E " error:" build.log | head; echo "build failed: $WORK/build.log on the Mac"; exit 1; }
runner=dd/Build/Products/Debug-iphoneos/PhoneDrive-Runner.app
profile=$(ls "$HERE"/drive-profiles/*.mobileprovision | head -1)
rm -rf "$runner"/PlugIns/*.dSYM
# Xcode names the runner <test bundle>.xctrunner; the profile is for the plain id.
plutil -replace CFBundleIdentifier -string com.kaichuan.phonedrive "$runner/Info.plist"
cp "$profile" "$runner/embedded.mobileprovision"
security cms -D -i "$profile" > profile.plist
plutil -extract Entitlements xml1 -o entitlements.plist profile.plist
rm profile.plist
sign() { mac-sign "$@" >> sign.log 2>&1; }
: > sign.log
for item in "$runner"/PlugIns/*.xctest/Frameworks/* "$runner"/PlugIns/*.xctest "$runner"/Frameworks/*; do
  sign "$item" || { tail -5 sign.log; exit 1; }
done
sign --entitlements entitlements.plist "$runner" || { tail -5 sign.log; exit 1; }
codesign --verify --strict --deep "$runner" >> sign.log 2>&1 || { tail -5 sign.log; exit 1; }
echo "signed"
xctestrun=$(ls dd/Build/Products/*.xctestrun | head -1)
sed -i "" "s/com.kaichuan.phonedrive.tests.xctrunner/com.kaichuan.phonedrive/" "$xctestrun"
rm -rf runs out
{env}
if timeout 2400 xcodebuild test-without-building -xctestrun "$xctestrun" -destination "id=$PHONE_UDID" \
    -only-testing:"PhoneDrive/{test}" -resultBundlePath runs/last.xcresult > test.log 2>&1; then
  result="passed"
else
  result="failed"
fi
grep -E "drive:" test.log || true
grep -E " error:|Restarting after" test.log | head -5 || true
# The result bundle can hold screenshots of the phone; nothing of it is kept.
rm -rf runs
echo "test $result"
"""

STOP = r"""
xcrun simctl shutdown all
echo "simulators shut down"
"""


def push_head() -> None:
    dirty = subprocess.run(["git", "status", "--porcelain", "--untracked-files=no"], cwd=ROOT,
                           capture_output=True, text=True, check=True).stdout.strip()
    if dirty:
        print("note: uncommitted changes are not in this build", file=sys.stderr)
    subprocess.run(["git", "push", "-q", "--force", "mac", "HEAD:refs/heads/build"], cwd=ROOT, check=True)


def on_mac(script: str, kind: str = "build") -> None:
    # Bytes, not text: on Windows a text pipe sends \r\n, and bash then reads `set -e\r`.
    result = subprocess.run(["ssh", "-o", "BatchMode=yes", "mac", "~/.mac-dev/bin/mac-run", kind],
                            input=script.encode())
    if result.returncode:
        sys.exit(result.returncode)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    phone = commands.add_parser("phone")
    phone.add_argument("--build", type=int, metavar="N", help="a release's build number, in place of the clock's")
    sim = commands.add_parser("sim")
    sim.add_argument("--pad", action="store_true", help="the iPad simulator instead of the iPhone's")
    sim.add_argument("--wait", type=int, default=8, help="seconds between launch and the screenshot")
    sim.add_argument("--name", default="launch", help="the screenshot's file name, without .png")
    sim.add_argument("--dark", action="store_true", help="深色模式 for the run, as the PC's --dark")
    sim.add_argument("--glass", action="store_true", help="液态玻璃底栏 for the run, as the PC's --glass")
    commands.add_parser("stop")
    drive = commands.add_parser("drive")
    drive.add_argument("test", help="Class/testMethod in tools/phone_drive, e.g. Measure/testDrags")
    drive.add_argument("--env", action="append", default=[], metavar="K=V", help="reaches the test as DRIVE_K")
    args = parser.parse_args()

    if args.command == "stop":
        on_mac(STOP, "sim")
        return
    if args.command == "sim":
        # Asked before HEAD is pushed, so a Mac that runs no simulator turns it down at once.
        on_mac("true", "sim")
    push_head()
    if args.command == "phone":
        build = str(args.build) if args.build else "$(date +%y%m%d%H%M)"
        on_mac(PREPARE + PHONE.replace("{build}", build))
        return
    if args.command == "drive":
        exports = []
        for pair in args.env:
            key, _, value = pair.partition("=")
            if not key.isidentifier() or not all(c.isalnum() or c in ",._:-/" for c in value):
                parser.error(f"--env {pair!r}: K=V with a plain name and value")
            # xcodebuild hands TEST_RUNNER_-prefixed variables to the test, without the prefix.
            exports.append(f"export TEST_RUNNER_DRIVE_{key}={value}")
        if not all(c.isalnum() or c in "/_" for c in args.test):
            parser.error("test: Class/testMethod")
        on_mac(PREPARE + DRIVE.replace("{env}", "\n".join(exports)).replace("{test}", args.test))
        return
    name, device_type = SIMULATORS["pad" if args.pad else "phone"]
    on_mac(PREPARE + SIM.format(
        name=name, type=device_type, bundle=BUNDLE_ID, wait=args.wait, shot=args.name, dark=str(args.dark).lower(),
        glass=str(args.glass).lower()
    ), "sim")
    SHOTS.mkdir(parents=True, exist_ok=True)
    target = SHOTS / f"{args.name}.png"
    subprocess.run(["scp", "-q", "-o", "BatchMode=yes", f"mac:.mac-dev/bilifast/shots/{args.name}.png", str(target)],
                   check=True)
    print(target)


if __name__ == "__main__":
    main()
