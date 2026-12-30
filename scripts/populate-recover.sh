#!/usr/bin/env bash
# Populate a mounted GPT partition named recover (PARTLABEL, not filesystem label).
# Use ext4 or FAT, allow at least 2 GiB for updates, and use the first partition
# on a USB stick. This script does not partition or format disks.
# Requires curl, sha256sum, bsdtar, and ssh-keygen; partition installs also need
# findmnt and blkid. Allow about 700 MB in the temporary directory for the ISO.
# On Debian, install bsdtar with: sudo apt install libarchive-tools
#
#   sudo ./populate-recover.sh /mnt/recover ~/.ssh/id_ed25519.pub
#   sudo ./populate-recover.sh /mnt/recover https://github.com/USERNAME.keys
# The HTTPS form authorizes all public keys returned by the URL at install time.
# To test without a partition or sudo, use an existing directory:
#   ./populate-recover.sh --no-label-check ./recover-test ~/.ssh/id_ed25519.pub
# Folder mode skips partition validation and omits PARTUUID from the boot menu.
#
# The installer verifies the pinned Grml Small ARM64 ISO from download.grml.org
# and writes extlinux.conf and a local SSH setup hook. The hook also installs
# kexec-boot.py (next to this script) as /usr/local/bin/kexec-boot in the
# live system, for booting the installed system from Grml via kexec. Grml
# uses the device tree provided by U-Boot. Rerun from a newer verified ZIP to
# update Grml independently of U-Boot. An extlinux.conf not created by this
# installer is left alone.
#
# Grml handles DHCP on all detected ports. SSH as grml at the DHCP address
# (default hostname: grml). Password and root SSH login are disabled. Grml
# regenerates SSH host keys on every boot; verify them on a trusted recovery
# network. No Internet access is needed at boot.

set -euo pipefail

grml_version='2026.12'
grml_sha256='5f33b45a26051b7cecd3ba0a6a61947cc51d5ae7a96dc000433ec0329d092334'
iso_name="grml-small-${grml_version}-arm64.iso"
boot_dir=boot/grmlsmallarm64
live_dir=live/grml-small-arm64
config=extlinux/extlinux.conf
owner='# qnap-grml-recover: '

fail() {
	printf 'populate-recover.sh: %s\n' "$*" >&2
	exit 1
}

fetch() {
	curl --disable --fail --show-error --location --proto '=https' --proto-redir '=https' --connect-timeout 20 --retry 2 "$@"
}

check() {
	local device header tool missing='' hint=''
	local tools=(bsdtar cat chmod cp curl find mkdir mktemp mv rm sed sha256sum ssh-keygen)
	printf 'Checking recovery target: %s\n' "$1"
	if [[ $no_label_check == false ]]; then
		tools+=(blkid findmnt sync)
	fi
	for tool in "${tools[@]}"; do
		command -v "$tool" >/dev/null || missing="${missing:+$missing }$tool"
	done
	if [[ -n $missing ]]; then
		[[ " $missing " != *' bsdtar '* ]] || hint=$'\nOn Debian, install bsdtar with: sudo apt install libarchive-tools'
		fail "missing required commands: $missing$hint"
	fi
	[[ -f $script_dir/kexec-boot.py ]] || fail "kexec-boot.py missing next to $0"
	CDPATH='' cd -P -- "$1/." || fail 'target directory does not exist'
	[[ $PWD != / ]] || fail 'refusing to install to /'
	if [[ $no_label_check == false ]]; then
		[[ $EUID -eq 0 ]] || fail 'run as root for partition installs, or use --no-label-check for folder testing'
		device=$(findmnt -nro SOURCE --mountpoint "$PWD") || fail 'target is not a mount point'
		[[ -b $device && $(blkid -p -s PART_ENTRY_SCHEME -o value -- "$device") == gpt &&
			$(blkid -p -s PART_ENTRY_NAME -o value -- "$device") == recover ]] || fail 'target must be a GPT partition named recover (PARTLABEL)'
		partuuid=$(blkid -p -s PART_ENTRY_UUID -o value -- "$device")
		! findmnt -n --mountpoint "$PWD/extlinux" >/dev/null || fail 'extlinux must not be a separate mount'
	fi
	[[ ! -L extlinux && ! -L $config ]] || fail 'refusing to write through a symbolic link'
	if [[ -e $config ]]; then
		[[ -f $config ]] || fail "$config is not a regular file"
		IFS= read -r header <"$config" || fail "cannot read $config"
		previous=${header#"$owner"}
		[[ $header == "$owner"* && $previous =~ ^qnap-grml\.[a-zA-Z0-9]{8}$ ]] || fail "refusing to overwrite $config not created by this installer"
	fi
}

prepare_keys() {
	local type blob keys=$1
	echo 'Preparing SSH public keys...'
	case $1 in
	https://*)
		keys=$work/input.keys
		fetch --max-time 60 --max-filesize 65536 --output "$keys" -- "$1"
		;;
	*://*) fail 'public-key URL must use HTTPS' ;;
	*) [[ -f $keys ]] || fail 'cannot read public-key file' ;;
	esac
	while read -r type blob _ || [[ -n $type ]]; do
		[[ -n $type && $type != \#* ]] || continue
		[[ $blob =~ ^[A-Za-z0-9+/]+=*$ ]] || fail 'invalid public key encoding'
		printf '%s %s\n' "$type" "$blob" | ssh-keygen -lf - >/dev/null || fail 'invalid OpenSSH public key'
		printf '%s %s\n' "$type" "$blob" >>"$work/authorized_keys"
	done <"$keys"
	[[ -s $work/authorized_keys ]] || fail 'no public keys supplied'
}

download() {
	local checksum
	printf 'Downloading %s for %s...\n' "$iso_name" "$PWD"
	fetch --output "$work/grml.iso" "https://download.grml.org/$iso_name"
	echo 'Verifying the Grml ISO checksum...'
	checksum=$(sha256sum <"$work/grml.iso")
	[[ ${checksum%% *} == "$grml_sha256" ]] || fail 'Grml ISO SHA-256 mismatch'
}

extract() {
	local file
	echo 'Extracting the Grml boot files and live filesystem...'
	payload=$(mktemp -d qnap-grml.XXXXXXXX)
	chmod 755 "$payload" # mktemp -d creates 0700; the payload must stay readable
	mkdir -p "$payload/"{"$boot_dir","$live_dir",conf}
	for file in "$boot_dir/"{vmlinuz,initrd.img} "$live_dir/"{filesystem.module,grml-small-arm64.squashfs} conf/bootid.txt; do
		bsdtar -xOf "$work/grml.iso" "$file" >"$payload/$file"
	done
}

create_config() {
	local boot_id media
	echo 'Generating the extlinux boot menu and SSH setup hook...'
	boot_id=$(<"$payload/conf/bootid.txt")
	media=${partuuid:+live-media=/dev/disk/by-partuuid/$partuuid }
	cat "$work/authorized_keys" >"$payload/authorized_keys"
	cp "$script_dir/kexec-boot.py" "$payload/kexec-boot.py"
	cat >"$payload/setup-ssh.sh" <<'EOF'
#!/bin/sh
set -eu

group=$(id -gn grml)
install -d -m 700 -o grml -g "$group" /home/grml/.ssh
install -m 600 -o grml -g "$group" "${0%/*}/authorized_keys" /home/grml/.ssh/authorized_keys
cat >/etc/ssh/sshd_config.d/00-qnap-recover.conf <<'CONFIG'
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
AllowUsers grml
CONFIG
systemctl start ssh.service
install -m 755 "${0%/*}/kexec-boot.py" /usr/local/bin/kexec-boot ||
	printf 'Warning: could not install kexec-boot\n' >&2
EOF
	chmod +x "$payload/setup-ssh.sh"

	# Grml's cloud-init integration replaces its own per-interface DHCP config.
	cat >"$payload/extlinux.conf" <<EOF
$owner$payload
DEFAULT grml
LABEL grml
  MENU LABEL Grml Small $grml_version (ARM64 recovery)
  LINUX /$payload/$boot_dir/vmlinuz
  INITRD /$payload/$boot_dir/initrd.img
  APPEND boot=live bootid=$boot_id ${media}live-media-path=/$payload/$live_dir/ nofstab noraid nolvm noautoconfig noswap raid=noautodetect nopersistence noeject cloud-init=disabled scripts=$payload/setup-ssh.sh
EOF
}

remove_payload() {
	[[ -e $1 || -L $1 ]] || return 0
	printf 'Removing recovery payload: %s\n' "$1"
	find "$1" -xdev -depth -delete
}

publish() {
	printf 'Publishing %s now that the recovery files are in place...\n' "$config"
	mkdir -p extlinux
	[[ -z $partuuid ]] || sync -f .
	mv -f -- "$payload/extlinux.conf" "$config"
	[[ -z $partuuid ]] || sync -f .
	[[ -n $previous ]] || return 0
	if [[ -z $partuuid ]] || ! findmnt -n --mountpoint "$PWD/$previous" >/dev/null; then
		remove_payload "$previous"
	fi
}

cleanup() {
	echo 'Cleaning up temporary files...'
	if [[ -n $payload && $(sed -n '1p' "$config" 2>/dev/null) != "$owner$payload" ]]; then
		remove_payload "$payload"
	fi
	rm -rf -- "$work"
}

main() {
	script_dir=$(CDPATH='' cd -P -- "$(dirname -- "$0")" && pwd) || fail 'cannot locate script directory'
	no_label_check=false
	if [[ ${1:-} == --no-label-check ]]; then
		no_label_check=true
		shift
	fi
	if [[ $# -ne 2 || ${1:-} == --help ]]; then
		printf 'Usage: %s [--no-label-check] <recover-mount-or-folder> <ssh-public-key-file-or-https-url>\n' "$0"
		[[ ${1:-} == --help ]]
		return
	fi
	local key_source=$2
	[[ $key_source == /* || $key_source == *://* ]] || key_source="$PWD/$key_source"
	partuuid='' previous='' payload=''
	check "$1"
	work=$(mktemp -d "${TMPDIR:-/tmp}/qnap-recover.XXXXXXXX")
	trap cleanup EXIT
	trap 'exit 130' INT
	trap 'exit 143' TERM

	prepare_keys "$key_source"
	download
	extract
	create_config
	publish
	printf 'Prepared Grml %s in %s.\n' "$grml_version" "$PWD"
	[[ $no_label_check == true ]] || printf 'Hold Copy for internal recovery or Reset for USB. SSH as grml at the DHCP address (default hostname: grml).\n'
}

main "$@"
