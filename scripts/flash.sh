#!/bin/sh
# Update the existing U-Boot installation from an extracted release ZIP.
set -eu

emmc=/dev/mmcblk0
disk=/sys/block/mmcblk0
dt=/proc/device-tree

fail() {
	printf 'flash.sh: %s\n' "$*" >&2; exit 1
}

cd "$(dirname "$0")"
if [ ! -s uboot.release ] || ! IFS= read -r bundle_uboot_version <uboot.release; then
	fail 'use flash.sh from the release ZIP'
fi
bundle_version=${bundle_uboot_version#*-builder-}
[ "$(id -u)" -eq 0 ] || fail 'run sudo ./flash.sh'

model=$(dmesg 2>/dev/null | sed -n 's/.*Machine model: //p')
if [ -z "$model" ] && [ -r "$dt/model" ]; then
	model=$(tr -d '\000' <"$dt/model")
fi
case "$model" in
'Qnap TS-233' | 'Qnap TS-233 '* | 'Qnap TS-233-2G' | 'Qnap TS-233-2G '*) board=ts233 ;;
'Qnap TS-433' | 'Qnap TS-433 '* | 'Qnap TS-433-4G' | 'Qnap TS-433-4G '*) board=ts433 ;;
*) fail "unsupported NAS model: ${model:-unknown}" ;;
esac
image="u-boot-rockchip-$board.bin"
current=$(tr -d '\000' 2>/dev/null <"$dt/chosen/u-boot,version") || current=
printf 'Device: %s\nRunning U-Boot: %s\nNew U-Boot:     %s\n' "$model" "${current:-unknown}" "$bundle_uboot_version"
case "$current" in
*-builder-?*) installed=${current#*-builder-} ;;
*) fail "running U-Boot is not recognized as a build from this project" ;;
esac
if [ "$installed" = "$bundle_version" ] && [ "$bundle_version" = "${bundle_version%-dirty}" ]; then
	printf 'Already running this builder version.\n'
	exit 0
fi
case "$installed:$bundle_version" in
*[!0-9.:]*) printf 'Check update direction manually for development builds.\n' ;;
*)
	newest=$(printf '%s\n' "$installed" "$bundle_version" | LC_ALL=C sort -V | tail -n 1)
	[ "$newest" = "$bundle_version" ] || fail 'bundle is older than the running release'
	;;
esac

[ -f "$image" ] && bytes=$(stat -Lc %s "$image") && [ "$bytes" -gt 0 ] || fail "missing or empty image: $image"
[ -b "$emmc" ] && [ "$(cat "$disk/device/type")" = MMC ] || fail "$emmc is not eMMC"
case $(readlink -f "$disk/device") in
*/fe310000.mmc/mmc_host/*) ;;
*) fail "$emmc is not on the onboard eMMC controller" ;;
esac
[ "$(cat "$disk/ro")" = 0 ] && [ "$(cat "$disk/queue/logical_block_size")" = 512 ] || fail "$emmc must be writable with 512-byte sectors"
end=$((64 + (bytes + 511) / 512))
[ "$end" -le "$(cat "$disk/size")" ] || fail 'image exceeds eMMC capacity'
for start in "$disk"/mmcblk0p*/start; do
	[ -e "$start" ] || continue
	[ "$end" -le "$(cat "$start")" ] || fail 'image would overlap an eMMC partition'
done

printf '\nWrite %s bytes with:\n  dd if=%s of=%s bs=512 seek=64 conv=notrunc,fsync\n\n' "$bytes" "$image" "$emmc"
printf 'Verify there is no overlap with GPT metadata. Back up U-Boot and prepare maskrom recovery.\n'
[ -t 0 ] || fail 'flashing requires a terminal'
printf 'Type "flash" to confirm: '
if ! IFS= read -r answer || [ "$answer" != flash ]; then
	printf 'Cancelled. No firmware was written.\n'
	exit 0
fi
dd if="$image" of="$emmc" bs=512 seek=64 conv=notrunc,fsync || fail 'write failed; do not reboot'
cmp -n "$bytes" "$image" "$emmc" 0 32768 || fail 'read-back failed; do not reboot'
printf 'Write verified. U-Boot %s is ready for the next boot.\n' "$bundle_uboot_version"
printf 'Reboot when ready with: sudo systemctl reboot\n'
