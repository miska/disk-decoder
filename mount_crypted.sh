#!/bin/sh
#
# Disk Decoder - Simple script to automatically unlock encrypted drives
# Copyright (C) 2020  Michal Hrusecky <michal@hrusecky.net>
# 
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
# 
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
# 
# You should have received a copy of the GNU General Public License
# along with this program.  If not, see <https://www.gnu.org/licenses/>.
# 

# ShellCheck notes: bare `read` is intentional so that backslash escapes and
# backslash-newline line continuations work in config lines.  `echo -n` is also
# intentional when feeding keys to cryptsetup.
# shellcheck disable=SC2162,SC3037

# Avoid blocking on device-mapper udev cookie completion, which has hung in
# initramfs setups without a working 95-dm-notify.rules/dmsetup or udevd.  This
# only disables the *wait*, not udev itself: the dm dracut module installs the
# device-mapper rules that publish /dev/disk/by-uuid and the systemd device
# units.  The generic persistent-storage rules deliberately skip dm-* devices,
# so 10-dm.rules/13-dm-disk.rules are what make root=UUID= resolve after this
# script has opened the mapping.  trigger_udev() and settle_udev() give udev a
# nudge, while ensure_uuid_link() is the last-resort fallback.
export DM_DISABLE_UDEV=1

# Temporary debugging: log every step to stderr (kernel console/journal) and to
# /run so the initramfs log survives switch_root.  Hardcoded on for now.
DEBUG="${DEBUG:-1}"
LOG="${LOG:-/run/mount_crypted.log}"

debug() {
	[ "$DEBUG" = 1 ] || return 0
	_msg="mount_crypted: $*"
	echo "$_msg" >&2
	case "$LOG" in
	/*) [ -d "${LOG%/*}" ] && printf '%s\n' "$_msg" >> "$LOG" 2>/dev/null ;;
	esac
}

# Paths and defaults used below; override any of them from the environment.
[ "$CONFIG" ] || CONFIG="/etc/ssh_crypt"
[ "$MAPPER_DIR" ] || MAPPER_DIR="/dev/mapper"
[ "$MAPPER_PREFIX" ] || MAPPER_PREFIX="cr_"
[ "$MOUNT_DIR" ] || MOUNT_DIR="/mnt"
[ "$DEFAULT_PORT" ] || DEFAULT_PORT="22"

# Keep retrying locked devices in the initramfs for ten minutes and then give
# up, so a missing key server or device cannot block boot indefinitely.  A
# value of 0 means a single attempt (after waiting for devices).
if [ -z "$UNLOCK_TIMEOUT" ]; then
	if [ -e /etc/initrd-release ] || [ -d /run/initramfs ]; then
		UNLOCK_TIMEOUT=600
	else
		UNLOCK_TIMEOUT=0
	fi
fi

[ "$DST" ] || DST="$1"
[ "$DST" ] || DST="$(cat "$CONFIG" | sed -n 's|^:||p')"

# Format UUID:name:service1,service2,service3[:options[:subvol1,subvol2,subvol3]]
CFG="$(cat "$CONFIG" | grep -v '^[#:]')"

debug "starting: initrd=$([ -e /etc/initrd-release ] && echo yes || echo no) DM_DISABLE_UDEV=$DM_DISABLE_UDEV"
debug "config=$CONFIG mapper_dir=$MAPPER_DIR prefix=$MAPPER_PREFIX mount_dir=$MOUNT_DIR unlock_timeout=$UNLOCK_TIMEOUT"
debug "kernel=$(cat /proc/sys/kernel/osrelease 2>/dev/null)"
debug "cmdline=$(cat /proc/cmdline 2>/dev/null)"
debug "destinations=$DST"
echo "$CFG" | while read cr_conf; do
	[ -n "$cr_conf" ] || continue
	debug "config entry: $cr_conf"
done

get_target() {
	echo "$1" | sed 's|\(.*\):[0-9]*$|\1|'
}

get_port() {
	res="$(echo "$1" | sed -n 's|.*:\([0-9]*\)$|\1|p')"
	[ "$res" ] || res="$DEFAULT_PORT"
	echo "$res"
}

get_name() {
	echo "$1" | cut -f 2 -d :
}

get_uuid() {
	echo "$1" | cut -f 1 -d :
}

get_dev() {
	[ -z "$1" ] || blkid -o device -U "$1"
}

get_options() {
	res="$(echo "$1" | cut -f 4 -d :)"
	[ -z "$res" ] || res="$res,"
	echo "$res"
}

get_subvols() {
	res="$(echo "$1" | cut -f 5 -d : | sed 's|,| |g')"
	[ "$res" ] || res="@"
	echo "$res"
}

get_services() {
	echo "$1" | cut -f 3 -d : | sed 's|,| |g'
}

parse_config() {
	name="$(get_name "$cr_conf")"
	uuid="$(get_uuid "$cr_conf")"
	dev="$(get_dev "$uuid")"
	cr_dev="${MAPPER_PREFIX}${name}_${dev##*/}"
	options="$(get_options "$cr_conf")"
}

# Ask udev to reprocess a mapping that cryptsetup created with
# DM_DISABLE_UDEV=1.  This creates the /dev/disk/by-uuid link and the systemd
# device alias that UUID= references rely on.
trigger_udev() {
	if ! command -v udevadm > /dev/null 2>&1; then
		debug "udevadm not available, cannot rescan $1"
		return 0
	fi
	# --name-match wants the kernel device node (/dev/dm-N), not the
	# /dev/mapper symlink, so resolve it first.
	_node="$(readlink -f "$MAPPER_DIR/$1" 2>/dev/null)"
	[ -n "$_node" ] || _node="$MAPPER_DIR/$1"
	if udevadm trigger --action=change --name-match="$_node"; then
		debug "requested udev change event for $1 ($_node)"
	else
		debug "udevadm trigger failed for $1 ($_node)"
	fi
	return 0
}

settle_udev() {
	command -v udevadm > /dev/null 2>&1 || return 0
	if udevadm settle --timeout=5; then
		debug "udev settled"
	else
		debug "udev settle timed out"
	fi
	return 0
}

# Fallback for when udev could not process the mapping: create the by-uuid link
# ourselves so path-based lookups still work before local-fs-pre.target.
ensure_uuid_link() {
	_dev="$MAPPER_DIR/$1"
	_uuid="$(blkid -s UUID -o value "$_dev" 2>/dev/null)"
	if [ -z "$_uuid" ]; then
		debug "no filesystem UUID visible on $_dev"
		return 0
	fi
	if command -v udevadm > /dev/null 2>&1; then
		udevadm info --query=property --name="$_dev" 2>/dev/null |
		while IFS= read -r _prop; do
			debug "udev $_dev: $_prop"
		done
		if udevadm info --query=property --name="$_dev" 2>/dev/null |
			grep -q '^DEVLINKS=.*by-uuid'; then
			debug "udev published a by-uuid devlink for $1"
		else
			debug "udev has NOT published a by-uuid devlink for $1"
		fi
	fi
	if [ -e "/dev/disk/by-uuid/$_uuid" ]; then
		debug "by-uuid link present: $_uuid -> $(readlink "/dev/disk/by-uuid/$_uuid" 2>/dev/null)"
	else
		mkdir -p /dev/disk/by-uuid
		if ln -sfn "../../mapper/$1" "/dev/disk/by-uuid/$_uuid"; then
			debug "created by-uuid link $_uuid -> $1 by hand"
		else
			debug "failed to create by-uuid link $_uuid"
		fi
	fi
	return 0
}

uptime_seconds() {
	read -r _uptime _ < /proc/uptime
	echo "${_uptime%%.*}"
}

# Wait for configured block devices to appear.  In early boot, the service can
# start before storage devices have been enumerated.
wait_for_devices() {
	_timeout="${1:-${DEVICE_WAIT:-60}}"
	while [ "$_timeout" -gt 0 ]; do
		_missing=
		while read cr_conf; do
			[ -n "$cr_conf" ] || continue
			parse_config
			[ -b "$MAPPER_DIR/$cr_dev" ] && continue
			[ -n "$dev" ] && [ -b "$dev" ] && continue
			_missing=1
			break
		done <<EOF
$CFG
EOF
		[ -z "$_missing" ] && { debug "all configured source devices are present"; return 0; }
		# Poll directly instead of relying on udev, which may be absent or
		# disabled in the initramfs.
		debug "waiting for $dev (mapper $cr_dev), $_timeout attempt(s) left"
		sleep 1
		_timeout=$((_timeout - 1))
	done
	return 1
}

all_unlocked() {
	while read cr_conf; do
		[ -n "$cr_conf" ] || continue
		parse_config
		[ -b "$MAPPER_DIR/$cr_dev" ] || return 1
	done <<EOF
$CFG
EOF
	return 0
}

# Decode drives
unlock_devices() {
	debug "unlock_devices: UNLOCK_TIMEOUT=$UNLOCK_TIMEOUT"
	echo "$CFG" | while read cr_conf; do
		[ -n "$cr_conf" ] || continue
		parse_config
		debug "entry name=$name uuid=$uuid dev=$dev mapper=$cr_dev options=$options"
		if [ -n "$dev" ] && [ -b "$dev" ] && [ ! -b "$MAPPER_DIR/$cr_dev" ]; then
			for dst in $DST; do
				[ ! -b "$MAPPER_DIR/$cr_dev" ] || continue
				port="$(get_port "$dst")"
				target="$(get_target "$dst")"
				debug "querying $target:$port for key $uuid"
				key="$(ssh -o ConnectTimeout=4 -o ConnectionAttempts=1 \
					-o BatchMode=yes -o LogLevel=ERROR \
					-p "$port" "$target" < /dev/null 2>/dev/null |
					sed -n "s|^$uuid:||p")"
				if [ -n "$key" ]; then
					debug "received ${#key} key byte(s) for $uuid from $target:$port"
					if echo -n "$key" | cryptsetup -q open --type luks --key-file - "$dev" "$cr_dev"; then
						debug "opened $cr_dev from $dev"
						trigger_udev "$cr_dev"
						break
					else
						debug "cryptsetup failed to open $dev as $cr_dev"
					fi
				else
					debug "no key for $uuid from $target:$port"
				fi
			done
			if [ -n "$KEY" ] && [ ! -b "$MAPPER_DIR/$cr_dev" ]; then
				debug "trying KEY from environment for $uuid"
				if echo -n "$KEY" | cryptsetup -q open --type luks --key-file - "$dev" "$cr_dev"; then
					debug "opened $cr_dev from $dev using KEY"
					trigger_udev "$cr_dev"
				else
					debug "cryptsetup failed to open $dev as $cr_dev using KEY"
				fi
			fi
		else
			debug "skipping $cr_dev (source present: $([ -b "$dev" ] && echo yes || echo no), mapper present: $([ -b "$MAPPER_DIR/$cr_dev" ] && echo yes || echo no))"
		fi
	done
}

if [ "$UNLOCK_TIMEOUT" -gt 0 ]; then
	_deadline=$(( $(uptime_seconds) + UNLOCK_TIMEOUT ))
	while :; do
		unlock_devices
		if all_unlocked; then
			debug "all configured mappings are present"
			break
		fi
		_now="$(uptime_seconds)"
		if [ "$_now" -ge "$_deadline" ]; then
			echo "mount_crypted: unlock timeout expired, giving up" >&2
			break
		fi
		_remaining=$((_deadline - _now))
		[ "$_remaining" -gt 5 ] && _remaining=5
		debug "retrying in $_remaining second(s)"
		sleep "$_remaining"
	done
else
	wait_for_devices || debug "timed out waiting for source devices"
	unlock_devices
fi

# Let udev finish the mappings we created with DM_DISABLE_UDEV, then make sure
# every unlocked filesystem has a by-uuid link even without udev.
settle_udev
if command -v dmsetup > /dev/null 2>&1; then
	dmsetup ls --tree 2>&1 | while IFS= read -r _line; do
		debug "dm tree: $_line"
	done
fi
# Show whether the UUIDs the kernel/fstab will ask for actually exist.  This is
# the decisive diagnostic when boot waits for a /dev/disk/by-uuid device.
for _arg in $(cat /proc/cmdline 2>/dev/null); do
	case "$_arg" in
	root=UUID=*|resume=UUID=*)
		_uuid_arg="${_arg#*=UUID=}"
		if [ -e "/dev/disk/by-uuid/$_uuid_arg" ]; then
			debug "$_arg -> /dev/disk/by-uuid/$_uuid_arg present"
		else
			debug "$_arg -> /dev/disk/by-uuid/$_uuid_arg MISSING"
		fi
		;;
	esac
done
echo "$CFG" | while read cr_conf; do
	[ -n "$cr_conf" ] || continue
	parse_config
	[ -b "$MAPPER_DIR/$cr_dev" ] && ensure_uuid_link "$cr_dev"
done

# Scan for btrfs raids
debug "scanning for btrfs devices"
btrfs device scan --all-devices > /dev/null
echo "$CFG" | while read cr_conf; do
	[ -n "$cr_conf" ] || continue
	parse_config
	_mnt="$MOUNT_DIR/$name"
	debug "mount check $cr_dev -> $_mnt (root: $([ "$(stat -c %m "$_mnt" 2>/dev/null)" = / ] && echo yes || echo no), options=$options)"
	if [ -b "$MAPPER_DIR/$cr_dev" ] && [ "$(stat -c %m "$_mnt")" = / ] && [ "$options" \!= "nomount," ]; then
		mkdir -p "$_mnt"
		for subvol in $(get_subvols "$cr_conf"); do
			_sv="$(echo "$subvol" | sed 's|^@||')"
			mkdir -p "$_mnt/$_sv"
			debug "mounting $cr_dev subvol $subvol on $_mnt/$_sv"
			if mount -o "$(get_options "$cr_conf")subvol=$subvol" -t btrfs "$MAPPER_DIR/$cr_dev" "$_mnt/$_sv"; then
				debug "mounted $cr_dev subvol $subvol on $_mnt/$_sv"
			else
				debug "failed to mount $cr_dev subvol $subvol on $_mnt/$_sv"
			fi
		done
		for service in $(get_services "$cr_conf"); do
			debug "restarting service $service"
			[ ! -x "/etc/init.d/$service" ] || "/etc/init.d/$service" restart
			command -v systemctl > /dev/null && systemctl restart "$service"
		done
	fi
done

for _link in /dev/disk/by-uuid/*; do
	[ -e "$_link" ] || continue
	debug "by-uuid: ${_link##*/} -> $(readlink "$_link" 2>/dev/null)"
done
