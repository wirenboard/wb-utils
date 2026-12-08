#!/bin/bash

set -e

ROOTDEV="${ROOTDEV:-/dev/mmcblk0}"
TMPDIR="${TMPDIR:-/dev/shm}"

# Single or A/B rootfs layout
ROOTFS1_PART=${ROOTDEV}p2
ROOTFS2_PART=${ROOTDEV}p3
SWAP_PART=${ROOTDEV}p5
DATA_PART=${ROOTDEV}p6

# Extended rootfs layout (swap is a file on rootfs, so there is no swap partition)
EXT_ROOTFS_PART=${ROOTDEV}p2
EXT_RESERVED_PART=${ROOTDEV}p3

# appends a command to a trap
#
# - 1st arg:  code to add
# - remaining args:  names of traps to modify
#
trap_add() {
    trap_add_cmd=$1; shift || fatal "${FUNCNAME} usage error"
    for trap_add_name in "$@"; do
        trap -- "$( \
            # helper fn to get existing trap command from output
            # of trap -p
            extract_trap_cmd() { printf '%s\n' "$3"; } \
            # print existing trap command with newline
            eval "extract_trap_cmd $(trap -p "${trap_add_name}")" \
            # print the new trap command
            printf '%s\n' "${trap_add_cmd}" \
        )" "${trap_add_name}" \
            || fatal "unable to add to trap ${trap_add_name}"
    done
}

return_code() {
    return "$1"
}

# This function replaces die() from wb-run-update script.
# It reboots controller in case if script fails during Web-triggered update.
fatal() {
    local retcode=$?
    local msg="$*"

    if [ "$retcode" -eq 0 ]; then
        retcode=1
    fi

    if flag_set from-initramfs; then
        >&2 echo "!!! $msg"
        if flag_set from-webupdate; then
            mqtt_status "ERROR $msg"
        fi
        led_failure
        bash -c 'source /lib/libupdate.sh; buzzer_init; buzzer_on; sleep 1; buzzer_off' || true

        if ! flag_set no-reboot; then
            reboot -f
        fi

        # we may be here if --no-reboot flag is set for debugging
        exit "$retcode"
    else
        return_code "$retcode" || die "$msg"
    fi
}

# takes an array of strings and prints them centered in a box
print_centered_box() {
    local width="${WIDTH:-80}"
    local fill="${FILL:-#}"

    printf "%*s\n" "$width" "" | tr ' ' "$fill"

    for text in "$@"; do
        local text_len=${#text}
        local left_len=$(( (width - text_len) / 2 ))
        local right_len=$(( width - text_len - left_len ))

        printf "%*s%*s\n" "$(( left_len + text_len ))" "$text" "$right_len" ""
    done

    printf "%*s\n" "$width" "" | tr ' ' "$fill"
}

maybe_fix_uboot_dynamic_env() {
    local actual_env_offset=$(cat /proc/device-tree/wirenboard/uboot-env-offset 2>/dev/null) || true
    local actual_env_size=$(cat /proc/device-tree/wirenboard/uboot-env-size 2>/dev/null) || true
    local uboot_config="/etc/fw_env.config"
    local target_device=$1

    if [[ ! -z $actual_env_offset ]] && [[ ! -z $actual_env_size ]]; then
        info "Found actual uboot env offset: $actual_env_offset & size: $actual_env_size; Filling $uboot_config"
        cat > $uboot_config << EOF
# Configuration file for fw_(printenv/setenv) utility.
# Up to two entries are valid, in this case the redundant
# environment sector is assumed present.
#
# XXX this configuration might miss a fifth parameter for the "Number of
# sectors"

# MTD device name   Device offset   Env. size   Flash sector size
$target_device        0x$actual_env_offset         0x$actual_env_size
EOF
    else
        info "Using $uboot_config from rootfs"
    fi
}

prepare_env() {
    # shellcheck disable=SC2016  # we want to keep $'...' here
    trap_add 'fatal "Error at line $LINENO ($BASH_COMMAND)"' ERR

    # fix mounts in bootlet environment
    if [ ! -e /proc/self ]; then
        mount -t proc proc /proc
    fi

    if [ ! -e /dev/fd ]; then
        ln -s /proc/self/fd /dev/fd
    fi

    if [ ! -e /etc/mtab ]; then
        ln -s /proc/self/mounts /etc/mtab || true
    fi

    if [ ! -e /sys/kernel/config/device-tree ]; then
        mkdir -p /sys/kernel/config
        mount -t configfs configfs /sys/kernel/config
    fi

    WEBUPD_DIR="${WEBUPD_DIR:-/mnt/data/.wb-update}"

    # FLAGS variable is defined in wb-run-update
    # This is a hack to pass more flags from installation media for debugging
    flags_file="$(dirname "$FIT")/install_update.flags"
    if [ -e "$flags_file" ]; then
        ADDITIONAL_FLAGS=$(cat "$flags_file")
        info "Using flags from $flags_file: $ADDITIONAL_FLAGS"
        FLAGS="$FLAGS $ADDITIONAL_FLAGS "
    fi
    web_flags_file="$(dirname "$FIT")/install_update.web.flags"
    if [ -e "$web_flags_file" ]; then
        ADDITIONAL_FLAGS=$(cat "$web_flags_file")
        info "Using flags from $web_flags_file: $ADDITIONAL_FLAGS"
        FLAGS="$FLAGS $ADDITIONAL_FLAGS "
        if flag_set from-initramfs; then
            info "Removing web flags file $web_flags_file"
            rm "$web_flags_file"
        fi
    fi

    UPDATE_STATUS_FILE="$WEBUPD_DIR/state/update.status"
    UPDATE_LOG_FILE="$WEBUPD_DIR/state/update.log"

    if flag_set from-webupdate; then
        info "Web UI-triggered update detected, forwarding logs and status to files"

        mkdir -p "$(dirname "$UPDATE_STATUS_FILE")"
        mkdir -p "$(dirname "$UPDATE_LOG_FILE")"

        mqtt_status() {
            echo "$*" >> "$UPDATE_LOG_FILE"
            echo "$*" > "$UPDATE_STATUS_FILE"
        }

        rm -rf "$UPDATE_LOG_FILE"
    fi

    # we need to do it before /dev/mmcblk0p6 is unmounted, just in case
    if flag_set external-script && [ -z "$IS_IN_EXTERNAL_SCRIPT" ]; then
        EXTERNAL_SCRIPT="$(dirname "$FIT")/install_update.sh"
        info "--external-script flag is set, looking for external script in $EXTERNAL_SCRIPT"
        if [ -e "$EXTERNAL_SCRIPT" ]; then
            info "Running external script from $EXTERNAL_SCRIPT"

            trap EXIT  # reset all traps, allow external script to set its own
            IS_IN_EXTERNAL_SCRIPT=1
            # shellcheck source=utils/lib/wb-image-update/fit/install_update.sh
            source "$EXTERNAL_SCRIPT" || fatal "External script failed"
            IS_IN_EXTERNAL_SCRIPT=

            info "Returned from external script, exiting"
            exit 0
        else
            fatal "External script not found"
        fi
    fi

    if ! flag_set no-console-log; then

        TEMP_LOG_FILE="$(mktemp)"

        if flag_set mass-update; then
            FINAL_CONSOLE_LOG_DIR="$(dirname "$FIT")/logs"
            mkdir -p "$FINAL_CONSOLE_LOG_DIR"
            if [[ -w "$FINAL_CONSOLE_LOG_DIR" ]]; then

                move_log_file() {
                    cat "$TEMP_LOG_FILE" >> "$FINAL_CONSOLE_LOG_DIR/wb-console.$SERIAL.log"
                    rm "$TEMP_LOG_FILE"
                }

                exec > >(tee "$TEMP_LOG_FILE") 2>&1
                trap_add "move_log_file; sync; sync" EXIT
                info "Console logging enabled; tempfile $TEMP_LOG_FILE, final file $FINAL_CONSOLE_LOG_DIR/wb-console.%SERIAL%.log will be written on exit"
            fi
        else
            FINAL_CONSOLE_LOG_FILE="$(dirname "$FIT")/wb-console.log"
            if touch "$FINAL_CONSOLE_LOG_FILE" && [[ -w "$FINAL_CONSOLE_LOG_FILE" ]]; then
                exec > >(tee "$TEMP_LOG_FILE") 2>&1
                trap_add "cat '$TEMP_LOG_FILE' >> '$FINAL_CONSOLE_LOG_FILE'; rm '$TEMP_LOG_FILE'; sync; sync" EXIT
                info "Console logging enabled; tempfile $TEMP_LOG_FILE, final file $FINAL_CONSOLE_LOG_FILE will be written on exit"
            fi
        fi

    fi

    type fit_prop_string 2>/dev/null | grep -q 'shell function' || {
        fit_prop_string() {
            fit_prop "$@" | tr -d '\0'
        }
    }

    type mkfs_ext4 2>/dev/null | grep -q 'shell function' || {
        mkfs_ext4() {
            local part=$1
            local label=$2

            # no orphan_file: the 5.10 bootlet kernels and bullseye e2fsck do not know it,
            # and a kernel that does marks the fs unmountable for them after a power loss
            yes | mkfs.ext4 -L "$label" -O ^orphan_file -E stride=2,stripe-width=1024 -b 4096 "$part"
        }
    }

    #umount "$ROOTFS1_PART" >/dev/null 2>&1 || true
    umount "$ROOTFS2_PART" >/dev/null 2>&1 || true

    if ! flag_set from-webupdate && ! flag_set from-emmc-factoryreset; then
        umount "$DATA_PART" >/dev/null 2>&1 || true
    fi
}

ensure_tools() {
    if [ -z "$TOOLPATH" ]; then
        TOOLPATH=$(mktemp -d)
        export TOOLPATH
        mkdir -p "$TOOLPATH/proc" "$TOOLPATH/dev" "$TOOLPATH/etc" "$TOOLPATH/tmp"
        mount -t proc proc "$TOOLPATH/proc"
        ln -s /proc/self/mounts "$TOOLPATH/etc/mtab"
        mount --bind /dev "$TOOLPATH/dev"

        info "Temp toolpath: $TOOLPATH"

        fit_blob_data rootfs | tar xz -C "$TOOLPATH" ./var/lib/wb-image-update/deps.tar.gz
        tar xzf "$TOOLPATH/var/lib/wb-image-update/deps.tar.gz" -C "$TOOLPATH"
    fi
}

run_tool() {
    ensure_tools
    chroot "$TOOLPATH" "$@"
}

is_assoc_array() {
    [[ "$(declare -p "$1" 2>/dev/null)" =~ "declare -A" ]]
}

push_umount() {
    if ! is_assoc_array SAVED_MOUNTPOINTS; then
        declare -g -A SAVED_MOUNTPOINTS
    fi

    local part=$1
    local mountpoint
    mountpoint=$(mount | grep "$part" | awk '{print $3}')

    for mountpoint in $(mount | grep "$part" | awk '{print $3}'); do
        info "Unmounting $mountpoint and saving its mountpoint"
        umount "$mountpoint"
        SAVED_MOUNTPOINTS["$mountpoint"]="$part"
    done
}

pop_mounts() {
    if ! is_assoc_array SAVED_MOUNTPOINTS; then
        info "No old mountpoints to restore"
        return
    fi

    for mountpoint in "${!SAVED_MOUNTPOINTS[@]}"; do
        local part="${SAVED_MOUNTPOINTS[$mountpoint]}"
        info "Restoring mount of $part to $mountpoint"
        mount "$part" "$mountpoint"
    done

    unset SAVED_MOUNTPOINTS
}

reload_parttable() {
    push_umount "$ROOTFS1_PART"
    push_umount "$ROOTFS2_PART"
    push_umount "$DATA_PART"

    blockdev --rereadpt "$ROOTDEV"; RC=$?

    pop_mounts || true

    return $RC
}

disk_layout_is_ab() {
    [ "$(blockdev --getsz "$ROOTFS1_PART")" -eq "$(blockdev --getsz "$ROOTFS2_PART")" ]
}

disk_layout_is_extended() {
    [ ! -e "$DATA_PART" ]
}

sfdisk_set_size() {
    sed "s#^\\($1.*size=\\s\\+\\)[0-9]\\+\\(.*\\)#\\1 $2\\2#"
}

sfdisk_set_start() {
    sed "s#^\\($1.*start=\\s\\+\\)[0-9]\\+\\(.*\\)#\\1 $2\\2#"
}

sfdisk_set_type() {
    sed "s#^\\($1.*type=\\)[0-9]\\+#\\1$2#"
}

sfdisk_rm_partition() {
    sed "\#$1#d"
}

run_e2fsck() {
    local part=$1
    local E2FSCK_RC
    local tmpdir
    tmpdir=$(mktemp -d)

    # resize2fs wants last mount time to be less than last check time
    # (see https://github.com/tytso/e2fsprogs/blob/67f2b54667e65cf5a478fcea8b85722be9ee6e8d/resize/main.c#L442)
    # target system could have incorrect time => e2fsck could leave fs last_check timestamp untouched
    # (see https://github.com/tytso/e2fsprogs/blob/e76886f76dfca6b9228902cff028b3b7b1ac3131/e2fsck/e2fsck.c#L44)

    # so we need to renew partition's mount and check timestamps manually

    info "Mounting partition before calling e2fsck to renew mount time"
    mount "$part" "$tmpdir"
    umount "$tmpdir"; rmdir "$tmpdir"; sync

    info "Checking and repairing filesystem on $part"
    run_tool e2fsck -f -p "$part"; E2FSCK_RC=$?

    # e2fsck returns 1 and 2 if some errors were fixed, it's OK for us
    if [ "$E2FSCK_RC" -gt 2 ]; then
        info "Filesystem check failed, can't proceed with resizing"
        return 1
    fi

    # force update last_check ts
    run_tool tune2fs -T now "$part"

    if flag_set print-dumpe2fs; then
        info "Filesystem info after e2fsck on $part"
        dumpe2fs_output=$(run_tool dumpe2fs "$part")
        info "$dumpe2fs_output"
    fi
}

# The 6.8 and 6.18 kernels mark an ext4 with orphan_file as orphan_present until a clean unmount.
# After a power loss the 5.10 bootlet kernel (WB6/WB7) refuses to mount it read-write and the
# update stops, so drop the feature with the e2fsprogs from the new rootfs before any mount.
remove_orphan_file_for_old_kernel() {
    local version part rc
    version=$(uname -r)
    if ((${version%%.*} >= 6)); then
        return 0
    fi

    for part in "$ROOTFS1_PART" "$ROOTFS2_PART" "$DATA_PART"; do
        [[ -b "$part" ]] || continue
        # dumpe2fs before 1.47 (bullseye bootlets) prints orphan_file as FEATURE_C12
        dumpe2fs -h "$part" 2>/dev/null |
            grep -Eq "^Filesystem features:.* (orphan_file|FEATURE_C12)( |$)" || continue
        if grep -q "^$part " /proc/mounts; then
            info "$part has orphan_file, but it is mounted already: leaving it as is"
            continue
        fi

        info "Removing orphan_file from $part: kernel $version does not support it"
        rc=0
        run_tool e2fsck -p "$part" || rc=$?
        # e2fsck returns 1 and 2 if some errors were fixed, it's OK for us
        if [ "$rc" -gt 2 ]; then
            info "WARNING: e2fsck failed on $part (code $rc), orphan_file is left"
            continue
        fi
        run_tool tune2fs -O ^orphan_file "$part" || info "WARNING: failed to remove orphan_file from $part"
    done
}

restore_mbr() {
    local mbr_backup=$1
    dd if="$mbr_backup" of="$ROOTDEV" oflag=direct conv=notrunc || true
    sync
    reload_parttable
}

ensure_extended_rootfs_parttable() {
    if disk_layout_is_extended; then
        info "Partition table seems to be changed already, continue"
        return 0
    fi

    info "Start repartition for extended-rootfs"

    run_e2fsck "$EXT_ROOTFS_PART"

    info "Backing up old MBR (and partition table)"
    local mbr_backup
    mbr_backup=$(mktemp)
    dd if="$ROOTDEV" of="$mbr_backup" bs=512 count=1 || {
        info "Failed to save MBR backup"
        return 1
    }

    # Extended rootfs layout (8Gb):
    #
    # /dev/mmcblk0p1 : start=        2048, size=       32768, type=53  # 16M
    # /dev/mmcblk0p2 : start=       34816, size=    14186496, type=83  # 6,8G
    # /dev/mmcblk0p3 : start=    14221312, size=     1048576, type=83  # 512M (reserved)
    #
    # Extended rootfs layout (16Gb):
    #
    # /dev/mmcblk0p1 : start=        2048, size=       32768, type=53  # 16M
    # /dev/mmcblk0p2 : start=       34816, size=    30963712, type=83  # 14.8G
    # /dev/mmcblk0p3 : start=    30998528, size=     1048576, type=83  # 512M (reserved)
    #
    # Extended rootfs layout (64Gb):
    #
    # /dev/mmcblk0p1 : start=        2048, size=       32768, type=53  # 16M
    # /dev/mmcblk0p2 : start=       34816, size=   131627008, type=83  # 62.8G
    # /dev/mmcblk0p3 : start=   131661824, size=     1048576, type=83  # 512M (reserved)
    #

    TEMP_DUMP="$(mktemp)"
    info "New disk dump will be saved in $TEMP_DUMP"

    info "Creating a new parition table"

    ROOTFS_START_BLOCKS=34816
    RESERVED_SIZE_BLOCKS=1048576

    local block_size=512
    local emmc_size=$(blockdev --getsize64 "$ROOTDEV")
    local write_protect_group_size=$(( 8*1024*1024 ))

    RESERVED_START_BLOCKS=$(( ((emmc_size / write_protect_group_size) * write_protect_group_size)/block_size - RESERVED_SIZE_BLOCKS ))
    ROOTFS_SIZE_BLOCKS=$(( RESERVED_START_BLOCKS - ROOTFS_START_BLOCKS ))

    info "Umount partitions"
    umount "$ROOTFS1_PART" >/dev/null 2>&1 || true
    umount "$ROOTFS2_PART" >/dev/null 2>&1 || true
    umount "$DATA_PART" >/dev/null 2>&1 || true

    # Starting from the source A/B (or single) dump, keep p1/p2/p3 and drop the
    # DOS extended container (p4) together with its logical swap (p5) and data
    # (p6). rootfs (p2) is grown; the former rootfs2 (p3) is repurposed as the
    # reserved partition at the end of the disk. label-id and the header are
    # preserved because we transform the existing dump in place.
    sfdisk --dump "$ROOTDEV" | \
        sfdisk_set_size  "$EXT_ROOTFS_PART" "$ROOTFS_SIZE_BLOCKS" | \
        sfdisk_rm_partition "${ROOTDEV}p4" | \
        sfdisk_rm_partition "$SWAP_PART" | \
        sfdisk_rm_partition "$DATA_PART" | \
        sfdisk_set_start "$EXT_RESERVED_PART" "$RESERVED_START_BLOCKS" | \
        sfdisk_set_size "$EXT_RESERVED_PART" "$RESERVED_SIZE_BLOCKS" | \
        sfdisk_set_type "$EXT_RESERVED_PART" 83 | \
        tee "$TEMP_DUMP" | \
        sfdisk -f "$ROOTDEV" --no-reread >/dev/null || {

        info "New parttable creation failed, restoring saved MBR backup"
        cat "$TEMP_DUMP"
        restore_mbr "$mbr_backup"
        return 1
    }

    cat "$TEMP_DUMP"
    sync
    reload_parttable

    if [ "$(blockdev --getsz "$EXT_ROOTFS_PART")" != "$ROOTFS_SIZE_BLOCKS" ]; then
        info "New parttable is not applied, restoring saved MBR backup and exit"
        restore_mbr "$mbr_backup"
        fatal "Failed to apply a new partition table"
    fi

    info "Creating filesystem on rootfs partition"
    mkfs_ext4 "$EXT_ROOTFS_PART" "rootfs" || {
        info "Creating new filesystem on rootfs partition failed!"
        info "Restoring saved MBR backup and exit"
        restore_mbr "$mbr_backup"
        fatal "Failed to create filesystem on new rootfs, exiting"
    }

    info "Creating filesystem on reserved partition"
    yes | mkfs.ext4 -L "reserved" -O ^has_journal,^orphan_file -E stride=2,stripe-width=1024 -b 4096 "$EXT_RESERVED_PART" || \
        info "WARNING: failed to create filesystem on reserved partition, leaving it empty"

    # Brick-safety: the factory FIT is gone with the data partition, store this one right away
    update_current_factory_fit_if_not_compatible ""

    info "Repartition is done!"
}

# Convert an extended-rootfs layout
# back to the single-rootfs layout. Runs only on the factoryreset
# path under the --unextend-rootfs flag (see maybe_repartition).
ensure_single_rootfs_parttable() {
    if ! disk_layout_is_extended; then
        info "Partition table already has a data partition (p6), nothing to unextend"
        return 0
    fi

    info "Converting extended-rootfs layout back to the single-rootfs layout"

    info "Backing up old MBR (and partition table)"
    local mbr_backup
    mbr_backup=$(mktemp)
    dd if="$ROOTDEV" of="$mbr_backup" bs=512 count=1 || {
        info "Failed to save MBR backup"
        return 1
    }

    # Preserve the MBR label-id so PARTUUID references and U-Boot keep working:
    # it is a random per-device disk identifier assigned at manufacturing, so it
    # must be read from the current table rather than hardcoded
    local label_id
    label_id=$(sfdisk --dump "$ROOTDEV" | sed -n 's/^label-id:[[:space:]]*//p') || {
        info "Failed to read label-id from the current partition table"
        return 1
    }

    info "Umount partitions"
    umount "$ROOTFS1_PART" >/dev/null 2>&1 || true

    TEMP_DUMP="$(mktemp)"
    info "New disk dump will be saved in $TEMP_DUMP"

    info "Creating a new parition table"
    {
        echo "label: dos"
        [ -n "$label_id" ] && echo "label-id: $label_id"
        echo "unit: sectors"
        echo ""
        echo "${ROOTDEV}p1 : start=2048, size=32768, type=53"  # uboot; invariant 16MiB
        echo "${ROOTDEV}p2 : start=34816, size=4194304, type=83"  # rootfs; 2GiB
        echo "${ROOTDEV}p3 : start=4229120, size=4096, type=83"  # 2MiB placeholder; compatibility w A/B layout
        echo "${ROOTDEV}p4 : start=4233216, type=5"  # extended container; fill
        echo "${ROOTDEV}p5 : start=4235264, size=524288, type=82"  # swap; 256MiB logical
        echo "${ROOTDEV}p6 : start=4761600, type=83"  # data; logical fill
    } | tee "$TEMP_DUMP" | sfdisk -f "$ROOTDEV" --no-reread >/dev/null || {
        info "New parttable creation failed, restoring saved MBR backup"
        cat "$TEMP_DUMP"
        restore_mbr "$mbr_backup"
        return 1
    }

    cat "$TEMP_DUMP"
    sync
    reload_parttable

    if [ "$(blockdev --getsz "$ROOTFS1_PART")" != 4194304 ]; then  # p2 size, see table above
        info "New parttable is not applied, restoring saved MBR backup and exit"
        restore_mbr "$mbr_backup"
        fatal "Failed to apply a new partition table"
    fi

    info "Creating filesystem on data partition"
    mkfs_ext4 "$DATA_PART" "data" || {
        info "Creating new filesystem on data partition failed!"
        info "Restoring saved MBR backup and exit"
        restore_mbr "$mbr_backup"
        fatal "Failed to create filesystem on new data partition, exiting"
    }

    # Brick-safety: put a recovery FIT on the fresh data partition BEFORE the
    # mkfs below wipes the old rootfs. Then, if power is lost in the
    # mkfs/extract window, U-Boot can still restore firmware -- it loads
    # factoryreset.fit from the data partition (trymmcdatapart). The old rootfs
    # on p2 is still intact here, so a failure is recoverable: restore and bail.
    info "Stashing recovery FIT onto the new data partition"
    local data_mnt stash_fit
    data_mnt=$(mktemp -d)
    stash_fit="$data_mnt/.wb-restore/factoryreset.fit"
    if mount -t ext4 "$DATA_PART" "$data_mnt"; then
        if mkdir -p "$data_mnt/.wb-restore" && cp "$FIT" "$stash_fit" && sync; then
            # Set the same immutable protection the factory FIT carries on normal
            # systems. We create the file here, so the end-of-run factory-FIT
            # finalizer preserves whatever immutability state it finds -- without
            # +i now, the final factory FIT would stay unprotected after rollback.
            if fw_compatible "fit-immutable-support"; then
                chattr +i "$stash_fit" || info "WARNING: failed to set immutable attr on stashed factoryreset.fit"
            fi
        else
            umount "$data_mnt" >/dev/null 2>&1 || true
            restore_mbr "$mbr_backup"
            fatal "Failed to stash recovery FIT onto the new data partition"
        fi
        umount "$data_mnt" >/dev/null 2>&1 || true
    else
        restore_mbr "$mbr_backup"
        fatal "Failed to mount new data partition to stash recovery FIT"
    fi
    rmdir "$data_mnt" 2>/dev/null || true

    info "Creating filesystem on rootfs partition"
    mkfs_ext4 "$ROOTFS1_PART" "rootfs" || {
        info "Creating new filesystem on rootfs partition failed!"
        info "Restoring saved MBR backup and exit"
        restore_mbr "$mbr_backup"
        fatal "Failed to create filesystem on new rootfs, exiting"
    }

    info "Creating swap on swap partition"
    mkswap "$SWAP_PART" || info "WARNING: failed to create swap on $SWAP_PART, firstboot will retry"

    info "Repartition to unextended layout is done!"
}

ensure_enlarged_rootfs_parttable() {
    if ! disk_layout_is_ab; then
        info "Partition table seems to be changed already, continue"
        return 0
    fi

    info "Enlarging first rootfs partition"

    run_e2fsck "$ROOTFS1_PART"

    info "Backing up old MBR (and partition table)"
    local mbr_backup
    mbr_backup=$(mktemp)
    dd if="$ROOTDEV" of="$mbr_backup" bs=512 count=1 || {
        info "Failed to save MBR backup"
        return 1
    }

    # Classic layout:
    #
    # label: dos
    # label-id: 0x3f9de3f0
    # device: /dev/mmcblk0
    # unit: sectors
    # sector-size: 512
    #
    # /dev/mmcblk0p1 : start=        2048, size=       32768, type=53
    # /dev/mmcblk0p2 : start=       34816, size=     2097152, type=83
    # /dev/mmcblk0p3 : start=     2131968, size=     2097152, type=83
    # /dev/mmcblk0p4 : start=     4229120, size=   117913600, type=5
    # /dev/mmcblk0p5 : start=     4231168, size=      524288, type=82
    # /dev/mmcblk0p6 : start=     4757504, size=   117385216, type=83  # differs between models
    #
    # New layout with mmcblk0p3 size == 4 blocks:
    #
    # ...  # unchanged
    # /dev/mmcblk0p2 : start=       34816, size=     4194300, type=83
    # /dev/mmcblk0p3 : start=     4229116, size=           4, type=83
    # /dev/mmcblk0p4 : start=     4229120, size=   117913600, type=5
    # ...  # unchanged
    #
    # All this sfdisk magic is here to keep label-id and other partitions safe and sound

    info "Creating a new parition table"
    ROOTFS_START_BLOCKS=34816
    ROOTFS_SIZE_BLOCKS=4194300

    TEMP_DUMP="$(mktemp)"
    info "New disk dump will be saved in $TEMP_DUMP"

    sfdisk --dump "$ROOTDEV" | \
        sfdisk_set_size  "$ROOTFS1_PART" "$ROOTFS_SIZE_BLOCKS" | \
        sfdisk_set_start "$ROOTFS2_PART" "$((ROOTFS_START_BLOCKS + ROOTFS_SIZE_BLOCKS))" | \
        sfdisk_set_size  "$ROOTFS2_PART" 4 | \
        tee "$TEMP_DUMP" | \
        sfdisk -f "$ROOTDEV" --no-reread >/dev/null || {

        info "New parttable creation failed, restoring saved MBR backup"
        restore_mbr "$mbr_backup"
        return 1
    }

    sync
    reload_parttable

    if [ "$(blockdev --getsz "$ROOTFS1_PART")" != "$ROOTFS_SIZE_BLOCKS" ]; then
        info "New parttable is not applied, restoring saved MBR backup and exit"
        restore_mbr "$mbr_backup"
        fatal "Failed to apply a new partition table"
    fi

    info "Expanding filesystem on this partition"
    local e2fs_undofile
    e2fs_undofile=$(mktemp)
    run_tool e2fsck -y "$ROOTFS1_PART"
    run_tool resize2fs -z "$e2fs_undofile" "$ROOTFS1_PART" || {
        info "Filesystem expantion failed, restoring everything"
        run_tool e2undo "$e2fs_undofile" "$ROOTFS1_PART" || true
        restore_mbr "$mbr_backup"
        return 1
    }

    info "Repartition is done!"
}

ensure_ab_rootfs_parttable() {
    if disk_layout_is_ab; then
        info "Partition table seems to be A/B, continue"
        return 0
    fi

    info "Restoring A/B partition table"

    cleanup_rootfs "$ROOTFS1_PART"

    run_e2fsck "$ROOTFS1_PART" || {
        info "Filesystem check failed, can't proceed with restoring A/B partition table"
        return 1
    }

    info "Shrinking filesystem on $ROOTFS1_PART"
    local e2fs_undofile
    e2fs_undofile=$(mktemp)
    run_tool resize2fs -z "$e2fs_undofile" "$ROOTFS1_PART" 262144 || {
        info "Filesystem expantion failed, restoring everything"
        run_tool e2undo "$e2fs_undofile" "$ROOTFS1_PART" || true
        sync
        return 1
    }

    info "Backing up old MBR (and partition table)"
    local mbr_backup
    mbr_backup=$(mktemp)
    dd if="$ROOTDEV" of="$mbr_backup" bs=512 count=1 || {
        info "Failed to save MBR backup"
        return 1
    }

    # Classic layout:
    #
    # label: dos
    # label-id: 0x3f9de3f0
    # device: /dev/mmcblk0
    # unit: sectors
    # sector-size: 512
    #
    # /dev/mmcblk0p1 : start=        2048, size=       32768, type=53
    # /dev/mmcblk0p2 : start=       34816, size=     2097152, type=83
    # /dev/mmcblk0p3 : start=     2131968, size=     2097152, type=83
    # /dev/mmcblk0p4 : start=     4229120, size=   117913600, type=5
    # /dev/mmcblk0p5 : start=     4231168, size=      524288, type=82
    # /dev/mmcblk0p6 : start=     4757504, size=   117385216, type=83  # differs between models
    #
    # All this sfdisk magic is here to keep label-id and other partitions safe and sound

    info "Creating a new parition table"
    ROOTFS_START_BLOCKS=34816
    ROOTFS_SIZE_BLOCKS=2097152

    TEMP_DUMP="$(mktemp)"
    info "New disk dump will be saved in $TEMP_DUMP"

    sfdisk --dump "$ROOTDEV" | \
        sfdisk_set_size  "$ROOTFS1_PART" "$ROOTFS_SIZE_BLOCKS" | \
        sfdisk_set_start "$ROOTFS2_PART" "$((ROOTFS_START_BLOCKS + ROOTFS_SIZE_BLOCKS))" | \
        sfdisk_set_size  "$ROOTFS2_PART" "$ROOTFS_SIZE_BLOCKS" | \
        tee "$TEMP_DUMP" | \
        sfdisk -f "$ROOTDEV" --no-reread >/dev/null || {

        info "New parttable creation failed, restoring saved MBR backup"
        restore_mbr "$mbr_backup"
        return 1
    }

    sync
    reload_parttable

    if [ "$(blockdev --getsz "$ROOTFS1_PART")" != "$ROOTFS_SIZE_BLOCKS" ]; then
        info "New parttable is not applied, restoring saved MBR backup and exit"
        restore_mbr "$mbr_backup"
        fatal "Failed to apply a new partition table"
    fi

    info "Creating filesystem on second partition"
    mkfs_ext4 "$ROOTFS2_PART" "rootfs" || {
        info "Creating new filesystem on second partition failed!"
        info "Restoring saved MBR backup and exit"
        restore_mbr "$mbr_backup"
        fatal "Failed to create filesystem on new rootfs, exiting"
    }

    info "Repartition is done!"
}

reset_immutable()
{
    local exclude="-path /mnt/data/.wb-restore -o -path /mnt/data/.wb-update -o -path /mnt/sdcard -o -path /mnt/rootfs/dev"
    info "Trying to reset immutable attributes for files..."
    find /mnt/ \( $exclude \) -prune -o -type f -print0 | xargs -0 chattr -i
}

cleanup_rootfs() {
    local ROOT_PART="$1"
    local mountpoint
    local cmd

    mountpoint="$(mktemp -d)"
    mount -t ext4 "$ROOT_PART" "$mountpoint" >/dev/null 2>&1 || fatal "Unable to mount root filesystem"

    info "Cleaning up $ROOT_PART"
    rm -rf /tmp/empty && mkdir /tmp/empty

    if which rsync >/dev/null; then
        info "Cleaning up using rsync"
        cmd=(rsync -a --delete --exclude="/mnt/data/" /tmp/empty/ "$mountpoint")
    else
        info "Can't find rsync, cleaning up using rm -rf (may be slower)"
        cmd=(rm -rf "$mountpoint"/..?* "$mountpoint"/.[!.]* "${mountpoint:?}"/*)
    fi

    "${cmd[@]}" || (reset_immutable && "${cmd[@]}") || fatal "Failed to cleanup rootfs"
    umount "$mountpoint" || true
}

ensure_uboot_ready_for_webupd() {
    local version
    version=$(awk '{ print $2 }' /proc/device-tree/chosen/u-boot-version | sed 's/-g[0-9a-f]\+$//')
    if dpkg --compare-versions "$version" lt "2021.10-wb1.6.0~~"; then
        info "Flashed U-boot version is too old, updating it before reboot"
        u-boot-install-wb -f || fatal "Failed to update U-boot"
    fi
}

check_compatible() {
    local fit_compat
    fit_compat=$(fit_prop_string / compatible)
    [[ -z "$fit_compat" || "$fit_compat" == "unknown" ]] && return 0
    for compat in $(tr < /proc/device-tree/compatible  '\000' '\n'); do
        [[ "$fit_compat" == "$compat" ]] && return 0
    done
    return 1
}

select_new_partition() {
    info "Getting mmcpart from U-Boot environment"
    PART=$(fw_printenv mmcpart | sed 's/.*=//') || PART=""

    case "$PART" in
        2)
            PART=3
            PREVIOUS_PART=2
            ;;
        3)
            PART=2
            PREVIOUS_PART=3
            ;;
        *)
            if flag_set from-initramfs; then
                info "Update is started from initramfs and unable to determine active rootfs partition, will overwrite rootfs0"
                PART=2
                PREVIOUS_PART=3
            else
                fatal "Unable to determine second rootfs partition (current is '$PART')"
            fi
            ;;
    esac
}

extend_tmpfs_size(){
    info "Extend tmpfs size to whole RAM"
    MEMSIZE_KB=$(grep MemTotal /proc/meminfo | awk '{print $2}')
    MEMSIZE_MB=$((MEMSIZE_KB / 1024))

    info "Remount tmpfs in /tmp with size=${MEMSIZE_MB}M"
    mount -o remount,size=${MEMSIZE_MB}M /tmp
}

mount_data_dir() {
    local mnt
    mnt=$(mktemp -d)
    if disk_layout_is_extended; then
        mount "$ROOTFS1_PART" "$mnt" || fatal "Unable to mount root partition"
        echo "$mnt /mnt/data/"
    else
        mount "$DATA_PART" "$mnt" || fatal "Unable to mount data partition"
        echo "$mnt /"
    fi
}

maybe_update_current_factory_tmpfs_size_fix() {
    info "Maybe update factoryreset.fit to fix tmpfs size issue at 512M RAM (with emmc update)"

    MEMSIZE_KB=$(grep MemTotal /proc/meminfo | awk '{print $2}')
    MEMSIZE_MB=$((MEMSIZE_KB / 1024))

    if ((MEMSIZE_MB<1024)); then

        local mnt prefix factory_fit
        # shellcheck disable=SC2046
        set -- $(mount_data_dir) || fatal "Unable to mount data partition"
        mnt=$1
        prefix=$2
        factory_fit="$mnt$prefix.wb-restore/factoryreset.fit"

        if ! FIT="$factory_fit" fw_compatible repartition-ramsize-fix; then
            info "Replace factoryreset.fit with current fit to fix rootfs extending issue at 512M RAM"
            copy_this_fit_to_factory
        else
            info "Factoryreset.fit already includes a fix for the 512MB RAM repartition issue (repartition-ramsize-fix compatibility)"
        fi

        umount "$mnt" || true
        sync
    fi
}

maybe_repartition() {
    if flag_set restore-ab-rootfs ; then
        info "Restoring A/B scheme as requested"
        if ! ensure_ab_rootfs_parttable; then
            fatal "Failed to restore A/B scheme"
        fi
        info "A/B scheme restored!"
        return
    fi

    if flag_set extend-rootfs && ! flag_set from-webupdate && ! flag_set from-emmc-factoryreset; then
        info "Extending rootfs as requested"
        if ! ensure_extended_rootfs_parttable; then
            fatal "Failed to extend rootfs"
        fi
        info "rootfs extended!"
        return
    fi

    if flag_set unextend-rootfs && ! flag_set from-webupdate && ! flag_set from-emmc-factoryreset; then
        info "Reverting to the factory single-rootfs layout as requested"
        if ! ensure_single_rootfs_parttable; then
            fatal "Failed to revert to single-rootfs layout"
        fi
        info "rootfs unextended!"
        return
    fi

    if ensure_enlarged_rootfs_parttable; then
        info "rootfs enlarged!"
    else
        info "Repartition failed, continuing without it"
    fi
}

get_update_debian_version() {
    fit_prop_string / release-target | sed 's/wb[[:digit:]]\+\///'
}

get_installed_debian_version() {
    if disk_layout_is_ab; then
        actual_rootfs=${ROOTDEV}p${PREVIOUS_PART}
    else
        actual_rootfs=$EXT_ROOTFS_PART
    fi
    local MNT
    MNT=$(mktemp -d)

    if flag_set from-initramfs ; then
        if [[ -e "$actual_rootfs" ]]; then
            info "Temporarily mount actual rootfs $actual_rootfs to check previous OS release"
            if mount -t ext4 -o ro "$actual_rootfs" "$MNT" >/dev/null 2>&1 ; then
                sync
                # shellcheck source=/dev/null
                source "$MNT/etc/os-release"
                echo "$VERSION_CODENAME"
                umount "$MNT" >/dev/null 2>&1 || true
            else
                info "Failed to mount rootfs from $actual_rootfs, skipping release check"
                echo "unknown"
            fi
        fi
    else
        # shellcheck source=/dev/null
        source "${OS_RELEASE_FILE:-/etc/os-release}"
        echo "$VERSION_CODENAME"
    fi
}

get_release_version() {
    case "$1" in
        stretch)  echo 9 ;;
        bullseye) echo 11 ;;
        trixie)   echo 13 ;;
        *)
            echo "Unknown Debian release: $1" >&2
            return 1
            ;;
    esac
}

ensure_no_downgrade() {
    local actual
    local upcoming
    local actual_version
    local upcoming_version

    actual=$(get_installed_debian_version)
    upcoming=$(get_update_debian_version)

    if ! actual_version=$(get_release_version "$actual"); then
        info "WARNING: Unable to resolve installed Debian release '$actual', skipping downgrade check"
        return
    fi

    if ! upcoming_version=$(get_release_version "$upcoming"); then
        info "WARNING: Unable to resolve update Debian release '$upcoming', skipping downgrade check"
        return
    fi

    info "Debian: $actual ($actual_version) -> $upcoming ($upcoming_version)"
    if [ "$upcoming_version" -lt "$actual_version" ]; then
        if ! flag_set factoryreset; then
            message=(
                ""
                "ROLLBACK FROM $actual TO $upcoming REQUESTED"
                ""
                "Due to major Debian release changes,"
                "this operation is allowed only via FACTORYRESET."
                ""
                "Rename .fit file to \"wbX_update_FACTORYRESET.fit\" ->"
                "put renamed file to usb-drive ->"
                "ensure, there is only one .fit file on usb-drive ->"
                "insert usb-drive to controller and reboot ->"
                "follow further factoryreset instructions."
                ""
            )

            print_centered_box "${message[@]}"
            fatal "Rollback from $actual to $upcoming is not allowed"
        fi
    fi
}

mount_rootfs() {
    local ROOT_PART=$1
    local MNT=$2
    info "Mounting $ROOT_PART at $MNT"
    mount -t ext4 "$ROOT_PART" "$MNT" >/dev/null 2>&1 || fatal "Unable to mount root filesystem"

    trap_add "info 'Unmounting rootfs'; umount -f $MNT >/dev/null 2>&1 || true ; sync" EXIT
}

extract_rootfs() {
    local MNT=$1

    info "Extracting files to new rootfs"
    pushd "$MNT"
    blob_size=$(fit_blob_size rootfs)
    (
        echo 0
        fit_blob_data rootfs | pv -n -s "$blob_size" | tar xzp || fatal "Failed to extract rootfs"
    ) 2>&1 | mqtt_progress "$x"
    popd
}

recover_certificates() {
    HIDDENFS_PART=${ROOTDEV}p1
    HIDDENFS_OFFSET=$((8192*512))  # 8192 blocks of 512 bytes
    DEVCERT_NAME="device.crt.pem"
    INTERM_NAME="intermediate.crt.pem"
    ROOTFS_CERT_PATH="/etc/ssl/certs/device_bundle.crt.pem"

    local ROOTFS_MNT=$1

    local HIDDENFS_MNT
    HIDDENFS_MNT=$(mktemp -d)

    info "Recovering device certificates"
    # make loop device
    LO_DEVICE=$(losetup -f)
    losetup -r -o "$HIDDENFS_OFFSET" "$LO_DEVICE" "$HIDDENFS_PART" ||
        fatal "Failed to add loopback device"

    if mount "$LO_DEVICE" "$HIDDENFS_MNT" >/dev/null 2>&1; then
        cat "$HIDDENFS_MNT/$INTERM_NAME" "$HIDDENFS_MNT/$DEVCERT_NAME" > "$ROOTFS_MNT/$ROOTFS_CERT_PATH" ||
            info "WARNING: Failed to copy device certificate bundle into new rootfs. Please report it to our support service"
        umount "$HIDDENFS_MNT"
        sync
    else
        info "WARNING: Failed to find certificates of device. Please report it to our support service"
    fi
}

mount_proc_sys_dev() {
    local ROOTFS_MNT=$1

    info "Mount /dev, /proc and /sys to rootfs $ROOTFS_MNT"
    mount -o bind /dev "$ROOTFS_MNT/dev"
    mount -o bind /proc "$ROOTFS_MNT/proc"
    mount -o bind /sys "$ROOTFS_MNT/sys"
    mount -o bind /sys/kernel/config "$ROOTFS_MNT/sys/kernel/config"
}

umount_proc_sys_dev() {
    local ROOTFS_MNT=$1

    info "Unmounting /dev, /proc and /sys from rootfs $ROOTFS_MNT"
    umount "$ROOTFS_MNT/dev"
    umount "$ROOTFS_MNT/proc"
    umount "$ROOTFS_MNT/sys/kernel/config"
    umount "$ROOTFS_MNT/sys"
}

run_postinst() {
    local ROOTFS_MNT=$1

    mount_proc_sys_dev "$ROOTFS_MNT"

    POSTINST_DIR=${2:-"$ROOTFS_MNT/usr/lib/wb-image-update/postinst/"}
    if [[ -d "$POSTINST_DIR" ]]; then
        info "Running post-install scripts"

        POSTINST_FILES="$(find "$POSTINST_DIR" -maxdepth 1 -type f | sort)"
        for file in $POSTINST_FILES; do
            info "> Processing $file"
            FIT="$FIT" "$file" "$ROOTFS_MNT" "$FLAGS" || true
        done
    fi

    umount_proc_sys_dev "$ROOTFS_MNT"
}

copy_this_fit_to_factory() {
    info "Copying $FIT to factory default location as requested"

    local mnt prefix factory_fit
    # shellcheck disable=SC2046
    set -- $(mount_data_dir) || fatal "Unable to mount data partition"
    mnt=$1
    prefix=$2
    factory_fit="$mnt$prefix.wb-restore/factoryreset.fit"

    if FIT="$factory_fit" fw_compatible "fit-immutable-support"; then
        info "Saving immutability state of $factory_fit"
        local was_immutable=$(lsattr -l "$factory_fit" | grep "Immutable" || true)
        chattr -i "$factory_fit"
        cp "$FIT" "$factory_fit"
        if [[ -n "$was_immutable" ]]; then
            chattr +i "$factory_fit" || info "WARNING: failed to set immutable attribute on $factory_fit"
        fi
    else  # no chattr / lsattr in factory fit
        cp "$FIT" "$factory_fit"
    fi
    umount "$mnt" || true
    sync
}

update_current_factory_fit_if_not_compatible() {
    local fit_compat_features=$1
    local mnt prefix factory_fit
    # shellcheck disable=SC2046
    set -- $(mount_data_dir) || fatal "Unable to mount data partition"
    mnt=$1
    prefix=$2

    # check if current fit supports +single-rootfs feature
    wb_restore_dir="$mnt$prefix.wb-restore"
    factory_fit="$wb_restore_dir/factoryreset.fit"
    original_factory_fit="$wb_restore_dir/factoryreset.original.fit"

    info "Checking, $factory_fit supports features: $fit_compat_features"
    if [[ ! -e "$factory_fit" ]]; then
        info "No factory FIT found, storing this update as factory FIT to use as bootlet"
        mkdir -p "$wb_restore_dir"
        cp "$FIT" "$factory_fit"
        if FIT="$factory_fit" fw_compatible "fit-immutable-support"; then
            chattr +i "$factory_fit" || info "WARNING: failed to set immutable attribute on $factory_fit"
        fi
        umount "$mnt" || true
        sync
        return
    fi

    local features_required
    local features_unsupported
    IFS=' ' read -ra features_required <<< "$fit_compat_features"
    for feature in "${features_required[@]}"; do
        FIT="$factory_fit" fw_compatible "$feature" || features_unsupported="$features_unsupported $feature"
        fw_compatible "$feature" || die "$feature is required, but not supported in $FIT! Choose another FIT"
    done
    if [[ -n "$features_unsupported" ]]; then
        # 1 MB of the free space is left to the file system itself
        local free_kb old_kb new_kb
        free_kb=$(($(df -Pk "$mnt" | awk 'NR==2 {print $4}') - 1024))
        old_kb=$(du -k "$factory_fit" | cut -f1)
        new_kb=$(du -k "$FIT" | cut -f1)
        # this FIT is written over the old factory FIT and takes its place
        ((free_kb + old_kb >= new_kb)) ||
            fatal "New factory FIT needs $(((new_kb - old_kb - free_kb) / 1024 + 1)) MB more of free space"

        info "Storing this update as factory FIT to use as bootlet (supports $fit_compat_features)"

        # rootfs is most of the FIT: do not put a damaged file in place of a working factory FIT
        fit_blob_verify_hash rootfs || fatal "rootfs blob hash verification failed"
        # the copy of the old factory FIT needs space of its own; an older copy gives its place to it
        if [[ -e "$original_factory_fit" ]]; then
            free_kb=$((free_kb + $(du -k "$original_factory_fit" | cut -f1)))
        fi
        if ((free_kb >= old_kb && free_kb >= new_kb)); then
            info "Old factory FIT will be kept as factoryreset.original.fit and will still be used to restore firmware"
            cp "$factory_fit" "$original_factory_fit"
            sync
        else
            info "WARNING: not enough free space to keep the old factory FIT as factoryreset.original.fit"
        fi
        copy_this_fit_to_factory
        FACTORY_FIT_REPLACED=y
    else
        info "Current factory FIT supports: $fit_compat_features, keeping it"
    fi

    umount "$mnt" || true
    sync
}

maybe_trigger_original_factory_fit_to_restore_ab() {
    local mnt prefix original_factory_fit
    # shellcheck disable=SC2046
    set -- $(mount_data_dir) || fatal "Unable to mount data partition"
    mnt=$1
    prefix=$2

    # check if current fit supports +single-rootfs feature
    original_factory_fit="$mnt$prefix.wb-restore/factoryreset.original.fit"

    if [ -e "$original_factory_fit" ] && (! FIT=$original_factory_fit fw_compatible "single-rootfs"); then
        info "Original factory FIT exists and not support single-rootfs, ensuring A/B rootfs scheme and use it to restore firmware"
        ensure_ab_rootfs_parttable || fatal "Failed to restore A/B rootfs scheme"

        info "Decoding current flags from '$FLAGS'"
        read -r -a FLAGS_ARRAY <<< "$FLAGS" || fatal "Failed to decode flags"

        info "Restoring original firmware from $original_factory_fit, flags ${FLAGS_ARRAY[*]}"
        wb-run-update "${FLAGS_ARRAY[@]}" --no-remove --no-confirm --original-factory-fit "$original_factory_fit" || fatal "Failed to restore firmware from original FIT"

        info "Original factory FIT restored, rebooting system"
        trap_add maybe_reboot EXIT
        exit 0
    fi

    umount "$mnt" || true
    sync
}

maybe_reboot() {
    if ! flag_set no-reboot; then
        info "Reboot system"
        mqtt_status REBOOT
        sync

        if flag_set from-initramfs; then
            reboot -f
        else
            reboot
        fi
    else
        info "Reboot is suppressed by flag --no-reboot, just exiting"
    fi
    exit 0
}

update_after_reboot() {
    ensure_uboot_ready_for_webupd

    info "Watch logs in the debug console, or in $UPDATE_LOG_FILE"
    info "Rebooting system to install update"
    info "Waiting for Wiren Board to boot again..."

    mkdir -p "$WEBUPD_DIR"
    mkdir -p "$(dirname "$UPDATE_STATUS_FILE")"
    mkdir -p "$(dirname "$UPDATE_LOG_FILE")"

    TARGET_UPDATE_FILE="$WEBUPD_DIR/webupd.fit"

    if [[ "$TARGET_UPDATE_FILE" -ef "$FIT" ]]; then
        if flag_set no-remove; then
            # FIXME: pass --no-remove to bootlet via flags file
            fatal "Flag --no-remove is ignored for $FIT, it is after-reboot FIT location"
        fi
    else
        if flag_set no-remove; then
            info "Flag --no-remove is set, keeping $FIT"
            cp "$FIT" "$TARGET_UPDATE_FILE"
        else
            mv "$FIT" "$TARGET_UPDATE_FILE"
        fi
    fi

    # write error note by default in the update status file,
    # it will be overwritten if update script is started properly after reboot
    echo "ERROR Nothing happened after reboot, maybe U-boot is outdated?" > "$UPDATE_STATUS_FILE"

    fw_setenv wb_webupd 1

    trap_add maybe_reboot EXIT
    exit 0
}

fw_compatible() {
    local feature="$1"
    local fw_compat
    fw_compat=$(fit_prop_string / firmware-compatible)

    case "$fw_compat" in
        *"+$feature "*) return 0 ;;
        *) return 1 ;;
    esac
}

play_note() {
    local FREQ=$1
    local NOTE_LENGTH=$2
    local SILENCE_LENGTH=$3
    local VOLUME=100

    local PERIOD=$(( 1000000000 / FREQ ))
    local DUTY_CYCLE=$(( (VOLUME / 100) * PERIOD / 2 ))

    echo "$PWM_BUZZER" > /sys/class/pwm/pwmchip0/export 2>/dev/null || true

    local r1=1
    local r2=1
    while [ $r1 -ne 0 ] || [ $r2 -ne 0 ]; do
        echo $DUTY_CYCLE > "/sys/class/pwm/pwmchip0/pwm${PWM_BUZZER}/duty_cycle" 2>/dev/null || true
        r1=$?
        echo $PERIOD > "/sys/class/pwm/pwmchip0/pwm${PWM_BUZZER}/period" 2>/dev/null || true
        r2=$?
    done
    buzzer_on
    sleep "$NOTE_LENGTH"
    buzzer_off
    sleep "$SILENCE_LENGTH"
}

beep_success() {
    # shellcheck source=/dev/null
    source /lib/libupdate.sh || true

    play_note 2793 0.1 0.02 # F7
    play_note 3135 0.1 0.02 # G7
    play_note 3520 0.3 0 # A7
}

populate_serial_and_fit_ver() {
    local ROOTFS_MNT=$1

    info "Populating serial number and fit version"
    mount_proc_sys_dev "$ROOTFS_MNT"

    SERIAL=$(chroot "$ROOTFS_MNT" /usr/bin/wb-gen-serial -s)
    FIT_VERSION=$(cat "$ROOTFS_MNT/usr/lib/wb-release" | grep TARGET)
    FIT_VERSION="$FIT_VERSION $(cat "$ROOTFS_MNT/usr/lib/wb-release" | grep SUITE)"
    FIT_VERSION="$FIT_VERSION $(cat "$ROOTFS_MNT/etc/wb-fw-version")"
    if [ -f "$ROOTFS_MNT/etc/wb-fw-custom" ]; then
        FIT_VERSION="$FIT_VERSION $(cat "$ROOTFS_MNT/etc/wb-fw-custom")"
    fi

    umount_proc_sys_dev "$ROOTFS_MNT"
}

log_mass_update() {
    local LOGS_DIR="$(dirname "$FIT")/logs"

    mkdir -p "$LOGS_DIR"
    if flag_set factoryreset; then
        echo "Unit $SERIAL factoryreset with fit $FIT_VERSION" >> "$LOGS_DIR/wb-mass-update.log"
    else
        echo "Unit $SERIAL updated with fit $FIT_VERSION" >> "$LOGS_DIR/wb-mass-update.log"
    fi
}

fw_has_proper_dtb() {
    local EMMC=${EMMC:-/dev/mmcblk0}
    local TMPFILE=$(mktemp)
    local tar_stderr
    local grep_status
    # creating empty DTB to apply overlay to
    echo "/dts-v1/; / { wirenboard {}; };" | dtc -I dts -O dtb -o "$TMPFILE"
    dtb_name=$(dd "if=$EMMC" bs=512 skip=2016 count=32 | fdtoverlay -i "$TMPFILE" -o - - | fdtget -t s - /wirenboard factory-fdt)
    rm -f "$TMPFILE"

    tar_stderr=$(mktemp) || return 1

    # grep exits on the first match (-q -m1), breaking the pipe; silence the
    # resulting "tar: stdout: write error" (EPIPE) since the check still succeeds
    fit_blob_data rootfs | LC_ALL=C tar tz 2>"$tar_stderr" | grep -q -m1 -F "$dtb_name"
    grep_status=$?

    grep -v -F 'tar: stdout: write error' "$tar_stderr" >&2 || true
    rm -f "$tar_stderr"

    return "$grep_status"
}

check_firmware_compatible() {
    if flag_set force-fw-compatible; then
        info "Firmware compatibility check skipped"
        return
    fi

    if ! fw_has_proper_dtb; then
        info "This firmware is too old for this device, please use newer one from https://fw-releases.wirenboard.com/"
        fatal "Firmware is not compatible with this device, no proper DTB found"
    fi

    info "Firmware seems to be compatible with this controller"
}

maybe_factory_reset() {
    if flag_set from-initramfs; then
        info "Wiping data partition (factory reset)"

        mkdir -p /mnt/rootfs
        mount -t auto "$ROOTFS1_PART" /mnt/rootfs || true

        mkdir -p /mnt/data
        if [[ -b "$DATA_PART" ]]; then
            mount -t auto "$DATA_PART" /mnt/data 2>/dev/null || true
        else
            mount --bind /mnt/rootfs/mnt/data /mnt/data || true
        fi

        # We need uenv config in bootlet (we booted up from) to be consistent with actual running uboot binary to perform getenv/setenv operations. Typical routines:
        # 1) *updating* => booted up with uboot binary as in-rootfs one => uboot-install-wb placed actual uenv config => copying uenv config from rootfs
        # 2) *updating* => booted up with uboot binary different from in-rootfs one (no u-boot-install-wb performed in rootfs) => old uenv config is still in rootfs => copying
        cp /mnt/rootfs/etc/fw_env.config /etc/fw_env.config || true

        rm -rf /tmp/empty && mkdir /tmp/empty

        local cmd=(rsync -a --delete --exclude="/.wb-restore/" --exclude="/.wb-update/" /tmp/empty/ /mnt/data/)
        "${cmd[@]}" || (reset_immutable && "${cmd[@]}")

        local factory_fit_dir="/mnt/data/.wb-restore"
        local factory_fit="${factory_fit_dir}/factoryreset.fit"
        if [[ ! -e "$factory_fit" ]]; then
            echo "Saving current update file as factory default image"
            mkdir -p "$factory_fit_dir"
            cp "$FIT" "$factory_fit"
        fi
    else
        fatal "Factory reset is now supported only from initramfs environment"
    fi
}

#---------------------------------------- main ----------------------------------------

# unit tests source this file for its functions only
[ -z "$INSTALL_UPDATE_FUNCTIONS_ONLY" ] || return 0

maybe_fix_uboot_dynamic_env $ROOTDEV
prepare_env

# --fail flag allows to simulate failed update for testing purposes
if flag_set fail; then
    fatal "Update failed by request"
fi

if flag_set from-initramfs; then
    extend_tmpfs_size
    remove_orphan_file_for_old_kernel
    maybe_update_current_factory_tmpfs_size_fix
fi

check_firmware_compatible

# The bootlet of the factory FIT may fill the Debug USB RAM disk, and then this very installation
# stalls or is killed for lack of memory. Replace such a factory FIT before anything else is
# changed on the eMMC and reboot: the update started again runs under the fixed bootlet. Only the
# FW button mode runs the bootlet of the factory FIT, the other modes take it from this FIT.
# Without free space for it the old factory FIT is not kept as factoryreset.original.fit.
if flag_set from-initramfs && flag_set factoryreset && fw_compatible bootlet-sparse-ramdisk &&
    { flag_set force-compatible || check_compatible; }; then
    update_current_factory_fit_if_not_compatible "bootlet-sparse-ramdisk"
    if [[ -n "$FACTORY_FIT_REPLACED" ]] && grep -q "bootmode=update_auto" /proc/cmdline; then
        info "Factory FIT is replaced, nothing is installed yet: start the firmware update once more"
        trap_add maybe_reboot EXIT
        exit 0
    fi
fi

if flag_set factoryreset; then
    if ! flag_set from-initramfs; then
        update_after_reboot
    else
        maybe_factory_reset
    fi
fi

if flag_set from-emmc-factoryreset; then
    maybe_trigger_original_factory_fit_to_restore_ab
fi

if flag_set force-compatible; then
    info "WARNING: Don't check compatibility. I hope you know what you're doing..."
else
    check_compatible || fatal "This update is incompatible with this device"
fi

if ! fit_blob_verify_hash rootfs; then
    fatal "rootfs blob hash verification failed"
else
    info "rootfs is valid, installing firmware update"
fi

# separate this from previous if to make it work
# without factoryreset after repartition
if ! flag_set from-initramfs; then
    if ! disk_layout_is_ab; then
        update_after_reboot
    fi
else
    if flag_set fail-in-bootlet; then
        fatal "Update failed by request"
    fi
fi

if ! flag_set from-initramfs && flag_set "force-repartition"; then
    update_current_factory_fit_if_not_compatible "single-rootfs wb8-debug-network-update-fix wrong-ab-layout-fix uboot-dynamic-env"
    update_after_reboot
fi

if ( ( flag_set "factoryreset" || flag_set "force-repartition" ) && ! flag_set "no-repartition" && ( ! disk_layout_is_extended || flag_set "unextend-rootfs" ) ); then
    maybe_repartition
fi

if disk_layout_is_ab; then
    select_new_partition
else
    info "Configuring environment for repartitioned eMMC"
    PART=2
    PREVIOUS_PART=nosuchpartition
fi

ROOT_PART=${ROOTDEV}p${PART}
info "Will install to $ROOT_PART"

if ! flag_set factoryreset; then
    ensure_no_downgrade
fi

cleanup_rootfs "$ROOT_PART"

MNT="$(mktemp -d)"
mount_rootfs "$ROOT_PART" "$MNT"
extract_rootfs "$MNT"

# Save serial number so we can use it later for logfile name
if flag_set mass-update; then
    populate_serial_and_fit_ver "$MNT"
fi

if ! flag_set no-certificates; then
    recover_certificates "$MNT"
fi

if ! flag_set no-postinst; then
    run_postinst "$MNT"

    if flag_set custom-postinst && [[ -d "$(dirname "$FIT")/install_update.postinst" ]]; then
        info "Running custom postinst scripts from $(dirname "$FIT")/install_update.postinst"
        run_postinst "$MNT" "$(dirname "$FIT")/install_update.postinst/"
    fi
fi

if flag_set copy-to-factory; then
    copy_this_fit_to_factory
elif flag_set factoryreset; then
    update_current_factory_fit_if_not_compatible "single-rootfs wb8-debug-network-update-fix wrong-ab-layout-fix uboot-dynamic-env"
fi

info "Switching to new rootfs"
fw_setenv mmcpart "$PART"
fw_setenv upgrade_available 1

info "Done!"
rm_fit
led_success || true
if flag_set mass-update; then
    beep_success
    log_mass_update
fi

trap_add maybe_reboot EXIT
