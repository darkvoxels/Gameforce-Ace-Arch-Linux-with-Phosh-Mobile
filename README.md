# Arch Linux ARM on the GameForce Ace

> **Note:** Most of this project was created with the help of AI. It worked at the time of publishing (December 2026). The build pulls the latest Arch Linux ARM release and packages, so later versions of Arch Linux ARM, the kernel or other components may break the install.

Scripts that put a plain [Arch Linux ARM](https://archlinuxarm.org/) system on the GameForce Ace handheld (Rockchip RK3588S), booted by upstream [U-Boot](https://github.com/u-boot/u-boot). No ROCKNIX or vendor system image is needed.

The result is a normal Arch system: you update it with `pacman -Syu`, kernel included, and install whatever desktop and apps you like. Optional scripts add a touch desktop (Phosh), a proper gamepad device, power-button wake and an install to the internal eMMC.

## Status

Tested on one GameForce Ace, which had ROCKNIX on its eMMC beforehand. A unit still running the stock Android system is untested.

| Hardware | State |
|---|---|
| Display (1080x1920 DSI panel) and backlight | Works |
| Touchscreen | Works |
| GPU (Mali-G610) | Works with Mesa: OpenGL 3.1, OpenGL ES 3.1, Vulkan through `vulkan-panfrost` |
| Wi-Fi and Bluetooth | Work (firmware installed by the build script) |
| Buttons, D-pad, sticks, analog triggers | Work; see the gamepad script for a single standard gamepad |
| Vibration motors | Work |
| USB-C (host and charging), battery gauge | Work |
| Accelerometer (screen rotation) | Works |
| Sound card | Detected; no audio packages are installed (see [Notes](#notes)) |
| Suspend | Works; the power button only wakes it with the wake script |
| Boot from SD card or internal eMMC | Works |

Pinned versions: U-Boot v2026.07, Rockchip BL31 v1.47 and DDR blob v1.10, driver sources from Linux v7.3.5. Last tested with kernel 7.3.6.

## What is in this folder

| Script | Runs on | What it does |
|---|---|---|
| `build-gameforce-ace-arch.sh` | PC | Builds U-Boot and writes a bootable Arch Linux ARM SD card |
| `setup-gameforce-ace-phosh.sh` | Ace | Installs the Phosh touch desktop and starts it at boot |
| `setup-gameforce-ace-gamepad.sh` | Ace | Merges the controls into one Xbox-style gamepad |
| `setup-gameforce-ace-powerkey-wake.sh` | Ace | Lets the power button wake the Ace from suspend |
| `setup-gameforce-ace-gpu-clock.sh` | Ace | Runs the GPU at its rated 1000 MHz and keeps it at full speed (already applied on new cards) |
| `install-gameforce-ace-to-emmc.sh` | Ace | Copies the SD-card system and its loader to the internal eMMC |

Every script prints its options with `--help`. The four `setup-` scripts can be run again safely and have an `--undo` option.

## Quick start

### 1. Build the SD card (on a PC)

You need:
- An x86-64 Linux PC. The script is written for Arch Linux; Rockchip's DDR tool is an x86-64 binary.
- An SD card of 8 GiB or more. Everything on it is erased.
- These packages: `base-devel git curl python python-pyelftools python-yaml dtc swig openssl aarch64-linux-gnu-gcc libarchive parted e2fsprogs arch-install-scripts qemu-user-static qemu-user-static-binfmt`

Run it as your normal user. It asks for `sudo` when it needs it:

```sh
./build-gameforce-ace-arch.sh
```

It asks for the card's device (for example `/dev/sdX`) and makes you type the path a second time before it erases anything. It refuses eMMC devices. The build downloads its sources into `~/.cache/gameforce-ace-arch` and takes a while, because the new system is updated with `pacman` under emulation.

### 2. First boot

Insert the card and power on. You get a text login on the Ace's screen.

- Logins are the Arch Linux ARM defaults: `alarm` / `alarm` and `root` / `root`. Change both passwords.
- The green LED blinks as a heartbeat while Linux is running, which helps if the screen stays dark. A kernel update replaces the device tree and with it this LED setting.
- Networking is not configured for you. The Wi-Fi firmware is installed, so set up Wi-Fi with the tool you prefer.

### 3. Optional setup (on the Ace)

Copy the scripts to the Ace, for example with `scp`, or onto the card's `SHARE` partition from the PC (it is mounted at `/userdata` on the Ace). Each one needs a network connection for its packages.

```sh
sudo ./setup-gameforce-ace-phosh.sh          # touch desktop, reboot afterwards
sudo ./setup-gameforce-ace-gamepad.sh        # one standard gamepad
sudo ./setup-gameforce-ace-powerkey-wake.sh  # power button wakes from suspend
```

The GPU clock setup is already on the card. Run `setup-gameforce-ace-gpu-clock.sh` only on a system built before that was added, or with `--undo` to turn it off.

### 4. Install to the internal eMMC (optional)

This erases the eMMC, including any ROCKNIX or Android system on it. Boot from the SD card, then:

```sh
sudo ./install-gameforce-ace-to-emmc.sh --dry-run   # checks only, writes nothing
sudo ./install-gameforce-ace-to-emmc.sh
```

When it finishes, power off, remove the SD card and power on. The Ace now boots from the eMMC alone.

- The SD card must have been built with the current build script. The installer refuses older cards, because their loader gives a black screen when it boots from the eMMC.
- The first 16 MiB of the eMMC (partition table and old loader) are saved to `/userdata` on the SD card first. That is not a backup of your data.
- With an SD card from this project inserted, the Ace boots the card's system instead of the eMMC's. That makes the card a rescue system.

## The scripts in detail

### `build-gameforce-ace-arch.sh`

- Builds upstream U-Boot v2026.07 with the `gameforce-ace-rk3588s` configuration, Rockchip's BL31 and a DDR blob set to 1848 MHz for LPDDR4.
- Partitions the card: `BOOT` (1 GiB), `SHARE` (256 MiB, mounted at `/userdata`) and the root filesystem in the rest. All three are ext4.
- Unpacks the generic Arch Linux ARM aarch64 root filesystem and updates it with `pacman -Syu` in an emulated chroot.
- Adds what the Arch kernel lacks for this device, as DKMS modules built from mainline Linux sources: the display panel, the battery charger (needed for USB-C and the battery gauge), the analog sticks and the PWM used by the vibration motors. DKMS rebuilds them on every kernel update.
- Installs the Wi-Fi and Bluetooth firmware that `linux-firmware` does not carry.
- Sets the GPU up to run at its rated 1000 MHz and stay at full speed, using the files from `setup-gameforce-ace-gpu-clock.sh`. That script must be in the same folder as the build script.
- Writes an `extlinux.conf` boot entry and `fstab` that refer to the filesystems by UUID.

It does not install a desktop, audio packages, a network manager or an SSH server.

### `setup-gameforce-ace-phosh.sh`

Installs Phosh, its compositor (`phoc`), the on-screen keyboard and `greetd`, and logs one user in to Phosh at boot.

| Option | Meaning |
|---|---|
| `--user NAME` | Account to log in automatically (default: the user who ran `sudo`) |
| `--scale N` | Interface scale on the 1080x1920 panel (default 2; `off` keeps the packaged default) |
| `--touch a\|b\|off` | Touch rotation rule, only needed for kernels before 7.3.6 (default `off`) |
| `--keep-lock` | Keep the lock screen and its password prompt (off by default) |
| `--undo` | Remove what the script installed (packages stay) |

It also sets the accelerometer's orientation so automatic screen rotation works. To apply a change without rebooting, run `sudo rm -f /run/greetd.run && sudo systemctl restart greetd`.

### `setup-gameforce-ace-gamepad.sh`

The kernel exposes the Ace's controls as three separate devices, with the triggers on unusual axes, so games and browsers see split or missing controls. This script installs a small service that merges them into one "Microsoft X-Box 360 pad" device and hides the raw ones.

- Sticks are centred at start-up and have a small dead zone.
- L2 and R2 are analog triggers.
- The D-pad is reported as a hat.

### `setup-gameforce-ace-powerkey-wake.sh`

Without it, the Ace suspends normally but only plugging in the charger wakes it. The script installs a tiny DKMS kernel module that makes the power button's interrupt a wake source. It is loaded at boot and rebuilt on kernel updates.

### `setup-gameforce-ace-gpu-clock.sh`

The GPU's top frequency step is 1000 MHz, but the mainline kernel has no clock source that can produce 1000 MHz, so that step really runs at 850 MHz. The script does two things:

- **1000 MHz.** A tiny DKMS kernel module raises the one clock generator that only the GPU uses (NPLL) from 850 to 1000 MHz. It is loaded before the GPU driver at every boot and rebuilt on kernel updates. The voltage for this step is unchanged (850 mV, the chip's rated value).
- **Full speed all the time.** A udev rule sets the GPU's frequency governor to `performance`, which removes the ramp-up lag of the default on-demand governor.

The GPU draws more power when idle with this setup. `--undo` goes back to 850 MHz and the on-demand governor.

The build script puts this on every new card, so you only need to run the script yourself on an older install, or with `--undo`.

### `install-gameforce-ace-to-emmc.sh`

Copies the running SD-card system to the eMMC: it creates the same three partitions, copies the loader byte for byte, copies the root and boot filesystems, and rewrites the UUIDs in `fstab` and `extlinux.conf`. It only runs on an Ace that was booted from the SD card, and it asks you to type the eMMC's device path before it erases anything.

| Option | Meaning |
|---|---|
| `--dry-run` | Run every check and print the plan; write nothing |
| `--target DEV` | The eMMC device (detected automatically when there is exactly one) |
| `--backup-dir DIR` | Where the backup of the old loader area goes (default `/userdata`) |

## How the boot works

```mermaid
flowchart LR
    A[Boot ROM] --> B["First stage at sector 64<br/>DDR setup + U-Boot SPL"]
    B --> C["FIT at sector 16384<br/>BL31 + U-Boot"]
    C --> D["extlinux.conf<br/>on the BOOT partition"]
    D --> E[Arch Linux kernel]
```

1. The RK3588S boot ROM looks for a loader at sector 64, on the eMMC first and then on the SD card.
2. The first stage sets up the memory and loads the FIT image from sector 16384 of the same device.
3. U-Boot looks for `extlinux/extlinux.conf`, on the SD card first and then on the eMMC, and boots the kernel, initramfs and device tree named there.

Two details are specific to this project:

- **FIT layout.** The build script repacks U-Boot's FIT image with the node names and control device tree that the ROCKNIX loader accepts. On a unit that has ROCKNIX on its eMMC, that loader runs first and loads U-Boot from the SD card, and it rejects upstream's own layout. The control device tree is built from ROCKNIX's public U-Boot source; no ROCKNIX binary is used.
- **SPLL patch.** Linux assumes one clock generator, SPLL, runs at 702 MHz, and the display's DSI controller is clocked from it. The boot ROM leaves it at 351 MHz, and U-Boot v2026.07 only corrects it when the first stage boots from an SD card. Booted from the eMMC, the screen stayed black with the backlight on. The build script adds one line to U-Boot so SPLL is set on eMMC boots as well, and tags the loader's version with `-ace-spll` so the installer can recognise it.

## Notes

- **Audio.** The sound card is detected, but nothing audio-related is installed. Once you have installed your audio stack, the speaker is very quiet until you raise the codec's output level: `sudo amixer -c 0 sset "Output 2" 28 && sudo alsactl store` (needs `alsa-utils`).
- **Graphics.** The Mesa drivers come from the Arch Linux ARM repositories. Programs that need desktop OpenGL above 3.1 have to use their Vulkan renderer, if they have one.
- **Kernel updates.** `pacman -Syu` updates the kernel. Keep `dkms` and `linux-aarch64-headers` installed so the Ace's drivers are rebuilt.
- **Suspend messages.** The kernel logs a few power-management warnings on resume. They have not caused problems.
- **Recovery.** If a loader on the eMMC ever fails to start, the Ace will not fall back to the SD card. Recovery then needs Rockchip's MaskROM mode and `rkdeveloptool`, so keep a backup of anything you care about before installing to the eMMC.

## Credits

- [U-Boot](https://github.com/u-boot/u-boot) and the Linux kernel developers, for the upstream GameForce Ace support.
- [Arch Linux ARM](https://archlinuxarm.org/), for the root filesystem and packages.
- [rockchip-linux/rkbin](https://github.com/rockchip-linux/rkbin), for the BL31 and DDR binaries, which are downloaded at build time.
- [ROCKNIX](https://github.com/ROCKNIX), used as a reference for the Ace's boot setup.
- [Armbian firmware](https://github.com/armbian/firmware), for the Wi-Fi and Bluetooth firmware files.
