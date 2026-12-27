# Fork of [fonix232/truenas-amdxdna](https://github.com/fonix232/truenas-amdxdna) by astral0pitek and neural network "Big Pickle" from OpenCode

The upstream repository is archived (read-only). This fork keeps the project alive and updates the CI build pipeline for newer TrueNAS releases.

> **Disclaimer:** This fork has never been tested! Use at your own risk and verify on a test machine first. If you ever test this, please let me know whether it was successful or not, and confirm that nothing broke and that everything is running truly stably on the TrueNAS system.

## Changes compared to upstream

### `builder/build_ko.sh` — kernel module build
- **SVA teardown fix retargeted:** the existing ordering fix (`amdxdna_sva_fini(client)` before `mmdrop(client->mm)` in `amdxdna_client_cleanup()`, which prevents a GPF when `iommu_sva_unbind_device()` walks an already-freed `mm_struct` on dirty FLM/container exit) now patches `amdxdna_drm.c` instead of `amdxdna_pci_drv.c`, matching the newer `amd/xdna-driver` source layout. An explicit file-existence check and a post-patch verification were added.
- **Driver version detection:** version is now read from `XDNA_DRIVER_VERSION` in the driver `Makefile` instead of parsing `AMDXDNA_DRIVER_MAJOR` / `AMDXDNA_DRIVER_MINOR` defines from `amdxdna_pci_drv.c`.
- **Kernel config probe workaround:** `configure_kernel.sh` can false-negative when probing `pages_use_count` (the probe misses `linux/refcount.h`). If the target kernel's `drm_gem_shmem_helper.h` uses `refcount_t pages_use_count`, the script forces the corresponding `HAVE_*_shmem_pages_use_count_refcnt` define in `config_kernel.h`.

### `.github/workflows/build.yml` — CI pipeline
- **Fixed `rocm_version` job output:** the `build-rocm-tools` job previously exposed `steps.ver.outputs.rocm_version`, which that step never produced. A new `Read rocm-tools version` step derives the version from the built `rocm-tools-*.raw` filename and exposes it as `steps.actual_ver.outputs.rocm_version`.

### `builder/get_xrt_version.sh` — XRT version detection
- Reads version defines from `src/CMake/settings.cmake` instead of the top-level `CMakeLists.txt` (where XRT no longer defines them).
- Simplified parsing with a direct regex match for `set(XRT_VERSION_MAJOR|MINOR|PATCH ...)` and removed the old `awk` fallback.

___
# truenas-amdxdna

Automated CI pipeline that produces a single self-extracting `.run` installer
containing [systemd-sysext](https://www.freedesktop.org/software/systemd/man/systemd-sysext.html)
images for the AMD XDNA kernel module and NPU firmware.

The `.run` auto-detects the running kernel and installs the matching variant.

## What's inside the bundle

| Image | Content | Kernel-versioned? |
|---|---|---|
| `amdxdna-<base_krel>.raw` | `amdxdna.ko` compiled from [amd/xdna-driver](https://github.com/amd/xdna-driver) | Yes — one per kernel + mode |
| `amdxdna-firmware.raw` | `amdnpu/` firmware from [linux-firmware git](https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git) | No — shared |

Both images use `ID=_any` in their extension-release files, making them
compatible with any TrueNAS OS version. Extensions are placed in
`/var/lib/extensions/` and merged over `/usr` by `systemd-sysext`.

## Repository layout

```
kernels.json                     Kernel build matrix
builder/
  1_fetch_firmware.sh            Fetch amdnpu firmware from kernel.org git, create npu.sbin symlinks
  2_prepare_headers.sh           Clone truenas/linux, apply config overlays, run modules_prepare
  3_package.sh                   Assemble sysext .raw images and single .run self-extractor
  installer-template.sh          Self-extracting installer (baked into .run at package time)
.github/
  workflows/build.yml            GitHub Actions CI workflow (5 jobs)
  copilot-instructions.md        AI assistant context for this repo
```

## kernels.json

Each entry defines a TrueNAS release to build for. Both production and debug
modes are built automatically.

```json
[
  {
    "base_version": "6.18.13",
    "truenas_tag":  "TS-26.0.0-BETA.1",
    "xdna_ref":     "main"
  }
]
```

| Field | Required | Description |
|---|---|---|
| `base_version` | yes | Kernel version number (e.g. `6.18.13`) |
| `truenas_tag` | yes | Git tag **or branch name** on [truenas/linux](https://github.com/truenas/linux) |
| `xdna_ref` | no | Branch/tag on amd/xdna-driver — defaults to `main` |
| `nightly` | no | If `true`, only built on scheduled runs or when `include_nightly` is set — defaults to `false` |

The full kernel release string `<base_version>-<mode>+truenas` is computed
automatically. Both `production` and `debug` are always built (their vermagic
strings differ, so each needs its own `.ko`).

## CI pipeline (GitHub Actions)

Five jobs, all re-runnable independently:

| Job | Runner | Purpose |
|---|---|---|
| `prepare-matrix` | ubuntu-24.04 | Read kernels.json, emit matrix JSON |
| `build-firmware` | ubuntu-24.04 | Fetch amdnpu firmware from kernel.org; cached by git commit |
| `prepare-headers` | ubuntu-22.04 | Clone truenas/linux, apply 3-overlay config, run modules_prepare; cached per tag+mode |
| `build` | ubuntu-22.04 | Restore headers cache, build amdxdna.ko, upload artifact |
| `package` | ubuntu-24.04 | Assemble all .raw images + single .run; re-run alone after installer changes |

Caches are keyed to avoid redundant work:
- Kernel headers: `truenas-kernel-headers-{kernel_sha}-{mode}-v11` (SHA resolved from tag or branch HEAD)
- Firmware: `amdxdna-firmware-{linux-firmware HEAD SHA}`

Nightly builds use branch refs (e.g. `linux-6.18`) instead of tags. The SHA
resolution in `prepare-matrix` ensures the kernel-headers cache correctly
invalidates when the branch advances.

To build a single release via `workflow_dispatch`, enter the `truenas_tag`
value (e.g. `TS-26.0.0-BETA.1`) in the **single_version** input.

## Installing on TrueNAS SCALE

Download `amdxdna-override.run` from the Actions run artifacts, copy to
TrueNAS, and run as root:

```bash
scp amdxdna-override.run root@freya:
bash amdxdna-override.run
```

The installer:
1. Auto-detects the running kernel via `uname -r`
2. Selects the matching `amdxdna-<base_krel>.raw` from the bundle
3. Lists available variants and exits cleanly if no match is found
4. Installs both `.raw` images into `/var/lib/extensions/`
5. Runs `systemd-sysext merge`, `depmod`, and `modprobe amdxdna`

Optional flags:
```
--sysext-dir <path>   Override install directory (default: /var/lib/extensions)
--no-reload           Skip module reload after merge
```

## After a TrueNAS system update

TrueNAS updates activate a new boot environment. `/var/lib/extensions/` is
on a writable dataset and persists across BEs, so the extensions survive
unless TrueNAS wipes that dataset. Re-run the installer if the module fails
to load after an update (a new kernel version will need a new CI build).

