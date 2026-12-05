#!/usr/bin/env bash
set -Eeuo pipefail

# One Xbox-style gamepad for the GameForce Ace. The kernel exposes the buttons, sticks and triggers as three separate
# devices (the triggers as odd HAT axes), so browsers and games see split or missing controls. A small service merges
# them into a single "Microsoft X-Box 360 pad" and hides the raw devices.
# Run on the Ace as root (sudo). Needs network for the package install. Safe to run again.

readonly PACKAGES=(python-evdev)

# ACE_SETUP_ROOT is only for testing: write the files under another root and skip packages, services and the device check.
root="${ACE_SETUP_ROOT:-}"

die() {
	printf 'Error: %s\n' "$*" >&2
	exit 1
}

usage() {
	cat <<'EOF'
Usage: sudo ./setup-gameforce-ace-gamepad.sh [--undo]

  --undo   Remove the service, the udev rule and the daemon (python-evdev is left installed).

Installs a service that merges the Ace's gpio-keys, adc-joystick and adc-trigger devices into one standard gamepad
(sticks, analog triggers L2/R2, D-pad, buttons) and hides the raw devices. It starts at boot and is also started now.
EOF
}

undo=0
while (($#)); do
	case "$1" in
	--undo)
		undo=1
		shift
		;;
	-h | --help)
		usage
		exit 0
		;;
	*) die "Unknown argument: $1" ;;
	esac
done

daemon="$root/usr/local/bin/ace-gamepad"
unit="$root/etc/systemd/system/ace-gamepad.service"
rule="$root/etc/udev/rules.d/70-ace-gamepad.rules"
modules="$root/etc/modules-load.d/ace-gamepad.conf"

if [[ -z "$root" ]]; then
	[[ $EUID -eq 0 ]] || die "Run this as root: sudo $0"
	grep -aq 'gameforce,ace' /proc/device-tree/compatible || die "This is not a GameForce Ace; refusing to continue."
fi

reload_udev() {
	[[ -n "$root" ]] || {
		udevadm control --reload
		udevadm trigger --subsystem-match=input --action=change
	}
}

if ((undo)); then
	if [[ -z "$root" ]]; then
		systemctl disable --now ace-gamepad.service 2>/dev/null || true
	fi
	rm -f "$daemon" "$unit" "$rule" "$modules"
	[[ -n "$root" ]] || systemctl daemon-reload
	reload_udev
	printf 'Removed. The raw gamepad devices are visible again.\n'
	exit 0
fi

if [[ -z "$root" ]]; then
	printf 'Installing packages: %s\n' "${PACKAGES[*]}"
	attempt=0
	until pacman -S --needed --noconfirm "${PACKAGES[@]}"; do
		attempt=$((attempt + 1))
		((attempt < 3)) || die "pacman failed three times."
	done
fi

install -d "$(dirname "$daemon")" "$(dirname "$unit")" "$(dirname "$rule")" "$(dirname "$modules")"

cat >"$daemon" <<'PYEOF'
#!/usr/bin/env python3
"""Merge the GameForce Ace's gpio-keys, adc-joystick and adc-trigger into one Xbox 360 style gamepad."""
import select
import sys
import time

import evdev
from evdev import AbsInfo, UInput
from evdev import ecodes as e

STICK_DEADZONE = 0.06
TRIGGER_DEADZONE = 0.03
# Vertical stick axes are reversed on this hardware relative to the standard layout.
INVERT = {e.ABS_X: False, e.ABS_Y: True, e.ABS_RX: False, e.ABS_RY: True}
# ABS_HAT2X is the left trigger and ABS_HAT2Y the right one unless swapped here.
SWAP_TRIGGERS = False

BUTTONS = [e.BTN_SOUTH, e.BTN_EAST, e.BTN_NORTH, e.BTN_WEST, e.BTN_TL, e.BTN_TR,
           e.BTN_SELECT, e.BTN_START, e.BTN_MODE, e.BTN_THUMBL, e.BTN_THUMBR]
DPAD = {e.BTN_DPAD_UP: (e.ABS_HAT0Y, -1), e.BTN_DPAD_DOWN: (e.ABS_HAT0Y, 1),
        e.BTN_DPAD_LEFT: (e.ABS_HAT0X, -1), e.BTN_DPAD_RIGHT: (e.ABS_HAT0X, 1)}


def find(name):
    while True:
        for path in evdev.list_devices():
            dev = evdev.InputDevice(path)
            if dev.name == name:
                return dev
            dev.close()
        print("waiting for %s" % name, file=sys.stderr, flush=True)
        time.sleep(1)


def stick(value, centre, low, high, invert):
    span = (high - centre) if value >= centre else (centre - low)
    x = (value - centre) / span if span else 0.0
    x = max(-1.0, min(1.0, x))
    if abs(x) < STICK_DEADZONE:
        return 0
    x = (abs(x) - STICK_DEADZONE) / (1 - STICK_DEADZONE) * (1 if x > 0 else -1)
    return int(-x * 32767 if invert else x * 32767)


def main():
    keys = find("gpio-keys")
    sticks = find("adc-joystick")
    triggers = find("adc-trigger")

    abs_caps = [(c, AbsInfo(0, -32768, 32767, 16, 128, 0)) for c in (e.ABS_X, e.ABS_Y, e.ABS_RX, e.ABS_RY)]
    abs_caps += [(c, AbsInfo(0, 0, 255, 0, 0, 0)) for c in (e.ABS_Z, e.ABS_RZ)]
    abs_caps += [(c, AbsInfo(0, -1, 1, 0, 0, 0)) for c in (e.ABS_HAT0X, e.ABS_HAT0Y)]
    ui = UInput({e.EV_KEY: BUTTONS, e.EV_ABS: abs_caps}, name="Microsoft X-Box 360 pad",
                vendor=0x045E, product=0x028E, version=0x0110, bustype=e.BUS_USB)
    # Grabbing hides the raw devices from games and browsers; the board's KEY_HOME still has to reach the desktop.
    home_ui = UInput({e.EV_KEY: [e.KEY_HOME]}, name="ace-gamepad-home")
    for raw in (keys, sticks, triggers):
        raw.grab()

    # Sticks rest slightly off centre on this hardware, so centre on the values seen at start-up.
    stick_info = {c: info for c, info in sticks.capabilities()[e.EV_ABS]}
    centre = {c: i.value for c, i in stick_info.items()}
    for c, v in centre.items():
        if abs(v - (stick_info[c].min + stick_info[c].max) / 2) > 600:
            centre[c] = (stick_info[c].min + stick_info[c].max) // 2
    # The triggers read high at rest and fall when pressed.
    trig_info = {c: info for c, info in triggers.capabilities()[e.EV_ABS]}
    rest = {c: i.value for c, i in trig_info.items()}
    trig_out = {e.ABS_HAT2X: e.ABS_Z, e.ABS_HAT2Y: e.ABS_RZ}
    if SWAP_TRIGGERS:
        trig_out = {e.ABS_HAT2X: e.ABS_RZ, e.ABS_HAT2Y: e.ABS_Z}
    hat = {e.ABS_HAT0X: 0, e.ABS_HAT0Y: 0}

    sources = {d.fd: d for d in (keys, sticks, triggers)}
    print("ace-gamepad running; stick centres %s trigger rest %s" % (centre, rest), flush=True)
    while True:
        ready, _, _ = select.select(list(sources), [], [])
        for fd in ready:
            dev = sources[fd]
            for ev in dev.read():
                if dev is keys and ev.type == e.EV_KEY:
                    if ev.code in BUTTONS:
                        ui.write(e.EV_KEY, ev.code, ev.value)
                    elif ev.code in DPAD:
                        axis, sign = DPAD[ev.code]
                        hat[axis] = sign if ev.value else 0
                        ui.write(e.EV_ABS, axis, hat[axis])
                    elif ev.code == e.KEY_HOME:
                        home_ui.write(e.EV_KEY, e.KEY_HOME, ev.value)
                        home_ui.syn()
                elif dev is sticks and ev.type == e.EV_ABS and ev.code in stick_info:
                    info = stick_info[ev.code]
                    ui.write(e.EV_ABS, ev.code, stick(ev.value, centre[ev.code], info.min, info.max, INVERT[ev.code]))
                elif dev is triggers and ev.type == e.EV_ABS and ev.code in trig_out:
                    rest[ev.code] = max(rest[ev.code], ev.value)
                    span = rest[ev.code] - trig_info[ev.code].min
                    t = max(0.0, min(1.0, (rest[ev.code] - ev.value) / span)) if span > 0 else 0.0
                    ui.write(e.EV_ABS, trig_out[ev.code], 0 if t < TRIGGER_DEADZONE else int(t * 255))
            ui.syn()


if __name__ == "__main__":
    main()
PYEOF
chmod 755 "$daemon"

cat >"$unit" <<'EOF'
[Unit]
Description=Merge the Ace's gamepad inputs into one Xbox-style controller

[Service]
ExecStart=/usr/local/bin/ace-gamepad
Restart=on-failure
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF

# Without ID_INPUT_JOYSTICK, browsers and SDL ignore the raw devices; the merged pad is the only one they list.
cat >"$rule" <<'EOF'
ACTION=="add|change", SUBSYSTEM=="input", ATTRS{name}=="gpio-keys|adc-joystick|adc-trigger", ENV{ID_INPUT_JOYSTICK}=""
EOF

printf 'uinput\n' >"$modules"

if [[ -z "$root" ]]; then
	modprobe uinput
	reload_udev
	systemctl daemon-reload
	systemctl enable ace-gamepad.service
	systemctl restart ace-gamepad.service
fi

printf '\nDone. The merged gamepad "Microsoft X-Box 360 pad" is running now and starts at every boot.\n'
printf 'To remove it: sudo %s --undo\n' "$0"
