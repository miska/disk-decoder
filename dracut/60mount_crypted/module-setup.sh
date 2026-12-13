#!/bin/bash
# dracut module-setup for mount_crypted

# Include when requested on the kernel command line, when a host config
# exists, or when explicitly added with "dracut --add mount_crypted".
check() {
    require_binaries ssh cryptsetup btrfs || return 1

    local arg
    for arg in $(cat /proc/cmdline 2> /dev/null); do
        case "$arg" in
            rd.mount_crypted|rd.mount_crypted=1|rd.mount_crypted=yes|rd.mount_crypted=on) return 0 ;;
        esac
    done

    [ -f "$dracutsysrootdir/etc/ssh_crypt" ] && return 0

    return 255
}

depends() {
    # systemd runs the unit from the initramfs, network provides connectivity
    # for key retrieval and btrfs provides the userspace tools.  The dm module
    # is required for dmsetup, its pre-udev hook and the device-mapper udev
    # rules (including 95-dm-notify.rules): the generic persistent storage
    # rules skip dm-* devices, so only the dm rules publish /dev/disk/by-uuid
    # and the systemd device units.  cryptsetup waits for the udev cookie and
    # 95-dm-notify.rules releases it, so normal udev processing works.
    echo "systemd btrfs network dm"
    return 0
}

# The crypt dracut module is deliberately not a dependency: it brings its own
# crypttab/rd.luks handling, which conflicts with unlocking here.  Install the
# kernel modules cryptsetup needs directly instead, using the same cipher
# detection as the crypt module.  Dracut can still select it on its own, so
# install() warns when that happens and the documentation explains how to omit
# it.
installkernel() {
    local _s390drivers=
    if [[ $DRACUT_ARCH == "s390" ]] || [[ $DRACUT_ARCH == "s390x" ]]; then
        _s390drivers="=drivers/s390/crypto"
    fi

    # Install dm_mod explicitly as well.  The dm dracut module pulls in more
    # device-mapper targets than this module needs, but the kernel module is
    # required before cryptsetup can create a mapping.
    hostonly='' instmods drbg dm_mod dm_crypt ${_s390drivers:+"$_s390drivers"}

    local name _ _ is_crypt cipher mods found=
    if [[ $hostonly_mode == "strict" ]] || [[ $mount_needs ]]; then
        # dmsetup reports e.g. "cryptvol: 0 2064384 crypt aes-xts-plain64 ..."
        if command -v dmsetup > /dev/null 2>&1; then
            while read -r name _ _ is_crypt cipher _; do
                [[ $is_crypt == "crypt" ]] || continue
                IFS='-:' read -ra mods <<< "$cipher"
                hostonly='' instmods "${mods[@]/#/crypto-}" "crypto-$cipher"
                found=1
            done < <(dmsetup table 2>/dev/null)
        fi
    fi

    # Locked devices have no active mapping to inspect, so fall back to the
    # whole crypto subsystem just like the crypt module does outside strict
    # hostonly mode.
    [[ $found ]] || hostonly='' instmods '=crypto'
}

install() {
    # udevadm is used to wait for and inspect udev after unlocking.
    # lsblk/dmsetup/findmnt/readlink are only there for the temporary debug log.
    # grep/cut/tr are used throughout the script, not only for debugging.
    inst_multiple -o ssh cryptsetup btrfs blkid udevadm lsblk dmsetup findmnt readlink grep cut tr
    # dracut selects the crypt module on its own in hostonly mode when the
    # decrypted filesystem's LUKS container is part of the host block-device
    # tree.  That module installs /etc/crypttab and the systemd-cryptsetup
    # generator, which then asks for a passphrase even though this module
    # unlocks the device over SSH.  It cannot be removed from a depends()
    # list; warn so the build log points at the right configuration option.
    if dracut_module_included "crypt"; then
        dwarn "60mount_crypted: the crypt dracut module is included and may prompt for a LUKS passphrase. Add 'omit_dracutmodules+=\" crypt \"' to the dracut configuration (or pass --omit crypt) when mount_crypted handles unlocking."
    fi
    # The installed system's own systemd-cryptsetup-generator reads
    # /etc/crypttab after switch_root, independently of what the initramfs
    # contains.  Entries for devices mount_crypted already unlocks make the host
    # boot ask for a passphrase too.
    if [ -f "$dracutsysrootdir/etc/ssh_crypt" ] &&
        [ -f "$dracutsysrootdir/etc/crypttab" ]; then
        while IFS=: read -r _uuid _rest; do
            case "$_uuid" in
            ''|\#*|:*) continue ;;
            esac
            if grep -q "$_uuid" "$dracutsysrootdir/etc/crypttab" 2> /dev/null; then
                dwarn "60mount_crypted: /etc/crypttab references $_uuid, which mount_crypted unlocks; systemd-cryptsetup may prompt for a passphrase on the installed system. Remove that crypttab entry or boot with luks=0."
            fi
        done < "$dracutsysrootdir/etc/ssh_crypt"
    fi
    # The dm module installs the rules for its own distribution, but list them
    # explicitly as well so the mapping udev events always reach the rules that
    # publish /dev/disk/by-uuid and the systemd device units.  95-dm-notify.rules
    # is essential: without its "dmsetup udevcomplete" cryptsetup waits forever
    # for the udev cookie, which is why DM_DISABLE_UDEV used to be necessary.
    local rule
    for rule in 10-dm.rules 55-dm.rules 13-dm-disk.rules \
        60-persistent-storage-dm.rules 95-dm-notify.rules; do
        inst_rules "$rule"
    done
    inst_multiple -o /etc/ssh/ssh_config /etc/ssh/ssh_known_hosts

    if [ -f "$dracutsysrootdir/etc/ssh_crypt" ]; then
        inst_simple "$dracutsysrootdir/etc/ssh_crypt" /etc/ssh_crypt
    fi

    # Root SSH config and keys for unattended key retrieval in initramfs.
    # Only unencrypted private keys are installed; passphrase-protected keys
    # cannot be used during early boot.
    if [ -f "$dracutsysrootdir/root/.ssh/config" ]; then
        inst_simple "$dracutsysrootdir/root/.ssh/config" /root/.ssh/config
    fi
    inst_multiple -o /root/.ssh/known_hosts

    local key pub
    for key in "$dracutsysrootdir"/root/.ssh/id_* "$dracutsysrootdir"/root/.ssh/*_id_*; do
        [ -f "$key" ] || continue
        case "$key" in
            *.pub|*.ppk) continue ;;
        esac
        if command -v ssh-keygen > /dev/null 2>&1; then
            ssh-keygen -y -P '' -f "$key" > /dev/null 2>&1 || continue
        else
            # Cannot verify passphrase status; skip to avoid protected keys.
            continue
        fi
        inst_simple "$key" "${key#$dracutsysrootdir}"
        pub="$key.pub"
        [ -f "$pub" ] && inst_simple "$pub" "${pub#$dracutsysrootdir}"
    done

    inst_simple "$moddir/mount_crypted.service" "$systemdsystemunitdir/mount_crypted.service"

    # Install the script next to the path baked into the generated unit.
    local exe
    exe="$(sed -n 's|^ExecStart=\([^ ]*\)/mount_crypted$|\1|p' "$moddir/mount_crypted.service")"
    [ -n "$exe" ] || exe="/usr/local/sbin"
    inst_simple "$moddir/mount_crypted" "$exe/mount_crypted"

    $SYSTEMCTL -q --root "$initdir" add-wants local-fs-pre.target mount_crypted.service
    # In the initramfs the root device unit is part of initrd-root-device.target
    # and has no job timeout.  Pull the service in there and order it before the
    # target so unlocking runs before systemd waits for the root filesystem.
    $SYSTEMCTL -q --root "$initdir" add-wants initrd-root-device.target mount_crypted.service
}
