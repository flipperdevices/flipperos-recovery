#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Flipper FZCO
#
# The parts outside the profiles, checked and written the way flipctl's Update
# FlipperOS screen does it (flipctl-slint crates/flipper-ui/src/component.rs):
#   firmware.sh check <channel>          one JSON record per part
#   firmware.sh update <part> <channel>  write the channel's newest build of a part
#   firmware.sh flash <part> <file>      write a part from a file, or with part
#                                        installer, restart into the file
# Parts: boot-menu (UFS loader partition), recovery (UFS LU 3), mcu-firmware
# (through the flipper-one-mcu-update driver). RW_DEVICE, when set, is the
# FlipperOS btrfs flipmeta records updates against.
set -euo pipefail

DIRECTORY=https://cdn-update.flipper.net.flipp.dev/flipper-one/directory.json
BOARD=flipper-one
MCU_CLASS=/sys/class/firmware/flipper-one-mcu
MCU_UART=27310000.serial
MCU_BAUD=1500000
MCU_DEADLINE=180
RECOVERY_LUN=3
PARTS=(boot-menu recovery mcu-firmware)

D=()
[ -n "${RW_DEVICE:-}" ] && D=(-d "$RW_DEVICE")

die() { echo "$*" >&2; exit 1; }

label() {
	case $1 in
	boot-menu) echo "Boot Menu" ;;
	recovery) echo "Recovery" ;;
	mcu-firmware) echo "MCU Firmware" ;;
	installer) echo "the installer" ;;
	esac
}

# The file's type in the update directory.
kind() {
	case $1 in
	mcu-firmware) echo mcu-firmware-uf2 ;;
	*) echo "$1" ;;
	esac
}

# --- where a part goes ---

ufs_host() {
	local h
	for h in /sys/devices/platform/soc/*.ufshc; do
		[ -d "$h" ] && { readlink -f "$h"; return; }
	done
	return 1
}

# The disks the UFS host serves, as block names.
ufs_disks() {
	local host b
	host=$(ufs_host) || return 1
	for b in /sys/block/*; do
		case $(readlink -f "$b/device") in "$host"/*) echo "${b##*/}" ;; esac
	done
}

# The data LUN is the largest disk: the others are boot LUNs of a few megabytes.
ufs_data_disk() {
	local n s best="" max=0
	for n in $(ufs_disks); do
		s=$(<"/sys/block/$n/size")
		if [ "$s" -gt "$max" ]; then max=$s; best=$n; fi
	done
	[ -n "$best" ] && echo "$best"
}

# The disk served as LUN $1; the SCSI device is named host:channel:target:lun.
ufs_lun_disk() {
	local n dev
	for n in $(ufs_disks); do
		dev=$(readlink -f "/sys/block/$n/device")
		[ "${dev##*:}" = "$1" ] && { echo "$n"; return; }
	done
	return 1
}

# Set NODE and CAP (bytes) for a block part, MCU_TARGET for the MCU. Fails when
# this machine has nowhere for the part.
target() {
	local disk p
	case $1 in
	boot-menu)
		disk=$(ufs_data_disk) || return 1
		for p in /sys/class/block/"$disk"/*/partition; do
			[ "$(<"$p")" = 1 ] || continue
			p=${p%/partition}
			NODE=/dev/${p##*/}
			CAP=$(($(<"$p/size") * 512))
			return 0
		done
		return 1
		;;
	recovery)
		disk=$(ufs_lun_disk "$RECOVERY_LUN") || return 1
		NODE=/dev/$disk
		CAP=$(($(<"/sys/block/$disk/size") * 512))
		;;
	mcu-firmware)
		[ -e "$MCU_CLASS/loading" ] || return 1
		MCU_TARGET=$(<"$MCU_CLASS/device/target")
		[ -n "$MCU_TARGET" ]
		;;
	esac
}

# Firmware that cannot take an image over I2C, such as the first release, makes
# the driver answer EOPNOTSUPP here.
mcu_updatable() {
	local out
	out=$(cat "$MCU_CLASS/device/boot_slot" 2>&1) && return 0
	[[ $out != *"not supported"* ]]
}

# --- what the channel offers ---

directory() { curl -fsSL --max-time 20 "$DIRECTORY"; }

# The part's file in the channel's newest version, as JSON {version, url, sha256}.
offered() {
	local part=$1 channel=$2 dir=$3 board=$BOARD
	[ "$part" = mcu-firmware ] && board=$MCU_TARGET
	jq -ce --arg ch "$channel" --arg type "$(kind "$part")" --arg target "$board" '
		first(.channels[] | select(.id == $ch)).versions
		| select(length > 0) | max_by(.timestamp // 0) as $v
		| first($v.files[] | select(.type == $type and .target == $target)) as $f
		| {version: $v.version, url: $f.url, sha256: ($f.sha256 // "")}' <<<"$dir"
}

# A file's size as the server states it; after redirects the last one is the file's.
content_length() {
	curl -fsSIL --max-time 20 "$1" | tr -d '\r' |
		awk 'tolower($1) == "content-length:" { n = $2 } END { if (n) print n }'
}

# --- what is there ---

# sha256 of the first $2 bytes of $1, read past the page cache. A direct read ends
# on a whole 4 KiB block, so it is read to the block past the end and cut back.
digest() {
	local whole=$((($2 + 4095) / 4096 * 4096))
	dd if="$1" bs=1M iflag=direct,count_bytes count="$whole" status=none |
		head -c "$2" | sha256sum | awk '{ print $1 }'
}

mcu_console() {
	local t
	for t in /sys/class/tty/*; do
		case $(readlink -f "$t/device" 2>/dev/null) in
		*"$MCU_UART"*) echo "/dev/${t##*/}"; return ;;
		esac
	done
	return 1
}

# "<commit> <branch>" the MCU runs, as its console's device_info says. The reply
# is read on the descriptor the command went out on, opened first.
mcu_build() {
	local tty out
	tty=$(mcu_console) || return 1
	out=$(stty -F "$tty" "$MCU_BAUD" raw -echo cs8 -cstopb -parenb clocal -crtscts &&
		exec 3<>"$tty" && printf '\rdevice_info\r' >&3 && timeout 1 cat <&3) || true
	tr -d '\r' <<<"$out" | awk -F: '
		{ k = $1; gsub(/^[ \t]+|[ \t]+$/, "", k); v = $2; gsub(/^[ \t]+|[ \t]+$/, "", v) }
		k == "rp2350_firmware_commit" { c = v }
		k == "rp2350_firmware_branch" { b = v }
		END { if (c != "") print c, b }'
}

# The bytes a UF2 carries, as spaced hex: each 512-byte block's payload, whose
# length is the little-endian word at offset 16.
uf2_payload_hex() {
	od -An -v -tx1 -w512 "$1" | awk '
		function hex(s,   i, n) { n = 0; for (i = 1; i <= 2; i++) n = n * 16 + index("0123456789abcdef", substr(s, i, 1)) - 1; return n }
		NF == 512 {
			len = hex($17) + 256 * hex($18)
			if (len > 476) len = 476
			for (i = 33; i < 33 + len; i++) printf " %s", $i
		}'
}

# Whether the MCU image at $1 is the build "<commit> <branch>" in $2: the image
# carries the commit and branch device_info reports, NUL terminated.
image_carries() {
	local commit=${2%% *} branch=${2#* } needle
	[ -n "$commit" ] || return 1
	needle=$(printf '%s\0%s\0' "$commit" "$branch" | od -An -v -tx1 | tr -s ' \n' ' ')
	uf2_payload_hex "$1" | grep -qF -- "${needle% }"
}

# Download $1 to $3 and check it against sha256 $2.
download() {
	curl -fsSL --max-time 600 -o "$3" "$1" || return 1
	[ -z "$2" ] || [ "$(sha256sum "$3" | awk '{ print $1 }')" = "$2" ]
}

scratch_file() {
	SCRATCH=$(mktemp /run/recovery-web-fw.XXXXXX)
	trap 'rm -f -- "$SCRATCH"' EXIT
}

# --- commands ---

# One part's standing against the channel, as JSON.
check_part() {
	local part=$1 channel=$2 dir=$3 offer="" bytes=0 sha state error="" device="" running=""
	local NODE="" CAP=0 MCU_TARGET=""
	if ! target "$part"; then
		state=absent
	elif [ "$part" = mcu-firmware ] && ! mcu_updatable; then
		state=unknown error="No I2C updater"
	elif [ -z "$dir" ]; then
		state=unknown error="The update server did not answer"
	elif ! offer=$(offered "$part" "$channel" "$dir"); then
		state=unknown error="Not on $channel"
	else
		state=offer
		if [ "$part" = mcu-firmware ]; then
			running=$(mcu_build || true)
			device=$running
			scratch_file
			if [ -n "$running" ] && download "$(jq -r .url <<<"$offer")" "$(jq -r .sha256 <<<"$offer")" "$SCRATCH" &&
				image_carries "$SCRATCH" "$running"; then
				state=current
			fi
			# check runs this in a pipeline, where the EXIT trap does not fire.
			rm -f -- "$SCRATCH"
		else
			bytes=$(content_length "$(jq -r .url <<<"$offer")" || echo 0)
			sha=$(jq -r .sha256 <<<"$offer")
			if [ -n "$sha" ] && [ "${bytes:-0}" -gt 0 ] && [ "$(digest "$NODE" "$bytes")" = "$sha" ]; then
				state=current
			fi
		fi
	fi
	jq -nc --arg key "$part" --arg label "$(label "$part")" --arg state "$state" \
		--arg error "$error" --arg device "$device" --arg node "${NODE:-}" \
		--argjson offer "${offer:-null}" \
		'{key: $key, label: $label, state: $state, error: $error, device: $device,
		  node: $node, offer: $offer}'
}

check() {
	local channel=$1 dir part
	dir=$(directory || true)
	for part in "${PARTS[@]}"; do
		check_part "$part" "$channel" "$dir"
	done | jq -s .
}

write_block() {
	local file=$1 sha=$2 bytes
	bytes=$(stat -c %s "$file")
	[ "$bytes" -le "$CAP" ] || die "The image is $bytes bytes and $NODE holds $CAP."
	echo "Writing $NODE"
	dd if="$file" of="$NODE" bs=1M conv=fsync status=none || die "Cannot write $NODE."
	echo "Reading it back"
	[ -z "$sha" ] || [ "$(digest "$NODE" "$bytes")" = "$sha" ] ||
		die "What was written does not read back."
}

upload_mcu() {
	local file=$1 start status left last=""
	status=$(<"$MCU_CLASS/status")
	[ "$status" = idle ] || die "The MCU is $status."
	echo "Handing the image to the MCU driver"
	# An image that never reached the driver whole is dropped with -1.
	{ echo 1 >"$MCU_CLASS/loading" && cat "$file" >"$MCU_CLASS/data" && echo 0 >"$MCU_CLASS/loading"; } ||
		{ echo -1 >"$MCU_CLASS/loading"; die "The driver did not take the image."; }
	start=$SECONDS
	while status=$(<"$MCU_CLASS/status") && [ "$status" != idle ]; do
		[ $((SECONDS - start)) -le "$MCU_DEADLINE" ] || die "Still $status."
		if [ "$status" != "$last" ]; then echo "MCU: $status"; last=$status; fi
		if [ "$status" = transferring ]; then
			left=$(<"$MCU_CLASS/remaining_size")
			echo "  $left bytes left"
		fi
		sleep 1
	done
	local error
	error=$(<"$MCU_CLASS/error")
	[ -z "$error" ] || die "MCU update failed: ${error#*:} while ${error%%:*}."
	echo "The MCU boots the new firmware the next time the device restarts or powers off."
}

update() {
	local part=$1 channel=$2 dir offer url sha version
	local NODE="" CAP=0 MCU_TARGET=""
	case " ${PARTS[*]} " in *" $part "*) ;; *) die "No such part: $part" ;; esac
	target "$part" || die "This device has nowhere to put $(label "$part")."
	if [ "$part" = mcu-firmware ] && ! mcu_updatable; then
		die "The running MCU firmware cannot be updated over I2C; update it over USB."
	fi
	echo "Reading the $channel channel"
	dir=$(directory) || die "The update server did not answer."
	offer=$(offered "$part" "$channel" "$dir") || die "$(label "$part") is not on $channel."
	url=$(jq -r .url <<<"$offer")
	sha=$(jq -r .sha256 <<<"$offer")
	version=$(jq -r .version <<<"$offer")
	echo "Downloading $(label "$part") $version"
	scratch_file
	download "$url" "$sha" "$SCRATCH" || die "The download failed or did not match its sha256."
	if [ "$part" = mcu-firmware ]; then
		upload_mcu "$SCRATCH"
	else
		write_block "$SCRATCH" "$sha"
	fi
	# Written by now, so a record that fails is said and not a failure.
	jq -c --arg ch "$channel" '{channel: $ch} + .' <<<"$offer" |
		{ read -r record && flipmeta "${D[@]}" set --json "updates.$part" "$record"; } ||
		echo "Could not record the update in the metadata partition." >&2
	echo "$(label "$part") is now $version."
}

# The part a file's published name says it is: bootmenu-falcon.itb,
# recovery-falcon.itb, installer-falcon.itb, flipperone-mcu-firmware.uf2.
named_part() {
	case ${1,,} in
	bootmenu* | boot-menu*) echo boot-menu ;;
	recovery*) echo recovery ;;
	installer*) echo installer ;;
	*.uf2) echo mcu-firmware ;;
	esac
}

# Whether the file is the format the part takes: a FIT, or a UF2 whose first
# block carries both start magics.
right_format() {
	if [ "$1" = mcu-firmware ]; then
		[ "$(od -An -N8 -tx1 "$2" | tr -d ' \n')" = 5546320a57515d9e ] &&
			[ $(($(stat -c %s "$2") % 512)) -eq 0 ]
	else
		[ "$(od -An -N4 -tx1 "$2" | tr -d ' \n')" = d00dfeed ]
	fi
}

flash() {
	local part=$1 file=$2 name named sha
	local NODE="" CAP=0 MCU_TARGET=""
	name=${file##*/}
	[ -f "$file" ] || die "No file to write."
	case " ${PARTS[*]} installer " in *" $part "*) ;; *) die "No such part: $part" ;; esac
	named=$(named_part "$name")
	[ -z "$named" ] || [ "$named" = "$part" ] ||
		die "$name is named like $(label "$named"), not $(label "$part")."
	right_format "$part" "$file" ||
		die "$name is not $([ "$part" = mcu-firmware ] && echo "a UF2 file" || echo "a FIT image")."
	sha=$(sha256sum "$file" | awk '{ print $1 }')
	echo "$name, $(stat -c %s "$file") bytes, sha256 $sha"
	[ "$part" = installer ] && exec "${0%/*}/installer.sh" image "$file"
	target "$part" || die "This device has nowhere to put $(label "$part")."
	if [ "$part" = mcu-firmware ]; then
		mcu_updatable || die "The running MCU firmware cannot be updated over I2C; update it over USB."
		upload_mcu "$file"
	else
		write_block "$file" "$sha"
	fi
	jq -nc --arg v "$name" --arg sha "$sha" '{channel: "manual", version: $v, sha256: $sha}' |
		{ read -r record && flipmeta "${D[@]}" set --json "updates.$part" "$record"; } ||
		echo "Could not record the update in the metadata partition." >&2
	echo "$(label "$part") is now $name."
}

# Sourced, it only defines the functions, for testing them one by one.
[ "${BASH_SOURCE[0]}" = "$0" ] || return 0

case ${1:-} in
check) [ $# -eq 2 ] || die "usage: $0 check <channel>"; check "$2" ;;
update) [ $# -eq 3 ] || die "usage: $0 update <part> <channel>"; update "$2" "$3" ;;
flash) [ $# -eq 3 ] || die "usage: $0 flash <part> <file>"; flash "$2" "$3" ;;
*) die "usage: $0 check <channel> | update <part> <channel> | flash <part> <file>" ;;
esac
