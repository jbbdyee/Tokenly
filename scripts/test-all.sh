#!/bin/bash
# Run every check that a change must pass, in every build configuration the code is compiled in.
#
#   scripts/test-all.sh            all checks
#   scripts/test-all.sh --quick    skip the Release and popover-fixture builds
#
# Checks, in order (the script stops at the first failure):
#   1. git diff --check (whitespace in the working tree), and nothing unexpected in the app and test folders
#      (both are Xcode synchronized folders: every file in them is compiled into or copied into the build)
#   2. Claude usage helper Node tests (src/ClaudeUsageHelper)
#   3. XCTest (the flags in the Xcode project), counted from the result bundle (.xcresult), not the log, and no new
#      Tokenly preference file in ~/Library/Preferences afterwards (tests must keep their settings in a temp folder)
#   4. Release build
#   5. Popover fixture build (TOKENLY_POPOVER_FIXTURE), compile only
#
# Build products and logs go to a temporary folder outside the repository (override with TOKENLY_TEST_DIR).
# Nothing is installed, signed, committed or uploaded, and no real account is queried.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PROJECT="$ROOT/src/Tokenly.xcodeproj"
OUT="${TOKENLY_TEST_DIR:-$(mktemp -d /private/tmp/tokenly-test-all.XXXXXX)}"
mkdir -p "$OUT"
quick=0
case "${1:-}" in
    "") ;;
    --quick) quick=1 ;;
    *) echo "usage: scripts/test-all.sh [--quick]" >&2; exit 64 ;;
esac

PRODUCT_FLAGS='$(inherited)'
FIXTURE_FLAGS="$PRODUCT_FLAGS TOKENLY_POPOVER_FIXTURE"

step() { printf '\n== %s\n' "$1"; }
fail() { echo "FAILED: $1 (log: $2)" >&2; exit 1; }

xctest() { # name flags
    local log="$OUT/test-$1.log" bundle="$OUT/test-$1.xcresult" summary="$OUT/test-$1-summary.json"
    rm -rf "$bundle" # xcodebuild refuses to overwrite an existing result bundle (TOKENLY_TEST_DIR may be reused)
    if ! xcodebuild test -project "$PROJECT" -scheme Tokenly -destination 'platform=macOS' \
        -derivedDataPath "$OUT/dd-$1" -resultBundlePath "$bundle" \
        "SWIFT_ACTIVE_COMPILATION_CONDITIONS=$2" > "$log" 2>&1; then
        grep -E '^Test case .* failed on|error:' "$log" | head -20 >&2 || true
        fail "XCTest ($1)" "$log"
    fi
    # Count from the result bundle, not the log: parallel test processes share the log, and another message can
    # land in the middle of a "Test case ... passed" line and split it (seen 2026-12-09: 503 ran, 502 lines matched).
    xcrun xcresulttool get test-results summary --path "$bundle" > "$summary" 2>> "$log" \
        || fail "XCTest ($1): could not read the result bundle" "$log"
    local result passed failed skipped lines
    result=$(plutil -extract result raw -o - "$summary")
    passed=$(plutil -extract passedTests raw -o - "$summary")
    failed=$(plutil -extract failedTests raw -o - "$summary")
    skipped=$(plutil -extract skippedTests raw -o - "$summary")
    [ "$result" = Passed ] && [ "$passed" -gt 0 ] && [ "$failed" -eq 0 ] \
        || fail "XCTest ($1): $result, $passed passed, $failed failed" "$log"
    lines=$(grep -c '^Test case .* passed on' "$log" || true)
    echo "ok  $passed passed, $skipped skipped (log lines matched: $lines)"
}

# Xcode registers every app it builds with LaunchServices; deleting a copy registered under the product ID can drop
# the installed /Applications/Tokenly.app from macOS's app list (see release.sh). Build-only steps use their own ID.
build() { # name configuration flags
    local log="$OUT/build-$1.log"
    xcodebuild build -project "$PROJECT" -scheme Tokenly -configuration "$2" -destination 'generic/platform=macOS' \
        -derivedDataPath "$OUT/dd-$1" "SWIFT_ACTIVE_COMPILATION_CONDITIONS=$3" \
        "PRODUCT_BUNDLE_IDENTIFIER=io.github.jbbdyee.tokenly.testall.$1" > "$log" 2>&1 \
        || { grep -E 'error:' "$log" | head -20 >&2 || true; fail "$1 build" "$log"; }
    echo "ok"
}

# src/Tokenly and src/TokenlyTests are Xcode synchronized folders, so any file left there (a note, a draft, a scratch
# script) silently ships in the app or the test bundle. Only these may be there; .DS_Store is ignored.
unexpected_files() {
    (cd "$ROOT/src" && find Tokenly TokenlyTests -type f ! -name .DS_Store \
        ! -path 'Tokenly/*.swift' \
        ! -path 'Tokenly/Info.plist' \
        ! -path 'Tokenly/AGYStatusLineBridge.py' \
        ! -path 'Tokenly/ClaudeStatusLineBridge.py' \
        ! -path 'Tokenly/Assets.xcassets/*' \
        ! -path 'TokenlyTests/*.swift' | sort)
}

# Names only, never contents. A test that leaves a new preference file there fails the run (TODO 16: 8 per run had
# piled up to 235). Writes to the installed app's own existing file are kept out by TokenlyMain's idle test host.
pref_files() { (cd "$HOME/Library/Preferences" && ls -1 | grep -i 'tokenly' | sort) || true; }

# Catches the cause before the run: a test that names its settings domain itself (`suiteName: "…"`, or
# `let name = "tokenly.…"` as in TODO 16) instead of taking one from TestDefaults.suite (TODO 20).
literal_suites() {
    (cd "$ROOT/src" && grep -nE 'suiteName:[[:space:]]*"|=[[:space:]]*"(tokenly\.|io\.github\.jbbdyee\.tokenly)' \
        TokenlyTests/*.swift) || true
}

# Build folders are kept (not deleted automatically) and cleared with /private/tmp on restart.
report_output() { echo "output: $OUT ($(du -sh "$OUT" | cut -f1)); delete it when no longer needed"; }

echo "Tokenly test-all → $OUT"

step "1/5 git diff --check, app and test folder contents"
git -C "$ROOT" diff --check || fail "git diff --check" "(output above)"
unexpected="$(unexpected_files)"
if [ -n "$unexpected" ]; then
    echo "$unexpected" | sed 's/^/  src\//' >&2
    fail "files above would be built into the app or tests; move them out of src/Tokenly and src/TokenlyTests" "(list above)"
fi
literal="$(literal_suites)"
if [ -n "$literal" ]; then
    echo "$literal" | sed 's/^/  src\//' >&2
    fail "tests above name a settings domain themselves; use TestDefaults.suite(\"…\") instead" "(list above)"
fi
echo "ok  no test names its own settings domain"

step "2/5 helper Node tests"
(cd "$ROOT/src/ClaudeUsageHelper" && node --test > "$OUT/node.log" 2>&1) || fail "Node tests" "$OUT/node.log"
grep -E '^ℹ (pass|fail) ' "$OUT/node.log" | tr '\n' ' '; echo

step "3/5 XCTest"
prefs_before="$(pref_files)"
xctest product "$PRODUCT_FLAGS"
new_prefs="$(comm -13 <(echo "$prefs_before") <(pref_files))"
if [ -n "$new_prefs" ]; then
    echo "$new_prefs" | sed 's/^/  ~\/Library\/Preferences\//' >&2
    fail "XCTest left the preference files above; use TestDefaults.suite for test settings" "(list above)"
fi
echo "ok  no new preference files"

if [ "$quick" -eq 1 ]; then
    printf '\n== 4-5/5 skipped (--quick)\n\nall checks passed (quick)\n'
    report_output
    exit 0
fi

step "4/5 Release build"
build release Release "$PRODUCT_FLAGS"

step "5/5 popover fixture build (TOKENLY_POPOVER_FIXTURE)"
build fixture Release "$FIXTURE_FLAGS"

printf '\nall checks passed\n'
report_output
