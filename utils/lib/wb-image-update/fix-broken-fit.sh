#!/bin/bash

set -e

# shellcheck source=utils/lib/wb_env.sh
. /usr/lib/wb-utils/wb_env.sh
wb_source "of"

# FIXME: wirenboard,wirenboard-720 is obsolete, use wirenboard,wirenboard-7xx instead.
# It requires wirenboard-7xx entries in older DTS.
# See https://wirenboard.bitrix24.ru/workgroups/group/218/tasks/task/view/61070/
if of_machine_match "wirenboard,wirenboard-7xx" || of_machine_match "wirenboard,wirenboard-720"; then
    # replace broken factoryreset FITs
    FACTORYRESET_FIT="/mnt/data/.wb-restore/factoryreset.fit"

    # do not fail during rootfs build
    if [ -e "$FACTORYRESET_FIT" ]; then
        FACTORYRESET_SHA256="$(sha256sum "$FACTORYRESET_FIT" | awk '{print $1}')"

        BROKEN_STABLE_FITS=(
            "7ca056ba02c24f882283d16a0c0ee4cc2c0a92cd509fabb89021cb5305b61a3a"
            "9ef0b4ac68d0c839a6ee59788a6230a3a21988472b006a6e37f4f1b6cfe73cc7"
            "82618e593e59fa571c298d64e596188df5877ead0207a9611eee1a5c4f5036d9"
            "b5e21070b69a0a258471c12f199f5f52c4d455b0cc5fbed7c4d2b055b21beccb"
        )

        BROKEN_TESTING_FITS=(
            "edd8d2735dbd3d7b616eea64fab6ff4acf7c3729e27a4085576d60c843b280b1"
        )

        download_fixed_fit() {
            URL="$1"
            shift
            for broken in "$@"; do
                if [[ "$FACTORYRESET_SHA256" == "$broken" ]]; then
                    echo "Broken factory FIT found, downloading a working one"
                    wget -O "${FACTORYRESET_FIT}.new" "${URL}?broken&from=${FACTORYRESET_SHA256}&serial=$(wb-gen-serial -s)"
                    local was_immutable=$(lsattr -l $FACTORYRESET_FIT | grep "Immutable" || true)
                    chattr -i $FACTORYRESET_FIT
                    mv "${FACTORYRESET_FIT}.new" "$FACTORYRESET_FIT"
                    sync
                    [[ -n "$was_immutable" ]] && chattr +i $FACTORYRESET_FIT
                    break
                fi
            done
        }

        STABLE_FIT_URL="https://fw-releases.wirenboard.com/fit_image/stable/7x/latest.fit"
        download_fixed_fit "$STABLE_FIT_URL" "${BROKEN_STABLE_FITS[@]}"

        TESTING_FIT_URL="https://fw-releases.wirenboard.com/fit_image/testing/7x/latest.fit"
        download_fixed_fit "$TESTING_FIT_URL" "${BROKEN_TESTING_FITS[@]}"
    fi
fi

# Trixie bootlets of WB7/WB8 before wb-initramfs 1.6.3 fill the Debug USB RAM disk with zeros,
# and FW button flashing runs out of memory: replace such a factory FIT once latest.fit is fixed
fit_header_has() {
    # FIT root properties (release-target, firmware-compatible) are in the first bytes
    head -c 4096 | tr '\0' '\n' | grep -aqF -- "$1"
}

replace_factory_fit_filling_ramdisk() {
    local url="https://fw-releases.wirenboard.com/fit_image/stable/$1/latest.fit"
    local fit="/mnt/data/.wb-restore/factoryreset.fit"
    local feature="+bootlet-sparse-ramdisk "
    # wget waits for a silent server for hours by default, and this is postinst
    local wget=(wget --timeout=15)

    [ -e "$fit" ] || return 0
    fit_header_has "$feature" < "$fit" && return 0
    fit_header_has "/trixie" < "$fit" || return 0
    "${wget[@]}" --tries=1 -q -O - --header="Range: bytes=0-4095" "$url" | fit_header_has "$feature" || return 0

    echo "Factory FIT bootlet fills the Debug USB RAM disk, downloading a fixed one"
    # the new FIT lies next to the old one until it is checked
    if [ "$(df -k --output=avail "$fit" | tail -1)" -lt $(($(du -k "$fit" | cut -f1) + 51200)) ]; then
        echo "Not enough space on /mnt/data, keeping the factory FIT"
        return 1
    fi
    "${wget[@]}" --tries=3 -O "${fit}.new" "${url}?bootlet&serial=$(wb-gen-serial -s)" || { rm -f "${fit}.new"; return 1; }
    if [ "$(md5sum < "${fit}.new" | cut -d' ' -f1)" != "$("${wget[@]}" --tries=1 -q -O - "${url}.md5" | cut -d' ' -f1)" ]; then
        rm -f "${fit}.new"
        echo "Downloaded FIT is corrupted, keeping the factory FIT"
        return 1
    fi
    local was_immutable
    was_immutable=$(lsattr -l "$fit" | grep "Immutable" || true)
    chattr -i "$fit"
    mv "${fit}.new" "$fit"
    sync
    [[ -n "$was_immutable" ]] && chattr +i "$fit"
    echo "Factory FIT replaced"
}

if of_machine_match "wirenboard,wirenboard-8xx"; then
    replace_factory_fit_filling_ramdisk 8x
elif of_machine_match "wirenboard,wirenboard-7xx" || of_machine_match "wirenboard,wirenboard-720"; then
    replace_factory_fit_filling_ramdisk 7x
fi
