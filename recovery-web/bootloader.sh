#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Flipper FZCO
#
# The boot entries in /boot/loader/entries of the FlipperOS filesystem, as U-Boot
# reads them: from the btrfs top level, so every path in an entry is checked there.
#   bootloader.sh check              JSON: every entry, what it boots, what is wrong
#   bootloader.sh show NAME          JSON: one entry's text
#   bootloader.sh save NAME TEXT     replace one entry's text
#   bootloader.sh delete NAME        remove one entry
#   bootloader.sh rebuild PROFILE    write a profile's entry again from its own kernel
#   bootloader.sh rebuild-all        the same for every profile
#   bootloader.sh clean              remove entries whose profile or kernel is gone
# Writes go through flipper-btrfs-tools' own library, under its lock. RW_FS is the
# FlipperOS btrfs device, RW_DEVICE the same when / is not it.
set -euo pipefail

die() { echo "$*" >&2; exit 1; }

[ -n "${RW_FS:-}" ] || die "No Flipper OS filesystem found."
D=()
[ -n "${RW_DEVICE:-}" ] && D=(-d "$RW_DEVICE")

# The top level, read-only, for looking.
TOP=
ro_top() {
	TOP=$(mktemp -d /run/recovery-web-boot.XXXXXX)
	trap 'umount -- "$TOP" 2>/dev/null; rmdir -- "$TOP"' EXIT
	mount -t btrfs -o ro,subvolid=5 "$RW_FS" "$TOP"
	ENTRIES=$TOP/boot/loader/entries
}

# The top level, writable, under the tools' lock. mount_top tears it down on exit.
rw_top() {
	# shellcheck source=/dev/null
	. /usr/lib/flipper-btrfs.sh
	# shellcheck disable=SC2034 # read by mount_top
	ROOTDEV=$RW_FS
	set_lock
	mount_top
	ENTRIES=$TOP/boot/loader/entries
	[ -d "$ENTRIES" ] || die "No loader entries on $RW_FS"
}

entry_name_ok() {
	[[ $1 =~ ^[A-Za-z0-9._+@-]+\.conf$ ]] || die "Not an entry name: $1"
}

# One key's values, a line each.
field() { awk -v k="$1" '$1 == k { sub(/^[^ \t]+[ \t]+/, ""); print }' "$2"; }

profiles() { list-profiles "${D[@]}" | awk '$1 ~ /^@/ {print $1}'; }

check() {
	ro_top
	# shellcheck source=/dev/null
	. /usr/lib/flipper-blsname.sh
	local uuid order=() f n=0 json=() p sv lx dtd ov root problems notes ver tries
	uuid=$(blkid -o value -s UUID "$RW_FS")
	[ -d "$ENTRIES" ] || { jq -n --arg u "$uuid" '{fs_uuid: $u, entries: [], missing: [], present: false}'; return; }
	mapfile -t order < <(sorted_entries)
	declare -A seen=()
	for f in "${order[@]}"; do
		n=$((n + 1))
		problems=(); notes=()
		lx=$(field linux "$f" | head -n1)
		sv=$(entry_subvol_of "$f")
		ver=$(field version "$f" | head -n1)
		tries=$(entry_tries_of "$f")
		if [ -z "$lx" ]; then problems+=("No linux line")
		elif [ ! -f "$TOP$lx" ]; then problems+=("Kernel not found: $lx"); fi
		while read -r p; do
			[ -n "$p" ] && [ ! -f "$TOP$p" ] && problems+=("Initrd not found: $p")
		done < <(field initrd "$f")
		p=$(field devicetree "$f" | head -n1)
		[ -n "$p" ] && [ ! -f "$TOP$p" ] && problems+=("Device tree not found: $p")
		dtd=$(field devicetreedir "$f" | head -n1)
		[ -n "$dtd" ] && [ ! -d "$TOP$dtd" ] && problems+=("Device tree folder not found: $dtd")
		for ov in $(field devicetree-overlay "$f"); do
			[ -f "$TOP$ov" ] || problems+=("Overlay not found: $ov")
		done
		if [ -z "$sv" ]; then problems+=("No rootflags=subvol= in options")
		elif [ ! -d "$TOP/$sv" ]; then problems+=("Profile $sv does not exist")
		else seen[$sv]=1; fi
		root=$(field options "$f" | tr ' ' '\n' | sed -n 's/^root=UUID=//p' | tail -n1)
		[ -n "$root" ] && [ "$root" != "$uuid" ] && problems+=("root= names another filesystem ($root)")
		[ "$tries" = 0 ] && notes+=("No tries left: boots only when picked in the menu")
		version_at_least "$ver" || notes+=("Kernel older than $BLS_MIN_KERNEL: the menu hides it")
		json+=("$(jq -n \
			--arg file "${f##*/}" --arg id "$(entry_id_of "$f")" --argjson order "$n" \
			--arg title "$(field title "$f" | head -n1)" --arg version "$ver" \
			--arg sort_key "$(field sort-key "$f" | head -n1)" --arg subvol "$sv" \
			--arg tries "$tries" --arg linux "$lx" \
			--argjson problems "$(jq -n '$ARGS.positional' --args "${problems[@]}")" \
			--argjson notes "$(jq -n '$ARGS.positional' --args "${notes[@]}")" \
			'$ARGS.named')")
	done
	local missing=()
	while read -r p; do
		[ -n "$p" ] && [ -z "${seen[$p]:-}" ] && missing+=("$p")
	done < <(profiles)
	printf '%s\n' "${json[@]}" | jq -s \
		--arg u "$uuid" \
		--argjson missing "$(jq -n '$ARGS.positional' --args "${missing[@]}")" \
		'{fs_uuid: $u, entries: ., missing: $missing, present: true}'
}

show() {
	entry_name_ok "$1"
	ro_top
	[ -f "$ENTRIES/$1" ] || die "No such entry: $1"
	jq -n --arg name "$1" --rawfile text "$ENTRIES/$1" '$ARGS.named'
}

# What an entry may hold: comments, blank lines and "key value" lines.
text_ok() {
	local line
	while IFS= read -r line; do
		[[ $line =~ ^([[:space:]]*|#.*|[a-z][a-z-]*([[:space:]]+[^[:space:]].*)?)$ ]] \
			|| die "Not an entry line: $line"
	done <<<"$1"
	grep -q '^linux[[:space:]]' <<<"$1" || die "An entry needs a linux line."
}

save() {
	entry_name_ok "$1"
	text_ok "$2"
	rw_top
	local f=$ENTRIES/$1 tmp
	[ -f "$f" ] || die "No such entry: $1"
	tmp=$(mktemp "$ENTRIES/.edit.XXXXXX")
	printf '%s\n' "${2%$'\n'}" >"$tmp"
	chmod 0644 "$tmp"
	# The file time breaks ties in the boot order, so an edit keeps it.
	touch -r "$f" "$tmp"
	mv -f "$tmp" "$f"
	sync -f "$ENTRIES"
	echo "Saved $1"
}

delete() {
	entry_name_ok "$1"
	rw_top
	[ -f "$ENTRIES/$1" ] || die "No such entry: $1"
	rm -f -- "${ENTRIES:?}/$1"
	sync -f "$ENTRIES"
	echo "Removed $1"
}

rebuild_one() {
	[ -d "$TOP/$1" ] || { echo "Warning: $1 does not exist" >&2; return 0; }
	with_bls "boot entry not written for $1" flipper_write_entry "$1" "$TOP/$1"
}

rebuild() {
	rw_top
	local p
	for p in "$@"; do rebuild_one "$p"; done
	sync -f "$ENTRIES"
}

rebuild_all() {
	local list
	mapfile -t list < <(profiles)
	[ ${#list[@]} -gt 0 ] || die "No profiles found."
	rebuild "${list[@]}"
}

clean() {
	rw_top
	local f sv n=0
	for f in "$ENTRIES"/*.conf; do
		[ -f "$f" ] || continue
		sv=$(awk '$1=="options"{for(i=2;i<=NF;i++) if($i ~ /^rootflags=subvol=/) s=$i}
			END{sub(/^rootflags=subvol=/,"",s); print s}' "$f")
		if [ -z "$sv" ] || [ ! -d "$TOP/$sv" ]; then
			rm -f -- "$f"; echo "Removed ${f##*/}: its profile is gone"; n=$((n + 1))
		fi
	done
	for sv in $(profiles); do
		with_bls "dead entries not checked for $sv" remove_dead_entries "$sv" "$TOP/$sv"
	done
	sync -f "$ENTRIES"
	[ "$n" = 0 ] && echo "No entries without a profile."
	return 0
}

[ "${BASH_SOURCE[0]}" = "$0" ] || return 0
case ${1:-} in
check) check ;;
show) show "${2:?}" ;;
save) save "${2:?}" "${3:?}" ;;
delete) delete "${2:?}" ;;
rebuild) rebuild "${2:?}" ;;
rebuild-all) rebuild_all ;;
clean) clean ;;
*) die "Usage: ${0##*/} check|show NAME|save NAME TEXT|delete NAME|rebuild PROFILE|rebuild-all|clean" ;;
esac
