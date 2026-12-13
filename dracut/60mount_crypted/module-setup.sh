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
    # is required for its device-mapper udev rules: the generic persistent
    # storage rules skip dm-* devices, so only 10-dm.rules and 13-dm-disk.rules
    # publish /dev/disk/by-uuid and the systemd device units.  DM_DISABLE_UDEV=1
    # in the script stops cryptsetup from waiting for the udev cookie, so the
    # rules can run without the old initramfs hang.
    echo "systemd btrfs network dm"
    return 0
}

# The crypt dracut module is deliberately not a dependency: it brings its own
# crypttab/rd.luks handling, which conflicts with unlocking here.  Install the
# kernel modules cryptsetup needs directly instead, using the same cipher
# detection as the crypt module.
installkernel() {
    local _s390drivers=
    if [[ $DRACUT_ARCH == "s390" ]] || [[ $DRACUT_ARCH == "s390x" ]]; then
        _s390drivers="=drivers/s390/crypto"
    fi

    # Install dm_mod explicitly so this module does not depend on dracut's dm
    # module, which also ships the udev rules and dmsetup we do not need.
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
    # udevadm is used to nudge and inspect udev after unlocking.
    # lsblk/dmsetup/findmnt/readlink are only there for the temporary debug log.
    inst_multiple -o ssh cryptsetup btrfs blkid udevadm lsblk dmsetup findmnt readlink
    # The dm module installs these, but install them explicitly too so the
    # by-uuid links are published even if a distribution renames or splits the
    # rules.  In particular this keeps dm-* out of the generic persistent
    # storage rule, which ignores device-mapper devices.
    inst_rules 10-dm.rules 13-dm-disk.rules 55-dm.rules 60-persistent-storage-dm.rules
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
}
