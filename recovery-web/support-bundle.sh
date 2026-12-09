#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Flipper FZCO
#
# The support bundle: what support, or an agent, needs to look into a problem.
#   support-bundle.sh [-o DIR] [WHAT-WENT-WRONG [WHEN [WHAT-BEFORE]]]
# writes a .tar.zst to stdout; with -o it leaves the files in DIR instead.
#
#   summary.txt                     the short version
#   state/system.txt                versions, boot parameters, uptime, memory, power
#   state/services.txt              units now, and the ones that failed in each boot
#   state/storage.txt               disks, mounts, space and errors
#   state/network.txt               interfaces, addresses, routes, DNS, connections
#   state/profiles.txt              profiles, boot order, versions, snapshots
#   logs/<boot-id>/journal.jsonl    the system's last 6 boots, and this one
#   logs/<boot-id>/journal.log      the same as journalctl shows it
#   logs/<boot-id>/journal-warnings.log   warnings and worse
#   logs/<this boot-id>/dmesg.txt
#   crashes/                        pstore records and crash reports
#   var-log/                        the system's /var/log, written in those boots
#   home/<user>/                    the users' app and session logs, the same
#   MANIFEST.txt                    every file, where it came from, what was left out
#
# Every file passes through mask.awk: network names, addresses and secrets do
# not leave the device. RW_FS names the FlipperOS btrfs, RW_DEVICE the -d the
# profile tools take; both as the recovery web server sets them.
set -u -o pipefail

HERE=${0%/*}
BOOTS=6
# The most one log file may bring: past it, its end, nearest the fault.
CAP=$((32 * 1024 * 1024))
# journald message IDs: a unit failed, a process dumped core.
UNIT_FAILED=d9b373ed55a64feb8242e02dbe79a49c
COREDUMP=fc2e22bc6ee647b6b90729ab34a250b1

keep=
if [ "${1:-}" = -o ]; then
	keep=${2:?usage: support-bundle.sh [-o DIR] [WHAT-WENT-WRONG [WHEN [WHAT-BEFORE]]]}
	shift 2
fi
WHAT=${1:-} WHEN=${2:-} BEFORE=${3:-}

DEV=()
[ -n "${RW_DEVICE:-}" ] && DEV=(-d "$RW_DEVICE")

CLEANUP=()
cleanup() { local i; for ((i = ${#CLEANUP[@]} - 1; i >= 0; i--)); do eval "${CLEANUP[i]}"; done; }
trap cleanup EXIT

WORK=$(mktemp -d /run/recovery-web-bundle.XXXXXX) || exit 1
CLEANUP+=("rm -rf --one-file-system -- '$WORK'")
if [ -n "$keep" ]; then
	B=$keep
	mkdir -p "$B" || exit 1
else
	B=$WORK/bundle
	mkdir "$B" || exit 1
fi
mkdir -p "$B/state" "$B/logs" "$B/crashes"

# The FlipperOS filesystem's top level, for the system's journal, profiles and
# crash records.
FS=${RW_FS:-}
TOP=
if [ -n "$FS" ] && mkdir "$WORK/os" && mount -o ro,subvolid=5 "$FS" "$WORK/os"; then
	TOP=$WORK/os
	CLEANUP+=("umount -- '$TOP'")
fi
JOURNAL=$TOP/@var-log/journal

# Each profile's machine ID. A boot through the boot menu names no profile on its
# kernel command line, but every entry it logged carries the machine ID.
declare -A PROFILE_OF=()
if [ -n "$TOP" ]; then
	for f in "$TOP"/@*/etc/machine-id; do
		[ -s "$f" ] || continue
		p=${f#"$TOP"/}
		PROFILE_OF[$(cat "$f")]=${p%%/*}
	done
fi

# title CMD...: a titled section of what CMD says.
run() {
	printf '== %s\n' "$1"
	shift
	timeout 120 "$@" 2>&1
	printf '\n'
}

# What came from where, for MANIFEST.txt: status, size, name, source, why.
MANIFEST=()
note() { MANIFEST+=("$(printf '%-4s %10s  %s  <- %s' "$1" "$2" "$3" "$4")${5:+  ($5)}"); }

# A file the bundle wrote itself, noted with the command behind it.
noted() {
	local size
	size=$(stat -c %s -- "$B/$1" 2>/dev/null) || size=0
	if [ "$size" -gt 0 ]; then note ok "$size" "$1" "$2"; else note none 0 "$1" "$2" "empty"; fi
}

# take FILE NAME: a log from the system's disk into the bundle as NAME. Binary
# and compressed files stay behind, since the masking cannot read them.
take() {
	local src=$1 name=$2 from=${1#"$TOP"/} size
	size=$(stat -c %s -- "$src" 2>/dev/null) || { note FAIL 0 "$name" "$from" "cannot read"; return; }
	case $src in
	*.gz | *.xz | *.zst | *.bz2 | *.lz4)
		note skip "$size" "$name" "$from" "compressed, masking cannot read it"
		return ;;
	esac
	if [ "$(head -c 8192 -- "$src" | tr -dc '\000' | wc -c)" -gt 0 ]; then
		note skip "$size" "$name" "$from" "binary, masking cannot read it"
		return
	fi
	mkdir -p -- "$B/${name%/*}"
	if [ "$size" -gt "$CAP" ]; then
		tail -c "$CAP" -- "$src" >"$B/$name.tail" &&
			note ok "$CAP" "$name.tail" "$from" "$size bytes, the last $CAP kept"
	else
		cp -- "$src" "$B/$name" && note ok "$size" "$name" "$from"
	fi
}

# A date from microseconds since the epoch.
usec_date() { date -d "@$(($1 / 1000000))" '+%Y-%m-%d %H:%M:%S %Z'; }

duration() {
	local s=$1
	if [ "$s" -ge 86400 ]; then echo "$((s / 86400)) d $((s % 86400 / 3600)) h"
	elif [ "$s" -ge 3600 ]; then echo "$((s / 3600)) h $((s % 3600 / 60)) min"
	else echo "$((s / 60)) min"
	fi
}

sysj() { journalctl -D "$JOURNAL" -q --no-pager "$@" 2>/dev/null; }

# Profile, kernel and root= of a system boot: the profile from the machine ID its
# entries carry, the rest from its first kernel messages. A profile found that
# way lives on FS.
boot_facts() {
	local facts mid prof root
	facts=$(boot_cmdline "$1")
	mid=$(sysj -b "$1" -n 1 -o json | jq -r '._MACHINE_ID // empty')
	prof=
	[ -n "$mid" ] && prof=${PROFILE_OF[$mid]:-}
	if [ -z "$prof" ]; then
		echo "$facts"
		return
	fi
	root=${facts##*$'\t'}
	[ "$root" = "?" ] && root=$FS
	facts=${facts#*$'\t'}
	printf '%s\t%s\t%s\n' "$prof" "${facts%$'\t'*}" "$root"
}

boot_cmdline() {
	sysj -b "$1" -k -o cat | head -n 200 | awk '
		/^Linux version / && k == "" { k = $3 }
		/Kernel command line:/ && !c {
			c = 1
			for (i = 1; i <= NF; i++) {
				if ($i ~ /^root=/) r = substr($i, 6)
				if ($i ~ /^rootflags=/ && (p = index($i, "subvol="))) {
					s = substr($i, p + 7); sub(/,.*/, "", s); sub(/^\//, "", s)
				}
			}
		}
		END { printf "%s\t%s\t%s\n", s == "" ? "?" : s, k == "" ? "?" : k, r == "" ? "?" : r }'
}

# The devices a root= names, and what kind of storage each is.
media() {
	local d out=() devs=()
	case $1 in
	UUID=*) mapfile -t devs < <(blkid -t "UUID=${1#UUID=}" -o device 2>/dev/null) ;;
	/dev/*) devs=("$1") ;;
	esac
	for d in "${devs[@]}"; do
		case ${d##*/} in
		mmcblk*) out+=("$d (SD card)") ;;
		sd*) out+=("$d (UFS)") ;;
		*) out+=("$d") ;;
		esac
	done
	[ ${#out[@]} -gt 0 ] || out=("$1")
	local IFS=, s
	s="${out[*]}"
	echo "${s//,/, }"
}

# A profile's system and build, from its os-release.
profile_os() {
	local f=$TOP/$1/etc/os-release
	[ -f "$f" ] || f=$TOP/$1/usr/lib/os-release
	[ -f "$f" ] || { echo "?"; return; }
	(
		# shellcheck disable=SC1090
		. "$f"
		echo "${PRETTY_NAME:-?}, build ${BUILD_ID:-?}${BUILD_GIT:+ (${BUILD_GIT%% *})}"
	)
}

# --- what this boot is ---

now=$(date '+%Y-%m-%d %H:%M:%S %Z (UTC%z)')
model=$(tr -d '\0' </proc/device-tree/model 2>/dev/null)
serial=$(rk3576_cpu_serial.sh 2>/dev/null | awk -F: '$1 == "serial" { gsub(/^[ \t]+|[ \t]+$/, "", $2); print $2 }')
this_id=$(tr -d - </proc/sys/kernel/random/boot_id)
this_os=$(. /etc/os-release && echo "${PRETTY_NAME:-?} ${BUILD_GIT:-${VERSION:-}}")
uptime_s=$(cut -d. -f1 /proc/uptime)
if [ "$(findmnt -no FSTYPE /)" = btrfs ]; then
	this_kind="profile $(findmnt -no SOURCE / | sed -n 's/.*\[\/*\(.*\)\]/\1/p')"
else
	this_kind=recovery
fi
meta=$(timeout 30 flipmeta "${DEV[@]}" get 2>/dev/null)
mcu=$(
	# shellcheck source=firmware.sh
	. "$HERE/firmware.sh" && set +e && mcu_build
)
# The usual reason the MCU does not answer.
: "${mcu:=no answer; the MCU answers on USB instead while a computer holds its console open}"

# The system's boots, newest first: id, first and last entry.
sys_boots=()
if [ -d "$JOURNAL" ]; then
	mapfile -t sys_boots < <(sysj --list-boots -o json |
		jq -r --argjson n "$BOOTS" 'sort_by(.index) | reverse | .[:$n][] | "\(.boot_id) \(.first_entry) \(.last_entry)"')
fi

# The system's last boot before this one.
last_sys=
for b in "${sys_boots[@]}"; do
	[ "${b%% *}" = "$this_id" ] || { last_sys=$b; break; }
done

# --- logs ---

boot_lines=()
for b in "${sys_boots[@]}"; do
	read -r id first last <<<"$b"
	[ "$id" = "$this_id" ] && continue
	mkdir -p "$B/logs/$id"
	sysj -b "$id" -o json >"$B/logs/$id/journal.jsonl"
	sysj -b "$id" -o short-precise >"$B/logs/$id/journal.log"
	sysj -b "$id" -o short-precise -p warning >"$B/logs/$id/journal-warnings.log"
	noted "logs/$id/journal.jsonl" "journalctl -b $id -o json"
	noted "logs/$id/journal.log" "journalctl -b $id -o short-precise"
	noted "logs/$id/journal-warnings.log" "journalctl -b $id -o short-precise -p warning"
	IFS=$'\t' read -r prof kern root < <(boot_facts "$id")
	boot_lines+=("$id  system  @${prof#@}  $(usec_date "$first") to $(usec_date "$last") ($(duration $(((last - first) / 1000000))))  kernel $kern  root $(media "$root")")
done
mkdir -p "$B/logs/$this_id"
journalctl -b 0 -o json --no-pager >"$B/logs/$this_id/journal.jsonl" 2>/dev/null
journalctl -b 0 -o short-precise --no-pager >"$B/logs/$this_id/journal.log" 2>/dev/null
journalctl -b 0 -o short-precise -p warning --no-pager >"$B/logs/$this_id/journal-warnings.log" 2>/dev/null
dmesg >"$B/logs/$this_id/dmesg.txt" 2>&1
noted "logs/$this_id/journal.jsonl" "journalctl -b 0 -o json ($this_kind)"
noted "logs/$this_id/journal.log" "journalctl -b 0 -o short-precise ($this_kind)"
noted "logs/$this_id/journal-warnings.log" "journalctl -b 0 -o short-precise -p warning ($this_kind)"
noted "logs/$this_id/dmesg.txt" "dmesg ($this_kind)"

# The files the system logged to outside the journal, from the start of the oldest
# boot above: /var/log, and the app and session logs in each user's home.
since=
for b in "${sys_boots[@]}"; do
	read -r id first _ <<<"$b"
	[ "$id" = "$this_id" ] || since=$((first / 1000000))
done
if [ -z "$TOP" ] || [ -z "$since" ]; then
	note none 0 "var-log/, home/" "the system's disk" "no system boots found"
else
	n=${#MANIFEST[@]}
	if [ -d "$TOP/@var-log" ]; then
		while IFS= read -r -d '' f; do
			take "$f" "var-log/${f#"$TOP/@var-log/"}"
		done < <(find "$TOP/@var-log" -xdev -path "$TOP/@var-log/journal" -prune -o -type f -newermt "@$since" -print0 | sort -z)
	fi
	[ ${#MANIFEST[@]} -gt "$n" ] || note none 0 "var-log/" "@var-log" "nothing written in these boots"
	for h in "$TOP"/@home/*/; do
		h=${h%/}
		[ -d "$h" ] || continue
		n=${#MANIFEST[@]}
		while IFS= read -r -d '' f; do
			take "$f" "home/${f#"$TOP/@home/"}"
		done < <(
			for d in .local/share/flipctl .cache/flipctl .local/state; do
				[ -d "$h/$d" ] && find "$h/$d" -xdev -type f -iname '*log*' -newermt "@$since" -print0
			done
			for f in .xsession-errors .local/share/sddm/wayland-session.log .local/share/sddm/xorg-session.log; do
				[ -f "$h/$f" ] && find "$h/$f" -newermt "@$since" -print0
			done | sort -z
		)
		[ ${#MANIFEST[@]} -gt "$n" ] || note none 0 "home/${h##*/}/" "@home/${h##*/}" "no logs written in these boots"
	done
fi

# --- crashes ---

mountpoint -q /sys/fs/pstore || mount -t pstore pstore /sys/fs/pstore 2>/dev/null
if [ -n "$(ls -A /sys/fs/pstore 2>/dev/null)" ]; then
	cp -r /sys/fs/pstore "$B/crashes/pstore"
fi
if [ -n "$TOP" ]; then
	for d in "$TOP"/@*/var/lib/systemd/pstore; do
		[ -n "$(ls -A "$d" 2>/dev/null)" ] || continue
		p=${d#"$TOP"/}
		mkdir -p "$B/crashes/saved-pstore"
		cp -r "$d" "$B/crashes/saved-pstore/${p%%/*}"
	done
fi
{
	echo "Crash reports in the system's journal (systemd-coredump), newest boot first."
	echo
	for b in "${sys_boots[@]}"; do
		read -r id _ <<<"$b"
		out=$(sysj -b "$id" "MESSAGE_ID=$COREDUMP" -o verbose)
		[ -n "$out" ] && printf '== boot %s\n%s\n\n' "$id" "$out"
	done
	if [ -n "$TOP" ]; then
		echo "== core files kept in the profiles"
		find "$TOP"/@*/var/lib/systemd/coredump -maxdepth 1 -type f -printf '%TY-%Tm-%Td %TH:%TM  %10s  %P  %h\n' 2>/dev/null |
			sed "s|  $TOP/|  |; s|/var/lib/systemd/coredump\$||"
	fi
} >"$B/crashes/coredumps.txt"

# --- state ---

{
	run "Collected" date '+%Y-%m-%d %H:%M:%S %Z (UTC%z)'
	run "Time and zone" timedatectl status
	printf '== Device\n%s\nserial %s\ncompatible %s\n\n' "$model" "${serial:-?}" \
		"$(tr '\0' ' ' </proc/device-tree/compatible 2>/dev/null)"
	run "This system (/etc/os-release)" cat /etc/os-release
	run "Kernel" uname -a
	run "Boot parameters" cat /proc/cmdline
	run "Uptime and load" uptime
	run "Memory" free -h
	run "Metadata partition (flipmeta)" sh -c 'flipmeta "$@" get | jq .' flipmeta "${DEV[@]}"
	printf '== MCU firmware running\n%s\n\n' "$mcu"
	echo "== Power supplies"
	for p in /sys/class/power_supply/*; do
		[ -r "$p/uevent" ] && { echo "-- ${p##*/}"; cat "$p/uevent"; }
	done
	echo
	echo "== Temperatures"
	for z in /sys/class/thermal/thermal_zone*; do
		[ -r "$z/temp" ] && echo "$(cat "$z/type"): $(($(cat "$z/temp") / 1000)) C"
	done
} >"$B/state/system.txt"

{
	run "This boot ($this_kind): failed units" systemctl --failed --no-pager
	run "This boot ($this_kind): all units" systemctl list-units --all --no-pager
	for b in "${sys_boots[@]}"; do
		read -r id _ <<<"$b"
		[ "$id" = "$this_id" ] && continue
		printf '== System boot %s: units that failed\n' "$id"
		sysj -b "$id" "MESSAGE_ID=$UNIT_FAILED" -o short-iso | grep . || echo none
		printf '\n'
	done
} >"$B/state/services.txt"

{
	run "Disks and partitions" lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,UUID,MODEL,MOUNTPOINTS
	run "Mounts" findmnt
	run "Free space" df -h
	run "btrfs filesystems" btrfs filesystem show
	if [ -n "$TOP" ]; then
		run "Space on $FS" btrfs filesystem usage "$TOP"
		run "Error counters on $FS" btrfs device stats "$TOP"
	fi
	echo "== UFS wear (health descriptor; 0x01 is 0-10% used)"
	for f in /sys/bus/platform/devices/*ufs*/health_descriptor/*; do
		[ -r "$f" ] && echo "${f##*/}: $(cat "$f")"
	done
	echo
	echo "== Storage errors in this boot's kernel log"
	dmesg | grep -iE 'I/O error|critical medium|blk_update_request|BTRFS (error|critical|warning)|EXT4-fs error|ufshcd.*(err|fail|timeout)|mmc[0-9].*(error|timeout)' || echo none
	echo
	for b in "${sys_boots[@]}"; do
		read -r id _ <<<"$b"
		[ "$id" = "$this_id" ] && continue
		printf '== Storage errors in system boot %s\n' "$id"
		sysj -b "$id" -k -o short-iso |
			grep -iE 'I/O error|critical medium|blk_update_request|BTRFS (error|critical|warning)|EXT4-fs error|ufshcd.*(err|fail|timeout)|mmc[0-9].*(error|timeout)' || echo none
		echo
	done
} >"$B/state/storage.txt"

{
	run "Interfaces" ip -br link
	run "Addresses" ip addr
	run "IPv4 routes" ip route
	run "IPv6 routes" ip -6 route
	run "DNS" resolvectl status
	run "NetworkManager" nmcli general
	run "Devices" nmcli device
	run "Connections" nmcli -f NAME,TYPE,DEVICE,STATE,AUTOCONNECT connection show
	run "Wi-Fi networks in range" nmcli -f IN-USE,SSID,BSSID,CHAN,SIGNAL,SECURITY device wifi list --rescan no
	if [ -n "$TOP" ]; then
		echo "== Connections saved in the profiles"
		for f in "$TOP"/@*/etc/NetworkManager/system-connections/*; do
			[ -f "$f" ] || continue
			p=${f#"$TOP"/}
			awk -F= -v p="${p%%/*}" '
				/^\[/ { sec = $0 }
				sec == "[connection]" && $1 ~ /^(id|type|autoconnect|interface-name)$/ { v = v " " $1 "=" substr($0, length($1) + 2) }
				END { print p ":" v }' "$f"
		done
	fi
} >"$B/state/network.txt"

{
	run "Profiles" list-profiles "${DEV[@]}"
	run "Snapshots" list-snapshots "${DEV[@]}"
	run "Boot order" set-boot-order "${DEV[@]}" --list
	if [ -n "$TOP" ]; then
		echo "== What each profile runs"
		for d in "$TOP"/@*/; do
			d=${d%/}
			d=${d##*/}
			[ -e "$TOP/$d/etc/os-release" ] || [ -e "$TOP/$d/usr/lib/os-release" ] || continue
			printf '%-20s %s\n' "$d" "$(profile_os "$d")"
		done
	fi
} >"$B/state/profiles.txt"

# --- summary ---

failed_text() { if [ -n "$1" ]; then echo "failed: $1"; else echo "none failed"; fi; }

versions() {
	jq -r '
		def part(p; name):
			if .updates[p] then "\(name) \(.updates[p].version) (\(.updates[p].channel))"
			elif .install.components[p] then "\(name) #\(.install.components[p].build.number) \(.install.components[p].build.timestamp[0:10])"
			else "\(name) unknown" end;
		[part("u-boot"; "U-Boot"), part("boot-menu"; "Boot Menu"), part("recovery"; "Recovery"), part("mcu-firmware"; "MCU")] | join(", ")' \
		<<<"$meta" 2>/dev/null || echo unknown
}

{
	echo "Flipper OS support bundle"
	echo
	echo "Collected:  $now"
	echo "Device:     ${model:-?}, serial ${serial:-?}"
	echo "Running:    $this_kind, $this_os, kernel $(uname -r)"
	echo "            boot $this_id, up $(duration "$uptime_s")"
	if [ -n "$last_sys" ]; then
		read -r id first last <<<"$last_sys"
		IFS=$'\t' read -r prof kern root < <(boot_facts "$id")
		echo "System:     last booted @${prof#@}: $(profile_os "@${prof#@}")"
		echo "            kernel $kern, root $(media "$root")"
		echo "            boot $id, $(usec_date "$first") to $(usec_date "$last") ($(duration $(((last - first) / 1000000))))"
	else
		echo "System:     no journal found${FS:+ on $FS}"
	fi
	echo "Installed:  $(versions)"
	echo "MCU runs:   $mcu"
	echo
	echo "Reported by the user:"
	echo "  What went wrong:      ${WHAT:-(not given)}" | sed '2,$s/^/                        /'
	echo "  When it happened:     ${WHEN:-(not given)}"
	echo "  What they did before: ${BEFORE:-(not given)}" | sed '2,$s/^/                        /'
	echo
	echo "State:"
	failed=$(systemctl --failed --plain --no-legend --no-pager 2>/dev/null | awk '{ print $1 }' | paste -sd' ')
	echo "  Services: this boot: $(failed_text "$failed")"
	if [ -n "$last_sys" ]; then
		read -r id _ <<<"$last_sys"
		failed=$(sysj -b "$id" "MESSAGE_ID=$UNIT_FAILED" -o cat --output-fields=UNIT | sort -u | paste -sd' ')
		echo "            system's last boot: $(failed_text "$failed")"
	fi
	if [ -n "$TOP" ]; then
		errs=$(btrfs device stats "$TOP" 2>/dev/null | awk '{ s += $2 } END { print s + 0 }')
		echo "  Storage:  $FS $(df -h --output=size,used,pcent "$TOP" | awk 'NR == 2 { print $1 " total, " $2 " used (" $3 ")" }'), $errs btrfs device errors"
	fi
	wear=$(for f in /sys/bus/platform/devices/*ufs*/health_descriptor/{life_time_estimation_a,life_time_estimation_b,eol_info}; do
		[ -r "$f" ] && printf '%s %s, ' "${f##*/}" "$(cat "$f")"
	done)
	[ -n "$wear" ] && echo "            UFS ${wear%, }"
	ioerr=$(dmesg | grep -ciE 'I/O error|critical medium|BTRFS (error|critical)')
	echo "            $ioerr storage errors in this boot's kernel log"
	echo "  Network:  $(ip -br -4 addr 2>/dev/null | awk '$1 != "lo" { printf "%s%s %s %s", n++ ? ", " : "", $1, $2, $3 }')"
	echo "            default route $(ip route show default 2>/dev/null | awk '{ print $3 " on " $5; exit }')"
	echo "            DNS $(resolvectl dns 2>/dev/null | awk -F': ' 'NF > 1 && $2 != "" { printf "%s%s", n++ ? ", " : "", $2 }')"
	for p in /sys/class/power_supply/*; do
		case $(cat "$p/type" 2>/dev/null) in
		Battery) echo "  Power:    battery $(cat "$p/capacity" 2>/dev/null)%, $(cat "$p/status" 2>/dev/null)" ;;
		esac
	done
	echo
	echo "Boots in logs/, newest first:"
	echo "  $this_id  $this_kind (this boot; dmesg.txt too)"
	for l in "${boot_lines[@]}"; do echo "  $l"; done
} >"$B/summary.txt"

# --- manifest ---

for f in summary.txt state/system.txt state/services.txt state/storage.txt state/network.txt state/profiles.txt; do
	noted "$f" "the commands under each == heading"
done
[ -d "$B/crashes/pstore" ] && note ok "$(du -sb "$B/crashes/pstore" | cut -f1)" "crashes/pstore/" "/sys/fs/pstore ($this_kind)"
[ -d "$B/crashes/saved-pstore" ] && note ok "$(du -sb "$B/crashes/saved-pstore" | cut -f1)" "crashes/saved-pstore/" "@*/var/lib/systemd/pstore"
noted crashes/coredumps.txt "journalctl MESSAGE_ID=$COREDUMP, and the core files in @*/var/lib/systemd/coredump"
{
	echo "Flipper OS support bundle: what each file is and where it came from."
	echo "Sizes are before masking. skip: left on the device, with why; none: nothing to take."
	if [ -n "$since" ]; then
		echo "Logs outside the journal: files written since $(date -d "@$since" '+%Y-%m-%d %H:%M:%S %Z')."
	fi
	echo
	printf '%s\n' "${MANIFEST[@]}"
} >"$B/MANIFEST.txt"

# --- masking ---

# Wi-Fi names and secrets known in advance: saved connections in this system and
# in every profile and snapshot, and the networks in range.
LITS=$WORK/lits
{
	conf=(/etc/NetworkManager/system-connections/* /run/NetworkManager/system-connections/*)
	[ -n "$TOP" ] && conf+=("$TOP"/@*/etc/NetworkManager/system-connections/* "$TOP"/@*/@*/etc/NetworkManager/system-connections/*
		"$TOP"/@*/etc/wpa_supplicant/*.conf "$TOP"/@*/etc/hostapd/*.conf)
	# shellcheck disable=SC2016
	for f in "${conf[@]}"; do [ -f "$f" ] && printf '%s\0' "$f"; done |
		xargs -0 -r awk -F= '
			function flush() { if ((type == "wifi" || type == "802-11-wireless") && id != "") print "ssid\t" id; id = type = "" }
			FNR == 1 { flush() }
			/^\[/ { sec = $0; next }
			{ k = $1; sub(/^[ \t]+/, "", k); v = substr($0, index($0, "=") + 1); sub(/^"/, "", v); sub(/"$/, "", v) }
			sec == "[connection]" && k == "id" { id = v }
			sec == "[connection]" && k == "type" { type = v }
			k == "ssid" { print "ssid\t" v }
			k ~ /^(psk|password|wep-key[0-3]|private-key-password|pin|leap-password|wpa_passphrase|sae_password)$/ && v != "" { print "secret\t" v }
			END { flush() }'
	nmcli -t -f SSID device wifi list --rescan no 2>/dev/null | sed 's/\\:/:/g; s/^/ssid\t/'
} | sort -u | while IFS=$'\t' read -r kind val; do
	[ -n "$val" ] || continue
	printf '%s\t%s\t%s\n' "$kind" "$val" "$val"
	esc=$(jq -Rr @json <<<"$val")
	esc=${esc:1:${#esc}-2}
	[ "$esc" = "$val" ] || printf '%s\t%s\t%s\n' "$kind" "$val" "$esc"
done | awk -F'\t' '
	# Too short to find without hitting other words; a short number is likely a PIN
	# that the key=value rule catches anyway.
	$1 == "ssid" && length($3) >= 3
	$1 == "secret" && length($3) >= 4 && !($3 ~ /^[0-9]+$/ && length($3) < 8)' >"$LITS"

mapfile -d '' files < <(find "$B" -type f -print0)
if [ ${#files[@]} -gt 0 ]; then
	awk -v lits="$LITS" -f "$HERE/mask.awk" "${files[@]}" || { echo "Masking failed." >&2; exit 1; }
	for f in "${files[@]}"; do
		if [ -f "$f.masked" ]; then mv -f -- "$f.masked" "$f"; else : >"$f"; fi
	done
fi

[ -n "$keep" ] || tar -C "$B" --sort=name -cf - . | zstd -q -T0 -c
