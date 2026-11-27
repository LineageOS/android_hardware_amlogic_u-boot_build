#!/usr/bin/env bash

set -o errexit
set -o pipefail
set -o nounset
set -o xtrace

function usage() {
    echo "Usage: $0 [soc] [board] [fragment.cfg] [power-up key]"
}

if [[ $# -lt 2 ]]; then
    usage
    exit 22
fi

SOCFAMILY=${1}
REFBOARD=${2}
FRAGMENT=${3:-}
PWRKEYCODE=${4:-}

UBOOT_SRC="$(realpath "$(dirname "$0")/../u-boot")"

if ! [[ "$SOCFAMILY" == "g12a" || "$SOCFAMILY" == "g12b" || "$SOCFAMILY" == "sm1" ]]; then
    echo "${SOCFAMILY} is not supported - should be [g12a, g12b, sm1]"
    usage
    exit 22
fi

if [[ "$SOCFAMILY" == "sm1" ]]; then
    SOCFAMILY="g12a"
fi

bl2="bl2/bin/$SOCFAMILY"
bl30="bl30/bin/$SOCFAMILY"
bl31="bl31/bl31_1.3/bin/$SOCFAMILY"
fip="fip"
ddr="$fip/$SOCFAMILY"
dir="bl33/v2015"
VARIANT=${FRAGMENT:+$(basename "${FRAGMENT}" .cfg)}
TMP="uboot-bins-${REFBOARD}-${VARIANT:-base}-$(date +%Y%m%d-%H%M%S)"

TMP_GIT=$(mktemp -d)

TOOLCHAIN_PATH=

# Build the ptrace-based time-spoof wrapper early so we can install it as an
# aml_encrypt shim after the FIP blobs are downloaded.  aml_encrypt is
# statically linked, so LD_PRELOAD has no effect; fake_time intercepts
# SYS_time at the kernel level instead.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
FAKE_TIME="${SCRIPT_DIR}/fake_time"
rm -f "${FAKE_TIME}"
cc -O2 -o "${FAKE_TIME}" "${SCRIPT_DIR}/fake_time.c"

if command -v aarch64-none-elf-gcc &>/dev/null && command -v arm-none-eabi-gcc &>/dev/null; then
    echo "Using system toolchain"
else
    TOOLCHAIN_AARCH64=$TMP_GIT/gcc-linaro_aarch64-elf
    TOOLCHAIN_ARM=$TMP_GIT/gcc-linaro-arm-none-eabi

    mkdir "$TOOLCHAIN_AARCH64"
    wget -qO- https://developer.arm.com/-/cdn-downloads/permalink/legacy-linaro-gnu-toolchains/7.3-2018.05/gcc-linaro-7.3.1-2018.05-i686_aarch64-elf.tar.xz \
        | tar -xJ --strip-components=1 -C "$TOOLCHAIN_AARCH64"

    mkdir "$TOOLCHAIN_ARM"
    wget -qO- https://mirror.twds.com.tw/armbian-dl/_toolchain/gcc-linaro-arm-none-eabi-4.8-2014.04_linux.tar.xz \
        | tar -xJ --strip-components=1 -C "$TOOLCHAIN_ARM"

    TOOLCHAIN_PATH="$TOOLCHAIN_AARCH64/bin:$TOOLCHAIN_ARM/bin:"
fi

# FIP src and blX
get_fip_blx () {
    local GITBRANCH="aml-fip"
    git clone -n --depth=1 --filter=tree:0 --single-branch https://github.com/Stricted/deadpool_u-boot.git -b $GITBRANCH $TMP_GIT/FIP
    (
        cd "$TMP_GIT/FIP"
        git sparse-checkout set --no-cone "/$bl2" "/$bl30" "/$bl31" "/$fip"
        git checkout
    )
}

get_fip_blx || exit

# U-Boot (bl33) — symlink into TMP_GIT so mk_script finds it at the expected path
mkdir -p "$TMP_GIT/bl33"
ln -s "$UBOOT_SRC" "$TMP_GIT/$dir"

cat > "$TMP_GIT/mk" << 'EOF'
#!/bin/bash
source fip/mk_script.sh
EOF
chmod a+rwx,o-w "$TMP_GIT/mk"

(
    cd "$TMP_GIT/FIP"
    for i in "bl2" "bl30" "bl31" "fip"; do
        cp -r "$i" "$TMP_GIT" && sync
    done
)

# Replace each aml_encrypt binary with a fake_time wrapper so that the
# timestamp embedded by mk_script uses SOURCE_DATE_EPOCH rather than the
# wall clock.  The wrapper references $SOURCE_DATE_EPOCH from the
# environment (exported below) at runtime.
# The BPI FIP names the binary aml_encrypt_${SOC} (e.g. aml_encrypt_g12a),
# not plain aml_encrypt, so glob for all aml_encrypt* variants.
for _socdir in "$TMP_GIT/fip/g12a" "$TMP_GIT/fip/g12b"; do
    for _real in "${_socdir}"/aml_encrypt*; do
        [[ -x "$_real" ]] || continue
        mv "$_real" "${_real}.real"
        printf '#!/bin/bash\nexec "%s" "$SOURCE_DATE_EPOCH" "%s" "$@"\n' \
            "$FAKE_TIME" "${_real}.real" > "$_real"
        chmod +x "$_real"
    done
done

# custom power-up key
if [[ -n "$PWRKEYCODE" ]]; then
    board_cfg="$TMP_GIT/$dir/board/amlogic/configs/${REFBOARD}.h"
    head_tmp="$(mktemp "$TMP_GIT/tmp.XXXX")"
    awk -v pwr_key="$PWRKEYCODE" \
        '{if ($2=="CONFIG_IR_REMOTE_POWER_UP_KEY_VAL6") $3=pwr_key; print $0}' \
        "$board_cfg" > "$head_tmp"
    cp "$head_tmp" "$board_cfg"
fi

# Pre-configure u-boot so mk uses our .config rather than running defconfig itself
(
    cd "$TMP_GIT/$dir"
    rm -rf build/
    PATH="${TOOLCHAIN_PATH}${PATH}" CROSS_COMPILE=aarch64-elf- make "${REFBOARD}_defconfig"
    if [[ -n "${FRAGMENT}" ]]; then
        ./scripts/kconfig/merge_config.sh -O build build/.config "${FRAGMENT}"
    fi
)
# Replace the defconfig step in build_bl33.sh with a no-op
sed -i 's/make .*_defconfig.*/true/' "$TMP_GIT/fip/build_bl33.sh"

SOURCE_DATE_EPOCH=$(git -C "$UBOOT_SRC" log -1 --pretty=%ct HEAD)
export SOURCE_DATE_EPOCH
export TZ=UTC   # aml_encrypt's localtime() must interpret the frozen epoch as UTC

# mk_script passes AVBMODE/SYSTEMMODE to make on the command line (defaulting
# to "null"), which overrides anything exported in the environment, so the
# caller's AVBMODE must be translated into mk's --avb2 flag.
# Build fastboot flash/erase/download into bl33 (CONFIG_FASTBOOT_WRITING_CMD).
MK_ARGS=(--fastboot-write)
if [[ "${AVBMODE:-}" == "avb2" && "${BUILD_VERSION:-}" == "2015" ]]; then
    MK_ARGS+=(--avb2 --build-version 2015)
fi

(
    cd "$TMP_GIT"
    PATH="${TOOLCHAIN_PATH}${PATH}" CROSS_COMPILE=aarch64-elf- ./mk "${REFBOARD}" "${MK_ARGS[@]}" > /dev/null
)

mkdir "$TMP"
ln -sfn "$TMP" uboot-bins

cp "$TMP_GIT/build"/{u-boot.bin,u-boot.bin.sd.bin,u-boot.bin.usb.bl2,u-boot.bin.usb.tpl} "$TMP/" && sync
dd if="$TMP/u-boot.bin" of="$TMP/sd.img" conv=fsync bs=512 seek=1

date > "$TMP/info.txt"
echo "COMMIT: $(git -C "$UBOOT_SRC" rev-parse HEAD)" >> "$TMP/info.txt"

if [[ "$SOCFAMILY" == "g12b" ]]; then
    dd if=$TMP_GIT/bl2/bin/$SOCFAMILY/bl2.bin of=$TMP_GIT/bl2_info.bin bs=$((0x1)) count=$((0x53)) skip=$((0xba90))
    echo "bl2: $(< "$TMP_GIT/bl2_info.bin")" >> $TMP/info.txt
    dd if=$TMP_GIT/bl30/bin/$SOCFAMILY/bl30.bin of=$TMP_GIT/bl30_info.bin bs=$((0x1)) count=$((0x40)) skip=$((0x76d7))
    echo "bl30: $(< "$TMP_GIT/bl30_info.bin")" >> $TMP/info.txt
    dd if=$TMP_GIT/bl31/bl31_1.3/bin/$SOCFAMILY/bl31.img of=$TMP_GIT/bl31_info.bin bs=$((0x1)) count=$((0x58)) skip=$((0x1e038))
    echo "bl31: $(< "$TMP_GIT/bl31_info.bin")" >> $TMP/info.txt
else
    dd if=$TMP_GIT/bl2/bin/$SOCFAMILY/bl2.bin of=$TMP_GIT/bl2_info.bin bs=$((0x1)) count=$((0x53)) skip=$((0xbdb8))
    echo "bl2: $(< "$TMP_GIT/bl2_info.bin")" >> $TMP/info.txt
    dd if=$TMP_GIT/bl30/bin/$SOCFAMILY/bl30.bin of=$TMP_GIT/bl30_info.bin bs=$((0x1)) count=$((0x46)) skip=$((0x7d12))
    echo "bl30: $(< "$TMP_GIT/bl30_info.bin")" >> $TMP/info.txt
    dd if=$TMP_GIT/bl31/bl31_1.3/bin/$SOCFAMILY/bl31.img of=$TMP_GIT/bl31_info.bin bs=$((0x1)) count=$((0x58)) skip=$((0x1f078))
    echo "bl31: $(< "$TMP_GIT/bl31_info.bin")" >> $TMP/info.txt
fi

for component in "$TMP_GIT"/*; do
    if [[ -d "$component/.git" ]]; then
        echo "$(basename "$component"): $(git --git-dir="$component/.git" log --pretty=format:%H -1 HEAD)" >> "$TMP/info.txt"
    fi
done

if [[ "$REFBOARD" == "sm1_bananapim5_v1" ]]; then
    dd if=$TMP_GIT/$ddr/aml_ddr.fw of=$TMP_GIT/fw_version.bin bs=$((0x1)) count=$((0x13)) skip=$((0xb28d))
    dd if=$TMP_GIT/$ddr/aml_ddr.fw of=$TMP_GIT/fw_built.bin bs=$((0x1)) count=$((0x49)) skip=$((0xadd8))
    sed -i "s/ :/:/" $TMP_GIT/fw_built.bin | echo "DDR-FIRMWARE: $(< "$TMP_GIT/fw_version.bin")" >> $TMP/info.txt
    echo "$(< "$TMP_GIT/fw_built.bin")" >> $TMP/info.txt
    SOCFAMILY="sm1"
fi

[[ -n "$PWRKEYCODE" ]] && echo "KEY-POWER: $PWRKEYCODE" >> "$TMP/info.txt"
[[ -n "$FRAGMENT"   ]] && echo "FRAGMENT: $FRAGMENT"    >> "$TMP/info.txt"

echo "SOC: $SOCFAMILY"   >> "$TMP/info.txt"
echo "BOARD: $REFBOARD"  >> "$TMP/info.txt"

rm -rf "${TMP_GIT}"
