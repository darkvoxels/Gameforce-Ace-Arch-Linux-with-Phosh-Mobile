#!/usr/bin/env bash
set -Eeuo pipefail

# Clone the Arch Linux ARM system running from the SD card, loader included, onto the Ace's internal eMMC, so the Ace
# boots without the card. Run on the Ace, booted from the SD card, as root. ERASES THE EMMC.

readonly BOOT_START_SECTOR=32768
readonly BOOT_SIZE_SECTORS=2097152
readonly SHARE_START_SECTOR=2129920
readonly SHARE_SIZE_SECTORS=524288
readonly ROOT_START_SECTOR=2654208
readonly LOADER_SECTOR=64
readonly FIRST_STAGE_SECTORS=16320
# build-gameforce-ace-arch.sh tags first stages that set up SPLL; an untagged one leaves the display black when booted from the eMMC.
readonly LOADER_TAG='U-Boot SPL [^ ]*-ace-spll'
readonly MIN_TARGET_BYTES=$((8 * 1024 * 1024 * 1024))

# ACE_EMMC_TEST=1 lets the test suite use loop devices; it needs --target, --src-disk, --src-root and --src-boot.
test_mode="${ACE_EMMC_TEST:-0}"

die() {
	printf 'Error: %s\n' "$*" >&2
	exit 1
}

usage() {
	cat <<'EOF'
Usage: sudo ./install-gameforce-ace-to-emmc.sh [--dry-run] [--target /dev/mmcblkN] [--backup-dir DIR]

Copies the running SD-card system onto the internal eMMC. Everything on the eMMC is erased, including ROCKNIX.
The first 16 MiB of the eMMC (partition table and old loader) are saved to the backup directory (default
/userdata) before anything is written. The SD card's loader is copied too, so the Ace then boots from the eMMC alone.

  --dry-run      Run every check and print what would happen; write nothing.
  --target DEV   The eMMC device. Detected automatically when there is exactly one.
  --backup-dir   Where the backup of the old eMMC loader area goes (default: /userdata).

After it finishes: power off, remove the SD card, power on. With the SD card inserted the Ace boots the card's system.
EOF
}

dry_run=0
target=""
backup_dir="/userdata"
src_disk=""
src_root_mount="/"
src_boot_mount="/boot"
while (($#)); do
	case "$1" in
	--dry-run)
		dry_run=1
		shift
		;;
	--target)
		target=${2:?--target needs a device}
		shift 2
		;;
	--backup-dir)
		backup_dir=${2:?--backup-dir needs a directory}
		shift 2
		;;
	--src-disk)
		[[ "$test_mode" == 1 ]] || die "--src-disk is for the test suite only."
		src_disk=${2:?}
		shift 2
		;;
	--src-root)
		[[ "$test_mode" == 1 ]] || die "--src-root is for the test suite only."
		src_root_mount=${2:?}
		shift 2
		;;
	--src-boot)
		[[ "$test_mode" == 1 ]] || die "--src-boot is for the test suite only."
		src_boot_mount=${2:?}
		shift 2
		;;
	-h | --help)
		usage
		exit 0
		;;
	*) die "Unknown argument: $1" ;;
	esac
done

work_mounts=()
cleanup() {
	local m
	for ((i = ${#work_mounts[@]} - 1; i >= 0; i--)); do
		m=${work_mounts[i]}
		mountpoint -q "$m" && umount "$m" || true
		rmdir "$m" 2>/dev/null || true
	done
}
trap cleanup EXIT

disk_type() {
	cat "/sys/block/${1##*/}/device/type" 2>/dev/null || true
}

for tool in lsblk sfdisk blkid mkfs.ext4 tar dd sha256sum od partprobe udevadm findmnt wipefs e2fsck mountpoint sed grep; do
	command -v "$tool" >/dev/null 2>&1 || die "Missing required command: $tool"
done

[[ $EUID -eq 0 ]] || die "Run this as root (the checks read the disks directly): sudo $0 ${*:-}"

if [[ "$test_mode" != 1 ]]; then
	[[ "$(uname -m)" == aarch64 ]] || die "This runs on the Ace itself (aarch64), not on a PC."
	grep -aq 'gameforce,ace' /proc/device-tree/compatible || die "This is not a GameForce Ace; refusing to continue."
fi

# --- source: the running system on the SD card ---
src_root_dev=$(findmnt -no SOURCE "$src_root_mount") || die "Cannot find the device mounted at $src_root_mount."
src_boot_dev=$(findmnt -no SOURCE "$src_boot_mount") || die "Cannot find the device mounted at $src_boot_mount (is /boot mounted?)."
if [[ -z "$src_disk" ]]; then
	src_disk="/dev/$(lsblk -no PKNAME "$src_root_dev" | head -n 1)"
fi
[[ -b "$src_disk" ]] || die "Cannot work out the source disk."
if [[ "$test_mode" != 1 ]]; then
	[[ "$(disk_type "$src_disk")" == SD ]] || die "The running system is on $src_disk, which is not an SD card. Boot from the SD card."
fi

# The source loader must look valid before it goes anywhere else.
src_rkns=$(dd if="$src_disk" bs=512 skip="$LOADER_SECTOR" count=1 status=none | od -An -c -N 4 | tr -d ' \n')
src_fit=$(dd if="$src_disk" bs=512 skip=16384 count=1 status=none | od -An -tx1 -N 4 | tr -d ' \n')
[[ "$src_rkns" == "RKNS" ]] || die "No Rockchip boot header at sector 64 of $src_disk; the SD card's loader looks wrong."
[[ "$src_fit" == "d00dfeed" ]] || die "No FIT image at sector 16384 of $src_disk; the SD card's loader looks wrong."
# grep -c reads to the end; grep -q would close the pipe early and fail the pipeline under pipefail.
tag_hits=$(dd if="$src_disk" bs=512 skip="$LOADER_SECTOR" count="$FIRST_STAGE_SECTORS" status=none | grep -ac "$LOADER_TAG" || true)
((tag_hits > 0)) || die "This SD card's loader predates the eMMC display fix (the screen would stay black). Make a new card with the current build-gameforce-ace-arch.sh."

# --- target: the eMMC ---
if [[ -z "$target" ]]; then
	[[ "$test_mode" != 1 ]] || die "Test mode needs --target."
	candidates=()
	for d in /sys/block/mmcblk[0-9]; do
		[[ -e "$d" && "$(cat "$d/device/type" 2>/dev/null)" == MMC ]] && candidates+=("/dev/${d##*/}")
	done
	((${#candidates[@]} == 1)) || die "Expected exactly one eMMC device, found ${#candidates[@]}; pass --target."
	target=${candidates[0]}
fi
[[ -b "$target" ]] || die "Not a block device: $target"
target=$(readlink -f -- "$target")
[[ "$target" != "$src_disk" ]] || die "The target is the disk the system is running from."
if [[ "$test_mode" != 1 ]]; then
	[[ "$(disk_type "$target")" == MMC ]] || die "$target is not an eMMC (type '$(disk_type "$target")'); refusing."
fi
[[ "$(lsblk -dno TYPE "$target")" =~ ^(disk|loop)$ ]] || die "Select a whole disk, not a partition."
mounted=$(lsblk -nrpo MOUNTPOINTS "$target" | awk 'NF { print }')
[[ -z "$mounted" ]] || die "The target or one of its partitions is mounted: $mounted"
target_bytes=$(lsblk -bdno SIZE "$target")
((target_bytes >= MIN_TARGET_BYTES)) || die "The target is smaller than 8 GiB."

printf 'Source: %s (running system, loader checked)\n' "$src_disk"
printf 'Target: %s, %s GiB. It currently holds:\n' "$target" "$((target_bytes / 1073741824))"
lsblk -o NAME,SIZE,FSTYPE,LABEL "$target" | sed 's/^/  /'

if ((dry_run)); then
	printf '\nDry run: all checks passed. Nothing was written. It would:\n'
	printf '  1. save %s sectors from the start of %s to %s\n' "$BOOT_START_SECTOR" "$target" "$backup_dir"
	printf '  2. create a new GPT with BOOT (1 GiB), SHARE (256 MiB) and ALARMROOT (the rest) and format them\n'
	printf '  3. copy the loader (sectors %s-%s) from %s\n' "$LOADER_SECTOR" "$((BOOT_START_SECTOR - 1))" "$src_disk"
	printf '  4. copy the system from %s and %s, then fix the UUIDs in fstab and extlinux.conf\n' "$src_root_mount" "$src_boot_mount"
	exit 0
fi

printf '\nALL DATA ON %s WILL BE ERASED, including ROCKNIX and its storage.\n' "$target"
printf 'Type exactly "%s" to continue: ' "$target"
IFS= read -r confirmation
[[ "$confirmation" == "$target" ]] || die "Confirmation did not match; nothing was written."

# --- 1. back up the old loader area ---
install -d "$backup_dir"
stamp=$(date +%Y%m%d-%H%M%S)
backup_file="$backup_dir/emmc-before-install-$stamp.bin"
printf '\nSaving the old loader area to %s...\n' "$backup_file"
dd if="$target" of="$backup_file" bs=512 count="$BOOT_START_SECTOR" conv=fsync status=none
sfdisk -d "$target" >"$backup_file.partitions" 2>&1 || true
sha256sum "$backup_file" | tee "$backup_file.sha256"

# --- 2. partition and format ---
printf '\nPartitioning %s...\n' "$target"
sfdisk --wipe always "$target" <<EOF
label: gpt
unit: sectors

start=$BOOT_START_SECTOR, size=$BOOT_SIZE_SECTORS, type=L, name="BOOT"
start=$SHARE_START_SECTOR, size=$SHARE_SIZE_SECTORS, type=L, name="SHARE"
start=$ROOT_START_SECTOR, type=L, name="ROOT"
EOF
partprobe "$target"
udevadm settle
mapfile -t new_parts < <(lsblk -lnpo NAME "$target" | tail -n +2)
((${#new_parts[@]} == 3)) || die "Expected three partitions on $target."
new_boot=${new_parts[0]}
new_share=${new_parts[1]}
new_root=${new_parts[2]}
for part in "$new_boot" "$new_share" "$new_root"; do
	wipefs -a "$part" >/dev/null
done
mkfs.ext4 -F -q -L BOOT "$new_boot"
mkfs.ext4 -F -q -L SHARE "$new_share"
mkfs.ext4 -F -q -L ALARMROOT "$new_root"
udevadm settle

# --- 3. loader: the first stage at sector 64 and the FIT at sector 16384, byte for byte from the SD card ---
loader_sectors=$((BOOT_START_SECTOR - LOADER_SECTOR))
printf '\nCopying the loader (%s sectors)...\n' "$loader_sectors"
dd if="$src_disk" of="$target" bs=512 skip="$LOADER_SECTOR" seek="$LOADER_SECTOR" count="$loader_sectors" conv=fsync status=none
src_loader_sum=$(dd if="$src_disk" bs=512 skip="$LOADER_SECTOR" count="$loader_sectors" status=none | sha256sum)
dst_loader_sum=$(dd if="$target" bs=512 skip="$LOADER_SECTOR" count="$loader_sectors" status=none | sha256sum)
[[ "$src_loader_sum" == "$dst_loader_sum" ]] || die "The loader on $target does not match the SD card's after copying."

# --- 4. system ---
dst_root=$(mktemp -d /tmp/ace-emmc-root.XXXXXXXX)
work_mounts+=("$dst_root")
mount "$new_root" "$dst_root"
mkdir -p "$dst_root/boot" "$dst_root/userdata"
work_mounts+=("$dst_root/boot")
mount "$new_boot" "$dst_root/boot"

tar_copy() {
	tar --one-file-system --xattrs --acls --numeric-owner -C "$1" -cpf - . | tar --xattrs --acls --numeric-owner -C "$2" -xpf -
}
printf '\nCopying the root filesystem...\n'
tar_copy "$src_root_mount" "$dst_root"
printf 'Copying /boot...\n'
tar_copy "$src_boot_mount" "$dst_root/boot"

# --- 5. point fstab and the boot entry at the new filesystems ---
src_share_dev=$(lsblk -lnpo NAME,LABEL "$src_disk" | awk '$2 == "SHARE" { print $1 }' | head -n 1)
old_root_uuid=$(blkid -s UUID -o value "$src_root_dev")
old_boot_uuid=$(blkid -s UUID -o value "$src_boot_dev")
old_share_uuid=""
[[ -z "$src_share_dev" ]] || old_share_uuid=$(blkid -s UUID -o value "$src_share_dev")
new_root_uuid=$(blkid -s UUID -o value "$new_root")
new_boot_uuid=$(blkid -s UUID -o value "$new_boot")
new_share_uuid=$(blkid -s UUID -o value "$new_share")
[[ -n "$old_root_uuid" && -n "$old_boot_uuid" && -n "$new_root_uuid" && -n "$new_boot_uuid" && -n "$new_share_uuid" ]] || die "Could not read filesystem UUIDs."

fix_uuids() {
	local file=$1
	sed -i "s/$old_root_uuid/$new_root_uuid/g; s/$old_boot_uuid/$new_boot_uuid/g" "$file"
	[[ -z "$old_share_uuid" ]] || sed -i "s/$old_share_uuid/$new_share_uuid/g" "$file"
}
fix_uuids "$dst_root/etc/fstab"
fix_uuids "$dst_root/boot/extlinux/extlinux.conf"
for old in "$old_root_uuid" "$old_boot_uuid" ${old_share_uuid:+"$old_share_uuid"}; do
	if grep -q "$old" "$dst_root/etc/fstab" "$dst_root/boot/extlinux/extlinux.conf"; then
		die "An SD-card UUID is still referenced on the eMMC; not finishing."
	fi
done
grep -q "root=UUID=$new_root_uuid" "$dst_root/boot/extlinux/extlinux.conf" || die "extlinux.conf does not point at the new root."

for required in boot/Image boot/initramfs-linux.img boot/extlinux/extlinux.conf etc/fstab usr/lib/os-release; do
	[[ -s "$dst_root/$required" ]] || die "The copied system is missing $required."
done
ls "$dst_root"/boot/dtbs/rockchip/rk3588s-gameforce-ace.dtb >/dev/null || die "The copied system is missing the Ace device tree."

sync
umount "$dst_root/boot"
umount "$dst_root"
for part in "$new_boot" "$new_share" "$new_root"; do
	e2fsck -fn "$part" >/dev/null || die "Filesystem check failed on $part."
done

printf '\nDone. The eMMC now holds a copy of this system and its loader.\n'
printf 'Old eMMC loader area saved as %s\n' "$backup_file"
printf 'Test it: power off, remove the SD card, power on. With the SD card inserted the Ace boots the card instead.\n'
