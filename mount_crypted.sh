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

# Let udev do its normal job.  cryptsetup waits for the device-mapper udev
# cookie and the dm rules then publish /dev/disk/by-uuid links and the systemd
# device units that root=UUID= and fstab UUID= entries depend on.  The dm
# dracut module provides the matching rules, including 95-dm-notify.rules which
# releases the cookie.  Do not set DM_DISABLE_UDEV: skipping the wait only makes
# udev process the mapping later and a hand-made symlink cannot create the
# systemd device unit that the boot actually waits for.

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
		[ -z "$_missing" ] && return 0
		# Poll directly instead of relying on udev having finished
		# enumerating the device.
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

# Final safety net: let udev finish any events that are still queued.
# cryptsetup already waits for the cookie of each mapping it opens, so this is
# never the mechanism that creates the by-uuid links.
settle_udev() {
	command -v udevadm > /dev/null 2>&1 || return 0
	udevadm settle --timeout=10
	return 0
}

# Decode drives
unlock_devices() {
	echo "$CFG" | while read cr_conf; do
		[ -n "$cr_conf" ] || continue
		parse_config
		if [ -n "$dev" ] && [ -b "$dev" ] && [ ! -b "$MAPPER_DIR/$cr_dev" ]; then
			for dst in $DST; do
				[ ! -b "$MAPPER_DIR/$cr_dev" ] || continue
				port="$(get_port "$dst")"
				key="$(ssh -o ConnectTimeout=4 -o ConnectionAttempts=1 \
					-o BatchMode=yes -o LogLevel=ERROR \
					-p "$port" "$(get_target "$dst")" < /dev/null 2>/dev/null |
					sed -n "s|^$uuid:||p")"
				if [ -n "$key" ]; then
					echo -n "$key" |
						cryptsetup -q open --type luks \
							--key-file - "$dev" "$cr_dev" &&
						break
				fi
			done
			if [ -n "$KEY" ] && [ ! -b "$MAPPER_DIR/$cr_dev" ]; then
				echo -n "$KEY" |
					cryptsetup -q open --type luks \
						--key-file - "$dev" "$cr_dev"
			fi
		fi
	done
}

if [ "$UNLOCK_TIMEOUT" -gt 0 ]; then
	_deadline=$(( $(uptime_seconds) + UNLOCK_TIMEOUT ))
	while :; do
		unlock_devices
		all_unlocked && break
		_now="$(uptime_seconds)"
		if [ "$_now" -ge "$_deadline" ]; then
			echo "mount_crypted: unlock timeout expired, giving up" >&2
			break
		fi
		_remaining=$((_deadline - _now))
		[ "$_remaining" -gt 5 ] && _remaining=5
		sleep "$_remaining"
	done
else
	wait_for_devices
	unlock_devices
fi

# Let udev finish processing the mappings so the by-uuid links and systemd
# device units exist before the filesystems are used.
settle_udev

# Scan for btrfs raids
btrfs device scan --all-devices > /dev/null
echo "$CFG" | while read cr_conf; do
	[ -n "$cr_conf" ] || continue
	parse_config
	_mnt="$MOUNT_DIR/$name"
	if [ -b "$MAPPER_DIR/$cr_dev" ] &&
		[ "$(stat -c %m "$_mnt" 2>/dev/null)" = / ] &&
		[ "$options" \!= "nomount," ]; then
		mkdir -p "$_mnt"
		for subvol in $(get_subvols "$cr_conf"); do
			_sv="$(echo "$subvol" | sed 's|^@||')"
			mkdir -p "$_mnt/$_sv"
			mount -o "$(get_options "$cr_conf")subvol=$subvol" \
				-t btrfs "$MAPPER_DIR/$cr_dev" "$_mnt/$_sv"
		done
		for service in $(get_services "$cr_conf"); do
			[ ! -x "/etc/init.d/$service" ] ||
				"/etc/init.d/$service" restart
			command -v systemctl > /dev/null &&
				systemctl restart "$service"
		done
	fi
done
