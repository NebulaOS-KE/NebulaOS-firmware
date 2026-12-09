#!/bin/sh
# NebulaOS Wi-Fi radio power save (802.11 power save of the Cypress
# CYW43438, mainline brcmfmac). Left alone, it is ON: the kernel default
# (CONFIG_CFG80211_DEFAULT_PS=y) plus the chip firmware's PM_FAST mode.
# brcmfmac has no module parameter for it; the control is the standard
# nl80211/iw `set power_save` path.
#
# Not the same as the SDIO BUS sleep between the processor and the chip:
# that one is off since 1.0.2 (etc/udev/rules.d/60-nebulaos-no-sleep.rules).
#
# DEFAULT SINCE 1.0.6 (decided 2026-12-09): power save OFF (P1). It was a
# marker-only experiment since 2026-07-31 (pre-qualification Phase A5,
# docs/NEBULAOS_CAMERA_USB_RT_SOURCE_ANALYSIS.md sec 18.8/18.17). The July
# A/B (docs/NEBULAOS_WIFI_CAMERA_RT_LIVE_QUALIFICATION_REPORT.md, Phase B4)
# measured less network lag with it off: ping P95 20.3 -> 14.1 ms, P99
# 31.4 -> 25.9 ms, same median, no loss either way. A #41 reporter also saw
# a smoother camera stream with it off. Cost: a little more power in the
# Wi-Fi chip (not measured; the printer runs from mains). It is not shown to
# be the #41 freeze cause: no Wi-Fi work or SDIO transfer was in progress at
# any recorded freeze.
#
# Modes (marker file below, persistent partition):
#   P1 (the default: no marker, or anything but P0 in it) -
#       `iw dev wlan0 set power_save off` at every boot (S01wifi, before
#       wpa_supplicant starts).
#   P0 - no override: the default above, power save on. The way back.
# /usr/libexec/nebulaos-wifi-power-save {status|off|on|verify} changes the
# marker and applies it at once.

NEBULAOS_WIFI_PS_MARKER="${NEBULAOS_WIFI_PS_MARKER:-/usr/data/nebulaos/maintenance/wifi-power-save-mode}"

# Prints the currently-requested mode (P0 or P1): P0 only when the marker
# says exactly P0, otherwise P1 - an absent, empty or unrecognized marker
# falls back to the default (power save off).
nebulaos_wifi_ps_requested_mode() {
	marker="${1:-$NEBULAOS_WIFI_PS_MARKER}"
	if [ -f "$marker" ]; then
		mode=$(cat "$marker" 2>/dev/null)
		case "$mode" in
			P0) printf 'P0'; return 0 ;;
		esac
	fi
	printf 'P1'
}

# Prints the real, currently-effective power-save state for an interface,
# as reported by the kernel itself (not just the requested marker) - "on",
# "off", or "unknown" if the interface doesn't exist or iw can't be run.
nebulaos_wifi_ps_effective_state() {
	iface="${1:-wlan0}"
	out=$(iw dev "$iface" get power_save 2>/dev/null) || {
		printf 'unknown'
		return 1
	}
	case "$out" in
		*"Power save: on"*) printf 'on' ;;
		*"Power save: off"*) printf 'off' ;;
		*) printf 'unknown'; return 1 ;;
	esac
}

# Applies the requested mode to the given interface. Idempotent (safe to
# call every boot, and safe to call more than once per boot) - never
# blocks: `iw` either returns promptly or this function's own caller is
# expected to not depend on its exit code for anything boot-critical.
# Logs success/failure either way, never blocks boot on either outcome.
nebulaos_wifi_ps_apply() {
	iface="${1:-wlan0}"
	requested=$(nebulaos_wifi_ps_requested_mode)
	case "$requested" in
		P0)
			echo "nebulaos-wifi-power-save: P0 (marker) - no override, power save stays at the default (on) on $iface"
			return 0
			;;
		*)
			if iw dev "$iface" set power_save off 2>/dev/null; then
				echo "nebulaos-wifi-power-save: P1 (default) applied - power_save off on $iface"
				return 0
			fi
			echo "nebulaos-wifi-power-save: P1 (default) but 'iw dev $iface set power_save off' failed - power save stays at the default (on)" >&2
			return 1
			;;
	esac
}
