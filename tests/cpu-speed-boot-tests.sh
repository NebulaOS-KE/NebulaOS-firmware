#!/bin/sh
# 1.0.6 CPU speed (Settings > System): S03nebulaos-cpu-speed applies the
# stored choice early in boot. 1200 -> written to /proc/nebulaos_cpu_mhz;
# anything else (absent, 912, garbage) -> nothing written, the kernel's
# 912 MHz stays. Restart-loop guard: cpu-mhz.trying exists from just before
# the switch until HOLD seconds later or a clean stop; found at the next
# start -> no switch, the choice back to 912, a notice. A refused switch
# drops the marker at once only if the CPU still reads 912. Every case leaves one
# state file and one log line and exits 0; an unknown argument is a usage
# error.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
S03="$ROOT/scripts/build/overlay/etc/init.d/S03nebulaos-cpu-speed"
PASS=0 FAIL=0
pass() { PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
check() { if eval "$2"; then pass; else fail "$1"; fi; }

W=$(mktemp -d "${TMPDIR:-/tmp}/cpu-speed.XXXXXX") || exit 1
[ -n "$W" ] && [ -d "$W" ] || exit 1
trap 'rm -rf "$W"' EXIT

env_s03() {   # the test paths for S03, then the command
	CS_SYSTEM_DIR="$W/case/system" CS_PROC="$W/case/proc" CS_KMSG="$W/case/kmsg" \
		CS_STATE="$W/case/run/cpu-speed" CS_HOLD="${HOLD:-30}" \
		CS_LAST_RESET="$W/case/last-reset" "$@"
}
run() {   # run <setting|-> <proc: file|missing|dir|roN> [trying] -> sets $out, $rc
	rm -rf "$W/case"; mkdir -p "$W/case/system"
	[ "$1" != - ] && printf '%s\n' "$1" > "$W/case/system/cpu-mhz"
	case "$2" in
		file) echo 912 > "$W/case/proc" ;;
		dir) mkdir "$W/case/proc" ;;   # the write fails, the read too
		ro*) echo "${2#ro}" > "$W/case/proc"; chmod 444 "$W/case/proc" ;;   # the write fails, reads N
		missing) ;;
	esac
	[ "${3:-}" = trying ] && echo "${MARK:-1200}" > "$W/case/system/cpu-mhz.trying"
	[ -n "${REASON:-}" ] && echo "REASON=$REASON" > "$W/case/last-reset"
	out=$(env_s03 sh "$S03" start 2>&1)
	rc=$?
}
state() { cat "$W/case/run/cpu-speed" 2>/dev/null; }
trying() { [ -e "$W/case/system/cpu-mhz.trying" ]; }
notice() { cat "$W/case/system/notices/cpu-speed.txt" 2>/dev/null; }

check "S03 is executable" '[ -x "$S03" ]'
check "S03 passes sh -n" 'sh -n "$S03"'

run - file
check "no setting: exit 0" '[ $rc -eq 0 ]'
check "no setting: proc untouched" '[ "$(cat "$W/case/proc")" = 912 ]'
check "no setting: state default" '[ "$(state)" = "$(printf "SETTING=912\nRUNNING_MHZ=912\nRESULT=default")" ]'
check "no setting: kmsg line" 'grep -qx "nebulaos-cpu-speed: setting 912 MHz, running at 912 MHz (default)" "$W/case/kmsg"'

run 912 file
check "912: proc untouched, default" '[ "$(cat "$W/case/proc")" = 912 ] && state | grep -qx RESULT=default'

run 1200 file
check "1200: written to proc" '[ "$(cat "$W/case/proc")" = 1200 ]'
check "1200: applied" 'state | grep -qx RESULT=applied && state | grep -qx SETTING=1200 && state | grep -qx RUNNING_MHZ=1200'
check "1200: exit 0" '[ $rc -eq 0 ]'
check "1200: stdout line" 'printf "%s\n" "$out" | grep -qx "nebulaos-cpu-speed: setting 1200 MHz, running at 1200 MHz (applied)"'
check "1200: the guard marker is held after the switch" 'trying'
check "1200: no notice" '[ -z "$(notice)" ]'
env_s03 sh "$S03" stop >/dev/null 2>&1
check "clean stop: the marker goes" '! trying'

HOLD=1 run 1200 file
i=0; while trying && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
check "the marker goes by itself after HOLD seconds" '! trying'
check "after HOLD: still applied, choice kept" '[ "$(cat "$W/case/system/cpu-mhz")" = 1200 ] && state | grep -qx RESULT=applied'

# The last start at 1200 MHz did not live HOLD seconds (marker still there).
REASON=FREEZE run 1200 file trying
check "loop guard: no switch" '[ "$(cat "$W/case/proc")" = 912 ]'
check "loop guard: fallback, setting 912" 'state | grep -qx RESULT=fallback && state | grep -qx SETTING=912 && state | grep -qx RUNNING_MHZ=912'
check "loop guard: the choice is back to 912" '[ "$(cat "$W/case/system/cpu-mhz")" = 912 ] && [ ! -e "$W/case/system/cpu-mhz.tmp" ]'
check "loop guard: marker removed" '! trying'
check "loop guard: one notice for the screen" 'notice | grep -q "runs at 912 MHz again" && [ "$(notice | wc -l)" -eq 1 ]'
check "loop guard: exit 0, kmsg line" '[ $rc -eq 0 ] && grep -qx "nebulaos-cpu-speed: setting 912 MHz, running at 912 MHz (fallback)" "$W/case/kmsg"'
# ...and the start after that is an ordinary 912 MHz start (no loop, no second notice)
rm -f "$W/case/system/notices/cpu-speed.txt"
out=$(env_s03 sh "$S03" start 2>&1)
check "after the fallback: default, no new notice" 'state | grep -qx RESULT=default && [ -z "$(notice)" ] && [ "$(cat "$W/case/proc")" = 912 ]'

run 912 file trying
check "912 with a stale marker: marker removed, default, no notice" '! trying && state | grep -qx RESULT=default && [ -z "$(notice)" ]'

run 1200 missing
check "1200 without the kernel interface: unsupported, exit 0" '[ $rc -eq 0 ] && state | grep -qx RESULT=unsupported && state | grep -qx RUNNING_MHZ=unknown'
check "1200 without the kernel interface: nothing created" '[ ! -e "$W/case/proc" ] && ! trying'

# Refused before the clock was touched (the CPU still reads 912): no guard.
if [ "$(id -u)" -eq 0 ]; then
	echo "SKIP: clean refusal (root can write a read-only file)"
else
	run 1200 ro912
	check "1200 refused, still 912: refused, exit 0" '[ $rc -eq 0 ] && state | grep -qx RESULT=refused && state | grep -qx RUNNING_MHZ=912'
	check "1200 refused, still 912: marker removed at once" '! trying'
	run 1200 ro1200
	check "1200 refused, reads 1200: the guard is held" 'state | grep -qx RESULT=refused && state | grep -qx RUNNING_MHZ=1200 && trying'
fi

# Refused part-way (EIO, the CPU does not read 912): the guard is held as
# after a switch, goes after HOLD seconds, and catches a restart before that.
HOLD=1 run 1200 dir
check "1200 failed part-way: refused, exit 0" '[ $rc -eq 0 ] && state | grep -qx RESULT=refused && state | grep -qx RUNNING_MHZ=unknown'
check "1200 failed part-way: the guard is held" 'trying'
i=0; while trying && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
check "1200 failed part-way: the marker goes after HOLD seconds" '! trying'
run 1200 dir
rmdir "$W/case/proc"; echo 912 > "$W/case/proc"   # restarted within HOLD: the kernel's 912 again
echo REASON=FREEZE > "$W/case/last-reset"
out=$(env_s03 sh "$S03" start 2>&1)
check "a restart after a part-way failure: fallback, choice 912, notice" 'state | grep -qx RESULT=fallback && [ "$(cat "$W/case/system/cpu-mhz")" = 912 ] && notice | grep -q "runs at 912 MHz again" && ! trying'

# Why the last start ended decides what a marker means (1.0.6: no fallback
# for a plain power cut).
REASON=CRASH run 1200 file trying
check "marker + CRASH: fallback" 'state | grep -qx RESULT=fallback && [ "$(cat "$W/case/proc")" = 912 ]'
for why in RESTART POWER_OFF; do
	REASON=$why run 1200 file trying
	check "marker + $why: no fallback, 1200 again, plain marker" 'state | grep -qx RESULT=applied && [ "$(cat "$W/case/proc")" = 1200 ] && [ "$(cat "$W/case/system/cpu-mhz.trying")" = 1200 ] && [ -z "$(notice)" ]'
	check "marker + $why: log says orderly" 'grep -q "(applied, after an orderly $why)" "$W/case/kmsg"'
done
for why in POWER_ON POWER_CYCLED UNKNOWN ""; do
	REASON=$why run 1200 file trying
	check "marker + power loss '$why': one more try at 1200" 'state | grep -qx RESULT=applied && [ "$(cat "$W/case/proc")" = 1200 ] && [ -z "$(notice)" ] && [ "$(cat "$W/case/system/cpu-mhz")" = 1200 ]'
	check "marker + power loss '$why': the marker counts the try" 'grep -qx "1200 power-loss" "$W/case/system/cpu-mhz.trying"'
	check "marker + power loss '$why': log says so" 'grep -q "one more try" "$W/case/kmsg"'
done
# a second short start after a power loss -> fallback, whatever the reason now
MARK="1200 power-loss" REASON=POWER_ON run 1200 file trying
check "second short start after a power loss: fallback" 'state | grep -qx RESULT=fallback && [ "$(cat "$W/case/system/cpu-mhz")" = 912 ] && notice | grep -q "912 MHz again" && ! trying'
# a power-loss try that lives HOLD seconds clears the count
HOLD=1 REASON=POWER_CYCLED run 1200 file trying
i=0; while trying && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
check "a power-loss try that lives HOLD seconds: marker gone, still 1200" '! trying && [ "$(cat "$W/case/system/cpu-mhz")" = 1200 ]'
# no marker: the reason does not matter
REASON=FREEZE run 1200 file
check "no marker + FREEZE: plain switch" 'state | grep -qx RESULT=applied && [ -z "$(notice)" ]'
env_s03 sh "$S03" stop >/dev/null 2>&1

# /usr/data not writable: no marker, so no switch
rm -rf "$W/case"; mkdir -p "$W/case/system"; echo 1200 > "$W/case/system/cpu-mhz"; echo 912 > "$W/case/proc"
out=$(CS_SYSTEM_DIR="$W/case/system" CS_TRYING="$W/case/no-such-dir/cpu-mhz.trying" CS_PROC="$W/case/proc" \
	CS_KMSG="$W/case/kmsg" CS_STATE="$W/case/run/cpu-speed" sh "$S03" start 2>&1)
check "no marker possible: skipped, no switch" 'state | grep -qx RESULT=skipped && [ "$(cat "$W/case/proc")" = 912 ]'

for junk in 1000 "1200x" "" "  " abc 12000; do
	run "$junk" file
	check "setting '$junk': 912 default" '[ "$(cat "$W/case/proc")" = 912 ] && state | grep -qx SETTING=912 && state | grep -qx RESULT=default'
done

run 1200 file
env_s03 sh "$S03" stop >/dev/null 2>&1
rm -f "$W/case/kmsg"; mkdir "$W/case/kmsg"   # kmsg not writable: still fine
out=$(env_s03 sh "$S03" start 2>/dev/null); rc=$?
check "kmsg not writable: exit 0, line on stdout" '[ $rc -eq 0 ] && printf "%s\n" "$out" | grep -q "^nebulaos-cpu-speed: setting 1200"'

env_s03 sh "$S03" stop >/dev/null 2>&1
check "stop: exit 0" '[ $? -eq 0 ]'
env_s03 sh "$S03" stop >/dev/null 2>&1
check "stop without a marker: exit 0" '[ $? -eq 0 ]'
sh "$S03" bogus >/dev/null 2>&1
check "unknown argument: usage error" '[ $? -eq 2 ]'

# Boot order: after the black box, before everything that loads the CPU.
INIT="$ROOT/scripts/build/overlay/etc/init.d"
first_after=$(ls "$INIT" | grep '^S' | sort | grep -A1 -x 'S03nebulaos-cpu-speed' | tail -1)
check "S03 runs after S03nebulaos-blackbox" '[ "$(ls "$INIT" | grep "^S" | sort | grep -B1 -x S03nebulaos-cpu-speed | head -1)" = S03nebulaos-blackbox ]'
check "S03 runs before S55klipper" '[ "$first_after" != S55klipper ] && [ "$(printf "%s\n%s\n" S03nebulaos-cpu-speed S55klipper | sort | head -1)" = S03nebulaos-cpu-speed ]'

echo "cpu-speed-boot-tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
