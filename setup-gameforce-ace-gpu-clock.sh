#!/usr/bin/env bash
set -Eeuo pipefail

# Full-speed GPU for the GameForce Ace. The GPU's top step is 1000 MHz, but the mainline kernel's clock tree cannot
# produce 1000 MHz, so that step really ran at 850 MHz. A tiny DKMS module raises the one PLL only the GPU uses (NPLL)
# to 1000 MHz, and a udev rule keeps the GPU at its top step (governor "performance") so there is no ramp-up lag.
# Run on the Ace as root (sudo). Needs network for the package install. Safe to run again.

readonly PACKAGES=(dkms gcc make linux-aarch64-headers)
readonly DKMS_NAME=ace-gpu-clock
readonly DKMS_VERSION=1.0
readonly GPU_DEVFREQ=fb000000.gpu
readonly NPLL_HZ=1000000000

# ACE_SETUP_ROOT writes the files under another root and skips packages, DKMS and the device check.
# build-gameforce-ace-arch.sh uses it to put them on a new card; it is also how the script is tested.
root="${ACE_SETUP_ROOT:-}"

die() {
	printf 'Error: %s\n' "$*" >&2
	exit 1
}

usage() {
	cat <<'EOF'
Usage: sudo ./setup-gameforce-ace-gpu-clock.sh [--undo]

  --undo   Remove the module, its DKMS package and the governor rule, and go back to 850 MHz and the on-demand governor
           (the DKMS and compiler packages are left installed).

Makes the GPU's 1000 MHz step run at a real 1000 MHz and keeps the GPU at that step. Applied now and at every boot.
The GPU then draws more power when idle.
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
softdep="$root/etc/modprobe.d/$DKMS_NAME.conf"
rule="$root/etc/udev/rules.d/71-ace-gpu-governor.rules"
gpu="/sys/class/devfreq/$GPU_DEVFREQ"

if [[ -z "$root" ]]; then
	[[ $EUID -eq 0 ]] || die "Run this as root: sudo $0"
	grep -aq 'gameforce,ace' /proc/device-tree/compatible || die "This is not a GameForce Ace; refusing to continue."
	[[ -d "$gpu" ]] || die "No GPU frequency device at $gpu."
fi

# The module refuses to touch NPLL while the GPU is clocked from it, which is only at the top step.
with_gpu_off_npll() {
	local old_max lowest
	old_max=$(<"$gpu/max_freq")
	lowest=$(tr ' ' '\n' <"$gpu/available_frequencies" | sort -n | head -n 1)
	echo "$lowest" >"$gpu/max_freq"
	sleep 0.5
	"$@" || {
		echo "$old_max" >"$gpu/max_freq"
		return 1
	}
	echo "$old_max" >"$gpu/max_freq"
}

if ((undo)); then
	rm -f "$softdep" "$rule"
	if [[ -z "$root" ]]; then
		udevadm control --reload
		echo simple_ondemand >"$gpu/governor"
		if [[ -d "/sys/module/${DKMS_NAME//-/_}" ]]; then
			with_gpu_off_npll rmmod "$DKMS_NAME" || die "Could not unload $DKMS_NAME."
		fi
		dkms remove "$DKMS_NAME/$DKMS_VERSION" --all 2>/dev/null || true
	fi
	rm -rf "$src"
	printf 'Removed. The GPU is back to 850 MHz at its top step and the on-demand governor.\n'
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

install -d "$src" "$(dirname "$softdep")" "$(dirname "$rule")"
cat >"$src/$DKMS_NAME.c" <<'EOF'
// SPDX-License-Identifier: GPL-2.0
/* Raises NPLL so the GPU's 1000 MHz step is real; NPLL has no other users on the Ace. */
#include <linux/clk.h>
#include <linux/clk-provider.h>
#include <linux/module.h>
#include <linux/of.h>
#include <dt-bindings/clock/rockchip,rk3588-cru.h>

#define NPLL_HZ 1000000000UL

static struct clk *npll;
static unsigned long old_rate;

static int __init ace_gpu_clock_init(void)
{
	struct of_phandle_args spec = { .args_count = 1, .args = { PLL_NPLL } };
	int ret;

	spec.np = of_find_compatible_node(NULL, NULL, "rockchip,rk3588-cru");
	if (!spec.np)
		return -ENODEV;
	npll = of_clk_get_from_provider(&spec);
	of_node_put(spec.np);
	if (IS_ERR(npll))
		return PTR_ERR(npll);

	/* Re-locking the PLL under a running GPU would drop its clock to 24 MHz mid-frame. */
	if (__clk_is_enabled(npll)) {
		pr_err("ace-gpu-clock: NPLL is in use (GPU at its top step); load this while the GPU is on a lower step\n");
		clk_put(npll);
		return -EBUSY;
	}

	old_rate = clk_get_rate(npll);
	ret = clk_set_rate(npll, NPLL_HZ);
	if (!ret && clk_get_rate(npll) != NPLL_HZ)
		ret = -EINVAL;
	if (ret) {
		pr_err("ace-gpu-clock: could not set NPLL to %lu Hz (%d), now %lu Hz\n", NPLL_HZ, ret, clk_get_rate(npll));
		clk_set_rate(npll, old_rate);
		clk_put(npll);
		return ret;
	}
	pr_info("ace-gpu-clock: NPLL %lu -> %lu Hz\n", old_rate, NPLL_HZ);
	return 0;
}

static void __exit ace_gpu_clock_exit(void)
{
	if (__clk_is_enabled(npll))
		pr_warn("ace-gpu-clock: NPLL is in use, leaving it at %lu Hz\n", clk_get_rate(npll));
	else
		clk_set_rate(npll, old_rate);
	clk_put(npll);
}

module_init(ace_gpu_clock_init);
module_exit(ace_gpu_clock_exit);

MODULE_DESCRIPTION("Run the RK3588 GPU's 1000 MHz step at 1000 MHz by raising NPLL");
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
# Loading it before the GPU driver means NPLL is raised before anything can be clocked from it.
printf 'softdep panthor pre: %s\n' "$DKMS_NAME" >"$softdep"
printf 'ACTION=="add", SUBSYSTEM=="devfreq", KERNEL=="%s", ATTR{governor}="performance"\n' "$GPU_DEVFREQ" >"$rule"

if [[ -z "$root" ]]; then
	dkms remove "$DKMS_NAME/$DKMS_VERSION" --all 2>/dev/null || true
	dkms install "$DKMS_NAME/$DKMS_VERSION"
	if [[ ! -d "/sys/module/${DKMS_NAME//-/_}" ]]; then
		with_gpu_off_npll modprobe "$DKMS_NAME" || die "Could not load $DKMS_NAME; see dmesg."
	fi
	[[ "$(</sys/kernel/debug/clk/npll/clk_rate)" == "$NPLL_HZ" ]] || die "NPLL is not at $NPLL_HZ Hz."
	udevadm control --reload
	echo performance >"$gpu/governor"
	sleep 0.5
	[[ "$(</sys/kernel/debug/clk/clk_gpu/clk_rate)" == "$NPLL_HZ" ]] || die "The GPU clock is $(</sys/kernel/debug/clk/clk_gpu/clk_rate) Hz, not $NPLL_HZ Hz."
fi

if [[ -n "$root" ]]; then
	printf 'Files written under %s. Build the module there with: dkms install %s/%s\n' "$root" "$DKMS_NAME" "$DKMS_VERSION"
	exit 0
fi
printf '\nDone. The GPU now runs at 1000 MHz and stays at its top step (set at every boot, rebuilt on kernel updates).\n'
printf 'To remove it: sudo %s --undo\n' "$0"
