#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Flipper FZCO
#
# The FlipperOS installer, found and booted the way flipctl's system update does
# it (flipctl-slint crates/flipper-ui/src/update.rs and boot.rs):
#   installer.sh check <channel>              JSON: the channel's newest installer
#   installer.sh run <channel> [--dry-run]    download it and kexec into it
#   installer.sh image <file> [--dry-run]     kexec into an installer given as a file
# A channel is the branch the installer codebase was built from. The FIT is booted
# with boot-profile --image, which picks this board's configuration and grafts the
# running memory node into its device tree.
set -euo pipefail

SERVER=https://dl-linux-images.flipp.dev
BUILDER=falcon-installer
IMAGE=flipper-one/installer-falcon.itb
LOOK_BACK=25
# One console, the debug UART, so the text UI stays off the panel; see flipctl's
# INSTALLER_CMDLINE.
CMDLINE="fbcon=map:1 console=ttyS0,1500000n8 quiet driver_async_probe=rk_gmac-dwmac,leds-gpio"

die() { echo "$*" >&2; exit 1; }

get() { curl -fsSL --max-time 30 "$1"; }

branch() {
	case $1 in
	nightly) echo dev ;;
	release) echo release ;;
	*) die "Unknown channel: $1" ;;
	esac
}

# The newest build on the channel's branch that published the image, as JSON.
latest() {
	local want name build listing
	want=$(branch "$1")
	listing=$(get "$SERVER/$BUILDER/manifest.json") || die "The build server did not answer."
	while read -r name; do
		build=$(get "$SERVER/$BUILDER/${name}manifest.json") || continue
		jq -ce --arg want "$want" --arg image "$IMAGE" --arg base "$SERVER/$BUILDER/$name" '
			(.sourcestamps[] | select(.codebase == "installer" and .branch == $want)) as $s
			| (.files[] | select(.path == $image)) as $f
			| {version: "\(.build.number) \(.build.timestamp[:10])", revision: $s.revision,
			   branch: $s.branch, url: "\($base)\($image)", bytes: $f.size, sha256: $f.sha256}
		' <<<"$build" && return 0
	done < <(jq -r '.directories | sort_by(.mtime) | reverse | .[:'"$LOOK_BACK"'][] | .name' <<<"$listing")
	die "No $1 build of the installer."
}

check() { latest "$1"; }

# kexec into the FIT at $1; $2 is an optional --dry-run.
boot() {
	local dry=()
	[ "${2:-}" = --dry-run ] && dry=(--dry-run)
	echo "Starting the installer. This page disconnects."
	sync
	boot-profile "${dry[@]}" --cmdline "$CMDLINE" --image "$1"
}

run() {
	local offer url sha file
	offer=$(latest "$1")
	url=$(jq -r .url <<<"$offer")
	sha=$(jq -r .sha256 <<<"$offer")
	file=/run/recovery-web-installer-$1.itb
	echo "Installer $(jq -r .version <<<"$offer") ($(jq -r '.revision[:7]' <<<"$offer"))"
	if [ -f "$file" ] && [ "$(sha256sum "$file" | awk '{ print $1 }')" = "$sha" ]; then
		echo "Already downloaded"
	else
		echo "Downloading $(($(jq -r .bytes <<<"$offer") / 1048576)) MB"
		curl -fsSL --max-time 600 -o "$file" "$url" || { rm -f -- "$file"; die "The download failed."; }
		[ "$(sha256sum "$file" | awk '{ print $1 }')" = "$sha" ] ||
			{ rm -f -- "$file"; die "The download does not match its sha256."; }
	fi
	boot "$file" "${2:-}"
}


[ "${BASH_SOURCE[0]}" = "$0" ] || return 0
case ${1:-} in
check) check "${2:?}" ;;
run) run "${2:?}" "${3:-}" ;;
image) boot "${2:?}" "${3:-}" ;;
*) die "Usage: ${0##*/} check <channel>|run <channel> [--dry-run]|image <file> [--dry-run]" ;;
esac
