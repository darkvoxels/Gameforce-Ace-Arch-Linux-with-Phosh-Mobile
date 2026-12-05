#!/usr/bin/env bash
set -Eeuo pipefail

# Upstream U-Boot + Arch Linux ARM only. ROCKNIX/REG are references; no binaries from them are installed (one dtb is built from ROCKNIX's public source).

readonly U_BOOT_URL="https://git.u-boot-project.org/u-boot/u-boot.git"
readonly U_BOOT_TAG="v2026.07"
readonly U_BOOT_COMMIT="ece349ade2973e220f524ce59e59711cc919263f"
readonly U_BOOT_CONFIG="gameforce-ace-rk3588s_defconfig"
# Shows in the first stage's version banner; install-gameforce-ace-to-emmc.sh looks for it to know the loader has the SPLL fix.
readonly U_BOOT_LOCALVERSION="-ace-spll"

readonly RKBIN_URL="https://github.com/rockchip-linux/rkbin.git"
readonly RKBIN_COMMIT="7c35e21a8529b3758d1f051d1a5dc62aae934b2b"
readonly BL31_NAME="rk3588_bl31_v1.47.elf"
readonly BL31_SHA256="226567ab56b5d5ba5201e93111c117472a38f7e5881d2fd4e5b8124d5d330cfa"

# The Ace's on-board loader only accepts this vendor control dtb in the FIT's fdt slot; built from source, not copied.
readonly FDT_SRC_URL="https://github.com/ROCKNIX/rk3588-uboot.git"
readonly FDT_SRC_COMMIT="e99376f7dd01e310a0874459a1fe7535be431f43"
readonly FDT_SRC_DEFCONFIG="orangepi_5_defconfig"
readonly FDT_SHA256="bcb1d629f49b714ebb4d8eb7897155104d56b2a08471244bce67519b14118233"

# The Arch kernel lacks drivers the Ace needs; mainline has them, so ship them as DKMS modules (rebuilt on kernel updates):
# the Himax panel, the BQ25703A charger whose VBUS regulator the USB-C controller waits for (no USB host or battery gauge
# without it), the ADC analog sticks, and the GPIO PWM the vibration motors use.
readonly KERNEL_SRC_BASE="https://raw.githubusercontent.com/gregkh/linux/v7.3.5"
readonly ACE_DRIVER_SOURCES=(
	"drivers/gpu/drm/panel/panel-himax-hx8394.c b24946ea35efdd6d2711625264a3cecafc8394ca55eec47b2a8dc46c9fd5cf56"
	"drivers/mfd/bq257xx.c c7971d6a3a8e95685e45b6aa6e7cc80bd88750c62da144cfa2fb592387f7f0dc"
	"drivers/regulator/bq257xx-regulator.c 3dab16dd6c90e8e728975d7ff7889d5a2fb46b7df702e1824da2e8a171b6451e"
	"drivers/power/supply/bq257xx_charger.c 4d299984f44655322ca152f33b058478b7988471eeaf228581a0766001ab66b3"
	"drivers/input/joystick/adc-joystick.c 3607d84cc55a7a7345533e87fdc9982b17ea6f8fcf0ffbdc047056f8240e61b0"
	"drivers/pwm/pwm-gpio.c c6dc9ceeea51e1a65a8046194e013a6fc5071a70593f4783bb72010d463f0133"
)

# Wi-Fi (BCM43456) and Bluetooth (BCM4345C5) firmware missing from Arch's linux-firmware.
readonly FIRMWARE_BASE="https://raw.githubusercontent.com/armbian/firmware/db8cc456dad5ad511b04f8a5130acda392cad20b/brcm"
readonly ACE_FIRMWARE=(
	"brcmfmac43456-sdio.bin 3167956a7b2cffc4cfcaf6a282b95728c529eebef18a5d9e6d9ff32de32cc67c"
	"brcmfmac43456-sdio.txt 66c71eb53b47c49d42386b66735134578640b0946f3f46e44f384fef5aacfd9e"
	"brcmfmac43456-sdio.clm_blob 2dbd7d22fc9af0eb560ceab45b19646d211bc7b34a1dd00c6bfac5dd6ba25e8a"
	"BCM4345C5.hcd f67164f0eda8d4ca96305e177a61542bf8b470f2f1c456b66fe8c660650f1c7a"
)

# DDR v1.10 was removed from rkbin master; it exists at this commit.
readonly DDR_BASE_URL="https://raw.githubusercontent.com/rockchip-linux/rkbin/8eada29ea5a0903a58324c49c7aa52aeccfd1b49/bin/rk35/rk3588_ddr_lp4_2112MHz_lp5_2736MHz_v1.10.bin"
readonly DDR_BASE_SHA256="51264b665e49673c293e09a7d00f348a770e65df96cd848527a8765bf687c2d1"
readonly DDR_LP4_MHZ=1848
readonly DDR_TUNED_SHA256="7e8fb35175646f78f5362c9a2a9129d2bdb810b7f9fb0d98e48f55c87823641c"

readonly ARCH_ROOTFS_URL="https://ca.us.mirror.archlinuxarm.org/os/ArchLinuxARM-aarch64-latest.tar.gz"
readonly DTB_PATH="rockchip/rk3588s-gameforce-ace.dtb"

# BOOT starts after the loader (ends near sector 19000) and the GPT.
readonly LOADER_SECTOR=64
readonly BOOT_START_SECTOR=32768
readonly BOOT_SIZE_SECTORS=2097152
readonly SHARE_START_SECTOR=2129920
readonly SHARE_SIZE_SECTORS=524288
readonly ROOT_START_SECTOR=2654208

readonly CACHE_DIR="${GAMEFORCE_ACE_CACHE:-$HOME/.cache/gameforce-ace-arch}"

# The GPU clock module and governor rule are written by the setup script, so a new card and a running Ace get the same files.
script_dir=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
readonly GPU_CLOCK_SETUP="$script_dir/setup-gameforce-ace-gpu-clock.sh"

die() {
	printf 'Error: %s\n' "$*" >&2
	exit 1
}

retry() {
	local attempt
	for attempt in 1 2 3; do
		"$@" && return 0
		printf 'Attempt %s failed: %s\n' "$attempt" "$*" >&2
	done
	return 1
}

cleanup() {
	if [[ -n "${root_mount:-}" ]] && mountpoint -q "$root_mount"; then
		sudo umount -R "$root_mount" || true
	fi
	[[ -z "${root_mount:-}" ]] || rmdir "$root_mount" 2>/dev/null || true
	[[ -z "${work_dir:-}" ]] || rm -rf -- "$work_dir"
}

usage() {
	cat <<'EOF'
Build a GameForce Ace (RK3588S) Arch Linux ARM SD card.

Builds upstream U-Boot for the Ace, installs it at sector 64, and installs the
generic Arch Linux ARM root filesystem. The new system is then updated with
pacman in an emulated chroot (needs qemu-user-static, qemu-user-static-binfmt
and arch-install-scripts) and gets a DKMS module for the Ace's display panel.

Run as a regular user. The whole SD-card device is erased after you retype its
exact path. eMMC is never written.

Sources are cached in $HOME/.cache/gameforce-ace-arch (override with GAMEFORCE_ACE_CACHE).
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
	usage
	exit 0
fi
[[ $# -eq 0 ]] || die "Unexpected argument: $1"
[[ -f "$GPU_CLOCK_SETUP" ]] || die "setup-gameforce-ace-gpu-clock.sh must be in the same folder as this script."

required_commands=(
	curl git make gcc python3 dtc swig openssl aarch64-linux-gnu-gcc
	sfdisk partprobe lsblk blkid mkfs.ext4 mount umount mountpoint wipefs
	udevadm bsdtar sudo find grep awk nproc readlink stat cmp sha256sum fdtget fdtput arch-chroot
)
missing_commands=()
for command_name in "${required_commands[@]}"; do
	command -v "$command_name" >/dev/null 2>&1 || missing_commands+=("$command_name")
done
if ((${#missing_commands[@]})); then
	printf 'Missing required commands: %s\n' "${missing_commands[*]}" >&2
	exit 1
fi
python3 -c 'import elftools, yaml' 2>/dev/null || die "Python modules pyelftools and PyYAML are required by U-Boot."
[[ "$(uname -m)" == "x86_64" ]] || die "rkbin's ddrbin_tool is an x86-64 binary; run this on an x86-64 host."
binfmt_aarch64=$(cat /proc/sys/fs/binfmt_misc/qemu-aarch64 2>/dev/null || true)
[[ "$binfmt_aarch64" =~ flags:\ [A-Z]*F ]] || die "No aarch64 binfmt handler; install qemu-user-static and qemu-user-static-binfmt (needed to run pacman in the new system)."

printf 'Whole SD-card device (for example /dev/sdX): '
IFS= read -r target
[[ "$target" == /dev/* && -b "$target" ]] || die "Not a block device: $target"
target=$(readlink -f -- "$target")
[[ "$(lsblk -dnro TYPE "$target")" =~ ^(disk|loop)$ ]] || die "Select a whole disk, not a partition."
device_type_path="/sys/block/${target##*/}/device/type"
if [[ -r "$device_type_path" && "$(<"$device_type_path")" == "MMC" ]]; then
	die "Internal eMMC targets are intentionally disabled; use a removable SD card."
fi
target_size=$(lsblk -bndo SIZE "$target")
((target_size >= 8 * 1024 * 1024 * 1024)) || die "The target must be at least 8 GiB."
mounted_paths=$(lsblk -nrpo MOUNTPOINT "$target" | awk 'NF { print }')
[[ -z "$mounted_paths" ]] || die "The target or one of its partitions is mounted: $mounted_paths"

printf '\nSelected target:\n'
lsblk -dnpo NAME,MODEL,SIZE "$target"
printf '\nALL DATA ON THIS DEVICE WILL BE ERASED.\nType exactly "%s" to continue: ' "$target"
IFS= read -r confirmation
[[ "$confirmation" == "$target" ]] || die "Confirmation did not match; nothing was written."

sudo -n true 2>/dev/null || sudo -v
mkdir -p "$CACHE_DIR"
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/gameforce-ace-arch.XXXXXXXX")
root_mount=$(mktemp -d "${TMPDIR:-/tmp}/gameforce-ace-root.XXXXXXXX")
trap cleanup EXIT

rootfs_tarball="$CACHE_DIR/ArchLinuxARM-aarch64-latest.tar.gz"
if [[ -s "$rootfs_tarball" ]]; then
	printf '\nUsing cached Arch Linux ARM root filesystem.\n'
else
	printf '\nDownloading Arch Linux ARM root filesystem...\n'
	curl --fail --location --retry 3 --continue-at - --output "$rootfs_tarball" "$ARCH_ROOTFS_URL"
fi
rootfs_listing=$(bsdtar -tf "$rootfs_tarball")
grep -Eq '(^|/)boot/Image$' <<<"$rootfs_listing" || die "Arch rootfs archive has no boot/Image."
grep -Eq "(^|/)boot/dtbs/${DTB_PATH//./\\.}\$" <<<"$rootfs_listing" || die "Arch rootfs archive has no boot/dtbs/$DTB_PATH."
grep -Eq '(^|/)boot/initramfs-linux\.img$' <<<"$rootfs_listing" || die "Arch rootfs archive has no boot/initramfs-linux.img."

driver_src_dir="$CACHE_DIR/ace-drivers-${KERNEL_SRC_BASE##*/}"
mkdir -p "$driver_src_dir"
for entry in "${ACE_DRIVER_SOURCES[@]}"; do
	driver_path=${entry% *}
	driver_sha=${entry#* }
	driver_file="$driver_src_dir/${driver_path##*/}"
	[[ -s "$driver_file" ]] || curl --fail --location --retry 3 --output "$driver_file" "$KERNEL_SRC_BASE/$driver_path"
	[[ "$(sha256sum "$driver_file" | cut -d' ' -f1)" == "$driver_sha" ]] || die "Checksum mismatch for $driver_path."
done

firmware_dir="$CACHE_DIR/ace-firmware"
mkdir -p "$firmware_dir"
for entry in "${ACE_FIRMWARE[@]}"; do
	firmware_name=${entry% *}
	firmware_sha=${entry#* }
	[[ -s "$firmware_dir/$firmware_name" ]] || curl --fail --location --retry 3 --output "$firmware_dir/$firmware_name" "$FIRMWARE_BASE/$firmware_name"
	[[ "$(sha256sum "$firmware_dir/$firmware_name" | cut -d' ' -f1)" == "$firmware_sha" ]] || die "Checksum mismatch for firmware $firmware_name."
done

printf '\nFetching rkbin and U-Boot sources...\n'
rkbin_dir="$CACHE_DIR/rkbin"
u_boot_dir="$CACHE_DIR/u-boot"
if [[ -d "$rkbin_dir/.git" ]]; then
	git -C "$rkbin_dir" fetch --depth 1 origin "$RKBIN_COMMIT"
	git -C "$rkbin_dir" reset --hard "$RKBIN_COMMIT"
else
	git clone "$RKBIN_URL" "$rkbin_dir"
	git -C "$rkbin_dir" fetch --depth 1 origin "$RKBIN_COMMIT"
	git -C "$rkbin_dir" checkout --detach "$RKBIN_COMMIT"
fi
if [[ -d "$u_boot_dir/.git" ]]; then
	git -C "$u_boot_dir" fetch --depth 1 origin tag "$U_BOOT_TAG"
else
	git clone --branch "$U_BOOT_TAG" --depth 1 "$U_BOOT_URL" "$u_boot_dir"
fi
git -C "$u_boot_dir" reset --hard "$U_BOOT_TAG"
[[ "$(git -C "$u_boot_dir" rev-parse HEAD)" == "$U_BOOT_COMMIT" ]] || die "U-Boot $U_BOOT_TAG does not match the pinned commit."

fdt_src_dir="$CACHE_DIR/rocknix-fdt-src"
if [[ ! -d "$fdt_src_dir/.git" ]]; then
	git init -q "$fdt_src_dir"
	git -C "$fdt_src_dir" remote add origin "$FDT_SRC_URL"
fi
if ! git -C "$fdt_src_dir" cat-file -e "$FDT_SRC_COMMIT^{commit}" 2>/dev/null; then
	git -C "$fdt_src_dir" fetch --depth 1 origin "$FDT_SRC_COMMIT"
fi
git -C "$fdt_src_dir" checkout -q -f --detach "$FDT_SRC_COMMIT"
git -C "$fdt_src_dir" clean -qfdx

bl31="$rkbin_dir/bin/rk35/$BL31_NAME"
[[ "$(sha256sum "$bl31" | cut -d' ' -f1)" == "$BL31_SHA256" ]] || die "BL31 checksum mismatch."

printf '\nBuilding the DDR training blob (LPDDR4 %s MHz)...\n' "$DDR_LP4_MHZ"
ddr_blob="$work_dir/rk3588_ddr_tuned.bin"
curl --fail --location --retry 3 --output "$ddr_blob" "$DDR_BASE_URL"
[[ "$(sha256sum "$ddr_blob" | cut -d' ' -f1)" == "$DDR_BASE_SHA256" ]] || die "DDR base blob checksum mismatch."
ddr_params="$work_dir/ddr_params.txt"
"$rkbin_dir/tools/ddrbin_tool" rk3588 -g "$ddr_params" "$ddr_blob" >/dev/null
sed -i -E "s/^lp4_freq=.*/lp4_freq=$DDR_LP4_MHZ/; s/^lp4x_freq=.*/lp4x_freq=$DDR_LP4_MHZ/" "$ddr_params"
"$rkbin_dir/tools/ddrbin_tool" rk3588 "$ddr_params" "$ddr_blob" >/dev/null
[[ "$(sha256sum "$ddr_blob" | cut -d' ' -f1)" == "$DDR_TUNED_SHA256" ]] || die "Tuned DDR blob does not match the known-good checksum."

printf '\nBuilding U-Boot %s (%s)...\n' "$U_BOOT_TAG" "$U_BOOT_CONFIG"
(
	cd "$u_boot_dir"
	make distclean >/dev/null 2>&1 || true
	export BL31="$bl31"
	export ROCKCHIP_TPL="$ddr_blob"
	# Upstream Ace has no display or LED setup in U-Boot. Without a UART the LEDs are the only progress signal:
	# green = SPL ran (default-state), red = U-Boot proper reached its main loop (boot-led).
	cat > arch/arm/dts/rk3588s-gameforce-ace-u-boot.dtsi <<-'EOF'
		// SPDX-License-Identifier: GPL-2.0+

		#include "rk3588s-u-boot.dtsi"

		&gpio3 {
			bootph-pre-ram;
		};

		&led_pins {
			bootph-pre-ram;
		};

		&gpio_leds {
			bootph-pre-ram;
		};

		&green_led {
			bootph-pre-ram;
			default-state = "on";
		};

		&red_led {
			bootph-pre-ram;
		};

		/ {
			options {
				u-boot {
					boot-led = <&red_led>;
				};
			};
		};
	EOF
	# Upstream sets SPLL (702 MHz, the DSI host's clock) only when the first stage boots from SD, so an eMMC boot leaves the panel black.
	sed -i '/^static int rk3588_clk_probe/,/^}/ s|^#ifdef CONFIG_XPL_BUILD$|&\n\trockchip_pll_set_rate(\&rk3588_pll_clks[SPLL], (void *)0xfd7d8000, SPLL, SPLL_HZ);|' drivers/clk/rockchip/clk_rk3588.c
	[[ "$(grep -c 'rk3588_pll_clks\[SPLL\], (void \*)0xfd7d8000' drivers/clk/rockchip/clk_rk3588.c)" == 1 ]] || die "Could not add the SPLL setup to U-Boot's clock driver."
	make NO_PYTHON=1 CROSS_COMPILE=aarch64-linux-gnu- "$U_BOOT_CONFIG"
	./scripts/config --disable CONFIG_PYLIBFDT --enable CONFIG_LED_BOOT --enable CONFIG_SPL_GPIO --enable CONFIG_SPL_LED --enable CONFIG_SPL_LED_GPIO \
		--disable CONFIG_LOCALVERSION_AUTO --set-str CONFIG_LOCALVERSION "$U_BOOT_LOCALVERSION"
	make NO_PYTHON=1 CROSS_COMPILE=aarch64-linux-gnu- olddefconfig
	make NO_PYTHON=1 -j"$(nproc)" CROSS_COMPILE=aarch64-linux-gnu- HOSTCFLAGS="-DOPENSSL_ENGINE_STUBS"
	# dtc -f: binman's template node names are valid for U-Boot but rejected by dtc's checks.
	# Capture first: grep -q closing the pipe makes dtc exit 141 under pipefail.
	uboot_dts=$(dtc -q -f -I dtb -O dts u-boot.dtb 2>/dev/null)
	grep -q 'boot-led' <<<"$uboot_dts" || die "Boot LED did not make it into the U-Boot device tree."
	spl_dts=$(dtc -q -f -I dtb -O dts spl/u-boot-spl.dtb 2>/dev/null)
	grep -q 'default-state' <<<"$spl_dts" || die "Green LED did not make it into the SPL device tree."
grep -aq "U-Boot SPL [^ ]*$U_BOOT_LOCALVERSION" "$u_boot_rockchip" || die "Built first stage is not tagged $U_BOOT_LOCALVERSION."
)
u_boot_rockchip="$u_boot_dir/u-boot-rockchip.bin"
[[ -s "$u_boot_rockchip" ]] || die "U-Boot build did not produce u-boot-rockchip.bin."
grep -aq 'DDR V1\.10 ' "$u_boot_rockchip" || die "Built loader does not contain DDR v1.10."

# The Ace's on-board first-stage loader only starts a FIT with ROCKNIX-style node names, so repack upstream's parts.
fit_dir="$work_dir/fit"
mkdir -p "$fit_dir"
for part in 1 2 3; do
	"$u_boot_dir/tools/dumpimage" -T flat_dt -p "$part" -o "$fit_dir/upstream-atf-$part.bin" "$u_boot_dir/u-boot.itb" >/dev/null
done
# Upstream atf-2/atf-3 (load 0xf0000 / 0xff100000) are numbered the other way round from the ROCKNIX layout.
mv "$fit_dir/upstream-atf-1.bin" "$fit_dir/atf-1.bin"
mv "$fit_dir/upstream-atf-3.bin" "$fit_dir/atf-2.bin"
mv "$fit_dir/upstream-atf-2.bin" "$fit_dir/atf-3.bin"
cp "$u_boot_dir/u-boot.bin" "$fit_dir/uboot.bin"
(
	cd "$fdt_src_dir"
	make CROSS_COMPILE=aarch64-linux-gnu- "$FDT_SRC_DEFCONFIG" >/dev/null
	# -Wno-error: this old tree trips modern GCC warnings in code unrelated to the dtb.
	make CROSS_COMPILE=aarch64-linux-gnu- KCFLAGS=-Wno-error dts/dt.dtb >/dev/null
)
[[ "$(sha256sum "$fdt_src_dir/dts/dt.dtb" | cut -d' ' -f1)" == "$FDT_SHA256" ]] || die "Loader control dtb does not match the known-good checksum."
cp "$fdt_src_dir/dts/dt.dtb" "$fit_dir/fdt.bin"
grep -aq 'bl31-v1\.47' "$fit_dir/atf-1.bin" || die "BL31 blob is not v1.47."

cat >"$fit_dir/loader.its" <<'EOF'
/dts-v1/;
/ {
	description = "FIT Image with ATF/OP-TEE/U-Boot/MCU";
	#address-cells = <1>;
	images {
		uboot {
			description = "U-Boot";
			data = /incbin/("uboot.bin");
			type = "standalone";
			arch = "arm64";
			os = "U-Boot";
			compression = "none";
			load = <0x00800000>;
			hash { algo = "sha256"; };
		};
		atf-1 {
			description = "ARM Trusted Firmware";
			data = /incbin/("atf-1.bin");
			type = "firmware";
			arch = "arm64";
			os = "arm-trusted-firmware";
			compression = "none";
			load = <0x00040000>;
			hash { algo = "sha256"; };
		};
		atf-2 {
			description = "ARM Trusted Firmware";
			data = /incbin/("atf-2.bin");
			type = "firmware";
			arch = "arm64";
			os = "arm-trusted-firmware";
			compression = "none";
			load = <0xff100000>;
			hash { algo = "sha256"; };
		};
		atf-3 {
			description = "ARM Trusted Firmware";
			data = /incbin/("atf-3.bin");
			type = "firmware";
			arch = "arm64";
			os = "arm-trusted-firmware";
			compression = "none";
			load = <0x000f0000>;
			hash { algo = "sha256"; };
		};
		fdt {
			description = "U-Boot dtb";
			data = /incbin/("fdt.bin");
			type = "flat_dt";
			arch = "arm64";
			compression = "none";
			hash { algo = "sha256"; };
		};
	};
	configurations {
		default = "conf";
		conf {
			description = "rk3588s-gameforce-ace";
			rollback-index = <0>;
			firmware = "atf-1";
			loadables = "uboot", "atf-2", "atf-3";
			fdt = "fdt";
		};
	};
};
EOF
(cd "$fit_dir" && "$u_boot_dir/tools/mkimage" -f loader.its -E -p 0x800 -B 0x200 loader.itb >/dev/null)

# Sectors 64-16383 hold the first stage (DDR + SPL); the FIT goes at sector 16384.
readonly FIRST_STAGE_BYTES=$((16320 * 512))
(($(stat -c%s "$u_boot_rockchip") > FIRST_STAGE_BYTES)) || die "u-boot-rockchip.bin is smaller than the first stage."
fit_magic=$(od -An -tx1 -j "$FIRST_STAGE_BYTES" -N 4 "$u_boot_rockchip" | tr -d ' \n')
[[ "$fit_magic" == "d00dfeed" ]] || die "Expected the FIT at sector 16384 of u-boot-rockchip.bin."
u_boot_image="$work_dir/loader.bin"
head -c "$FIRST_STAGE_BYTES" "$u_boot_rockchip" >"$u_boot_image"
cat "$fit_dir/loader.itb" >>"$u_boot_image"
loader_sectors=$((($(stat -c%s "$u_boot_image") + 511) / 512))
((LOADER_SECTOR + loader_sectors < BOOT_START_SECTOR)) || die "Loader would overlap the BOOT partition."

printf '\nPartitioning %s...\n' "$target"
sudo sfdisk --wipe always "$target" <<EOF
label: gpt
unit: sectors

start=$BOOT_START_SECTOR, size=$BOOT_SIZE_SECTORS, type=L, name="BOOT"
start=$SHARE_START_SECTOR, size=$SHARE_SIZE_SECTORS, type=L, name="SHARE"
start=$ROOT_START_SECTOR, type=L, name="ROOT"
EOF
sudo partprobe "$target"
sudo udevadm settle

mapfile -t target_parts < <(lsblk -lnpo NAME "$target" | tail -n +2)
((${#target_parts[@]} == 3)) || die "Expected three partitions on $target."
boot_partition=${target_parts[0]}
share_partition=${target_parts[1]}
root_partition=${target_parts[2]}

for part in "$boot_partition" "$share_partition" "$root_partition"; do
	sudo wipefs -a "$part" >/dev/null
done
sudo mkfs.ext4 -F -q -L BOOT "$boot_partition"
sudo mkfs.ext4 -F -q -L SHARE "$share_partition"
sudo mkfs.ext4 -F -q -L ALARMROOT "$root_partition"
sudo udevadm settle

printf '\nWriting the loader at sector %s...\n' "$LOADER_SECTOR"
# Clear stale loader data from earlier cards; sectors 0-33 hold the GPT.
sudo dd if=/dev/zero of="$target" bs=512 seek=34 count=$((BOOT_START_SECTOR - 34)) conv=fsync status=none
sudo dd if="$u_boot_image" of="$target" bs=512 seek="$LOADER_SECTOR" conv=fsync status=none
sudo dd if="$target" of="$work_dir/readback.bin" bs=512 skip="$LOADER_SECTOR" count="$loader_sectors" status=none
cmp -n "$(stat -c%s "$u_boot_image")" "$u_boot_image" "$work_dir/readback.bin" || die "Loader readback does not match."

root_uuid=$(sudo blkid -s UUID -o value "$root_partition")
boot_uuid=$(sudo blkid -s UUID -o value "$boot_partition")
share_uuid=$(sudo blkid -s UUID -o value "$share_partition")
[[ -n "$root_uuid" && -n "$boot_uuid" && -n "$share_uuid" ]] || die "Could not read filesystem UUIDs."
printf '  BOOT  UUID=%s\n  SHARE UUID=%s\n  ROOT  UUID=%s\n' "$boot_uuid" "$share_uuid" "$root_uuid"

printf '\nInstalling Arch Linux ARM...\n'
sudo mount "$root_partition" "$root_mount"
sudo mkdir -p "$root_mount/boot"
sudo mount "$boot_partition" "$root_mount/boot"
sudo bsdtar -xpf "$rootfs_tarball" -C "$root_mount"
sudo mkdir -p "$root_mount/userdata"

for required in boot/Image "boot/dtbs/$DTB_PATH" boot/initramfs-linux.img usr/lib/os-release; do
	[[ -s "$root_mount/$required" ]] || die "Installed system is missing $required."
done
[[ -x "$root_mount/usr/bin/pacman" ]] || die "Installed system is missing pacman."

printf '\nUpgrading the system and building the Ace drivers (emulated aarch64; this takes a while)...\n'
# No autodetect/kms: in this chroot autodetect would pack the build PC's hardware (GPU firmware) into the initramfs.
sudo install -d "$root_mount/etc/mkinitcpio.conf.d"
sudo tee "$root_mount/etc/mkinitcpio.conf.d/gameforce-ace.conf" >/dev/null <<'EOF'
HOOKS=(base systemd modconf keyboard sd-vconsole block filesystems fsck)
COMPRESSION="zstd"
EOF
sudo arch-chroot "$root_mount" pacman-key --init
sudo arch-chroot "$root_mount" pacman-key --populate archlinuxarm
# --disable-sandbox: pacman's download sandbox needs landlock, which qemu-user lacks.
retry sudo arch-chroot "$root_mount" pacman -Syu --noconfirm --disable-sandbox
retry sudo arch-chroot "$root_mount" pacman -S --noconfirm --needed --disable-sandbox dkms gcc make bc linux-aarch64-headers

kernel_dirs=("$root_mount"/usr/lib/modules/*)
((${#kernel_dirs[@]} == 1)) || die "Expected exactly one installed kernel, found ${#kernel_dirs[@]}."
kernel_release=${kernel_dirs[0]##*/}
dkms_src="$root_mount/usr/src/gameforce-ace-drivers-1.0"
sudo install -d "$dkms_src"
{
	printf 'PACKAGE_NAME="gameforce-ace-drivers"\nPACKAGE_VERSION="1.0"\nAUTOINSTALL="yes"\n'
	driver_index=0
	for entry in "${ACE_DRIVER_SOURCES[@]}"; do
		driver_path=${entry% *}
		driver_name=${driver_path##*/}
		sudo install -m 0644 "$driver_src_dir/$driver_name" "$dkms_src/$driver_name"
		printf 'BUILT_MODULE_NAME[%d]="%s"\nDEST_MODULE_LOCATION[%d]="/updates/dkms"\n' "$driver_index" "${driver_name%.c}" "$driver_index"
		printf 'obj-m += %s.o\n' "${driver_name%.c}" >>"$work_dir/dkms-makefile"
		driver_index=$((driver_index + 1))
	done
} >"$work_dir/dkms.conf"
sudo install -m 0644 "$work_dir/dkms.conf" "$dkms_src/dkms.conf"
sudo install -m 0644 "$work_dir/dkms-makefile" "$dkms_src/Makefile"
sudo arch-chroot "$root_mount" dkms install gameforce-ace-drivers/1.0 -k "$kernel_release"
sudo env ACE_SETUP_ROOT="$root_mount" bash "$GPU_CLOCK_SETUP" >/dev/null
sudo arch-chroot "$root_mount" dkms install ace-gpu-clock/1.0 -k "$kernel_release"
# The charger's regulator and charger drivers declare no module alias (mainline expects them built in), so nothing autoloads them.
sudo install -d "$root_mount/etc/modules-load.d"
printf 'bq257xx\nbq257xx-regulator\nbq257xx_charger\n' | sudo tee "$root_mount/etc/modules-load.d/gameforce-ace.conf" >/dev/null
for driver_module in panel-himax-hx8394 bq257xx bq257xx-regulator bq257xx_charger adc-joystick pwm-gpio ace-gpu-clock phy-rockchip-samsung-dcphy; do
	found_module=$(sudo find "$root_mount/usr/lib/modules/$kernel_release" -name "$driver_module.ko*" -print -quit)
	[[ -n "$found_module" ]] || die "Module $driver_module is missing for kernel $kernel_release."
done
sudo install -d "$root_mount/usr/lib/firmware/brcm"
for entry in "${ACE_FIRMWARE[@]}"; do
	sudo install -m 0644 "$firmware_dir/${entry% *}" "$root_mount/usr/lib/firmware/brcm/${entry% *}"
done
sudo rm -rf "$root_mount"/var/cache/pacman/pkg/*
for required in boot/Image "boot/dtbs/$DTB_PATH" boot/initramfs-linux.img; do
	[[ -s "$root_mount/$required" ]] || die "Upgraded system is missing $required."
done
initramfs_bytes=$(stat -c%s "$root_mount/boot/initramfs-linux.img")
((initramfs_bytes < 64 * 1024 * 1024)) || die "The initramfs is $initramfs_bytes bytes; U-Boot would take minutes to load it."
printf '  Kernel %s with Ace driver modules and firmware; initramfs %s MiB.\n' "$kernel_release" "$((initramfs_bytes / 1048576))"

# A heartbeat shows Linux is running even if the panel stays black.
sudo fdtput -t s "$root_mount/boot/dtbs/$DTB_PATH" /gpio-leds/led-0 linux,default-trigger heartbeat
[[ "$(sudo fdtget -t s "$root_mount/boot/dtbs/$DTB_PATH" /gpio-leds/led-0 linux,default-trigger)" == "heartbeat" ]] || die "Could not set the heartbeat LED trigger."

sudo install -d "$root_mount/boot/extlinux"
sudo tee "$root_mount/boot/extlinux/extlinux.conf" >/dev/null <<EOF
DEFAULT arch
MENU TITLE Boot Menu
PROMPT 0
TIMEOUT 50

LABEL arch
MENU LABEL Arch Linux ARM
LINUX /Image
INITRD /initramfs-linux.img
FDT /dtbs/$DTB_PATH
APPEND root=UUID=$root_uuid rw rootwait loglevel=7 console=ttyS2,1500000n8 console=tty0
EOF
if [[ -s "$root_mount/boot/initramfs-linux-fallback.img" ]]; then
	sudo tee -a "$root_mount/boot/extlinux/extlinux.conf" >/dev/null <<EOF

LABEL arch-fallback
MENU LABEL Arch Linux ARM with fallback initramfs
LINUX /Image
INITRD /initramfs-linux-fallback.img
FDT /dtbs/$DTB_PATH
APPEND root=UUID=$root_uuid rw rootwait loglevel=7 console=ttyS2,1500000n8 console=tty0
EOF
fi

sudo tee "$root_mount/etc/fstab" >/dev/null <<EOF
UUID=$root_uuid / ext4 defaults,noatime 0 1
UUID=$boot_uuid /boot ext4 defaults 0 2
UUID=$share_uuid /userdata ext4 defaults,noatime,nofail 0 2
EOF

sync
sudo umount -R "$root_mount"

printf '\nDone. Loader sha256: %s\n' "$(sha256sum "$u_boot_image" | cut -d' ' -f1)"
printf 'Default Arch Linux ARM logins: alarm/alarm and root/root. Change them after first boot.\n'
