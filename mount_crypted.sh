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

# Temporary debugging: log every step to stderr (kernel console/journal) and to
# /run so the initramfs log survives switch_root.  Hardcoded on for now.
DEBUG="${DEBUG:-1}"
LOG="${LOG:-/run/mount_crypted.log}"
# cryptsetup --debug output is captured here so the watchdog can show it even
# when cryptsetup blocks on the device-mapper udev cookie.
CRYPTSETUP_LOG="${CRYPTSETUP_LOG:-/run/mount_crypted.cryptsetup.log}"
# How often the watchdog dumps udev state while a cryptsetup open is running.
COOKIE_DUMP_INTERVAL="${COOKIE_DUMP_INTERVAL:-30}"

debug() {
	[ "$DEBUG" = 1 ] || return 0
	_msg="mount_crypted: $*"
	echo "$_msg" >&2
	case "$LOG" in
	/*) [ -d "${LOG%/*}" ] && printf '%s\n' "$_msg" >> "$LOG" 2>/dev/null ;;
	esac
}

# List processes that can be responsible for a passphrase prompt.  /proc is
# always there; ps is not necessarily installed in the initramfs.
report_crypt_processes() {
	for _p in /proc/[0-9]*; do
		[ -r "$_p/comm" ] || continue
		_comm="$(cat "$_p/comm" 2>/dev/null)" || continue
		case "$_comm" in
		systemd-cryptsetup|cryptsetup|systemd-ask-password|\
			systemd-ask-password-console|plymouth)
			debug "process ${_p#/proc/} $_comm: $(tr '\0' ' ' < "$_p/cmdline" 2>/dev/null)"
			;;
		esac
	done
	return 0
}

# A systemd-cryptsetup prompt can come from three places: the crypt dracut
# module inside the initramfs, /etc/crypttab inside the initramfs, or the
# installed system's own crypttab after switch_root.  Log which of them are
# visible so the prompt can be attributed instead of guessed at.
report_crypt_environment() {
	if [ -f /lib/dracut/modules.txt ]; then
		debug "dracut modules: $(tr '\n' ' ' < /lib/dracut/modules.txt 2>/dev/null)"
		if grep -qx crypt /lib/dracut/modules.txt 2>/dev/null; then
			debug "WARNING: the crypt dracut module is in this initramfs; systemd-cryptsetup can prompt for a passphrase even though mount_crypted unlocks the device"
		fi
	else
		debug "not running from a dracut initramfs (no /lib/dracut/modules.txt)"
	fi
	_found=
	for _f in /usr/lib/systemd/system-generators/systemd-cryptsetup-generator \
		/lib/systemd/system-generators/systemd-cryptsetup-generator \
		/usr/lib/systemd/systemd-cryptsetup \
		/lib/systemd/systemd-cryptsetup; do
		[ -e "$_f" ] || continue
		debug "crypt component: $_f"
		_found=1
	done
	[ "$_found" ] || debug "crypt components: none"
	if [ -f /etc/crypttab ]; then
		debug "/etc/crypttab is present:"
		while IFS= read -r _line; do
			case "$_line" in
			''|\#*) continue ;;
			esac
			debug "crypttab: $_line"
		done < /etc/crypttab
	else
		debug "/etc/crypttab is absent"
	fi
	_cmdline="$(cat /proc/cmdline 2>/dev/null)"
	case " $_cmdline " in
	*' rd.luks'*) debug "cmdline contains rd.luks: $_cmdline" ;;
	esac
	case " $_cmdline " in
	*' luks='*) debug "cmdline contains luks=: $_cmdline" ;;
	esac
	report_crypt_processes
	return 0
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

debug "starting: initrd=$([ -e /etc/initrd-release ] && echo yes || echo no)"
debug "config=$CONFIG mapper_dir=$MAPPER_DIR prefix=$MAPPER_PREFIX mount_dir=$MOUNT_DIR unlock_timeout=$UNLOCK_TIMEOUT"
debug "kernel=$(cat /proc/sys/kernel/osrelease 2>/dev/null)"
debug "cmdline=$(cat /proc/cmdline 2>/dev/null)"
report_crypt_environment
debug "cryptsetup=$(cryptsetup --version 2>&1)"
debug "dmsetup=$(command -v dmsetup 2>/dev/null || echo MISSING)"
if command -v systemctl > /dev/null 2>&1; then
	debug "systemd-udevd=$(systemctl is-active systemd-udevd.service 2>/dev/null || echo unknown)"
else
	debug "systemd-udevd=unknown (no systemctl)"
fi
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

# Final safety net: let udev finish any events that are still queued.
# cryptsetup already waits for the cookie of each mapping it opens, so this is
# never the mechanism that creates the by-uuid links.
settle_udev() {
	command -v udevadm > /dev/null 2>&1 || return 0
	if udevadm settle --timeout=10; then
		debug "udev settled"
	else
		debug "udev settle timed out"
	fi
	return 0
}

# Report what udev published for a mapping.  systemd resolves root=UUID= and
# fstab UUID= entries through the systemd device units and /dev/disk/by-uuid
# links created by udev, so a missing link here is exactly what stalls boot.
# Creating the link by hand is not a fix: it does not create the device unit.
report_uuid_links() {
	_dev="$MAPPER_DIR/$1"
	if command -v udevadm > /dev/null 2>&1; then
		udevadm info --query=property --name="$_dev" 2>/dev/null |
		while IFS= read -r _prop; do
			debug "udev $1: $_prop"
		done
		if udevadm info --query=property --name="$_dev" 2>/dev/null |
			grep -q '^DEVLINKS=.*by-uuid'; then
			debug "udev published a by-uuid devlink for $1"
		else
			debug "udev has NOT published a by-uuid devlink for $1"
		fi
	fi
	_uuid="$(blkid -s UUID -o value "$_dev" 2>/dev/null)"
	if [ -z "$_uuid" ]; then
		debug "no filesystem UUID visible on $_dev"
	elif [ -e "/dev/disk/by-uuid/$_uuid" ]; then
		debug "by-uuid link present: $_uuid -> $(readlink "/dev/disk/by-uuid/$_uuid" 2>/dev/null)"
	else
		debug "by-uuid link MISSING for $_uuid"
	fi
	return 0
}

# Dump everything that matters when cryptsetup appears to be stuck waiting for
# its device-mapper udev cookie.  If the cookie is never released this shows
# whether udevd is alive, whether 95-dm-notify.rules/dmsetup are present, and
# what udev currently knows about the mapping.
dump_udev_state() {
	_what="${1:-}"
	debug "===== udev diagnostics (mapping ${_what:-none}) ====="
	if command -v systemctl > /dev/null 2>&1; then
		debug "udevd active=$(systemctl is-active systemd-udevd.service 2>/dev/null || echo unknown) pid=$(systemctl show -p MainPID --value systemd-udevd.service 2>/dev/null || echo unknown)"
	else
		debug "udevd state unknown (no systemctl)"
	fi
	debug "udev control socket: $([ -S /run/udev/control ] && echo present || echo MISSING)"
	debug "device-mapper control: $([ -c /dev/mapper/control ] && echo present || echo MISSING)"
	debug "dmsetup in PATH: $(command -v dmsetup 2>/dev/null || echo MISSING)"
	debug "dmsetup used by 95-dm-notify.rules: $([ -x /usr/sbin/dmsetup ] && echo /usr/sbin/dmsetup || { [ -x /sbin/dmsetup ] && echo /sbin/dmsetup || echo MISSING; })"
	for _rule in /etc/udev/rules.d/95-dm-notify.rules \
		/usr/lib/udev/rules.d/95-dm-notify.rules \
		/lib/udev/rules.d/95-dm-notify.rules; do
		[ -e "$_rule" ] && debug "cookie release rule: $_rule"
	done
	if [ -n "$_what" ] && [ -e "$MAPPER_DIR/$_what" ] &&
		command -v udevadm > /dev/null 2>&1; then
		udevadm info --query=property --name="$MAPPER_DIR/$_what" 2>/dev/null |
		while IFS= read -r _prop; do
			debug "udev $_what: $_prop"
		done
	fi
	if command -v dmsetup > /dev/null 2>&1; then
		dmsetup ls --tree 2>&1 | while IFS= read -r _line; do
			debug "dm tree: $_line"
		done
		if [ -n "$_what" ] && [ -e "$MAPPER_DIR/$_what" ]; then
			dmsetup info "$_what" 2>&1 | while IFS= read -r _line; do
				debug "dmsetup info: $_line"
			done
		fi
	fi
	if [ "$DEBUG" = 1 ] && [ -s "$CRYPTSETUP_LOG" ] &&
		command -v grep > /dev/null 2>&1; then
		debug "recent cryptsetup udev-related debug lines:"
		grep -iE 'udev|cookie|device-mapper|dm-' "$CRYPTSETUP_LOG" 2>/dev/null |
		while IFS= read -r _line; do
			debug "cryptsetup: $_line"
		done
	fi
	debug "crypt/ask-password processes:"
	report_crypt_processes
	if command -v systemctl > /dev/null 2>&1; then
		systemctl list-units --all --no-legend --no-pager \
			'systemd-cryptsetup@*' 2>/dev/null |
		while IFS= read -r _line; do
			debug "crypt unit: $_line"
		done
		systemctl list-jobs --no-legend --no-pager 2>/dev/null |
		while IFS= read -r _line; do
			debug "job: $_line"
		done
	fi
	debug "===== end udev diagnostics ====="
	return 0
}

# Run cryptsetup open in the foreground while a watchdog dumps udev state every
# COOKIE_DUMP_INTERVAL seconds.  In debug mode cryptsetup itself runs with
# --debug and its output is kept in CRYPTSETUP_LOG, which the watchdog also
# reports.  This turns a silent cookie hang into a diagnosable one.
open_mapping() {
	_dev="$1"
	_name="$2"
	_interval="$COOKIE_DUMP_INTERVAL"
	case "$_interval" in
	''|*[!0-9]*|0) _interval=30 ;;
	esac
	if [ "$DEBUG" = 1 ]; then
		: > "$CRYPTSETUP_LOG" 2>/dev/null
	fi
	(
		_ticks=0
		while :; do
			sleep 1
			_ticks=$((_ticks + 1))
			[ "$_ticks" -ge "$_interval" ] || continue
			_ticks=0
			debug "cryptsetup for $_name is still running after ${_interval}s, possible udev cookie stall"
			dump_udev_state "$_name"
		done
	) &
	_watchdog=$!

	if [ "$DEBUG" = 1 ]; then
		cryptsetup --debug open --type luks --key-file - "$_dev" "$_name" \
			2>> "$CRYPTSETUP_LOG"
	else
		cryptsetup -q open --type luks --key-file - "$_dev" "$_name"
	fi
	_rc=$?

	kill "$_watchdog" 2>/dev/null
	wait "$_watchdog" 2>/dev/null

	if [ "$DEBUG" = 1 ] && [ -s "$CRYPTSETUP_LOG" ]; then
		while IFS= read -r _line; do
			debug "cryptsetup: $_line"
		done < "$CRYPTSETUP_LOG"
	fi
	if [ "$_rc" -eq 0 ]; then
		debug "opened $_name from $_dev"
	else
		debug "cryptsetup failed to open $_dev as $_name (exit $_rc)"
	fi
	return "$_rc"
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
					if echo -n "$key" | open_mapping "$dev" "$cr_dev"; then
						break
					fi
				else
					debug "no key for $uuid from $target:$port"
				fi
			done
			if [ -n "$KEY" ] && [ ! -b "$MAPPER_DIR/$cr_dev" ]; then
				debug "trying KEY from environment for $uuid"
				if echo -n "$KEY" | open_mapping "$dev" "$cr_dev"; then
					debug "opened $cr_dev from $dev using KEY"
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

# Let udev finish processing the mappings.  cryptsetup already waited for the
# udev cookie of each open, so the by-uuid links and systemd device units should
# already exist; this settle is only a final safety net.
settle_udev
# If a passphrase prompt is on the console, these lines identify its source.
report_crypt_processes
if command -v systemctl > /dev/null 2>&1; then
	systemctl list-units --all --no-legend --no-pager \
		'systemd-cryptsetup@*' 2>/dev/null |
	while IFS= read -r _line; do
		debug "crypt unit: $_line"
	done
fi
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
	[ -b "$MAPPER_DIR/$cr_dev" ] && report_uuid_links "$cr_dev"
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
