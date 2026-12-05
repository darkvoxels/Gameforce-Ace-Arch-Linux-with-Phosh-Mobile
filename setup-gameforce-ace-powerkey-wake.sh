#!/usr/bin/env bash
set -Eeuo pipefail

# Lets the power button wake the GameForce Ace from suspend. The RK806 PMIC raises the power-key interrupt, but the kernel
# never arms that interrupt as a wake source, so after a deep suspend only plugging in the charger (USB-C) wakes the Ace.
# This installs a tiny DKMS module that arms it, so it is rebuilt on every kernel update.
# Run on the Ace as root (sudo). Needs network for the package install. Safe to run again.

readonly PACKAGES=(dkms gcc make linux-aarch64-headers)
readonly DKMS_NAME=ace-pmic-wake
readonly DKMS_VERSION=1.0

# ACE_SETUP_ROOT is only for testing: write the files under another root and skip packages, DKMS and the device check.
root="${ACE_SETUP_ROOT:-}"

die() {
	printf 'Error: %s\n' "$*" >&2
	exit 1
}

usage() {
	cat <<'EOF'
Usage: sudo ./setup-gameforce-ace-powerkey-wake.sh [--undo]

  --undo   Remove the module and its DKMS package (the DKMS and compiler packages are left installed).

Installs a module that arms the PMIC interrupt as a wake source, loads it at boot and loads it now.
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

src="$root/usr/src/$DKMS_NAME-$DKMS_VERSION"
modules="$root/etc/modules-load.d/$DKMS_NAME.conf"

if [[ -z "$root" ]]; then
	[[ $EUID -eq 0 ]] || die "Run this as root: sudo $0"
	grep -aq 'gameforce,ace' /proc/device-tree/compatible || die "This is not a GameForce Ace; refusing to continue."
fi

if ((undo)); then
	if [[ -z "$root" ]]; then
		rmmod "$DKMS_NAME" 2>/dev/null || true
		dkms remove "$DKMS_NAME/$DKMS_VERSION" --all 2>/dev/null || true
	fi
	rm -rf "$src"
	rm -f "$modules"
	printf 'Removed. After a suspend the power button may no longer wake the Ace; plugging in the charger does.\n'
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

install -d "$src" "$(dirname "$modules")"
cat >"$src/$DKMS_NAME.c" <<'EOF'
// SPDX-License-Identifier: GPL-2.0
/* Arms the RK806 PMIC interrupt as a system wake source so the power key can wake the Ace from suspend. */
#include <linux/interrupt.h>
#include <linux/module.h>
#include <linux/of.h>
#include <linux/of_irq.h>

static int pmic_irq;

static int __init ace_pmic_wake_init(void)
{
	struct device_node *np = of_find_compatible_node(NULL, NULL, "rockchip,rk806");
	int ret;

	if (!np)
		return -ENODEV;
	pmic_irq = of_irq_get(np, 0);
	of_node_put(np);
	if (pmic_irq <= 0)
		return pmic_irq ? pmic_irq : -ENODEV;
	ret = enable_irq_wake(pmic_irq);
	if (ret)
		pmic_irq = 0;
	return ret;
}

static void __exit ace_pmic_wake_exit(void)
{
	if (pmic_irq)
		disable_irq_wake(pmic_irq);
}

module_init(ace_pmic_wake_init);
module_exit(ace_pmic_wake_exit);

MODULE_DESCRIPTION("Arm the RK806 PMIC IRQ as a wake source");
MODULE_LICENSE("GPL");
EOF
printf 'obj-m += %s.o\n' "$DKMS_NAME" >"$src/Makefile"
cat >"$src/dkms.conf" <<EOF
PACKAGE_NAME="$DKMS_NAME"
PACKAGE_VERSION="$DKMS_VERSION"
AUTOINSTALL="yes"
BUILT_MODULE_NAME[0]="$DKMS_NAME"
DEST_MODULE_LOCATION[0]="/updates/dkms"
EOF
printf '%s\n' "$DKMS_NAME" >"$modules"

if [[ -z "$root" ]]; then
	dkms remove "$DKMS_NAME/$DKMS_VERSION" --all 2>/dev/null || true
	dkms install "$DKMS_NAME/$DKMS_VERSION"
	rmmod "$DKMS_NAME" 2>/dev/null || true
	modprobe "$DKMS_NAME"
	irq=$(grep -E 'rk806$' /proc/interrupts | head -n 1 | cut -d: -f1 | tr -d ' ')
	[[ -n "$irq" && "$(cat "/sys/kernel/irq/$irq/wakeup")" == enabled ]] || die "The PMIC interrupt is not armed as a wake source."
fi

printf '\nDone. The power button now wakes the Ace from suspend (loaded at every boot, rebuilt on kernel updates).\n'
printf 'To remove it: sudo %s --undo\n' "$0"
