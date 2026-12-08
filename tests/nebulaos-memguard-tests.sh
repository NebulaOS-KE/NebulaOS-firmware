#!/bin/sh
#
# Offline tests for /usr/libexec/nebulaos-memguard (MEM-T12..T14).
# The daemon is sourced through NEBULAOS_MEMGUARD_NO_AUTORUN with every path
# (MG_PROC, MG_SYS, MG_RUN, MG_PIDDIR, MG_LOCKS, MG_LOG) pointed at fixtures,
# and the Moonraker query (mg_http) and service actions stubbed.
#
# Usage: sh tests/nebulaos-memguard-tests.sh

set -u
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
MG="$REPO_ROOT/scripts/build/overlay/usr/libexec/nebulaos-memguard"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/memguard-tests.XXXXXX")
[ -n "${WORK:-}" ] && [ -e "$WORK" ] || { echo "FATAL: mktemp failed" >&2; exit 1; }
trap 'rm -rf "$WORK"' EXIT INT TERM

PASS=0
FAIL=0
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
expect() { [ "$2" = "$3" ] && pass "$1" || fail "$1 (got '$2', want '$3')"; }

sh -n "$MG" && pass "memguard parses" || fail "memguard does not parse"

export MG_PROC="$WORK/proc" MG_SYS="$WORK/sys" MG_RUN="$WORK/run" MG_PIDDIR="$WORK/varrun" \
	MG_LOCKS="$WORK/locks" MG_LOG="$WORK/log/memguard.log" \
	NEBULAOS_OOM_POLICY="$REPO_ROOT/scripts/build/overlay/etc/nebulaos-oom-policy.sh"
mkdir -p "$MG_PROC" "$MG_SYS/block/zram0" "$MG_RUN/memguard" "$MG_RUN/shed" "$MG_PIDDIR" "$MG_LOCKS"

meminfo() { printf 'MemTotal:       245000 kB\nMemFree:         10000 kB\nMemAvailable:   %s kB\n' "$1" > "$MG_PROC/meminfo"; }
uptime() { echo "$1.00 1.00" > "$MG_PROC/uptime"; }
mmstat() { echo "100 50 $1 $2 0 0 0 0" > "$MG_SYS/block/zram0/mm_stat"; }
fakeproc() { # pid comm adj [rss_kb]
	mkdir -p "$MG_PROC/$1"
	echo "$2" > "$MG_PROC/$1/comm"
	echo "$3" > "$MG_PROC/$1/oom_score_adj"
	printf 'Name:\t%s\nVmRSS:\t%s kB\n' "$2" "${4:-1000}" > "$MG_PROC/$1/status"
}
meminfo 150000; uptime 100; mmstat 0 50000000

NEBULAOS_MEMGUARD_NO_AUTORUN=1
# shellcheck disable=SC1090
. "$MG"
HTTP_REPLY=""
mg_http() { [ -n "$HTTP_REPLY" ] && { printf '%s' "$HTTP_REPLY"; return 0; }; return 1; }

# --- (a) print state is sticky across a failed Moonraker query --------------
# (while a Klippy process runs - G91 R3 below)
fakeproc 100 python3 -700;      echo 100 > "$MG_PIDDIR/klippy.pid"
PRINT=0
HTTP_REPLY='{"result":{"status":{"print_stats":{"state":"printing"}}}}'
mg_poll_print_state; expect "printing -> PRINT=1" "$PRINT" 1
HTTP_REPLY=""
mg_poll_print_state; expect "failed query keeps PRINT=1 (sticky)" "$PRINT" 1
HTTP_REPLY='{"result": {"status": {"print_stats": {"state": "paused"}}}}'
mg_poll_print_state; expect "paused (spaced JSON) -> PRINT=1" "$PRINT" 1
HTTP_REPLY='{"result":{"status":{"print_stats":{"state":"standby"}}}}'
mg_poll_print_state; expect "successful standby clears PRINT" "$PRINT" 0
HTTP_REPLY=""
mg_poll_print_state; expect "failed query keeps PRINT=0" "$PRINT" 0

# G91 R3: a positive "Klippy not ready" clears the sticky marker - Moonraker
# says error/shutdown, or no Klippy process runs at all. Moonraker
# "disconnected"/"startup" with Klippy alive (Moonraker restarted mid-print)
# stays sticky.
mg_http() {
	case "$1" in
	/server/info*) [ -n "$INFO_REPLY" ] && { printf '%s' "$INFO_REPLY"; return 0; }; return 1 ;;
	esac
	[ -n "$HTTP_REPLY" ] && { printf '%s' "$HTTP_REPLY"; return 0; }; return 1
}
INFO_REPLY=""
PRINT=1 HTTP_REPLY=""
INFO_REPLY='{"result": {"klippy_state": "startup", "klippy_connected": true}}'
mg_poll_print_state; expect "Moonraker says startup, Klippy alive: sticky" "$PRINT" 1
INFO_REPLY='{"result":{"klippy_state":"disconnected"}}'
mg_poll_print_state; expect "Moonraker disconnected, Klippy alive: sticky" "$PRINT" 1
INFO_REPLY='{"result": {"klippy_state": "shutdown"}}'
mg_poll_print_state; expect "Klippy shutdown: PRINT cleared" "$PRINT" 0
PRINT=1 INFO_REPLY='{"result":{"klippy_state":"error"}}'
mg_poll_print_state; expect "Klippy error: PRINT cleared" "$PRINT" 0
PRINT=1 INFO_REPLY=""
rm -f "$MG_PIDDIR/klippy.pid"
mg_poll_print_state; expect "no Klippy process, Moonraker silent: PRINT cleared" "$PRINT" 0
echo 100 > "$MG_PIDDIR/klippy.pid"

# G91 N6: activity in the same query - idle_timeout "Printing" or a heater
# target; any of the last 3 samples (5 s each) -> klipper-active.
ACT=0 ACT_H1=0 ACT_H2=0 ACT_H3=0
HTTP_REPLY='{"result": {"status": {"print_stats": {"state": "standby"}, "idle_timeout": {"state": "Printing"}, "extruder": {"target": 0.0}, "heater_bed": {"target": 0.0}}}}'
mg_poll_print_state; expect "idle_timeout Printing -> ACT" "$ACT" 1
HTTP_REPLY='{"result":{"status":{"print_stats":{"state":"standby"},"idle_timeout":{"state":"Ready"},"extruder":{"target":0.0},"heater_bed":{"target":0.0}}}}'
mg_poll_print_state; expect "1 sample later: still ACT" "$ACT" 1
mg_poll_print_state; expect "2 samples later: still ACT" "$ACT" 1
mg_poll_print_state; expect "3 idle samples: ACT cleared" "$ACT" 0
HTTP_REPLY='{"result":{"status":{"print_stats":{"state":"standby"},"idle_timeout":{"state":"Idle"},"extruder":{"target":0.0},"heater_bed":{"target":60.0}}}}'
mg_poll_print_state; expect "bed target 60 -> ACT" "$ACT" 1
expect "heating alone is not PRINT" "$PRINT" 0
HTTP_REPLY='{"result":{"status":{"print_stats":{"state":"standby"},"idle_timeout":{"state":"Idle"},"extruder":{"target":215.0},"heater_bed":{"target":0.0}}}}'
mg_poll_print_state; expect "extruder target 215 -> ACT" "$ACT" 1
STATE=NORMAL MAINT=0; mg_publish
[ -e "$MG_RUN/klipper-active" ] && pass "klipper-active marker written" || fail "klipper-active marker missing"
ACT=0; mg_publish
[ ! -e "$MG_RUN/klipper-active" ] && pass "klipper-active removed" || fail "klipper-active not removed"
PRINT=1 HTTP_REPLY="" INFO_REPLY='{"result":{"klippy_state":"shutdown"}}' ACT=1 ACT_H1=1
mg_poll_print_state; expect "Klippy shutdown also clears ACT" "$ACT" 0
INFO_REPLY="" PRINT=0 HTTP_REPLY=""

# maintenance: a lock file, or Moonraker busy while not printing
mg_poll_maint_state; expect "no lock, no answer -> MAINT=0" "$MAINT" 0
: > "$MG_LOCKS/klipper.lock"
mg_poll_maint_state; expect "update lock -> MAINT=1" "$MAINT" 1
rm -f "$MG_LOCKS/klipper.lock"
HTTP_REPLY='{"result":{"busy":true,"version_info":{}}}'
mg_poll_maint_state; expect "update_manager busy -> MAINT=1" "$MAINT" 1
PRINT=1
mg_poll_maint_state; expect "busy is not queried while printing" "$MAINT" 0
PRINT=0; HTTP_REPLY=""

# markers
STATE=NORMAL PRINT=1 MAINT=0
mg_publish
[ -e "$MG_RUN/print-active" ] && pass "print-active marker written" || fail "print-active marker missing"
[ ! -e "$MG_RUN/maintenance-active" ] && pass "no maintenance marker" || fail "maintenance marker present"
expect "state file" "$(cat "$MG_RUN/memguard/state")" NORMAL
PRINT=0; mg_publish
[ ! -e "$MG_RUN/print-active" ] && pass "print-active removed" || fail "print-active not removed"

# --- (b) adj enforcement ------------------------------------------------------
fakeproc 100 python3 -700;      echo 100 > "$MG_PIDDIR/klippy.pid"
fakeproc 101 klipper_mcu 0;     echo 101 > "$MG_PIDDIR/klipper_mcu.pid"
fakeproc 102 python3 -400;      echo 102 > "$MG_PIDDIR/moonraker.pid"
fakeproc 200 python3 -400       # a Moonraker subprocess that inherited -400
fakeproc 201 nginx 0            # nginx worker
fakeproc 202 dropbear 0
fakeproc 203 udevd -1000        # udevd keeps its own value
fakeproc 204 sh 0               # untouched
fakeproc 205 ustreamer 300;     echo 999 > "$MG_PIDDIR/ustreamer.pid"   # stale pidfile
fakeproc 206 watchdog -1000;    echo 206 > "$MG_PIDDIR/nebulaos-watchdog.pid"
mg_enforce_adj
expect "G117(b): the watchdog feeder keeps -1000 (listed, not reset to 500)" "$(cat "$MG_PROC/206/oom_score_adj")" -1000
expect "klippy re-asserted to -900" "$(cat "$MG_PROC/100/oom_score_adj")" -900
expect "klipper_mcu re-asserted to -1000" "$(cat "$MG_PROC/101/oom_score_adj")" -1000
expect "moonraker keeps -400" "$(cat "$MG_PROC/102/oom_score_adj")" -400
expect "unlisted negative adj reset to 500" "$(cat "$MG_PROC/200/oom_score_adj")" 500
expect "nginx by comm -> -300" "$(cat "$MG_PROC/201/oom_score_adj")" -300
expect "dropbear by comm -> -300" "$(cat "$MG_PROC/202/oom_score_adj")" -300
expect "udevd untouched" "$(cat "$MG_PROC/203/oom_score_adj")" -1000
expect "non-negative unlisted untouched" "$(cat "$MG_PROC/204/oom_score_adj")" 0
expect "stale pidfile does not protect the old pid's value" "$(cat "$MG_PROC/205/oom_score_adj")" 300

# klipper_mcu RSS alert
fakeproc 101 klipper_mcu -1000 9000
mg_check_mcu_rss
grep -q 'ALERT klipper_mcu VmRSS 9000' "$MG_LOG" && pass "klipper_mcu RSS alert logged" || fail "no klipper_mcu RSS alert"

# HWDP-MEM-5 locked-memory alert: resident Mlocked, never klippy's VmLck range
lockinfo() { # Mlocked line content, or "" for no line
	printf 'MemTotal:       249132 kB\nMemFree:         10000 kB\nMemAvailable:   150000 kB\nUnevictable:     31032 kB\n' > "$MG_PROC/meminfo"
	[ -n "$1" ] && printf 'Mlocked:        %s\n' "$1" >> "$MG_PROC/meminfo"
	printf 'SwapTotal:      131068 kB\n' >> "$MG_PROC/meminfo"
}
locked_alerts() { grep -c 'ALERT resident locked memory' "$MG_LOG" 2>/dev/null || true; }
# klippy as measured on ke-dev: VmLck 128280 kB (MCL_ONFAULT range), resident ~30 MiB
printf 'Name:\tpython3\nVmLck:\t128280 kB\nVmRSS:\t30368 kB\n' > "$MG_PROC/100/status"
MG_LOCKED_ALERTED=0
lockinfo "31032 kB"; mg_read_meminfo; mg_check_locked
expect "Mlocked parsed after MemAvailable" "$MLOCKED" 31032
expect "MemAvailable still parsed with Mlocked present" "$MA" 150000
expect "large VmLck + normal resident locked -> no alert" "$(locked_alerts)" 0
lockinfo "70000 kB"; mg_read_meminfo; mg_check_locked
expect "resident locked above 64 MiB -> alert" "$(locked_alerts)" 1
mg_check_locked
expect "alert logged once while still high" "$(locked_alerts)" 1
lockinfo "60000 kB"; mg_read_meminfo; mg_check_locked
expect "inside the re-arm margin -> still latched" "$MG_LOCKED_ALERTED" 1
lockinfo "50000 kB"; mg_read_meminfo; mg_check_locked
expect "below the re-arm margin -> re-armed" "$MG_LOCKED_ALERTED" 0
lockinfo "70000 kB"; mg_read_meminfo; mg_check_locked
expect "re-armed alert fires again" "$(locked_alerts)" 2
lockinfo ""; MG_LOCKED_ALERTED=0; mg_read_meminfo; mg_check_locked; rc=$?
expect "no Mlocked line -> unknown" "$MLOCKED" ""
expect "no Mlocked line -> check returns 0" "$rc" 0
expect "no Mlocked line -> no alert" "$(locked_alerts)" 2
expect "no Mlocked line -> MemAvailable still parsed" "$MA" 150000
lockinfo "abc kB"; mg_read_meminfo; mg_check_locked; rc=$?
expect "malformed Mlocked -> check returns 0" "$rc" 0
expect "malformed Mlocked -> no alert" "$(locked_alerts)" 2
lockinfo "-5 kB"; mg_read_meminfo; mg_check_locked; rc=$?
expect "negative Mlocked -> no alert, rc 0" "$rc:$(locked_alerts)" "0:2"
( MG_PROC="$WORK/noproc"; mg_read_meminfo 2>/dev/null; mg_check_locked ); rc=$?
expect "unreadable meminfo -> no crash" "$rc" 0
# the check reads no per-process file: it must not depend on /proc/<pid> at all
mv "$MG_PROC/100" "$MG_PROC/100.hidden"
lockinfo "70000 kB"; MG_LOCKED_ALERTED=0; mg_read_meminfo; mg_check_locked
expect "alert without any /proc/<pid> access" "$(locked_alerts)" 3
mv "$MG_PROC/100.hidden" "$MG_PROC/100"
meminfo 150000

# --- (c) absent PSI reads as zero; present PSI parses ---------------------------
mg_read_psi; expect "absent PSI: SOME10=0" "$SOME10" 0; expect "absent PSI: FULL10=0" "$FULL10" 0
mkdir -p "$MG_PROC/pressure"
printf 'some avg10=12.34 avg60=1.00 avg300=0.00 total=1\nfull avg10=5.67 avg60=0.00 avg300=0.00 total=1\n' > "$MG_PROC/pressure/memory"
mg_read_psi; expect "PSI some avg10" "$SOME10" 12; expect "PSI full avg10" "$FULL10" 5
rm -rf "$MG_PROC/pressure"

mg_read_meminfo; expect "MemAvailable parsed" "$MA" 150000
mg_read_zram; expect "zram mem_used" "$ZU" 0; expect "zram mem_limit" "$ZL" 50000000

# --- ticks: slow work runs every 5 s by elapsed time, not by modulo ---------
CALLS=0
mg_poll_print_state() { CALLS=$((CALLS + 1)); }
MG_LAST_SLOW= MG_LAST_SNAPSHOT=
for t in 100 101 103 104 105 107 111; do uptime $t; mg_tick; done
expect "slow work ran at t=100,105,111" "$CALLS" 3

# --- MEM-T13: eMMC swap only during maintenance ---------------------------------
SWF="$WORK/swapfile"; : > "$SWF"
MG_SWAPFILE=$SWF MG_SWAPON="$WORK/swapon" MG_SWAPOFF="$WORK/swapoff"
printf '#!/bin/sh\necho "swapon $*" >> %s/swap.calls\n' "$WORK" > "$WORK/swapon"
printf '#!/bin/sh\necho "swapoff $*" >> %s/swap.calls\n' "$WORK" > "$WORK/swapoff"
chmod +x "$WORK/swapon" "$WORK/swapoff"
swaps() { # used_kB or "" for inactive
	printf 'Filename\tType\tSize\tUsed\tPriority\n/dev/zram0 partition 131068 0 100\n' > "$MG_PROC/swaps"
	[ -n "$1" ] && printf '%s file 131068 %s 10\n' "$SWF" "$1" >> "$MG_PROC/swaps"
}
NOW=5000 STATE=NORMAL
# (d) maintenance and the swapfile inactive -> swapon
rm -f "$WORK/swap.calls"; swaps ""; MAINT=1
mg_diskswap_reconcile
grep -q "swapon -p 10 $SWF" "$WORK/swap.calls" 2>/dev/null && pass "(d) MAINT=1 -> swapon" || fail "(d) no swapon"
# (e) idle, used 0 -> swapoff
rm -f "$WORK/swap.calls"; swaps 0; MAINT=0; MA=150000 ZU=0 ZL=50000000
mg_diskswap_reconcile; wait 2>/dev/null
grep -q "swapoff $SWF" "$WORK/swap.calls" 2>/dev/null && pass "(e) used 0 -> swapoff" || fail "(e) no swapoff"
NOW=5005; mg_diskswap_reconcile   # reaps the finished swapoff
# (f) used 100 MiB with MA 120 MiB -> deferred
rm -f "$WORK/swap.calls"; swaps 102400; MA=122880 ZU=0 ZL=50000000; MG_DEFER_LOGGED=
NOW=5010; mg_diskswap_reconcile
[ ! -e "$WORK/swap.calls" ] && pass "(f) used 100 MiB, MA 120 MiB -> deferred" || fail "(f) swapoff not deferred"
grep -q DISKSWAP_OFF_DEFERRED "$MG_LOG" && pass "(f) deferral logged" || fail "(f) deferral not logged"
# never at P2+
swaps 0; MA=150000; STATE=P2
NOW=5015; mg_diskswap_reconcile
[ ! -e "$WORK/swap.calls" ] && pass "no swapoff at P2" || fail "swapoff at P2"
STATE=NORMAL
# rollback policy
MG_DISKSWAP_POLICY=always; NOW=5020; mg_diskswap_reconcile
[ ! -e "$WORK/swap.calls" ] && pass "MG_DISKSWAP_POLICY=always leaves the tier alone" || fail "policy=always acted"
MG_DISKSWAP_POLICY=maintenance
# watchdog: a hanging swapoff is aborted after 120 s
printf '#!/bin/sh\nexec sleep 300\n' > "$WORK/swapoff"
swaps 0; NOW=6000; MG_SWAPOFF_HOLD=0
mg_diskswap_reconcile
[ -n "${MG_SWAPOFF_PID:-}" ] && pass "swapoff runs in the background" || fail "swapoff not backgrounded"
NOW=6121; mg_diskswap_reconcile
grep -q DISKSWAP_OFF_TIMEOUT "$MG_LOG" && pass "a swapoff over 120 s is aborted and logged" || fail "no swapoff watchdog"
[ "$MG_SWAPOFF_HOLD" = $((6121 + 600)) ] && pass "cooldown after an aborted swapoff" || fail "no cooldown ($MG_SWAPOFF_HOLD)"
rm -f "$MG_PROC/swaps"

# --- MEM-T14: pressure levels P1..P4 ------------------------------------------
printf '#!/bin/sh\necho "S56 $*" >> %s/svc.calls\n' "$WORK" > "$WORK/S56"
printf '#!/bin/sh\necho "S58 $*" >> %s/svc.calls\n' "$WORK" > "$WORK/S58"
chmod +x "$WORK/S56" "$WORK/S58"
MG_S56="$WORK/S56" MG_S58="$WORK/S58"
ZU=0 ZL=50000000 SOME10=0 FULL10=0 PRINT=1
fresh() { LEVEL=0 ENTER_CNT=0 EXIT_SINCE= LAST_ESCALATE=-1000 P4_SINCE= EXHAUSTED_LOGGED=0 STATE=NORMAL; rm -f "$WORK/svc.calls" "$MG_RUN"/shed/* "$MG_RUN"/memguard/deny-maintenance; }
run() { # seconds MA_MiB -> evaluate once per second, record level changes
	_n=$1
	while [ "$_n" -gt 0 ]; do
		NOW=$((NOW + 1)); MA=$(($2 * 1024)); _old=$LEVEL
		mg_evaluate
		[ "$LEVEL" != "$_old" ] && TRANS="$TRANS P$LEVEL@$NOW"
		_n=$((_n - 1))
	done
}
# (g) scripted MA series enters P1..P4 with >= 10 s spacing
fresh; NOW=10000; TRANS=""
fakeproc 102 python3 -400 30000; echo 102 > "$MG_PIDDIR/moonraker.pid"
run 20 80; run 15 50; run 15 35; run 15 28; run 15 20
expect "(g) transitions" "$TRANS" " P1@10022 P2@10037 P3@10052 P4@10067"
expect "(g) state P4" "$STATE" P4
[ -e "$MG_RUN/memguard/deny-maintenance" ] && pass "(g) P1 denies maintenance" || fail "(g) no deny-maintenance"
[ -e "$MG_RUN/shed/camera" ] && pass "(g) P2 sheds the camera (also while printing)" || fail "(g) camera not shed"
[ -e "$MG_RUN/shed/nebulascreen" ] && grep -q 'S58 stop' "$WORK/svc.calls" && pass "(g) P3 stops NebulaScreen" || fail "(g) NebulaScreen not stopped"
# fast drop: escalation is still one level per 10 s
fresh; NOW=20000; TRANS=""; run 40 10
expect "(g) a sudden drop still escalates one level per 10 s" "$TRANS" " P1@20002 P2@20012 P3@20022 P4@20032"
# (h) recovery: each level held 60 s
TRANS=""; run 241 100
expect "(h) de-escalation one level per 60 s dwell" "$TRANS" " P3@20101 P2@20161 P1@20221 P0@20281"
expect "(h) back to NORMAL" "$STATE" NORMAL
[ ! -e "$MG_RUN/shed/camera" ] && [ ! -e "$MG_RUN/shed/nebulascreen" ] && [ ! -e "$MG_RUN/memguard/deny-maintenance" ] \
	&& pass "(h) every marker removed" || fail "(h) markers left: $(ls "$MG_RUN/shed" "$MG_RUN/memguard")"
grep -q 'S58 start' "$WORK/svc.calls" && pass "(h) NebulaScreen restarted on leaving P3" || fail "(h) NebulaScreen not restarted"
# (i) P4 with Moonraker RSS 40 MiB -> no restart
fresh; NOW=30000; fakeproc 102 python3 -400 40960; run 40 10
grep -q 'S56' "$WORK/svc.calls" 2>/dev/null && fail "(i) Moonraker restarted at 40 MiB" || pass "(i) P4 with Moonraker at 40 MiB: no restart"
# P4 with a bloated Moonraker -> one restart
fresh; NOW=40000; MG_LAST_MR_RESTART=; fakeproc 102 python3 -400 80000; run 40 10; wait 2>/dev/null
grep -q 'S56 stop' "$WORK/svc.calls" && grep -q 'S56 start' "$WORK/svc.calls" && pass "P4 with Moonraker at 78 MiB: restarted" || fail "bloated Moonraker not restarted"
[ ! -e "$MG_RUN/shed/moonraker-restarting" ] && pass "moonraker-restarting marker removed afterwards" || fail "moonraker-restarting marker left"
# (j) a second P4 within 1800 s -> no restart
rm -f "$WORK/svc.calls"; LEVEL=3 ENTER_CNT=0 LAST_ESCALATE=-1000; NOW=40600; run 5 10; wait 2>/dev/null
grep -q 'S56' "$WORK/svc.calls" 2>/dev/null && fail "(j) second restart within 1800 s" || pass "(j) second P4 within 1800 s: no restart"
# P4_EXHAUSTED after 120 s
fresh; NOW=50000; fakeproc 102 python3 -400 30000; run 200 10
expect "P4 held 120 s -> P4_EXHAUSTED" "$STATE" P4_EXHAUSTED
[ "$(grep -c 'SUPPORTED WORKLOAD EXCEEDED' "$MG_LOG")" = 1 ] && pass "exhaustion logged once" || fail "exhaustion log count wrong"
# (k) PSI-only escalation
fresh; NOW=60000; TRANS=""; FULL10=25; run 40 200; FULL10=0
expect "(k) PSI full avg10 25 alone reaches P4" "$STATE" P4
# zram nearly full alone reaches P2 but no further
fresh; NOW=70000; ZU=46000000; run 60 200; ZU=0
expect "zram >= 90% of mem_limit alone -> P2" "$STATE" P2
# tracker-only mode
fresh; NOW=80000; MG_ACTIONS=0; run 40 10; MG_ACTIONS=1
[ ! -e "$MG_RUN/shed/camera" ] && [ ! -e "$WORK/svc.calls" ] && pass "MG_ACTIONS=0: tracks without acting" || fail "MG_ACTIONS=0 acted"
expect "MG_ACTIONS=0 still reports the level" "$STATE" P4
# a restarted memguard clears a previous instance's sheds
fresh; : > "$MG_RUN/shed/nebulascreen"; : > "$MG_RUN/shed/camera"
mg_reset_markers
[ ! -e "$MG_RUN/shed/nebulascreen" ] && [ ! -e "$MG_RUN/shed/camera" ] && grep -q 'S58 start' "$WORK/svc.calls" \
	&& pass "restart clears stale sheds and restarts NebulaScreen" || fail "stale sheds not cleared"


# --- #27: once-a-minute load line -------------------------------------------
export MG_LOAD_LOG="$WORK/log/load.log"
lr_stat() { # cpu0 user sys idle irq softirq iowait / cpu1 same
	printf 'cpu  0 0 0 0 0 0 0 0 0 0\ncpu0 %s 0 %s %s %s %s %s 0 0 0\ncpu1 %s 0 %s %s %s %s %s 0 0 0\nintr 1\n' \
		"$1" "$2" "$3" "$6" "$4" "$5" "$7" "$8" "$9" "${12}" "${10}" "${11}" > "$MG_PROC/stat"
}
lr_pstat() { # pid comm utime stime
	mkdir -p "$MG_PROC/$1"
	echo "$1 ($2) S 1 1 1 0 -1 0 0 0 0 0 $3 $4 0 0 20 0 1 0 100 0 0" > "$MG_PROC/$1/stat"
}
for _x in "$MG_PROC"/[0-9]*; do rm -rf "$_x"; done
rm -f "$MG_PIDDIR"/*.pid
mkdir -p "$MG_PROC/net"
lr_pstat 300 python3 1000 500; echo 300 > "$MG_PIDDIR/klippy.pid"
printf 'Name:\tpython3\nCpus_allowed_list:\t1\n' > "$MG_PROC/300/status"
lr_pstat 301 ustreamer 10 10; echo 301 > "$MG_PIDDIR/ustreamer.pid"
lr_pstat 400 "kworker/0:1-events" 5 5
lr_pstat 401 "irq/9-13500000." 0 100
lr_pstat 402 nginx 1 1
lr_stat 1000 1000 8000 0 0 0   500 500 9000 0 0 0
printf '           CPU0       CPU1\n  9:     100000          0  INTC   9  otg\n 44:       5000          0  INTC  44  mmc1\nLOC:       100        200   timer\nERR:          0\n' > "$MG_PROC/interrupts"
printf 'Inter-|   Receive\n face |bytes    packets\n    lo: 5 1 0 0 0 0 0 0 5 1 0 0 0 0 0 0\n wlan0: 1048576 10 0 0 0 0 0 0 2097152 20 0 0 0 0 0 0\n' > "$MG_PROC/net/dev"
printf '  sl  local_address rem_address   st\n   0: 0100007F:1F90 0100007F:A000 01 x\n   1: 0100007F:A000 0100007F:1F90 01 x\n   2: 00000000:0050 00000000:0000 0A x\n   3: 9B0FA8C0:0050 160FA8C0:C000 01 x\n' > "$MG_PROC/net/tcp"
MG_LOAD_PRIMED=0
mg_load_record
[ ! -e "$MG_LOAD_LOG" ] && pass "load: the first call only takes the baseline" || fail "load: first call wrote a line"
# one minute later: cpu0 6000 jiffies (60 s at 100 Hz): us 1200 sy 600 irq 1800 si 600 io 0 idle 1800
lr_stat 2200 1600 9800 1800 600 0   800 700 14000 0 0 0
lr_pstat 300 python3 2200 800     # +1500 jiffies = 25 % of one CPU
lr_pstat 301 ustreamer 130 10      # +120 = 2 %
lr_pstat 400 "kworker/0:1-events" 305 5
lr_pstat 401 "irq/9-13500000." 0 700
printf '           CPU0       CPU1\n  9:     580000          0  INTC   9  otg\n 44:       5000          0  INTC  44  mmc1\nLOC:       6100       6200   timer\nERR:          0\n' > "$MG_PROC/interrupts"
printf 'Inter-|   Receive\n face |bytes    packets\n wlan0: 2097152 10 0 0 0 0 0 0 7340032 20 0 0 0 0 0 0\n' > "$MG_PROC/net/dev"
mg_load_record
LINE=$(cat "$MG_LOAD_LOG" 2>/dev/null)
for want in "load cpu0=20,10,30,10,0,30" "cpu1=" "klippy=25" "ustreamer=2" "kworker=5" "irq/9=10" \
	"int=9:480000/0,LOC:6000/6000" "wlan0=tx5120k/rx1024k" "cam=1 web=1" "kcpu=1"; do
	case "$LINE" in *"$want"*) pass "load line has '$want'" ;; *) fail "load line lacks '$want': $LINE" ;; esac
done
case "$LINE" in *"44:"*) fail "load line lists an IRQ that did not fire" ;; *) pass "load line skips silent IRQs" ;; esac
case "$LINE" in *moonraker=*) fail "load line lists a process that is not running" ;; *) pass "load line skips absent processes" ;; esac
# a new klippy pid starts from a fresh baseline, never a huge or negative value
lr_pstat 310 python3 50 50; echo 310 > "$MG_PIDDIR/klippy.pid"
printf 'Cpus_allowed_list:\t0-1\n' > "$MG_PROC/310/status"
mg_load_record
LINE=$(tail -1 "$MG_LOAD_LOG")
case "$LINE" in *" klippy=0 "*"kcpu=0-1"*) pass "restarted klippy: fresh baseline" ;; *) fail "restarted klippy: $LINE" ;; esac
grep -q "load" "$MG_LOG" && fail "load line went to memguard.log" || pass "load line stays out of memguard.log"

# #41: tasks started per load line, from /proc/stat "processes"
lr_stat 2200 1600 9800 1800 600 0   800 700 14000 0 0 0
printf 'processes 1000\n' >> "$MG_PROC/stat"
mg_load_record
lr_stat 2200 1600 9800 1800 600 0   800 700 14000 0 0 0
printf 'processes 1600\n' >> "$MG_PROC/stat"
mg_load_record
LINE=$(tail -1 "$MG_LOAD_LOG")
case "$LINE" in *"cpu1="*" forks=600 "*) pass "load line has forks=600 after the cpu fields" ;; *) fail "load line forks: $LINE" ;; esac

# --- #41: the 1 s tick starts no process --------------------------------------
# A marker is removed only when it exists, and the state file is rewritten
# only when the state changed or the file is gone. mv and rm are shell
# functions here that log each call.
TOOL_LOG="$WORK/tools.log"
mv() { echo "mv $*" >> "$TOOL_LOG"; command mv "$@"; }
rm() { echo "rm $*" >> "$TOOL_LOG"; command rm "$@"; }
STATE=NORMAL PRINT=0 ACT=0 MAINT=0
mg_publish
: > "$TOOL_LOG"
mg_publish
mg_publish
[ ! -s "$TOOL_LOG" ] && pass "steady state: publish runs no mv or rm" || fail "steady state: publish ran: $(cat "$TOOL_LOG")"
STATE=P1; mg_publish
grep -q '^mv ' "$TOOL_LOG" && pass "a state change rewrites the state file" || fail "a state change did not rewrite the state file"
expect "state file after a change" "$(cat "$MG_RUN/memguard/state")" P1
command rm -f "$MG_RUN/memguard/state"
mg_publish
expect "a removed state file is written again" "$(cat "$MG_RUN/memguard/state" 2>/dev/null)" P1
PRINT=1; mg_publish
: > "$TOOL_LOG"
PRINT=0; mg_publish
grep -q "^rm -f $MG_RUN/print-active\$" "$TOOL_LOG" && pass "an existing marker is removed" || fail "print-active removal: $(cat "$TOOL_LOG")"
[ ! -e "$MG_RUN/print-active" ] && pass "print-active gone" || fail "print-active still present"
unset -f mv rm

# The wait between ticks: a FIFO on fd 8, unlinked at once; a wait returns
# after its timeout (a hung wait fails the test, never hangs it).
waits_end() { # pid -> 0 if it ended within 3 s (killed otherwise)
	_n=0
	while [ "$_n" -lt 30 ] && kill -0 "$1" 2>/dev/null; do _n=$((_n + 1)); sleep 0.1; done
	kill -0 "$1" 2>/dev/null && { kill -9 "$1" 2>/dev/null; return 1; }
	return 0
}
(
	MG_UPTIME=/proc/uptime   # the fixture /proc has no uptime: use the real clock
	sleep() { echo "sleep $*" >> "$WORK/mg-sleep.log"; }
	: > "$WORK/mg-sleep.log"
	mg_wait_init || exit 1
	[ "$MG_WAIT_FD" = 8 ] || exit 2
	for _f in "$MG_RUN"/memguard/wait.*; do [ -e "$_f" ] && exit 3; done
	mg_wait 0.1
	mg_wait 0.1
	[ "$MG_WAIT_OK" = 1 ] || exit 4
	[ "$MG_WAIT_FD" = 8 ] || exit 5
	[ -s "$WORK/mg-sleep.log" ] && exit 6
	exit 0
) &
wpid=$!
if waits_end "$wpid"; then
	wait "$wpid"; rc=$?
	expect "FIFO wait (step: 1 init, 2 fd, 3 FIFO left behind, 4 not checked, 5 FIFO dropped, 6 sleep used)" "$rc" 0
else
	fail "two 0.1 s FIFO waits did not return within 3 s"
fi

# Opening the FIFO must not silence the shell's stderr: on `exec` a
# 2>/dev/null would stay in force like the fd 8 redirection (test build 5
# had that bug; harmless there, start-stop-daemon -b discards stderr anyway).
(
	mg_wait_init || exit 1
	[ "$MG_WAIT_FD" = 8 ] || exit 1
	echo "stderr-probe" >&2
	exit 0
) 2> "$WORK/mg-stderr.out"
rc=$?
expect "stderr still works after the FIFO is opened (rc)" "$rc" 0
expect "stderr still works after the FIFO is opened (line)" "$(grep -c '^stderr-probe$' "$WORK/mg-stderr.out")" 1

# #41 gap 2: the first FIFO wait checks that it really waited. A BusyBox
# without fractional read -t refuses a fractional tick at once; memguard must
# then wait with sleep for good instead of looping. `sleep` only logs here.
MG_UPTIME="$WORK/uptime-case"
for c in '1234.56 9.00=123456' '0.07 0.00=7' '12.05 1.00=1205'; do
	printf '%s\n' "${c%=*}" > "$MG_UPTIME"
	mg_uptime_cs && [ "$_mg_cs" = "${c#*=}" ] && pass "uptime '${c%=*}' = ${c#*=} cs" \
		|| fail "uptime '${c%=*}' read as '$_mg_cs', expected ${c#*=}"
done
for c in 'abc 1.00' '12.3 1.00' ''; do
	printf '%s\n' "$c" > "$MG_UPTIME"
	if mg_uptime_cs || [ -n "$_mg_cs" ]; then fail "uptime '$c' was accepted ('$_mg_cs')"; else pass "uptime '$c' rejected"; fi
done
unset MG_UPTIME
printf '1234.56 99.00\n' > "$WORK/uptime-frozen"
(
	MG_UPTIME="$WORK/uptime-frozen"
	sleep() { echo "sleep $*" >> "$WORK/mg-sleep.log"; }
	logger() { :; }   # mg_log writes syslog too: keep it off the host's
	: > "$WORK/mg-sleep.log"
	_before=$(grep -c 'did not wait' "$MG_LOG" 2>/dev/null)
	mg_wait_init || exit 1
	mg_wait 0.1
	[ -z "$MG_WAIT_FD" ] || exit 2
	[ "$(cat "$WORK/mg-sleep.log")" = "sleep 0.1" ] || exit 3
	mg_wait 1
	[ "$(grep -c '^sleep' "$WORK/mg-sleep.log")" = 2 ] || exit 4
	[ "$(grep -c 'did not wait' "$MG_LOG")" = $((${_before:-0} + 1)) ] || exit 5
	exit 0
) &
wpid=$!
if waits_end "$wpid"; then
	wait "$wpid"; rc=$?
	expect "a wait that returns at once falls back to sleep (step: 1 init, 2 FIFO kept, 3 no sleep, 4 second wait, 5 log lines)" "$rc" 0
else
	fail "the frozen-clock wait check did not finish within 3 s"
fi
(
	MG_UPTIME=/proc/uptime
	sleep() { echo "sleep $*" >> "$WORK/mg-sleep.log"; }
	logger() { :; }
	: > "$WORK/mg-sleep.log"
	mg_wait_init || exit 1
	mg_wait abc
	[ -z "$MG_WAIT_FD" ] || exit 2
	[ "$(cat "$WORK/mg-sleep.log")" = "sleep abc" ] || exit 3
	exit 0
) 2>/dev/null &
wpid=$!
if waits_end "$wpid"; then
	wait "$wpid"; rc=$?
	expect "a refused read -t falls back to sleep (step: 1 init, 2 FIFO kept, 3 no sleep)" "$rc" 0
else
	fail "the refused-read wait check did not finish within 3 s"
fi
(
	MG_RUN="$WORK/no-such-dir/run"
	mg_wait_init && exit 1
	[ -z "$MG_WAIT_FD" ] || exit 2
	mg_wait 0.1
	exit 0
) 2>/dev/null &
wpid=$!
if waits_end "$wpid"; then
	wait "$wpid"; rc=$?
	expect "no run dir: sleep fallback (step: 1 init succeeded, 2 fd set)" "$rc" 0
else
	fail "the sleep fallback wait did not return within 3 s"
fi
for v in 1 0.5 2 10; do mg_valid_tick "$v" && pass "tick '$v' accepted" || fail "tick '$v' rejected"; done
for v in '' 0 0.0 abc 1s -1 . 1.2.3; do
	mg_valid_tick "$v" && fail "tick '$v' accepted (the wait would return at once)" || pass "tick '$v' rejected"
done

echo "nebulaos-memguard-tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
