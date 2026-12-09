#!/bin/sh
#
# NebulaOS display sleep/wake touch watcher - the persistent background
# daemon side of the deferred sleep/touch-wake fields in
# /etc/nebulaos-display-qualified.sh (see that file's own
# ndq_apply_deferred_fields() for how/when this gets started, and this
# mission's own scope: this file builds the WAKE side only - polling the
# touch driver's sysfs touch_down_count and clearing the backlight class
# device's bl_power when a real touch is observed while the backlight is
# off. It never triggers sleep itself; nebulaos-backlight (the GUI sleep
# path) does that.
#
# Interfaces (both sysfs, paths from /etc/nebulaos-display-qualified.sh):
#   $NDQ_BACKLIGHT_SYSFS/actual_brightness  0 = off (asleep)
#   $NDQ_BACKLIGHT_SYSFS/bl_power           written 0 to wake
#   $NDQ_TOUCH_SYSFS/touch_down_count       decimal, increments per touch-down
#
# Sourced by S98nebulaos-display-sleep-wake-controller. Also sourced
# directly by tests/nebulaos-display-sleep-wake-controller-tests.sh so
# there is exactly one copy of this logic, never a second one to drift out
# of sync - the same one-implementation-multiple-consumers pattern
# /etc/nebulaos-display-qualified.sh and /etc/nebulaos-camera-idle-
# controller.sh already both use.

# Sources the display-qualified library for ndq_get_field/ndq_is_uint/
# NDQ_CONFIG_FILE/NDQ_BACKLIGHT_SYSFS/NDQ_TOUCH_SYSFS - reused rather than
# re-parsing the config or re-declaring the sysfs paths a second time.
# Overridable so the offline test suite can point this at a fake library
# the same way every other caller of NDQ_LIB in this codebase already does.
: "${NDQ_LIB:=/etc/nebulaos-display-qualified.sh}"
# shellcheck disable=SC1090
[ -f "$NDQ_LIB" ] && . "$NDQ_LIB"

# Poll interval, in (possibly fractional) seconds - this image's BusyBox
# `sleep` is built with CONFIG_FLOAT_DURATION=y (see
# vendor/buildroot-x2000/package/busybox/busybox.config), so a sub-second
# value is safe to pass directly. 0.2s (200ms) is the chosen value: fast
# enough that a human touching the screen while it is asleep perceives the
# wake as immediate (a few hundred ms is well under the threshold where a
# human notices input lag), while staying far from a busy-loop - this is a
# real-time printer control system sharing the same CPU, and this daemon
# only ever does meaningful work (a sysfs read, occasionally a sysfs
# write) once every tick, the rest is sleeping. Named/overridable the same
# way NEBULAOS_CAMERA_IDLE_POLL_INTERVAL already is in this codebase's
# other background polling controller.
NEBULAOS_DISPLAY_SLEEP_WAKE_POLL_INTERVAL="${NEBULAOS_DISPLAY_SLEEP_WAKE_POLL_INTERVAL:-0.2}"

ndq_swc_log() {
	echo "nebulaos-display-sleep-wake-controller: $1" >&2
}

# ============================================================
# Config
# ============================================================

# Prints "polling" or "disabled" - reads touch_wake_mode from the
# persisted config via the shared library's own ndq_get_field(), never a
# second parser. Fails safe to "disabled" on anything missing/malformed -
# this watcher must never start its real loop work on a guess.
ndq_swc_requested_mode() {
	file="${1:-$NDQ_CONFIG_FILE}"
	mode=$(ndq_get_field "$file" touch_wake_mode 2>/dev/null)
	case "$mode" in
		polling) printf 'polling' ;;
		*) printf 'disabled' ;;
	esac
}

# GUI/service readiness mission (2026-10-09): the GUI sleep path (the
# display domain of nebulaos-osconfig, through /etc/nebulaos-backlight.sh)
# also needs this watcher, independently of the display-qualification config:
# it is the touch-wake path that keeps a GUI-initiated sleep recoverable when
# GuppyScreen or Moonraker is not responding. The display domain persists
# TOUCH_WAKE="1" in display.env; a missing file means not allowed.
: "${NDQ_DISPLAY_ENV:=/usr/data/nebulaos/display/display.env}"

ndq_swc_touch_wake_allowed() {
	[ "$(ndq_swc_requested_mode)" = "polling" ] && return 0
	grep -qx 'TOUCH_WAKE="1"' "$NDQ_DISPLAY_ENV" 2>/dev/null
}

# ============================================================
# Driver reads
# ============================================================

# Returns 0 (asleep) only when actual_brightness reads exactly 0; anything
# else, including an unreadable file, is "not asleep" - do nothing, the
# safe direction on any doubt. The backlight class device is registered by
# the controller; this default only applies when the library above was not
# sourced (tests).
: "${NDQ_BACKLIGHT_SYSFS:=/sys/class/backlight/nebulaos_backlight}"

#
# #41 (2026-12-08): every read here uses the shell's own `read`, never
# $(cat ...): the watcher ticks 5 times a second for as long as the printer
# runs, and each $(cat) is a fork + exec. The #41 freeze recordings show
# 20-90 new processes per second on NebulaOS (stock: next to none) and a
# short-lived process on CPU0 at the freeze far more often than its share of
# CPU time - so the polling loops must not start processes.
ndq_swc_backlight_is_asleep() {
	[ -r "$NDQ_BACKLIGHT_SYSFS/actual_brightness" ] || return 1
	_swc_v=
	{ read -r _swc_v || :; } 2>/dev/null < "$NDQ_BACKLIGHT_SYSFS/actual_brightness"
	[ "$_swc_v" = 0 ]
}

# Sets _swc_count to the touch driver's touch_down_count (empty if unknown);
# returns 1 if the sysfs attribute is missing or unreadable. An empty
# NDQ_TOUCH_SYSFS (no touch directory when the library was sourced) is
# re-resolved on each call, so a long-running watcher picks the directory up
# once it exists. No process is started once the directory is known.
ndq_swc_read_touch_count() {
	_swc_count=
	if [ -z "$NDQ_TOUCH_SYSFS" ] && command -v ndq_find_touch_sysfs >/dev/null 2>&1; then
		NDQ_TOUCH_SYSFS=$(ndq_find_touch_sysfs)
	fi
	[ -n "$NDQ_TOUCH_SYSFS" ] && [ -r "$NDQ_TOUCH_SYSFS/touch_down_count" ] || return 1
	{ read -r _swc_count || :; } 2>/dev/null < "$NDQ_TOUCH_SYSFS/touch_down_count"
	return 0
}

# Prints the touch driver's touch_down_count, or nothing (return 1) if the
# sysfs attribute is missing or unreadable (for tests and tools; the loop
# uses ndq_swc_read_touch_count directly).
ndq_swc_touch_down_count() {
	ndq_swc_read_touch_count || return 1
	[ -n "$_swc_count" ] && printf '%s\n' "$_swc_count"
	return 0
}

# Wakes the backlight: bl_power=0 (the kernel restores the kept brightness
# level); if brightness itself was 0, also sets 4 (full, safe-on). The only
# writes this watcher ever issues.
ndq_swc_wake() {
	if [ ! -w "$NDQ_BACKLIGHT_SYSFS/bl_power" ]; then
		ndq_swc_log "wake: $NDQ_BACKLIGHT_SYSFS/bl_power not present or not writable - cannot wake"
		return 1
	fi
	if printf '0' > "$NDQ_BACKLIGHT_SYSFS/bl_power" 2>/dev/null; then
		_swc_b=
		{ read -r _swc_b || :; } 2>/dev/null < "$NDQ_BACKLIGHT_SYSFS/brightness"
		[ "$_swc_b" = 0 ] && \
			printf '4' > "$NDQ_BACKLIGHT_SYSFS/brightness" 2>/dev/null
		ndq_swc_log "wake: cleared bl_power on $NDQ_BACKLIGHT_SYSFS"
		return 0
	fi
	ndq_swc_log "wake: write of bl_power on $NDQ_BACKLIGHT_SYSFS failed"
	return 1
}

# ============================================================
# One tick of the watch loop - pure enough to unit test: real side effects
# (the wake write) only happen via ndq_swc_wake, and the ONLY real-world
# read this performs is via ndq_swc_backlight_is_asleep/
# ndq_swc_touch_down_count, both of which read from overridable file-path
# variables - so tests can fake the entire kernel-facing surface with
# plain files in a temp sysfs tree, the same convention
# tests/nebulaos-display-qualified-tests.sh uses.
#
# ndq_swc_tick PREV_ASLEEP LAST_TOUCH_COUNT
#   PREV_ASLEEP: "yes" if the display was believed asleep as of the
#     previous tick, "no" otherwise (or on the very first tick ever).
#   LAST_TOUCH_COUNT: the touch_down_count observed the last time this
#     loop found the display asleep, or "-" if there is no baseline yet
#     (i.e. the previous tick was not asleep) - "-" is a sentinel, never a
#     real touch_down_count, which is always a plain non-negative integer.
#
# Prints "NEW_ASLEEP NEW_LAST_TOUCH_COUNT" (space-separated, same
# two-field convention as nebulaos_camera_idle_tick's own result) for the
# caller to carry into the next tick.
#
# ndq_swc_tick_vars is the same tick without a subshell: it leaves the
# result in SWC_ASLEEP / SWC_LAST (the loop uses it; #41: no process per
# tick). ndq_swc_tick prints it.
ndq_swc_tick_vars() {
	prev_asleep="$1"
	last_count="$2"

	if ! ndq_swc_backlight_is_asleep; then
		# Awake (or the backlight status is unreadable/uncertain, in which
		# case "do nothing" is the only safe choice anyway) - no need to
		# poll touch at all while awake, that is GuppyScreen's/the
		# backlight driver's own concern, not this watcher's. Always
		# reset the baseline here so a stale pre-sleep touch count can
		# never survive into the next asleep period and cause an instant
		# false wake.
		SWC_ASLEEP=no SWC_LAST=-
		return 0
	fi

	ndq_swc_read_touch_count
	current_count=$_swc_count
	[ -n "$current_count" ] || current_count="-"

	if [ "$prev_asleep" != "yes" ]; then
		# Just transitioned into asleep (or this is the very first tick
		# this loop has ever observed the display asleep) - establish the
		# baseline WITHOUT waking. A touch that happened before or during
		# the transition into sleep must never be mistaken for a NEW
		# touch that should wake it back up.
		SWC_ASLEEP=yes SWC_LAST=$current_count
		return 0
	fi

	# Already asleep as of the previous tick too - a real increase in
	# touch_down_count since then is a genuine new touch-down while
	# asleep, and is the one and only condition that wakes the display.
	if [ "$current_count" != "-" ] && [ "$last_count" != "-" ] \
		&& ndq_is_uint "$current_count" && ndq_is_uint "$last_count" \
		&& [ "$current_count" -gt "$last_count" ]; then
		ndq_swc_wake
	fi
	SWC_ASLEEP=yes SWC_LAST=$current_count
}

ndq_swc_tick() {
	ndq_swc_tick_vars "$1" "$2"
	printf '%s %s' "$SWC_ASLEEP" "$SWC_LAST"
}

# ============================================================
# Waiting without a process (#41)
# ============================================================
#
# `sleep` is a separate process: at 5 ticks per second that alone was 5
# processes per second. ndq_swc_wait_init opens a FIFO read-write on fd 9
# and unlinks it; nothing ever writes to it and, held open for writing by
# this shell itself, it never reaches end-of-file - so `read -t` on it
# simply times out. This BusyBox has CONFIG_FEATURE_SH_READ_FRAC=y
# (fractional -t), and its read polls, so a TERM still interrupts the wait
# and runs the trap at once. Without the FIFO (mkfifo/open failed) the
# loop falls back to `sleep`. The first FIFO wait checks that it really
# waited (ndq_swc_wait); if not, the loop falls back to `sleep` as well.
SWC_WAIT_FD=
SWC_WAIT_OK=
ndq_swc_wait_init() {
	SWC_WAIT_OK=
	_swc_dir="${NEBULAOS_SWC_RUN_DIR:-/run/nebulaos}"
	_swc_fifo="$_swc_dir/display-sleep-wake.$$.fifo"
	mkdir -p "$_swc_dir" 2>/dev/null
	rm -f "$_swc_fifo" 2>/dev/null
	mkfifo -m 600 "$_swc_fifo" 2>/dev/null || return 1
	# `command` keeps a failed open from ending the shell (exec is a
	# special builtin). The 2>/dev/null sits on a group around it: on the
	# exec itself it would stay in force, like the fd 9 redirection, and
	# silence this shell's stderr for good.
	{ command exec 9<>"$_swc_fifo"; } 2>/dev/null && SWC_WAIT_FD=9
	rm -f "$_swc_fifo" 2>/dev/null
	[ -n "$SWC_WAIT_FD" ]
}

# Centiseconds since boot in _swc_cs (/proc/uptime has two decimals), empty
# when it cannot be read. Shell builtins only.
ndq_swc_uptime_cs() {
	_swc_cs=
	_swc_u=
	{ read -r _swc_u _swc_rest || :; } 2>/dev/null < "${NEBULAOS_SWC_UPTIME:-/proc/uptime}"
	case "$_swc_u" in
		*[!0-9.]*|*.*.*) return 1 ;;
		[0-9]*.[0-9][0-9]) ;;
		*) return 1 ;;
	esac
	_swc_cs=${_swc_u%.*}${_swc_u#*.}
	while :; do
		case "$_swc_cs" in
			0?*) _swc_cs=${_swc_cs#0} ;;
			*) return 0 ;;
		esac
	done
}

# The first FIFO wait checks that `read -t` really waited. A BusyBox built
# without CONFIG_FEATURE_SH_READ_FRAC refuses "0.2" at once (status 2), and a
# wait that returns at once would spin a CPU. If the read was refused, came
# back in under 30 ms, or the time cannot be read, the FIFO is closed and
# every wait from then on is a `sleep`, as before #41 (one log line).
# Runs under BusyBox ash on the printer, never dash: `read -t` is an ash
# builtin there, and the first wait checks that it really waited.
# shellcheck disable=SC3045
ndq_swc_wait() {
	if [ -n "$SWC_WAIT_FD" ]; then
		if [ -n "$SWC_WAIT_OK" ]; then
			read -r -t "$1" _swc_none <&9 2>/dev/null
			return 0
		fi
		ndq_swc_uptime_cs
		_swc_t0=$_swc_cs
		read -r -t "$1" _swc_none <&9 2>/dev/null
		_swc_rc=$?
		ndq_swc_uptime_cs
		if [ "$_swc_rc" != 2 ] && [ -n "$_swc_t0" ] && [ -n "$_swc_cs" ] \
			&& [ $((_swc_cs - _swc_t0)) -ge 3 ]; then
			SWC_WAIT_OK=1
			return 0
		fi
		SWC_WAIT_FD=
		{ command exec 9<&-; } 2>/dev/null
		ndq_swc_log "read -t $1 did not wait (status $_swc_rc) - falling back to sleep (one process per tick)"
		# stderr is /dev/null under start-stop-daemon -b: syslog too (once)
		logger -t nebulaos-display-sleep-wake "read -t $1 did not wait (status $_swc_rc) - falling back to sleep" 2>/dev/null
	fi
	sleep "$1"
}

# A poll interval `read -t` and `sleep` both accept and that is not zero: a
# plain decimal number of seconds. Anything else would make the wait return
# at once and the loop spin a CPU, so the loop falls back to 0.2.
ndq_swc_valid_interval() {
	case "$1" in
		''|.|*[!0-9.]*|*.*.*) return 1 ;;
		*[1-9]*) return 0 ;;
	esac
	return 1
}

# ============================================================
# The real, long-running loop.
# ============================================================
#
# No-op by construction whenever touch_wake_mode is not "polling" in the
# persisted config - checked once at loop entry (the same config this
# process would have been started under; if the config changes later, the
# next boot/apply picks that up, matching every other config-gated
# controller in this codebase, none of which hot-reload their own
# config).
#
# On TERM/INT (graceful stop, e.g. S98's own stop(), or a normal shutdown)
# - if currently believed asleep, wakes the display once as a safety net
# before exiting, so the display's state never depends on this watcher
# process continuing to run. Mirrors nebulaos_camera_idle_run_loop's own
# already-established "always resume/wake on the way out" trap - SIGKILL
# cannot be trapped, an already-accepted, already-documented limitation of
# that same existing pattern.
ndq_swc_run_loop() {
	if ! ndq_swc_touch_wake_allowed; then
		ndq_swc_log "touch_wake_mode is not 'polling' in the persisted config and display.env does not allow touch-wake - nothing to watch, exiting"
		return 0
	fi

	asleep="no"
	last_count="-"

	trap '
		if [ "$asleep" = "yes" ]; then
			ndq_swc_log "stopping - display currently believed asleep, waking as a safety net so display state never depends on this watcher continuing to run"
			ndq_swc_wake || true
		fi
		exit 0
	' TERM INT

	if ! ndq_swc_valid_interval "$NEBULAOS_DISPLAY_SLEEP_WAKE_POLL_INTERVAL"; then
		ndq_swc_log "poll interval '$NEBULAOS_DISPLAY_SLEEP_WAKE_POLL_INTERVAL' is not a positive number of seconds - using 0.2"
		NEBULAOS_DISPLAY_SLEEP_WAKE_POLL_INTERVAL=0.2
	fi
	ndq_swc_wait_init || ndq_swc_log "no wait FIFO - falling back to sleep (one process per tick)"

	while true; do
		ndq_swc_tick_vars "$asleep" "$last_count"
		asleep=$SWC_ASLEEP
		last_count=$SWC_LAST
		ndq_swc_wait "$NEBULAOS_DISPLAY_SLEEP_WAKE_POLL_INTERVAL"
	done
}
