![Banner](banner.png)

# SamFWDumper

A free tool that downloads Samsung firmware and pulls out the parts you need. No software to install, it all runs in your browser through GitHub Actions.

## What This Actually Means

You know those big firmware files from SamFW? This tool:
- Downloads that file for you
- Opens it up
- Grabs only what you asked for
- Gives you a download link

You don't need a powerful computer. You don't need to install anything. GitHub's servers do all the work.

---

## Before You Start

- Click the **Fork** button at the top right of this page and click fork to ur git account
- Go to the **Actions** tab on your fork. If workflows are disabled, click **"I understand my workflows"**

Done. You only do this once.

---

## How to Get a Firmware Link

Before using this tool, you need a direct download link from SamFW. Here's how:

1. Go to [samfw.com](https://samfw.com) and search for your device, you can type the model number (e.g., `SM-S918B`) or the device name (e.g., `S23 Ultra`), then pick your region/CSC (e.g., `EUX`)

2. Choose the firmware version, then click the red button **"Download SamFW Server"**

4. Wait a moment, a **"Download"** button will appear. Click it, then **cancel the download immediately**

5. Now right-click the same **"Download"** button again (or long-press if you're on Android) and select **"Copy link address"**

That link is what you'll paste into the workflow.

---

## Two workflows per tool: SamFW and samloader

| Workflow | Input | Use when |
|---|---|---|
| **Images Extractor** / **System Files Extractor** | SamFW direct link | The firmware is already on SamFW |
| **Images Extractor (samloader)** / **System Files Extractor (samloader)** | Model, CSC, IMEI (e.g. `SM-S901B`, `EUX`, `350330051234562`) | You want the **latest** firmware straight from Samsung before SamFW has it |

The samloader workflows have the same options as the SamFW ones, only the first inputs differ:

- `model`, `csc`, `imei`: required.
- **Force download version** (tick the box, then fill the version field, e.g. `S901BXXSPGZK3`): GitHub can't grey out a field, so the version field is simply ignored unless the box is ticked. Samsung's server only serves the **latest** build, so if the latest is a different version the run stops before downloading anything. Leave the box unticked to download whatever is latest.
- Network steps are retried up to 3 times.

**Output (GoFile):** the file is named after the firmware, e.g. `S901BXXSPGZK3-firmware-dump.zip` (`...-system-files.zip` for System Files). It contains a `firmware-info.txt` with model, CSC, AP / BL / CP / CSC / HOME_CSC versions and the package file list. GitHub Releases get the same text in the release notes.

**Pinning samloader:** the *Install samloader* step prints `samloader commit: <sha>`. Paste that into `SAMLOADER_REF` at the top of the workflow to stop upstream changes from breaking your runs.

## Two Ways to Use It

### 1. Extract Full Partition Images
Gets you the raw image files from the firmware. These are the big pieces that make up Android, you can flash them, inspect them, or use them in other projects.

**When you'd use this:** You need a specific image file to flash with Odin, look through, or include in a mod/patch.

**Which partitions can you grab?**

`boot` `dtbo` `init_boot` `odm` `odm_dlkm` `product` `recovery` `system` `system_dlkm` `system_ext` `vbmeta` `vbmeta_system` `vendor` `vendor_boot` `vendor_dlkm`

**How:**
- Go to **Actions** → **Images Extractor**
- Paste your SamFW link
- Pick compression 0~9 (0 = fast but big file, 9 = slow but small file)
- Choose upload destination (GoFile or GitHub Releases)
- Tick the partitions you want
- Pick the **output filesystem** (see below)
- Optionally turn on **debloat** (see below)
- Hit **Run workflow**. Wait a few minutes. Download link appears.

#### Convert to EROFS / ext4 (no PC needed)
Samsung ships `system`, `product`, ... as EROFS, ext4 or F2FS, and many phone tools cannot open F2FS. The **Convert to** option rebuilds every filesystem partition (system, system_ext, product, vendor, vendor_dlkm, system_dlkm, odm, odm_dlkm) on the GitHub runner, so you download something you can open directly:

| Option | Result |
|---|---|
| `erofs` (default) | EROFS image. **EROFS compression** `lz4hc` (smallest), `lz4` (faster) or `none` |
| `ext4` | ext4 image, shrunk to its minimum size |
| `original` | Keep the filesystem as it is (F2FS is converted to EROFS because F2FS cannot be rebuilt here) |

Boot, vendor_boot, dtbo, vbmeta, recovery, ... are never touched. Sparse images are un-sparsed first. If one image cannot be converted, the original is kept and a warning is shown, so you still get your files.

Tip: set **Compression level** to `none` when downloading to a phone, EROFS is already compressed.

#### Debloat (optional)
Turn on **debloat** and the images are debloated *before* they are packed, using a UN1CA-style debloat file:

- The list is [`debloat/debloat.sh`](debloat/debloat.sh) in this repo. Edit it any time (GitHub web editor works), commit, run again. No other file/URL option.
- It applies to `system`, `system_ext`, `product` and `vendor` (whichever you ticked). Entries are paths **relative to the partition root**, exactly like UN1CA: `SYSTEM_DEBLOAT+="..."`, `PRODUCT_DEBLOAT+="..."`, `SYSTEM_EXT_DEBLOAT+="..."`, `VENDOR_DEBLOAT+="..."`.
- The UN1CA helpers `GET_PROP`, `SET_PROP`, `GET_FLOATING_FEATURE_CONFIG`, `SET_FLOATING_FEATURE_CONFIG` and `DELETE_FROM_WORK_DIR` work (they read the stock firmware you are dumping). `ADD_TO_WORK_DIR` needs the UN1CA firmware cache, so it is skipped. Unknown UN1CA functions are skipped with a note, they do not crash the run.
- Entries that don't exist in the image are simply skipped, they never fail the run. If the list itself is missing or has a syntax error you get a warning and the images are converted without debloat.
- Every removed entry is printed in the log.

### 2. Pull Specific Files and Folders
Digs into the firmware and pulls out individual files like folders, apps, configs, libraries, ringtones, build.prop, PIT from CSC or whatever you tick.

**When you'd use this:** You want a folder, an app, a config file to study, camera tuning data, boot animation files, AI files, anything sitting inside the system.

**Which files and folders can you pull?**

| What | What's inside |
|---|---|
| `app` | Preinstalled apps (APKs) |
| `bin` | System binaries |
| `cameradata` | Camera tuning files |
| `etc` | Configs and permissions |
| `lib` | 32-bit libraries |
| `lib64` | 64-bit libraries |
| `media` | Sounds, fonts, boot animation |
| `priv-app` | Privileged system apps |
| `saiv` | Samsung AI Vision stuff |
| `config` | XML configs |
| `super config` | Super image metadata (for repacking) |
| `build.prop` | Device info and fingerprint |
| `framework-res RRO` | Overlay APK from product partition |
| `PIT file` | Partition table from CSC |
| `wallpaper-res.apk` | Wallpaper APK from priv-app |

**How:**
- Go to **Actions** → **System Files Extractor**
- Paste your SamFW link
- Pick compression 0~9 (0 = fast but big file, 9 = slow but small file)
- Choose upload destination (GoFile or GitHub Releases)
- Tick what you need
- Hit **Run workflow**. Wait a few minutes. Download link appears.

## What's Happening Behind the Scenes

1. Downloads the firmware zip
2. Unzips it, finds the AP tar (and CSC when extracting PIT)
3. Checks for dynamic partitions and unpacks super.img if found
4. Grabs exactly what you selected, nothing extra
5. (Images Extractor) optionally converts to EROFS/ext4 and debloats
6. Packages everything as `.xz`, `.tar.xz` or raw images (`none`)
7. Uploads to **GitHub Releases** or **GoFile** and gives you a link

Works on both legacy and modern Samsung devices. If the device uses A/B slots, partition names are kept untouched (`_a` and `_b`).

## License

This project is licensed under the [PolyForm Noncommercial License 1.0.0](LICENSE) — personal and non-commercial use only. See the [LICENSE](LICENSE) file for the full terms.

For commercial licensing inquiries, contact the repository owner via GitHub.

## Used tools

This project relies on several open-source tools:

- [android-tools](https://github.com/nmeum/android-tools) (Apache-2.0) — Android platform utilities
- [apktool](https://github.com/iBotPeaches/Apktool) (Apache-2.0) — APK reverse engineering
- [erofs-utils](https://github.com/sekaiacg/erofs-utils) (GPL-2.0/Apache-2.0) — EROFS filesystem tools
- [lpunpack/lpdump](https://github.com/LonelyFool/lpunpack_and_lpmake) (Apache-2.0) — Dynamic partition unpacking
- [platform/build](https://android.googlesource.com/platform/build) (Apache-2.0) — Android build system
- [e2fsprogs](https://github.com/tytso/e2fsprogs) (GPL-2.0/LGPL-2.1) — Ext4 filesystem utilities
- [xz](https://github.com/tukaani-project/xz) (LGPL-2.1/GPL-2.0) — Compression library
- [lz4](https://github.com/lz4/lz4) (BSD-2-Clause) — Fast compression

Upload integration via [GoFile API](https://gofile.io/api) and inspired by [Sushrut1101/GoFile-Upload](https://github.com/Sushrut1101/GoFile-Upload).

## Credits

<div align="center">

<a href="https://samfw.com" target="_blank"><img src="https://img.shields.io/badge/🌐_SamFW-Firmware_Source-181717?style=for-the-badge&labelColor=1428A0" alt="SamFW"></a><br>
<sub>The platform that makes firmware accessible to everyone. The backbone this project stands on.</sub>

---

<table>
<tr>
<td align="center" width="200">
<a href="https://github.com/DevCat3" target="_blank">
<img src="https://github.com/DevCat3.png" width="64" height="64" style="border-radius:50%"><br>
<b>DevCatowa</b>
</a><br>
<sub>For helping in writing scripts that shaped the soul of this repo. an inspiring catowa. </sub>
</td>
<td align="center" width="200">
<a href="https://github.com/QOS3" target="_blank">
<img src="https://github.com/QOS3.png" width="64" height="64" style="border-radius:50%"><br>
<b>QOS3</b>
</a><br>
<sub>For being our كطري </sub>
</td>
<td align="center" width="200">
<a href="https://github.com/armond0x" target="_blank">
<img src="https://github.com/armond0x.png" width="64" height="64" style="border-radius:50%"><br>
<b>ARMOND</b>
</a><br>
<sub>For the extraordinary commitment of being alive. Truly, it's enough we see you. </sub>
</td>
</tr>
</table>

</div>

---

Copyright © 2026 Xiatsuma. All rights reserved.
