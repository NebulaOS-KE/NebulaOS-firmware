#!/usr/bin/env bash
#
# 1.0.6: tools/verify-architecture.sh (canonical:
# tools/workspace-control/scripts/verify-architecture.sh) on worktrees.
#   - the screen checkout may be a git worktree (.git is a file, not a dir)
#   - --firmware/--screen/... DIR check another tree than the root checkouts
# Drives the real checker against a synthetic workspace root; only the
# screen pin line and the option handling are looked at.
#
# Usage: bash tests/verify-architecture-trees-tests.sh

set -uo pipefail
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
CHECKER=$REPO_ROOT/tools/workspace-control/scripts/verify-architecture.sh
command -v git >/dev/null || { echo "SKIP: no git"; exit 0; }

PASS=0
FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
WORK=$(mktemp -d "${TMPDIR:-/tmp}/verify-arch-trees.XXXXXX") || exit 1
[ -n "$WORK" ] && [ -d "$WORK" ] || exit 1
trap 'rm -rf "$WORK"' EXIT INT TERM
export GIT_CONFIG_NOSYSTEM=1 HOME="$WORK"
G() { git -c user.name=t -c user.email=t@example.invalid -c init.defaultBranch=main "$@"; }

# a screen repo with two commits; the pin is the first
G init -q "$WORK/screen-repo"
G -C "$WORK/screen-repo" commit -q --allow-empty -m one
PIN=$(git -C "$WORK/screen-repo" rev-parse HEAD)
G -C "$WORK/screen-repo" commit -q --allow-empty -m two

root=$WORK/root
mkdir -p "$root/tools" "$root/NebulaOS-firmware/manifests"
cp "$CHECKER" "$root/tools/verify-architecture.sh"
chmod 755 "$root/tools/verify-architecture.sh"
printf 'NEBULASCREEN_PIN=%s\n' "$PIN" > "$root/NebulaOS-firmware/manifests/dependencies.conf"
# the root screen checkout is a worktree: .git is a file
G -C "$WORK/screen-repo" worktree add -q "$root/NebulaOS-nebulascreen" HEAD 2>/dev/null
[ -f "$root/NebulaOS-nebulascreen/.git" ] || { echo "FATAL: no worktree fixture"; exit 1; }

screen_line() { "$root/tools/verify-architecture.sh" --quick "$@" 2>/dev/null \
	| awk '$1=="INV" && $2=="shipping-pin-resolves:screen" { print; exit }'; }

case "$(screen_line)" in
	*PASS*"1 commit(s) behind"*) pass "screen checkout as a worktree (.git file) is checked" ;;
	*) fail "worktree screen checkout: $(screen_line)" ;;
esac

# --screen: another tree, here one whose HEAD does not contain the pin
G init -q "$WORK/other-screen"
G -C "$WORK/other-screen" commit -q --allow-empty -m other
case "$(screen_line --screen "$WORK/other-screen")" in
	*FAIL*"not in repo"*) pass "--screen DIR is the tree that gets checked" ;;
	*) fail "--screen: $(screen_line --screen "$WORK/other-screen")" ;;
esac

# --firmware: the manifest comes from that tree
mkdir -p "$WORK/fw2/manifests"
printf 'NEBULASCREEN_PIN=%s\n' "$(git -C "$WORK/screen-repo" rev-parse HEAD)" > "$WORK/fw2/manifests/dependencies.conf"
case "$(screen_line --firmware "$WORK/fw2")" in
	*PASS*"0 commit(s) behind"*) pass "--firmware DIR: its manifest's pin is used" ;;
	*) fail "--firmware: $(screen_line --firmware "$WORK/fw2")" ;;
esac
out=$("$root/tools/verify-architecture.sh" --quick --firmware "$WORK/fw2" 2>/dev/null)
printf '%s\n' "$out" | grep -qx "FIRMWARE_TREE=$(cd "$WORK/fw2" && pwd -P)" \
	&& pass "the other firmware tree is named in the output" || fail "no FIRMWARE_TREE line"

"$root/tools/verify-architecture.sh" --bogus >/dev/null 2>&1; rc=$?
[ "$rc" = 2 ] && pass "an unknown option: exit 2" || fail "unknown option gave rc=$rc"
"$root/tools/verify-architecture.sh" --screen "$WORK/nonexistent" >/dev/null 2>&1; rc=$?
[ "$rc" = 2 ] && pass "a missing directory: exit 2" || fail "missing directory gave rc=$rc"

echo "verify-architecture-trees-tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
