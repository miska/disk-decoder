#!/bin/sh
#
# fstab_uuid - replace /dev/mapper device paths in fstab with UUID= references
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

# Mapper names created by mount_crypted contain the kernel device name, so a
# /dev/mapper path in fstab can change after a reboot.  Filesystem UUIDs are
# stable and should be used instead.

FSTAB=/etc/fstab
INPLACE=

usage() {
	cat <<EOF
Usage: $(basename "$0") [-i] [-f fstab]

Rewrite fstab entries whose device is a /dev/mapper or /dev/dm-* path so that
they use UUID= instead.  By default the result is written to standard output;
with -i the fstab file is updated in place.  Filesystems whose UUID cannot be
determined are left unchanged with a warning and the exit status is 1.

Options:
  -f fstab  fstab file to read (default: $FSTAB)
  -i        update the fstab file in place
  -h        show this help
EOF
}

while getopts "f:ih" opt; do
	case $opt in
	f) FSTAB=$OPTARG ;;
	i) INPLACE=1 ;;
	h) usage; exit 0 ;;
	*) usage >&2; exit 2 ;;
	esac
done
shift $((OPTIND - 1))

if [ $# -gt 0 ]; then
	usage >&2
	exit 2
fi

if [ ! -r "$FSTAB" ]; then
	echo "$(basename "$0"): cannot read $FSTAB" >&2
	exit 1
fi

_failed=

convert() {
	while IFS= read -r line || [ -n "$line" ]; do
		# Keep blank lines and comments (including indented ones) as they are.
		case $line in
		*[![:space:]]*) ;;
		*) printf '%s\n' "$line"; continue ;;
		esac
		set -f
		# shellcheck disable=SC2086
		set -- $line
		set +f
		case $1 in
		'#'*) printf '%s\n' "$line"; continue ;;
		esac
		dev=$1
		shift
		case $dev in
		/dev/mapper/*|/dev/dm-*) ;;
		*) printf '%s\n' "$line"; continue ;;
		esac
		uuid=$(blkid -s UUID -o value "$dev" 2>/dev/null)
		if [ -z "$uuid" ]; then
			echo "$(basename "$0"): cannot determine UUID of $dev, leaving entry unchanged" >&2
			_failed=1
			printf '%s\n' "$line"
			continue
		fi
		if [ $# -gt 0 ]; then
			printf 'UUID=%s %s\n' "$uuid" "$*"
		else
			printf 'UUID=%s\n' "$uuid"
		fi
	done
}

if [ -z "$INPLACE" ]; then
	convert < "$FSTAB"
	[ -z "$_failed" ] || exit 1
	exit 0
fi

# Write to a temporary file and only replace fstab when every entry resolved.
tmp=$(mktemp "$FSTAB.XXXXXX") || exit 1
trap 'rm -f "$tmp"' EXIT HUP INT TERM
convert < "$FSTAB" > "$tmp"
if [ -n "$_failed" ]; then
	echo "$(basename "$0"): not updating $FSTAB because some UUIDs are unknown" >&2
	exit 1
fi
chmod --reference="$FSTAB" "$tmp" || exit 1
mv -f "$tmp" "$FSTAB" || exit 1
