# FEX-Emu and Steam on the GameForce Ace

How to rebuild the FEX-Emu and Steam setup on the Ace from scratch. It assumes Arch Linux ARM from this project with a desktop (Phosh) already running.

Written on 5 December 2026, with FEX built from git on 25 November 2026 (`FEX-2611-99`). The steps were pieced together from the working Ace. They have not been rerun from a clean system as one sequence.

## Current state

| Part | State |
|---|---|
| FEX runs x86 programs | Works |
| x86 programs use the Mali GPU (OpenGL and Vulkan) | Works, with the Fedora RootFS |
| Steam starts, signs in, downloads games | Works |
| Native Linux games (tested with Megabonk) | Work |
| Steam's window | Freezes for a minute or two now and then, usually after a popup; it recovers |
| Launching a game through Proton | Failed before the read-only RootFS fix in step 3; not retested since |

## 1. Install the build tools

```sh
sudo pacman -S --needed base-devel git cmake ninja clang lld llvm pkgconf python python-setuptools nasm \
    qt6-base qt6-declarative sdl2-compat libepoxy squashfs-tools squashfuse
```

## 2. Build and install FEX

```sh
cd ~
git clone --recurse-submodules https://github.com/FEX-Emu/FEX.git
mkdir FEX/Build && cd FEX/Build
CC=clang CXX=clang++ cmake -DCMAKE_INSTALL_PREFIX=/usr -DCMAKE_BUILD_TYPE=Release -DUSE_LINKER=lld \
    -DENABLE_LTO=True -DBUILD_TESTING=False -DENABLE_ASSERTIONS=False -G Ninja ..
ninja -j4
sudo ninja install
```

Then register FEX as the handler for x86 programs and check it:

```sh
sudo systemctl restart systemd-binfmt
ls /proc/sys/fs/binfmt_misc/        # should list FEX-x86 and FEX-x86_64
```

If the two entries are missing, check that `/usr/lib/binfmt.d/FEX-x86.conf` and `FEX-x86_64.conf` exist, and reboot.

## 3. Install the Fedora RootFS

FEX needs an x86 system image (a RootFS). **Use Fedora 44, not Ubuntu.** FEX's Ubuntu 24.04 image has no x86 drivers for the Mali GPU, so everything falls back to software rendering and Steam's window becomes unusable. Fedora's image includes them (Panfrost for OpenGL, PanVK for Vulkan).

```sh
mkdir -p ~/.local/share/fex-emu/RootFS && cd ~/.local/share/fex-emu/RootFS
curl -fL -o Fedora_44.sqsh https://rootfs.fex-emu.gg/Fedora_44/2026-08-11/Fedora_44.sqsh
FEXRootFSFetcher "$PWD/Fedora_44.sqsh"       # prints the hash; expected fda4aaeab0fa69ba
unsquashfs -n -f -d Fedora_44 Fedora_44.sqsh
chmod a-w Fedora_44
```

The download is about 850 MB and the extracted folder about 2.8 GB. The image's address and hash come from <https://rootfs.fex-emu.gg/RootFS_links.json>; look there if a newer image has replaced this one.

**Do not skip the `chmod`.** It makes the RootFS's top folder read-only. Without it, the first Steam start creates a `home` folder inside the RootFS, full of empty copies of your home's folders. From then on Steam's runtime container sees those empty folders in place of your real home, and Steam exits a few seconds after every start.

Make it the default RootFS. On a fresh setup, create the config file:

```sh
mkdir -p ~/.config/fex-emu
echo '{"Config":{"RootFS":"Fedora_44"}}' > ~/.config/fex-emu/Config.json
```

If `~/.config/fex-emu/Config.json` already exists, change its `"RootFS"` value to `"Fedora_44"` instead, or pick it in the `FEXConfig` tool.

## 4. Check FEX and the GPU

```sh
FEXBash -c "uname -m; grep PRETTY_NAME /etc/os-release"
FEXBash -c "vulkaninfo --summary | grep -E 'deviceName|driverName'"
```

Expected: `x86_64`, `Fedora Linux 44`, and a Vulkan device named `Mali-G610 MC4` with driver `panvk`. A second device called `llvmpipe` is normal. If `llvmpipe` is the only device, the wrong RootFS is selected.

## 5. Install the Steam launcher

Valve only ships the launcher as a Debian package, so unpack it by hand:

```sh
mkdir ~/steam-deb && cd ~/steam-deb
curl -fLO https://repo.steampowered.com/steam/archive/stable/steam-launcher_latest_all.deb
ar x steam-launcher_latest_all.deb
tar -xf data.tar.xz
sudo cp -r usr/. /usr/
sudo cp -r lib/udev/. /usr/lib/udev/
```

Use `cp -r` as shown. Do not copy the package's `lib` folder straight onto `/lib`, and do not use `rsync`: on Arch `/lib` is a link to `/usr/lib`, and replacing it breaks the system. The package's `etc/apt` folder is not needed.

This gives you `/usr/bin/steam`, `/usr/lib/steam/` and the controller udev rules.

## 6. Start Steam

From a terminal inside the desktop session:

```sh
FEXBash -c steam
```

The first start downloads the Steam client (about 3 GB in `~/.local/share/Steam`), so it takes a while. Later starts take about a minute.

To confirm Steam's interface is on the GPU, look in `~/.local/share/Steam/logs/webhelper_gpu.txt` for a `GL_RENDERER` line that mentions `Mali-G610 MC4 (Panfrost)`.

To make the Steam icon in the app grid start it the same way, put a copy of the launcher entry in your home folder with its command changed:

```sh
mkdir -p ~/.local/share/applications
sed -E 's|^Exec=/usr/bin/steam %U$|Exec=FEXBash -c steam|; s|^Exec=steam (steam://[^ ]+)$|Exec=FEXBash -c "steam \1"|' \
    /usr/share/applications/steam.desktop > ~/.local/share/applications/steam.desktop
```

## Notes

- **Steam exits right after starting.** If `~/.local/share/Steam/logs/console-linux.txt` ends with `pv-adverb ... Failed to execute child process ... (No such file or directory)`, check for a `home` folder inside `~/.local/share/fex-emu/RootFS/Fedora_44`. Move it out (it can hold game settings written there by mistake), then run the `chmod a-w` from step 3.
- **Per user.** The RootFS, the FEX config and Steam all live in your home folder. Repeat steps 3 to 6 for another user.
- **Window freezes.** When Steam's window stops responding, wait. Steam restarts it after a minute or two, and downloads keep running meanwhile.
- **Thunks.** The Ace's FEX build also has the library-forwarding thunks built (using `nix`, `Data/nix/cmake_enable_libfwd.sh` and `-DBUILD_THUNKS=True`), but they are all switched off in the config. They are not needed for anything above, so these steps leave them out.
- **Updating FEX.** Run `git pull --recurse-submodules` in `~/FEX`, then `ninja -j4` and `sudo ninja install` in `~/FEX/Build`.
- **Reference.** The FEX wiki has pages on [setting up a RootFS](https://wiki.fex-emu.com/index.php/Development:Setting_up_RootFS) and on [Steam](https://wiki.fex-emu.com/index.php/Steam).
