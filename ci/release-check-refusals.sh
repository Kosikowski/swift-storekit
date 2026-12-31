#!/bin/sh
#
# What it does: proves `swift package release-check` REFUSES what it cannot check, where
#   it once went on and printed "clean":
#     · an argument it does not know (`--app=/path`, a typo), a flag given twice, a flag
#       with nothing after it, one app without the other, an app that is not there;
#     · a Mach-O file in an app that `nm` cannot read.
#   The plugin is a SwiftPM command plugin, which no test target can import, so it is
#   driven from outside. Every case fails before anything is built, or on a two-file
#   fake app, so the whole run takes seconds.
#
# How to run it: `./ci/release-check-refusals.sh`, or `make release-check-refusals`
#   (part of `make check`).
#
# What it needs: the Swift toolchain (`swift`, and `nm` and `strings` beside it). No
#   Xcode project, no simulator, no network.
#
# Where its results go: stdout, one line per case; exit 1 at the first case that did not
#   fail, or failed for another reason. Its two fake apps are made in a temporary
#   directory and removed.

set -eu
cd "$(dirname "$0")/.."
SWIFT=${SWIFT:-swift}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

refuses() { # what the message must say, then the arguments
    expected=$1
    shift
    if output=$("$SWIFT" package release-check "$@" 2>&1); then
        echo "release-check-refusals: release-check $* PASSED. It must not:"
        echo "$output"
        exit 1
    fi
    if ! printf '%s\n' "$output" | grep -q -F -- "$expected"; then
        echo "release-check-refusals: release-check $* failed, but not for the reason it should (\"$expected\"):"
        echo "$output"
        exit 1
    fi
    echo "refused: release-check $*"
}

mkdir -p "$work/Release.app" "$work/Debug.app"
echo "not code" > "$work/Release.app/Info.plist"
echo "not code" > "$work/Debug.app/Info.plist"

refuses 'is not an argument this takes' "--app=$work/Release.app" "--debug-app=$work/Debug.app"
refuses 'is not an argument this takes' --verbose
refuses 'is not an argument this takes' "$work/Release.app"
refuses 'is not an argument this takes' --app "$work/Release.app" --debug-app "$work/Debug.app" extra
refuses 'is not an argument this takes' --App "$work/Release.app" --debug-app "$work/Debug.app"
refuses 'needs the path to a built .app' --app
refuses 'needs the path to a built .app' --app --debug-app "$work/Debug.app"
refuses 'needs the path to a built .app' --app "$work/Release.app" --debug-app
refuses 'needs the path to a built .app' --app ''
refuses 'is given twice' --app "$work/Release.app" --app "$work/Release.app" --debug-app "$work/Debug.app"
refuses 'both --app and --debug-app are needed' --app "$work/Release.app"
refuses 'both --app and --debug-app are needed' --debug-app "$work/Debug.app"
refuses 'there is nothing at' --app "$work/Missing.app" --debug-app "$work/Debug.app"
refuses 'there is nothing at' --app "$work/Release.app" --debug-app "$work/Missing.app"

# A file with a Mach-O header and nothing behind it: `nm` cannot read it, and what cannot
# be read proves nothing. In the release app, and then only in the debug one.
printf '\317\372\355\376 not an object file at all' > "$work/Release.app/Broken"
refuses 'nm could not read' --app "$work/Release.app" --debug-app "$work/Debug.app"
rm "$work/Release.app/Broken"
printf '\317\372\355\376 not an object file at all' > "$work/Debug.app/Broken"
refuses 'nm could not read' --app "$work/Release.app" --debug-app "$work/Debug.app"

echo "release-check-refusals: clean"
