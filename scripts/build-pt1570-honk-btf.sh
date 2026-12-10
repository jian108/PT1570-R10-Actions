#!/usr/bin/env bash
# Build a detached BTF blob for the exact PT1570-R10 kernel headers.
# The blob is packaged by daeuniverse/openwrt-packages/vmlinux-btf.
set -euo pipefail

TOPDIR="${1:?usage: build-pt1570-honk-btf.sh <openwrt-buildroot> <daeuniverse-feed>}"
FEED="${2:?missing daeuniverse feed path}"
OUT="${TOPDIR}/.honk-btf"
mkdir -p "${OUT}"

# Find the actual RTL9617C Linux kernel headers.
# Do not use -type f because autoconf.h may be a symlink.
KDIR=""

while IFS= read -r header; do
  case "${header}" in
    "${TOPDIR}"/build_dir/target-*/linux-*/linux-*/include/generated/autoconf.h)
      candidate="${header%/include/generated/autoconf.h}"

      if [[ -f "${candidate}/include/linux/kconfig.h" ]]; then
        KDIR="${candidate}"
        break
      fi
      ;;
  esac
done < <(
  find "${TOPDIR}/build_dir" \
    -path '*/include/generated/autoconf.h' \
    -print | sort
)

if [[ -z "${KDIR}" ]]; then
  echo "::error::Target Linux kernel headers not found"
  echo "========== Available autoconf.h files =========="
  find "${TOPDIR}/build_dir" \
    -path '*/include/generated/autoconf.h' \
    -print || true
  echo "========== Target Linux directories =========="
  find "${TOPDIR}/build_dir" \
    -maxdepth 4 -type d -name 'linux-*' -print || true
  exit 1
fi

echo "Selected Linux kernel headers: ${KDIR}"

CROSS_GCC="$(find "${TOPDIR}"/staging_dir/toolchain-*/bin -maxdepth 1 \
  -type f -name '*-openwrt-linux-musl-gcc' | head -n1)"
[[ -n "${CROSS_GCC}" ]] || {
  echo "::error::OpenWrt cross GCC not found in staging_dir/toolchain-*"
  exit 1
}
TOOLCHAIN_BIN="$(dirname "${CROSS_GCC}")"
CROSS_PREFIX="${TOOLCHAIN_BIN}/$(basename "${CROSS_GCC}" | sed 's/gcc$//')"
STAGING_DIR="$(find "${TOPDIR}/staging_dir" -mindepth 1 -maxdepth 1 -type d -name 'target-*' | head -n1)"
[[ -d "${STAGING_DIR}" ]] || { echo "::error::target STAGING_DIR not found"; exit 1; }
export STAGING_DIR STAGING_DIR_HOST="${TOPDIR}/staging_dir/host"
export PATH="${TOOLCHAIN_BIN}:${PATH}"

KERNEL_RELEASE=""

if [[ -f "${KDIR}/include/config/kernel.release" ]]; then
  KERNEL_RELEASE="$(cat "${KDIR}/include/config/kernel.release")"
elif [[ -f "${KDIR}/include/generated/utsrelease.h" ]]; then
  KERNEL_RELEASE="$(
    sed -n 's/^#define UTS_RELEASE "\(.*\)"$/\1/p' \
      "${KDIR}/include/generated/utsrelease.h"
  )"
fi

if [[ -z "${KERNEL_RELEASE}" || "${KERNEL_RELEASE}" == "<"* ]]; then
  echo "::error::Cannot determine real Linux kernel release"
  echo "KDIR=${KDIR}"
  ls -la "${KDIR}/include/config/" 2>/dev/null || true
  ls -la "${KDIR}/include/generated/" 2>/dev/null || true
  exit 1
fi

echo "Resolved kernel release: ${KERNEL_RELEASE}"

echo "Kernel headers: ${KDIR}"
echo "Kernel release: ${KERNEL_RELEASE}"
echo "Cross compiler: ${CROSS_PREFIX}gcc"
echo "STAGING_DIR: ${STAGING_DIR}"

# PT1570-R10 is aarch64_cortex-a53 (arm64 kernel).
LINUX_KARCH=arm64
CC="${CROSS_PREFIX}gcc"
btf_cflags=(
  -nostdinc
  -isystem "$("${CC}" -print-file-name=include)"
  -D__KERNEL__
  -include "${KDIR}/include/linux/kconfig.h"
)
for extra in "${KDIR}/include/linux/compiler-version.h" "${KDIR}/include/linux/compiler_types.h"; do
  [[ ! -f "${extra}" ]] || btf_cflags+=(-include "${extra}")
done
btf_cflags+=(
  -I"${KDIR}/arch/${LINUX_KARCH}/include"
  -I"${KDIR}/arch/${LINUX_KARCH}/include/generated"
  -I"${KDIR}/include"
  -I"${KDIR}/include/generated"
  -I"${KDIR}/arch/${LINUX_KARCH}/include/uapi"
  -I"${KDIR}/arch/${LINUX_KARCH}/include/generated/uapi"
  -I"${KDIR}/include/uapi"
  -I"${KDIR}/include/generated/uapi"
  -I"${KDIR}"
  -mcpu=cortex-a53
  -std=gnu11 -funsigned-char -fshort-wchar -fno-common -fno-PIE
  -O2 -g -gdwarf-4 -fno-eliminate-unused-debug-types
  -Wno-error -Wno-unused-function -Wno-unused-variable
)

rm -f "${OUT}"/*.o "${OUT}"/vmlinux
for unit in core modules private; do
  source="${FEED}/src/shadow_btf_${unit}.c"
  [[ -f "${source}" ]] || { echo "::error::Missing BTF source: ${source}"; exit 1; }
  if [[ "${unit}" == core ]]; then
    "${CC}" "${btf_cflags[@]}" -c "${source}" -o "${OUT}/shadow_btf_${unit}.o"
  elif ! "${CC}" "${btf_cflags[@]}" -c "${source}" -o "${OUT}/shadow_btf_${unit}.o" 2>"${OUT}/shadow_btf_${unit}.err"; then
    echo "::warning::Optional BTF stub ${unit} did not compile; continuing with core types"
    sed -n '1,20p' "${OUT}/shadow_btf_${unit}.err" || true
    rm -f "${OUT}/shadow_btf_${unit}.o"
  fi
done

objs=("${OUT}"/shadow_btf_*.o)
"${CROSS_PREFIX}ld" -r -o "${OUT}/shadow_btf.o" "${objs[@]}"
"${CROSS_PREFIX}readelf" -S "${OUT}/shadow_btf.o" | grep -q '\.debug_info' || {
  echo "::error::BTF stub object has no DWARF .debug_info"
  exit 1
}

if pahole --help 2>&1 | grep -q -- '--btf_encode_detached'; then
  pahole --btf_encode_detached="${OUT}/vmlinux" "${OUT}/shadow_btf.o"
else
  pahole -J "${OUT}/shadow_btf.o"
  "${CROSS_PREFIX}objcopy" --dump-section .BTF="${OUT}/vmlinux" "${OUT}/shadow_btf.o"
fi

python3 - "${OUT}/vmlinux" <<'PY'
import struct, sys
data = open(sys.argv[1], "rb").read()
if len(data) < 24:
    sys.exit("BTF blob is too short")
magic, version, flags, hdr_len, type_off, type_len, str_off, str_len = struct.unpack("<HBBIIIII", data[:24])
if magic != 0xEB9F or not type_len:
    sys.exit(f"invalid BTF header: magic={magic:#x}, type_len={type_len}")
print(f"Verified BTF: version={version}, types={type_len}, strings={str_len}, size={len(data)}")
PY

pahole -C sk_buff "${OUT}/shadow_btf.o" >/dev/null
echo "VMLINUX_BTF_SRC=${OUT}/vmlinux" >> "${GITHUB_ENV}"
echo "VMLINUX_BTF_VERSION=${KERNEL_RELEASE}" >> "${GITHUB_ENV}"
echo "VMLINUX_BTF_KERNEL_RELEASE=${KERNEL_RELEASE}" >> "${GITHUB_ENV}"
echo "HONK_VERSION=0.1.0_beta7" >> "${GITHUB_ENV}"
echo "HONK_GIT_TAG=v0.1.0-beta.7" >> "${GITHUB_ENV}"
echo "BTF ready: ${OUT}/vmlinux (${KERNEL_RELEASE})"
