#!/usr/bin/env bash
set -Eeuo pipefail

# Phosh (touch shell) for the GameForce Ace, on an Arch Linux ARM card made by build-gameforce-ace-arch.sh.
# Run on the Ace as root (sudo). Needs network for the package install. Safe to run again.

readonly PACKAGES=(phosh phoc squeekboard iio-sensor-proxy greetd)
# The Goodix controller reports a landscape frame, but phoc rotates touch by the output rotation as well.
readonly TOUCH_MATRIX_A="0 -1 1 1 0 0"
readonly TOUCH_MATRIX_B="0 1 0 -1 0 1"
# The accelerometer is mounted turned 180 degrees about Z relative to the panel.
readonly SENSOR_MATRIX="-1, 0, 0; 0, -1, 0; 0, 0, 1"

# ACE_SETUP_ROOT is only for testing: write the files under another root and skip packages, services and the device check.
root="${ACE_SETUP_ROOT:-}"

die() {
	printf 'Error: %s\n' "$*" >&2
	exit 1
}

usage() {
	cat <<'EOF'
Usage: sudo ./setup-gameforce-ace-phosh.sh [--user NAME] [--touch a|b|off] [--scale N|off] [--keep-lock] [--undo]

  --user NAME   Account that is logged in to Phosh automatically (default: the user who ran sudo).
  --touch a|b   Touch rotation rule for kernels before 7.3.6 only (a for the old swapped touch axes, b the other way).
                Default off: kernel 7.3.6 and later report the touchscreen correctly and need no rule.
  --scale N     Phosh interface scale on the 1080x1920 panel (default 2; 1.5 is smaller). off keeps the packaged default.
  --keep-lock   Keep the Phosh lock screen and its password prompt (it is turned off by default).
  --undo        Remove everything this script installed (packages are left alone).

Installs Phosh, its compositor and keyboard, starts it at boot through greetd, and sets up screen rotation from
the accelerometer, touch orientation and the no-lock option. Reboot afterwards.
EOF
}

user=""
touch_mode="off"
scale="2"
keep_lock=0
undo=0
while (($#)); do
	case "$1" in
	--user)
		user=${2:?--user needs a name}
		shift 2
		;;
	--touch)
		touch_mode=${2:?--touch needs a, b or off}
		shift 2
		;;
	--scale)
		scale=${2:?--scale needs a number or off}
		shift 2
		;;
	--keep-lock)
		keep_lock=1
		shift
		;;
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
[[ "$touch_mode" =~ ^(a|b|off)$ ]] || die "--touch must be a, b or off."
[[ "$scale" == off || "$scale" =~ ^[1-4](\.[0-9]+)?$ ]] || die "--scale must be a number from 1 to 4, or off."

wrapper="$root/usr/local/bin/start-phosh"
greetd_config="$root/etc/greetd/config.toml"
phoc_ini="$root/etc/phosh/phoc.ini"
sensor_rule="$root/etc/udev/rules.d/61-ace-sensor.rules"
touch_rule="$root/etc/udev/rules.d/62-ace-touch.rules"
dconf_profile="$root/etc/dconf/profile/user"
dconf_defaults="$root/etc/dconf/db/local.d/00-ace-nolock"
unlock_dropin="$root/etc/systemd/user/mobi.phosh.Shell.service.d/unlocked.conf"

if [[ -z "$root" ]]; then
	[[ $EUID -eq 0 ]] || die "Run this as root: sudo $0"
	grep -aq 'gameforce,ace' /proc/device-tree/compatible || die "This is not a GameForce Ace; refusing to continue."
fi

reload_udev() {
	[[ -n "$root" ]] || {
		udevadm control --reload
		udevadm trigger --subsystem-match=input --subsystem-match=iio --action=change
	}
}

if ((undo)); then
	[[ -n "$root" ]] || systemctl disable greetd.service 2>/dev/null || true
	rm -f "$wrapper" "$sensor_rule" "$touch_rule" "$dconf_defaults" "$unlock_dropin"
	[[ ! -e "$greetd_config.orig" ]] || mv -f "$greetd_config.orig" "$greetd_config"
	rm -f "$phoc_ini"
	[[ ! -e "$phoc_ini.orig" ]] || mv -f "$phoc_ini.orig" "$phoc_ini"
	[[ -n "$root" ]] || dconf update
	reload_udev
	printf 'Removed. Reboot to get the text login back.\n'
	exit 0
fi

if [[ -z "$user" ]]; then
	user="${SUDO_USER:-}"
fi
[[ -n "$user" && "$user" != root ]] || die "Say which user to log in with --user NAME (not root)."
id "$user" >/dev/null 2>&1 || die "No such user: $user"

if [[ -z "$root" ]]; then
	printf 'Installing packages: %s\n' "${PACKAGES[*]}"
	attempt=0
	until pacman -S --needed --noconfirm "${PACKAGES[@]}"; do
		attempt=$((attempt + 1))
		((attempt < 3)) || die "pacman failed three times."
	done
	for needed in /usr/bin/phosh-session /usr/share/wayland-sessions/phosh.desktop /usr/lib/systemd/system/greetd.service; do
		[[ -e "$needed" ]] || die "Missing $needed after the install."
	done
fi

install -d "$(dirname "$wrapper")" "$(dirname "$greetd_config")" "$(dirname "$sensor_rule")"

# phoc must draw on the panel's DRM device and render on the GPU's; their numbering is not fixed, so find them by driver.
cat >"$wrapper" <<'EOF'
#!/bin/sh
export XDG_SESSION_TYPE=wayland
export XDG_CURRENT_DESKTOP="Phosh:GNOME"
for dev in /sys/class/drm/card[0-9]; do
	[ "$(basename "$(readlink -f "$dev/device/driver")")" = rockchip-drm ] && export WLR_DRM_DEVICES="/dev/dri/${dev##*/}"
done
for dev in /sys/class/drm/renderD*; do
	[ "$(basename "$(readlink -f "$dev/device/driver")")" = panthor ] && export WLR_RENDER_DRM_DEVICE="/dev/dri/${dev##*/}"
done
exec phosh-session
EOF
chmod 755 "$wrapper"

# greetd runs the automatic login once per boot; the default session is a plain text login for when you log out.
[[ -e "$greetd_config" && ! -e "$greetd_config.orig" ]] && cp "$greetd_config" "$greetd_config.orig"
cat >"$greetd_config" <<EOF
[terminal]
vt = 1

[initial_session]
command = "/usr/local/bin/start-phosh"
user = "$user"

[default_session]
command = "agreety --cmd /bin/bash"
user = "greeter"
EOF

# phosh-session reads /etc/phosh/phoc.ini in place of the packaged one; DSI-1 is the Ace's panel.
if [[ "$scale" == off ]]; then
	rm -f "$phoc_ini"
else
	install -d "$(dirname "$phoc_ini")"
	[[ -e "$phoc_ini" && ! -e "$phoc_ini.orig" ]] && cp "$phoc_ini" "$phoc_ini.orig"
	printf '[output:DSI-1]\nscale = %s\n' "$scale" >"$phoc_ini"
fi

cat >"$sensor_rule" <<EOF
SUBSYSTEM=="iio", KERNEL=="iio:device*", ATTR{name}=="mpu6880", ENV{ACCEL_MOUNT_MATRIX}="$SENSOR_MATRIX"
EOF

case "$touch_mode" in
a) touch_matrix=$TOUCH_MATRIX_A ;;
b) touch_matrix=$TOUCH_MATRIX_B ;;
off) touch_matrix="" ;;
esac
if [[ -n "$touch_matrix" ]]; then
	cat >"$touch_rule" <<EOF
ACTION=="add|change", SUBSYSTEM=="input", KERNEL=="event*", ENV{ID_INPUT_TOUCHSCREEN}=="1", ENV{LIBINPUT_CALIBRATION_MATRIX}="$touch_matrix"
EOF
else
	rm -f "$touch_rule"
fi

if ((keep_lock)); then
	rm -f "$dconf_defaults" "$unlock_dropin"
else
	install -d "$(dirname "$dconf_profile")" "$(dirname "$dconf_defaults")" "$(dirname "$unlock_dropin")"
	[[ -e "$dconf_profile" ]] || printf 'user-db:user\nsystem-db:local\n' >"$dconf_profile"
	grep -q 'system-db:local' "$dconf_profile" || printf 'system-db:local\n' >>"$dconf_profile"
	cat >"$dconf_defaults" <<'EOF'
[mobi/phosh/shell/lockscreen]
require-unlock=false

[org/gnome/desktop/screensaver]
lock-enabled=false
lock-delay=uint32 0
EOF
	printf '[Service]\nExecStart=\nExecStart=/usr/lib/phosh/phosh --unlocked\n' >"$unlock_dropin"
fi

if [[ -z "$root" ]]; then
	dconf update
	reload_udev
	systemctl enable greetd.service
fi

printf '\nDone. Phosh starts for "%s" at the next boot (touch: %s, lock screen: %s).\n' "$user" "$touch_mode" "$( ((keep_lock)) && echo kept || echo off)"
printf 'Reboot now. If taps land in the wrong place, try --touch a (kernels before 7.3.6) or --touch b.\n'
printf 'To apply a change without rebooting: sudo rm -f /run/greetd.run && sudo systemctl restart greetd (greetd only starts the automatic login once per boot).\n'
printf 'To remove everything: sudo %s --undo\n' "$0"
