# Native Linux OS (Alpine ARM64) for Boyue Likebook Ares Note K78 / K78W

**This is not a KOReader mod or Android skin — it is a complete, bare-metal Linux operating system (Alpine Linux 3.20 ARM64) that replaces Android on the Boyue Likebook Ares Note K78 / K78W (`Rockchip RK3368`).**

There is **zero Android userspace, zero ART/Dalvik JVM, zero SurfaceFlinger, and zero Boyue/Google services**. The device boots a real, lightweight Alpine ARM64 Linux system directly onto the hardware (non-destructively from microSD via Rockchip `LBA 64`, or persistently on eMMC via Stage-2 `switch_root` with automatic USB RNDIS + SSH rescue fallback).

**KOReader is simply one native Linux application** (and convenient full-screen launcher) running on top of this Linux OS — right alongside Dropbear SSH, USB RNDIS networking, Syncthing, direct `/dev/ebc` E-Ink rendering, raw `/dev/input` Wacom EMR, ALSA 48 kHz audio, and your own freestanding C / AArch64 / Python programs.

> **Disclaimer**: Independent hardware preservation and interoperability project for user-owned equipment. This repository contains **zero Boyue/Rockchip proprietary firmware binaries, kernel images, Wi-Fi blobs, prebuilt binaries, or SSH keys**. Users extract stock partitions (`boot.img`, `parameter.img`, `wbf.img`, `resource.img`, `recovery.img`, and Wi-Fi firmware) from their own device.

---

## Why Native Linux (Not a Modded KOReader on Android)

| Layer | Stock Android / Android KOReader | Native Alpine Linux (`likebook-k78-linux`) |
|---|---|---|
| **Operating System** | Android + ART/Dalvik JVM + Boyue/Google services | **Pure Alpine Linux 3.20 ARM64** — zero Android userspace, full POSIX shell, Dropbear SSH, Syncthing, freestanding C/NEON |
| **Boot & Risk** | Stock eMMC only | **Non-destructive microSD boot (`LBA 64`)** leaving Android 100% untouched on eMMC, or persistent eMMC `switch_root` with **automatic USB RNDIS + SSH rescue** |
| **E-Ink Display** | Android SurfaceFlinger / JNI overhead | **Direct `/dev/ebc` ioctls (`0x7000..0x7008`)** + AArch64 NEON 8→5-bit converter (`~2 ms`) + hardware **85 Hz A2-Waterfall** mode |
| **Hardware Access** | Sandboxed Android APIs | Raw `/dev/input` **Wacom EMR** (4096 pressure, tilt, hover, eraser), direct dual cold/warm PWM frontlight, raw **ALSA Wolfson WM8904** 48 kHz DAC, USB RNDIS gadget (`192.168.7.2`) |
| **Power & Sleep** | Android wakelocks & background drain | **Real kernel `suspend-to-RAM`** (`echo mem > /sys/power/state`) cleanly powering down Wi-Fi SDIO and USB OTG |
| **UI & Extensibility** | Tied to Android apps | **KOReader is optional**: run native KOReader ARM64 as your reading/app shell, SSH in over USB/Wi-Fi, or run any custom `/dev/ebc` Linux binary directly |

---

## What Native Linux Unlocks on the K78W

Because the K78W runs a real ARM64 Linux kernel + userspace with direct `/dev/ebc` 85 Hz E-Ink, Wacom EMR, USB RNDIS, and ALSA access, it becomes far more than an e-reader:

1. **A Bare-Metal ARM64 Linux Handheld (`RK3368`, 8× Cortex-A53, 2 GB RAM):** Full Alpine Linux environment with Dropbear SSH (`192.168.7.2` over USB RNDIS or Wi-Fi), **Tailscale VPN** (`k78-tailscale`), **remote `tmux` terminal** (`10_remux_tmux.lua` + `k78-tmux-ssh` over LAN/USB/Tailscale), Syncthing, freestanding `-nostdlib` AArch64 binaries, and reverse-engineered `/dev/ebc` 85 Hz graphics.
2. **Native Linux KOReader (Optional Default Shell):** Hardware-accelerated `/dev/ebc` framebuffer driver, 85 Hz A2-Waterfall pen responsiveness, dual cold/warm frontlight control, built-in **Web/PWA remote** (`remote.lua` on port `8780`), and true suspend-to-RAM.
3. **K78-SCREEN — 85 Hz Mini-Cintiq / 2nd E-Ink Linux Monitor:** Native Wayland/PipeWire ScreenCast + sub-1.2 ms `x86_64` Bayer/Text/HQ XOR-delta encoder + simultaneous 120 Hz Wacom stylus return over USB RNDIS (`< 1 ms`) or Wi-Fi.
4. **K78-TABLET — Native Linux Wacom Graphics Tablet + Trackpad + E-Ink ExpressKeys (`uinput`):** Freestanding 5 KB AArch64 daemon streaming 4096-level pressure, tilt X/Y, hover, eraser, trackpad, and customizable E-Ink ExpressKeys over outbound USB TCP (zero firewall rules).
5. **K78-BOARD — 85 Hz Infinite Vector Whiteboard:** Wacom pen draws (pressure + calligraphic tilt, shapes, eraser), finger pans cleanly with zero accidental marks, exports cropped **vector SVG**.
6. **K78-UPIC & Wave Synth + USB-MIDI Controller:** Freestanding AArch64 `-nostdlib` polyphonic **Xenakis UPIC / GENDYN** & **Dual-Wavetable** synthesizers driving the Wolfson WM8904 48 kHz DAC directly (draw sound arcs with Wacom pressure + contactless hover Theremin + 48 kHz WAV export), plus an **85 Hz class-compliant USB-MIDI (`f_midi`) / WebSocket Polyphonic Sequencer & 4ths Pad Controller** (`09_sidecar_rytm.lua`).
7. **Stock Android Companion — Boyue `.note` → PDF `/Ink` Converter:** Standalone Python tool for users still on stock Android (no root required).

---

## Architecture & Component Overview

| Component | Stack | What It Does |
|---|---|---|
| **Native Alpine Linux OS** | Alpine 3.20 ARM64 + stock Linux `4.4.103` kernel + minimal Debian `glibc` runtime | Boots with zero Android userspace via non-destructive Rockchip SDCard Boot (`LBA 64`) or Stage-2 `switch_root`, with automatic USB RNDIS (`192.168.7.2`) + Dropbear SSH rescue fallback. |
| **Direct `/dev/ebc` 85 Hz Driver** | Reverse-engineered `rk_epd` ioctls (`0x7000..0x7008`) + AArch64 NEON (`k78_ebc_neon.c`) | ~2 ms full-screen 8-bit → 5-bit even EBC conversion, hardware **85 Hz A2-Waterfall** mode, dual cold/warm PWM frontlight, real `suspend-to-RAM`. |
| **Native KOReader Frontend** | `koreader/ffi/` + `frontend/device/likebook/` + `k78tools.koplugin` | Runs official ARM64 KOReader natively on `/dev/ebc` (no Android wrapper) with a quick toolbar for E-Ink refresh mode, frontlight, Wi-Fi, Syncthing, native apps, and sleep. |
| **K78-SCREEN (85 Hz Monitor)** | Wayland Portal/PipeWire/GStreamer + `k78_enc_x64.c` (< 1.2 ms) + `k78_stream_neon.c` | Bayer 4×4 85 Hz / Crisp Text 85 Hz / Auto-HQ 16-gray + XOR-delta PackBits RLE over TCP `19781` (USB RNDIS or Wi-Fi) with live Wacom stylus return to the host. |
| **K78-TABLET (`uinput`)** | Freestanding AArch64 `k78_tablet_sender.c` (~5 KB) + `k78_tablet_host.py` | Exposes 3 virtual Linux devices: Wacom Tablet (4096 pressure, tilt X/Y, hover, eraser), relative Trackpad, and E-Ink ExpressKeys. Outbound USB TCP `19782` (zero firewall rules) + optional Wi-Fi UDP `19780`. |
| **K78-BOARD** | `07_tableau_blanc.lua` | 85 Hz infinite canvas: Wacom pen draws, finger pans cleanly with zero accidental marks, exports cropped vector SVG. |
| **K78-UPIC** | Freestanding AArch64 `k78_upic_engine.c` (`-nostdlib`, ALSA WM8904 48 kHz) + `03_xenakis_upic.lua` | Real-time graphic synthesizer inspired by Iannis Xenakis's UPIC: draw frequency arcs & waveforms with Wacom 4096-level pressure, contactless hover Theremin, stochastic GENDYN, spatial echo, and 48 kHz WAV export. |
| **Boyue `.note` Converter** | Pure Python + PyMuPDF (`tools/boyue_notes/`) | Decodes Boyue's proprietary LEB128 `.note` format (stock Android, no root) into standard PDF `/Ink` annotations readable by Okular, Zotero, Acrobat, etc. |

---

## Repository Layout

```text
├── Makefile                    # Cross-compiles all 6 freestanding AArch64 targets + x86_64 host encoder
├── build/                      # Native Linux OS builders (Stage-1, Stage-2 switch_root, Alpine rootfs, SD boot)
│   ├── build_boot_linux.py     # Stage-1 Alpine initramfs + Rockchip SHA-1 signed boot_linux.img
│   ├── build_boot_linux_stage2.py # Stage-2 switch_root image with automatic USB/SSH rescue fallback
│   ├── build_rootfs.py         # Persistent Alpine ARM64 + glibc + KOReader + Syncthing rootfs builder
│   ├── write_sd_boot.sh        # Non-destructive Rockchip SDCard Boot writer (LBA 64 magic + verify)
│   ├── k78-usb-reset           # Clean dwc_otg USB RNDIS / USB-MIDI (f_midi) gadget switcher
│   ├── k78-tailscale           # Userspace Tailscale VPN daemon wrapper for Alpine K78W
│   └── k78-tmux-ssh            # Dropbear SSH / Tailscale nc bridge for remote tmux control
├── src/                        # Freestanding AArch64 (-nostdlib) device daemons/NEON libs & host encoder
│   ├── k78_ebc_banner.c        # Freestanding AArch64 /dev/ebc boot/rescue splash banner
│   ├── k78_ebc_neon.c          # AArch64 NEON 8-bit -> 5-bit even EBC converter (libk78ebc.so)
│   ├── k78_enc_x64.c           # x86_64 <1.2 ms E-Ink Bayer/Text/HQ + XOR-delta PackBits encoder
│   ├── k78_stream_neon.c       # AArch64 freestanding stream decoder (libk78stream.so)
│   ├── k78_tablet_sender.c     # 120 Hz freestanding Wacom/Trackpad/ExpressKeys TCP streamer
│   ├── k78_upic_engine.c       # Freestanding AArch64 polyphonic Xenakis UPIC/GENDYN audio engine
│   └── rk_reboot.c             # Rockchip reboot-reason helper (loader/recovery/poweroff)
├── host/                       # Linux desktop companion daemons (Wayland E-Ink monitor & uinput tablet)
│   ├── k78_display_host.py     # Linux Wayland/PipeWire 2nd E-Ink monitor streamer (TCP 19781)
│   ├── k78_tablet_host.py      # Linux uinput Wacom/Trackpad/ExpressKeys receiver (TCP 19782 / UDP 19780)
│   └── k78-tablet-host.service # Example systemd --user service
├── koreader/                   # Optional native Linux KOReader shell, /dev/ebc FFI driver & built-in apps
│   ├── ffi/                    # Reverse-engineered /dev/ebc FFI definitions & 85 Hz framebuffer
│   ├── frontend/device/likebook/ # Native KOReader K78W device & dual-frontlight powerd drivers
│   ├── plugins/k78tools.koplugin/ # Quick toolbar (Favorites, E-Ink, Light, Wi-Fi/USB-MIDI, Apps) + Web/PWA remote
│   └── apps/                   # 03_xenakis_upic, 04_wave_synth, 05_tablette_pc, 06_ecran_eink, 07_tableau_blanc, 09_sidecar_rytm, 10_remux_tmux
├── tools/boyue_notes/          # Standalone Boyue stock .note -> PDF /Ink converter
└── docs/
    ├── 01-hardware-and-ebc.md  # RK3368 hardware map, /dev/ebc ioctls, 85 Hz Waterfall & deadlock modes
    ├── 02-sdcard-and-boot.md   # SDCard Boot LBA 64 magic, ANDROID! SHA-1 & 4-byte alignment quirks
    └── 03-boyue-note-format.md # Boyue .note LEB128 format specification
```

---

## Building the Native Binaries

All 6 AArch64 device binaries are **freestanding (`-nostdlib`)** — no ARM64 cross-libc sysroot is required, only `clang`, `lld`, and a host C compiler (`gcc` or `clang`):

```bash
make all       # Builds bin/* (device + host encoder) and koreader/libs/*.so
# Or individually:
make device    # 4 AArch64 static executables + 2 AArch64 NEON shared libraries
make host      # bin/libk78enc_x64.so (x86_64 host display encoder)
```

---

## Building Pure Linux Images (Using Your Own Device Backup)

1. **Back up your device's stock partitions** (via `rkdeveloptool` in Loader/MaskROM mode, USB ID `2207:330a`) into `stock/`:
   - `stock/boot_v311_stock.img`
   - `stock/parameter.img`, `stock/wbf.img`, `stock/resource.img`, `stock/recovery.img`
   - Extract your device's AP6236/AP6255 Wi-Fi firmware files into `blobs/firmware/`.
2. **Download open-source upstream archives** into `dl/`:
   - Alpine 3.20 ARM64 minirootfs + `dropbear`, `dropbear-scp`, `dnsmasq`, `busybox-extras`, and `dl/apks/` (`wpa_supplicant`, `iw`, `e2fsprogs`, `dosfstools`, `curl`, `nano`, etc.)
   - Debian 12 ARM64 `libc6` + `libgcc-s1` `.deb` packages (for native KOReader ARM64)
   - Official KOReader ARM64 (`koreader-remarkable-aarch64-v*.zip`) & Syncthing ARM64 static tarball
   - *(Optional)* [ink-away.koplugin](https://github.com/EmirErtorer/ink-away.koplugin) placed in `plugins/ink-away.koplugin` (or pointed to via `K78_INK_AWAY`)
3. **(Optional) Generate an SSH key** and point `K78_SSH_PUB` to your `.pub` key (default fallback root password is `k78` — change it on first login!).
4. **Build and write a non-destructive microSD**:
   ```bash
   make all
   K78_SSH_PUB=~/.ssh/id_ed25519.pub python3 build/build_boot_linux.py
   K78_SSH_PUB=~/.ssh/id_ed25519.pub python3 build/build_rootfs.py
   K78_SSH_PUB=~/.ssh/id_ed25519.pub python3 build/build_boot_linux_stage2.py

   # Non-destructive microSD boot (eMMC Android stays untouched; verify /dev/sdX carefully!)
   sudo build/write_sd_boot.sh /dev/sdX
   ```
   See [`docs/02-sdcard-and-boot.md`](docs/02-sdcard-and-boot.md) for partition layout, Stage-2 `switch_root` installation, and rescue recovery.

---

## Linux Host Setup (2nd E-Ink Monitor & Wacom Tablet)

### 1. Wacom Tablet / Trackpad / ExpressKeys (`uinput`)

Ensure your user can write to `/dev/uinput` (e.g., `input` or `uinput` udev rule), then run:

```bash
python3 host/k78_tablet_host.py
```

Or install [`host/k78-tablet-host.service`](host/k78-tablet-host.service) under `~/.config/systemd/user/`. Over USB RNDIS (`192.168.7.2`), the host initiates an outbound TCP connection to port `19782`, requiring **zero firewall configuration**.

### 2. 85 Hz Mini-Cintiq / 2nd E-Ink Monitor (Wayland / PipeWire)

Dependencies: Python 3, PyGObject (`gi`), `dbus-python`, GStreamer + PipeWire plugin (`gst-plugin-pipewire`), and `bin/libk78enc_x64.so` (`make host`).

```bash
# Open "06_ecran_eink" on the K78W, then on your Linux desktop:
python3 host/k78_display_host.py                 # USB RNDIS (default 192.168.7.2)
python3 host/k78_display_host.py --host <WIFI_IP> # Over Wi-Fi
```

Select a monitor, window, or **New Virtual Output** (KDE Plasma Wayland) in the XDG ScreenCast portal.

---

## Stock Android Tool: Boyue `.note` → PDF `/Ink`

Even without installing Native Linux, you can convert Boyue's proprietary `.note` files into standard PDF `/Ink` annotations:

```bash
pip install pymupdf
python3 tools/boyue_notes/boyue_note.py handwriting123456_0.note
python3 tools/boyue_notes/notes_to_pdf.py NOTES_DIR PDFS_DIR OUTPUT_DIR
```

See [`docs/03-boyue-note-format.md`](docs/03-boyue-note-format.md) for the reverse-engineered binary specification.

---

## Compatibility with Other Boyue Likebook (`RK3368`) Models

Only the **Likebook Ares Note (K78 / K78W)** has been hardware-verified so far, **do not flash eMMC on another model blindly**. However, because the Stage-1 microSD boot (`LBA 64`) is non-destructive and builds from your own device's stock partitions, this project is a direct starting point for the entire **Rockchip RK3368** Likebook family sharing the same `1872×1404` E-Ink panel and `/dev/ebc` kernel driver:

* **Likebook Muses (`T78D`)** — closest hardware twin (`RK3368`, 7.8" `1872×1404`, Wacom EMR, `/dev/ebc`).
* **Likebook Mars (`T80D`)** — same `RK3368` + 7.8" `1872×1404` + `/dev/ebc` (no Wacom EMR digitizer).
* **Likebook Mimas (`T103`) & Alita (`T103D`)** — same `RK3368` + Wacom EMR + 10.3" `1872×1404` panel + `/dev/ebc` (requires adjusting Wacom/touch axis limits, DPI, physical buttons, and Wi-Fi chip ID in `device.lua`).
* **Newer Rockchip e-readers (`RK3566` / `RK3326`, e.g., Likebook P78/P10, Meebook P78 Pro / M7):** the Alpine ARM64 userspace and native apps (`K78-SCREEN`, `K78-TABLET`, `K78-UPIC`, Tailscale, `tmux`) are portable, but require adapting the `boot.img` format and kernel `4.19`/`5.10` EBC/DRM interface.

Own one of these models and want to test non-destructive microSD boot or contribute a device profile? Feel free to open an Issue or PR!

---

## Safety Notes

- Always take a full eMMC partition backup before touching eMMC partitions.
- Never submit `epd_mode` values `4, 7, 10, 11, 12` to `/dev/ebc` — they deadlock `ebc_thread` in the RK3368 `4.4.103` kernel (see [`docs/01-hardware-and-ebc.md`](docs/01-hardware-and-ebc.md)).
- The RK3368 pinhole reset + USB MaskROM/Loader (`2207:330a`) makes recovery straightforward as long as you keep your stock backup.

## License

MIT — see [`LICENSE`](LICENSE). Third-party projects packaged at build time (Alpine Linux, Debian glibc, KOReader, Syncthing) retain their respective upstream licenses.
