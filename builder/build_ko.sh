#!/usr/bin/env bash
set -euo pipefail

# Patch xdna-driver sources and compile amdxdna.ko against prepared kernel headers.
#
# Required env vars:
#   KERNEL_VERSION  - full kernel version string (e.g. 6.18.13-production+truenas)
#   KERNEL_SRC      - absolute path to prepared kernel headers directory
#   DRIVER_SRC      - absolute path to the amdxdna driver source directory
#                     (e.g. <workspace>/src/amdxdna-dkms/drivers/accel/amdxdna)
#
# Assumes config_kernel.h has already been generated in DRIVER_SRC by
# configure_kernel.sh before this script is called.
#
# Output:
#   ${DRIVER_SRC}/amdxdna.ko
#   Writes AMDXDNA_VERSION to $GITHUB_ENV  (if set)
#   Writes xdna_version    to $GITHUB_OUTPUT (if set)

: "${KERNEL_VERSION:?KERNEL_VERSION is required}"
: "${KERNEL_SRC:?KERNEL_SRC is required}"
: "${DRIVER_SRC:?DRIVER_SRC is required}"

[[ -d "${KERNEL_SRC}" ]] || { echo "ERROR: KERNEL_SRC '${KERNEL_SRC}' not found" >&2; exit 1; }
[[ -d "${DRIVER_SRC}" ]] || { echo "ERROR: DRIVER_SRC '${DRIVER_SRC}' not found" >&2; exit 1; }

drv_c="${DRIVER_SRC}/amdxdna_pci_drv.c"
[[ -f "${drv_c}" ]] || { echo "ERROR: ${drv_c} not found" >&2; exit 1; }

# Remove hardcoded MODULE_VERSION() — version is already advertised via
# DRM drm_driver.major/minor at runtime; the hardcoded value would shadow it.
sed -i '/^MODULE_VERSION(/d' "${drv_c}"

# Driver version (new xdna-driver layout): XDNA_DRIVER_VERSION in Makefile.
makefile="${DRIVER_SRC}/Makefile"
[[ -f "${makefile}" ]] || { echo "ERROR: ${makefile} not found" >&2; exit 1; }
xdna_modver=$(sed -nE 's/^XDNA_DRIVER_VERSION[[:space:]]*\?=[[:space:]]*([^[:space:]]+).*/\1/p' "${makefile}" | head -n1)
[[ -n "${xdna_modver}" ]] || { echo "ERROR: could not extract XDNA_DRIVER_VERSION from ${makefile}" >&2; exit 1; }
echo "Driver version: ${xdna_modver} (kernel: ${KERNEL_VERSION})"

# Fix: amdxdna_sva_fini must be called before mmdrop(client->mm).
# When FLM terminates dirty (SIGKILL / container stop), mm_users has already
# reached zero by the time DRM close runs; mmdrop then drops mm_count to zero
# and frees mm_struct, so the subsequent iommu_sva_unbind_device call traverses
# freed mm IOMMU SVA list entries, triggering a general protection fault.
# Swapping the two calls keeps the mm alive across the SVA unbind.
drm_c="${DRIVER_SRC}/amdxdna_drm.c"
[[ -f "${drm_c}" ]] || { echo "ERROR: ${drm_c} not found" >&2; exit 1; }
# Keep mm alive across SVA unbind (dirty FLM/container exit can race mm teardown).
awk '
  /^static void amdxdna_client_cleanup\(/ { in_fn = 1 }
  in_fn && /^\}/ { in_fn = 0 }
  in_fn && /^[[:space:]]+mmdrop\(client->mm\);/ {
    hold = $0; getline nxt
    if (nxt ~ /^[[:space:]]+amdxdna_sva_fini\(client\);/) {
      print nxt; print hold; next
    }
    print hold
    $0 = nxt
  }
  { print }
' "${drm_c}" > "${drm_c}.tmp" && mv "${drm_c}.tmp" "${drm_c}"
grep -q 'amdxdna_sva_fini(client)' "${drm_c}" \
  || { echo "ERROR: SVA ordering patch was not applied to ${drm_c}" >&2; exit 1; }
echo "Applied amdxdna_client_cleanup SVA-before-mmdrop fix"

# Workaround: configure_kernel.sh probe for pages_use_count can false-negative
# (probe misses linux/refcount.h). If the target kernel uses refcount_t for
# pages_use_count, force the matching branch in amdxdna_gem.c.
cfg="${DRIVER_SRC}/config_kernel.h"
if ! grep -q '^#define HAVE_6_16_shmem_pages_use_count_refcnt' "${cfg}" 2>/dev/null; then
  if grep -qE 'refcount_t[[:space:]]+pages_use_count' \
       "${KERNEL_SRC}/include/drm/drm_gem_shmem_helper.h" 2>/dev/null; then
    printf '\n#ifndef HAVE_6_16_shmem_pages_use_count_refcnt\n#define HAVE_6_16_shmem_pages_use_count_refcnt 1\n#endif\n' >> "${cfg}"
    echo "Patched config_kernel.h: HAVE_6_16_shmem_pages_use_count_refcnt=1"
  fi
fi


# Build the out-of-tree kernel module.
KBUILD_MODPOST_WARN=1 make -C "${KERNEL_SRC}" \
  M="${DRIVER_SRC}" \
  CFLAGS_MODULE="-DAMDXDNA_DEVEL" \
  OFT_CONFIG_AMDXDNA_PCI=y \
  modules
[[ -f "${DRIVER_SRC}/amdxdna.ko" ]] || { echo "ERROR: amdxdna.ko not found after build" >&2; exit 1; }
echo "Built: ${DRIVER_SRC}/amdxdna.ko"

[[ -n "${GITHUB_ENV:-}" ]]    && echo "AMDXDNA_VERSION=${xdna_modver}" >> "${GITHUB_ENV}"
[[ -n "${GITHUB_OUTPUT:-}" ]] && echo "xdna_version=${xdna_modver}"    >> "${GITHUB_OUTPUT}"
