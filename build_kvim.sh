#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

export SOURCE_DATE_EPOCH=$(git -C "../u-boot" log -1 --pretty=%ct HEAD)

export AVBMODE=avb2
BOARD=kvim
FIP_DIR=fip-kvim
UBOOT_BIN="${SCRIPT_DIR}/uboot-bins/u-boot.bin"
UBOOT_BL2="${SCRIPT_DIR}/uboot-bins/u-boot.bin.usb.bl2"
UBOOT_TPL="${SCRIPT_DIR}/uboot-bins/u-boot.bin.usb.tpl"
LINEAGE_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
DEVICE_PATH="${LINEAGE_ROOT}/device/khadas/kvim"
VENDOR_PATH="${LINEAGE_ROOT}/vendor/khadas/kvim"

[[ -d "${VENDOR_PATH}" ]] && mkdir -p "${VENDOR_PATH}/radio"

./build.sh "$BOARD"
./generate-bins-new.sh "$FIP_DIR" ../u-boot/build/u-boot.bin "${BOARD}-base"
[[ -d "${VENDOR_PATH}" ]] && cp "$UBOOT_BIN" "${VENDOR_PATH}/radio/bootloader.img"
[[ -d "${VENDOR_PATH}" ]] && cp "$UBOOT_BL2" "${VENDOR_PATH}/radio/bootloader-bl2.img"
[[ -d "${VENDOR_PATH}" ]] && cp "$UBOOT_TPL" "${VENDOR_PATH}/radio/bootloader-tpl.img"

if [[ -d "${DEVICE_PATH}" ]]; then
    cd "$DEVICE_PATH" && ./setup-makefiles.py
fi
if [[ -d "${VENDOR_PATH}" ]]; then
    cd "$VENDOR_PATH"
    SHA_HEAD=$(git -C "${SCRIPT_DIR}/../u-boot" rev-parse HEAD)
    git add -A
    git commit -m "kvim: Update bootloader image prebuilt" \
               -m "Generated as of ${SHA_HEAD}"
fi
