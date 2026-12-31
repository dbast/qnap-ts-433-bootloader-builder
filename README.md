# qnap-ts-433-bootloader-builder

[![Release](https://img.shields.io/github/v/release/dbast/qnap-ts-433-bootloader-builder?display_name=tag&sort=semver)](https://github.com/dbast/qnap-ts-433-bootloader-builder/releases/latest)
[![CI](https://img.shields.io/github/actions/workflow/status/dbast/qnap-ts-433-bootloader-builder/ci.yaml?branch=main&label=CI)](https://github.com/dbast/qnap-ts-433-bootloader-builder/actions/workflows/ci.yaml)
[![Security scan](https://img.shields.io/github/actions/workflow/status/dbast/qnap-ts-433-bootloader-builder/scan.yaml?branch=main&label=Security%20scan)](https://github.com/dbast/qnap-ts-433-bootloader-builder/actions/workflows/scan.yaml)
[![Reproducibility](https://img.shields.io/github/actions/workflow/status/dbast/qnap-ts-433-bootloader-builder/ci.yaml?branch=main&event=push&label=Reproducibility)](https://github.com/dbast/qnap-ts-433-bootloader-builder/actions/workflows/ci.yaml)
[![SLSA Build Level 3](https://slsa.dev/images/gh-badge-level3.svg)](#release-verification)
[![SBOM](https://img.shields.io/badge/SBOM-CycloneDX%201.6-6f42c1)](sbom.cdx.json)

Reproducible U-Boot images for the QNAP TS-233 and TS-433. Boot installed
Linux from eMMC or SATA, or use the buttons to boot a USB installer or an
internal recovery partition. With Grml set up for recovery, you can switch
between recovery and installed Linux over SSH using `kexec`.

## Usage

### First-time setup

1. **Back up the stock eMMC (optional).** If QTS still boots, enable SSH and use
   `dd` to read the whole eMMC device, not a partition. Keep the backup off the NAS.
1. **Get the bootloader.** Download a [release bundle](https://github.com/dbast/qnap-ts-433-bootloader-builder/releases/latest),
   then [verify and extract it](#release-verification), or [build it yourself](#building).
1. **Flash U-Boot once.** Use [MaskROM mode and `rkdeveloptool`](#maskrom) to
   install the image matching your NAS model.
1. **Boot an ARM64 installer from USB.** Use a bootable stick, such as one
   written with a Grml or NixOS installer ISO. No button is needed if no earlier
   boot target succeeds. Hold **Reset** at startup to force a USB-only scan
   if another target takes precedence. See the [OS installation guides](#distro-specific-documentation).

### Flashing

Use MaskROM for the initial flash or to recover a NAS that no longer boots.
For routine upgrades, see [Updating from Linux](#updating-from-linux).

#### Maskrom

Follow the [upstream MaskROM jumper instructions](https://docs.u-boot.org/en/stable/board/qnap/ts433.html#image-installation).
With the NAS in MaskROM mode and `rkdeveloptool` installed on the host, select
its model and flash the matching image:

```sh
cd artifacts/
MODEL=ts433                                         # or ts233
rkdeveloptool db rk356x_loader_v1.*.bin             # USB/maskrom loader (from rkbin)
rkdeveloptool wl 64 "u-boot-rockchip-${MODEL}.bin"  # write U-Boot to eMMC at sector 64
rkdeveloptool rd                                    # reset
```

## Recovery and updates

### Recovery boot buttons

| At startup     | Boot action                                                        |
| -------------- | ------------------------------------------------------------------ |
| Neither button | Normal boot.                                                       |
| Hold **Reset** | Scan all USB storage for a bootable device.                        |
| Hold **Copy**  | Open `extlinux.conf` on an internal GPT partition named `recover`. |

U-Boot turns the green HDD1 LED on steadily when it detects either button.
This confirms the shortcut was selected, not that boot succeeded. There is
no added wait to release a button. Reset takes precedence if both are held.
Neither shortcut saves settings or falls back to the normal boot order.

Holding Reset skips the global EFI boot manager but still allows EFI boot
from USB.

For Copy, give the recovery partition the GPT partition name `recover` (not
just a filesystem label). Its partition number does not matter. U-Boot checks
eMMC first, then the SATA bays, and uses the first matching partition that has
`/extlinux/extlinux.conf` or `/boot/extlinux/extlinux.conf`. Give that partition
its own kernel and any required initrd and device tree. The OS or installer
provisions these files; the firmware uses stock U-Boot commands.
Keep the installed OS first in the normal boot order: the name `recover`
does not hide `extlinux.conf` from a normal U-Boot scan.

### Boot and recovery paths

With this project's U-Boot installed, hold [Reset or Copy](#recovery-boot-buttons)
during startup to choose a one-time boot path. This example uses Grml for recovery.

```mermaid
flowchart TD
    start(["Power button or reboot"]) --> boot["U-Boot checks buttons"]
    boot -->|Copy Button| recover["Scan for internal recover partition with extlinux.conf"]
    boot -->|Reset Button| usb["Reduced scan:<br/>USB media only"]
    boot -->|No button| normal["Normal boot order scan:<br/>eMMC, SATA, USB"]
    recover --> recovery_linux["Recovery Linux<br/>e.g. GRML"]
    normal --> linux["Installed Linux<br/>on eMMC/SATA"]
    normal -->|If no earlier target boots| installer["OS installers or live Linux<br/>(on USB)"]
    usb --> installer
    linux <-.->|SSH + kexec| recovery_linux
```

Normal boot can try the EFI boot manager before the storage scan and network
boot after it. The scan can also find a bootable recovery partition. If U-Boot
presents an `extlinux.conf` menu, use the serial console to select an entry.

The dashed link shows [switching over SSH with `kexec`](#populate-a-grml-recovery-partition).
Connect to the running system and select an `extlinux.conf` entry to start
the next kernel directly. A regular reboot returns to U-Boot and checks the
buttons again.

### Populate a Grml recovery partition

The [signed release ZIP](#release-verification) includes
`populate-recover.sh` for installing Grml Small ARM64
with key-only SSH. Mount an existing GPT partition named `recover` on an
internal disk or USB stick, then run:

```sh
sudo ./populate-recover.sh /mnt/recover ~/.ssh/id_ed25519.pub
```

Unmount the partition and boot with **Copy** for internal recovery or
**Reset** for USB. Grml uses DHCP on the connected Ethernet port. Look for
its lease (default hostname `grml`) and SSH to that IP as `grml`. See the
script header for prerequisites, HTTPS key sources, and folder-mode testing.

From Grml, use `kexec-boot` to select a Linux entry in the installed system's
`extlinux.conf` over SSH without going through U-Boot's serial menu. Mount the
boot partition, then run:

```sh
sudo kexec-boot /mnt/boot/extlinux/extlinux.conf            # pick a label
sudo kexec-boot /mnt/boot/extlinux/extlinux.conf linux      # by LABEL name
sudo kexec-boot /mnt/boot/extlinux/extlinux.conf 1          # by index (0 = first)
```

Entries can use `LINUX` or `KERNEL`, `APPEND`, one initrd (`INITRD` or `initrd=`
in `APPEND`), and an explicit `FDT` file. If an entry uses `FDTDIR`, specify the
board's DTB with `FDT` as well. Device tree overlays and `LOCALBOOT` are
unsupported. Relative paths start at the config directory. Absolute paths
start at the boot partition root, which defaults to the parent of the config
directory. If the config is at `/mnt/system/boot/extlinux/extlinux.conf` on
the partition mounted at `/mnt/system`, pass `--boot-root /mnt/system`.

Use `--dry-run` or run without root to preview the exact commands without
loading a kernel. Use `--append-extra` to pass extra kernel parameters.

**RK3568 caveat:** On the TS-433, PCIe MSI errors after kexec can leave the
Realtek Ethernet port unusable. The helper appends `pci=nomsi` by default to
work around this. Use `--no-nomsi` to disable the workaround. The helper does
not change `extlinux.conf` or affect normal boots through U-Boot.

To boot into Grml from the installed system, use `kexec-boot.py` from the
extracted release ZIP. The installed system needs Python 3, kexec-tools,
and systemd:

```sh
sudo mkdir -p /mnt/recover
sudo mount /dev/disk/by-partlabel/recover /mnt/recover
sudo ./kexec-boot.py /mnt/recover/extlinux/extlinux.conf grml
```

`systemctl kexec` shuts down the installed system before starting Grml. For
remote filesystem repair, reconnect over SSH, verify that the target
filesystem is unmounted, then run `fsck`. Reboot via U-Boot or use `kexec-boot`
to return to the installed system.

### Updating from Linux

If the NAS already boots this project's U-Boot, run `flash.sh` from the
[verified release bundle](#release-verification) on the NAS. Back up the bootloader
and have MaskROM recovery ready before flashing. Verify that the image fits from
sector 64 (32 KiB) without overlapping GPT metadata or a partition.

```sh
cd artifacts
sudo ./flash.sh
```

The script detects the NAS model, shows the full versions of the running and
bundled U-Boot, and refuses older release tags. It checks the target against
Linux's partition map; verify GPT metadata separately. Type `flash` to confirm
the displayed `dd` command. After a successful `cmp` read-back, run
`sudo systemctl reboot` when ready.

For a manual update, verify the image fits without overlapping partition table
metadata or a partition, and verify the target eMMC device before writing:

```sh
IMAGE=artifacts/u-boot-rockchip-ts433.bin  # or u-boot-rockchip-ts233.bin
EMMC=/dev/mmcblk0  # verified whole eMMC device, not p1, boot0, or boot1
BYTES=$(stat -Lc %s "$IMAGE") && [ "$BYTES" -gt 0 ] &&
  sudo dd if="$IMAGE" of="$EMMC" bs=512 seek=64 conv=notrunc,fsync &&
  sudo cmp -n "$BYTES" "$IMAGE" "$EMMC" 0 32768
```

Reboot only if the write and read-back check succeed.

### Checking the installed version

On a running system, read the U-Boot version from the device tree:

```sh
cat /proc/device-tree/chosen/u-boot,version; echo
```

The output combines the upstream U-Boot release with the builder release tag. For release `26.08.0`, for example:

```text
2026.07-builder-26.08.0
```

Development builds include the commit count and abbreviated commit, for example
`2026.07-builder-26.08.0-2-g9930cd2`. Builds with uncommitted builder changes
also end in `-dirty`.

The full builder commit is stored separately in U-Boot's build tag and appears
in the boot banner and the U-Boot `version` command:

```text
U-Boot 2026.07-builder-26.08.0 (...), Build: 159b381c9f0e1201c9fee364881aa360b77f7494
```

The release bundle uses the same builder version, for example
`qnap-ts233-ts433-bootloader-26.08.0.zip`.

### Checking integrity

Nothing writes to the flashed region at runtime (no environment storage, no
persisted DDR training), so the on-eMMC bytes must always match the release
image. To check for corruption or manipulation without flashing, run from the
verified release bundle:

```sh
sudo ./flash.sh --verify-only
```

The script first validates the bundled image against its bundled SHA-256
checksum and then compares that checksum against the hash of the on-eMMC
region, so verification does not depend on trusting the local image copy.
Exit codes: 0 = version and checksum match, 2 = version matches but checksum
differs (corrupted or manipulated), 3 = checksum matches but running version
differs (reboot pending), 4 = both differ.

## Distro-specific documentation

For end-to-end TS-433 OS installation guides, see also:

- Debian: https://wiki.debian.org/InstallingDebianOn/Qnap/TS-433
- Gentoo: https://wiki.gentoo.org/wiki/QNAP_TS-433
- NixOS: https://github.com/dbast/nix-config

Or follow the instructions in the [debian](debian/) folder for an SSH-based Debian Trixie network installer.

## Building

The build produces `u-boot-rockchip-ts233.bin`, `u-boot-rockchip-ts433.bin`, and
a shared SPL loader for `rkdeveloptool`. Both models use the
`qnap-ts433-rk3568_defconfig`. The builder selects the device tree for each
model, and U-Boot can pass it to Linux at boot.

Build inputs:

- U-Boot (GPL-2.0) as a submodule
- Trusted Firmware-A (BSD-3-Clause) as a submodule
- Rockchip rkbin firmware blobs (proprietary, redistributable)
- A pinned Debian-based Docker build environment

> [!NOTE]
> This project intentionally uses newer rkbin DDR training firmware blobs than those referenced in the official U-Boot TS-433 documentation. It also integrates a self-built Trusted Firmware-A (BL31) instead of the proprietary rkbin version.

### Local build (requires Docker)

```sh
git clone git@github.com:dbast/qnap-ts-433-bootloader-builder.git
cd qnap-ts-433-bootloader-builder
make submodules enable-binfmt patch-rkbin spl-loader unpatch-rkbin build-image build-bl31 build-u-boot-tf-a
```

### Remote build

Fork the repo and trigger a build via “workflow dispatch” on any branch or tag (i.e. the button next to the build workflow in the Actions tab of the forked repo). The build will upload both model-specific U-Boot images and the updated SPL loader as workflow artifacts that are valid for 2 days.

## Release verification

Download a release bundle and its verification files, replacing `REPLACE_ME` with the release tag:

```sh
REPOSITORY=dbast/qnap-ts-433-bootloader-builder
RELEASE_TAG=REPLACE_ME
BUNDLE="qnap-ts233-ts433-bootloader-$RELEASE_TAG.zip"

gh release download "$RELEASE_TAG" --repo "$REPOSITORY" --pattern "$BUNDLE*"
```

Check the downloaded files using any or all of these independent methods. They
are ordered by operator independence: the top rows keep verifying with pure
math even if every service involved disappears, while the bottom rows are the
strongest today but hinge on entities that can vanish — GitHub as a live
service, Sigstore as a few kilobytes of trust-root keys cached by every
Sigstore client.

| Mechanism                  | What it verifies                                                                           | Trust anchor               |
| -------------------------- | ------------------------------------------------------------------------------------------ | -------------------------- |
| Reproducible build         | Two independent CI builds from the same inputs produce identical bytes                     | None — pure math           |
| Source NAR hashes          | Committed Git archives for the builder and all submodules, including nested ones           | None — pure math           |
| drand freshness token      | The bundle was assembled no earlier than its embedded League of Entropy beacon round       | None — offline math        |
| OpenTimestamps             | The bundle existed no later than its blockchain-anchored timestamp and has not changed     | Any Bitcoin node           |
| SHA-256 checksum           | The download is byte-for-byte identical to the published checksum                          | This release page          |
| Sigstore signature         | This repository's tagged CI workflow signed the release bundle                             | Sigstore                   |
| SLSA/in-toto provenance    | The source repository, commit, workflow and run that produced the bundle and U-Boot images | GitHub + Sigstore          |
| GitHub release attestation | The asset belongs to this immutable repository release and tag                             | GitHub                     |
| CycloneDX SBOM             | Pinned U-Boot, TF-A and rkbin versions and commits for vulnerability matching              | Informational, not a proof |
| VirusTotal                 | Current malware-engine results for the release bundle                                      | Informational, not a proof |

No single method proves that firmware is secure; the methods provide complementary
evidence about identity, integrity, provenance, time and known components.
Reproducibility is the strongest of them — it needs no third party at all,
just the pinned sources and build environment.

**Checksum** (quick integrity check):

```sh
sha256sum -c "$BUNDLE.sha256"
```

**GitHub release attestation** (proves the release is immutable and the downloaded asset matches it; requires GitHub CLI 2.81.0 or newer):

```sh
gh release verify "$RELEASE_TAG" --repo "$REPOSITORY"
gh release verify-asset "$RELEASE_TAG" "$BUNDLE" --repo "$REPOSITORY"
```

**Sigstore identity** (proves it was built by this repository's CI; requires Sigstore 3.0 or newer):

```sh
sigstore verify identity \
  --cert-identity "https://github.com/$REPOSITORY/.github/workflows/ci.yaml@refs/tags/$RELEASE_TAG" \
  --cert-oidc-issuer "https://token.actions.githubusercontent.com" \
  "$BUNDLE"
```

**Build provenance** (proves which commit, workflow and run built the images; requires GitHub CLI 2.68.0 or newer):

```sh
gh attestation verify "$BUNDLE" --repo "$REPOSITORY" \
  --signer-workflow "$REPOSITORY/.github/workflows/build.yaml" \
  --source-ref "refs/tags/$RELEASE_TAG" \
  --deny-self-hosted-runners
```

Add `--bundle "$BUNDLE.intoto.jsonl"` to verify offline against the downloaded
attestation instead of querying GitHub.

**OpenTimestamps** (proves the bundle existed at release time and has not changed since):

Drop `$BUNDLE.ots`, then `$BUNDLE`, onto https://opentimestamps.org.

**drand freshness token** (proves the bundle was assembled *no earlier than* a
publicly verifiable point in time — the complement of OpenTimestamps):

The bundle contains `DRAND.json`, a [drand](https://drand.love) beacon round
from the League of Entropy. Each round's value is a threshold BLS signature
that does not exist before its round's time, so embedding it proves the build
ran after `round_time` — which is recomputed from the round number, not
trusted from the file:

```sh
unzip -p "$BUNDLE" DRAND.json | jq .
# The beacon is self-certifying: randomness must equal sha256(signature)
SIG=$(unzip -p "$BUNDLE" DRAND.json | jq -r .signature)
printf '%s' "$SIG" | xxd -r -p | sha256sum
unzip -p "$BUNDLE" DRAND.json | jq -r .randomness  # must match
```

For full verification of the BLS signature against the League's public key,
and to confirm the round exists on the beacon chain:

```sh
ROUND=$(unzip -p "$BUNDLE" DRAND.json | jq -r .round)
drand get public --round "$ROUND" https://api.drand.sh
```

`round_time` should sit just before the release date and before the
OpenTimestamps time, bracketing the release assembly to a narrow window.
Verification is pure math against the League's well-known 48-byte public key,
so the proof keeps working even if every drand relay disappears.

After verification, extract the bundle for flashing:

```sh
unzip "$BUNDLE" -d artifacts
```

The U-Boot images carry their own provenance, so an extracted image can still be
verified on its own, without the bundle it came from:

```sh
gh attestation verify artifacts/u-boot-rockchip-ts433.bin --repo "$REPOSITORY" \
  --signer-workflow "$REPOSITORY/.github/workflows/build.yaml" \
  --source-ref "refs/tags/$RELEASE_TAG" \
  --deny-self-hosted-runners
```

### Software bill of materials

The repository tracks `sbom.cdx.json`, a CycloneDX source SBOM listing the pinned
U-Boot, Trusted Firmware-A and rkbin versions and commits. Components carry NVD
CPEs, which is what CVE scanners match on:

```sh
grype sbom:sbom.cdx.json
```

The upstream TF-A build adds the full builder commit and a link to that revision
to the firmware metadata. The version includes `-dirty` for uncommitted builder
changes. The resulting `sbom.cdx.json` is embedded in both images without growing
them and included unchanged in the ZIP and as a standalone release asset.

To retrieve the embedded SBOM from Linux on the NAS, replace `/dev/mmcblkX`
with the whole eMMC device, not a partition:

```sh
sudo dd if=/dev/mmcblk0 bs=512 skip=16376 count=8 status=none |
  dd bs=1 skip=48 status=none |
  LC_ALL=C tr -d '\377' > firmware-sbom.cdx.json
```

This skips the 48-byte header and removes the `0xff` padding without verifying
the checksum. It reads the currently flashed image, which may not be the one
used at boot.

GitHub Code Scanning runs Grype against the SBOM and CodeQL against the
repository's Python on every pull request, every push to `main`, and monthly.

## Reproducibility

This project aims for reproducible U-Boot and Trusted Firmware builds via:

- Building every commit twice on independent GitHub-hosted runners and requiring byte-identical release bundles

- Pinning the entire build environment via Dockerfile, using a pinned base image and date-based `snapshot.debian.org` URLs

- Pinning `u-boot` / `trusted-firmware-a` / `rkbin` submodules to specific commits

- Setting `SOURCE_DATE_EPOCH` from the last git commit timestamp (`git log -1 --format=%ct`) to fixate timestamps used during the U-Boot and Trusted Firmware builds (see [Reproducible builds](https://docs.u-boot.org/en/stable/build/reproducible.html))

- Treating the drand freshness beacon as a *recorded build input*: CI fetches one League of Entropy round per run, passes it to both build attempts, and stores it in the bundle as `DRAND.json`. To reproduce a release bundle byte-for-byte, inject the same beacon before packaging:

  ```sh
  make freshness DRAND_BEACON="$(unzip -p "$BUNDLE" DRAND.json | jq -c '{round, randomness, signature}')"
  ```

## Prior work and acknowledgements

[Heiko Stübner](https://github.com/mmind) upstreamed support for the RK3568-based
QNAP TS-233 and TS-433 in the Linux kernel and U-Boot, making it possible to run
mainline software instead of the vendor firmware.

- [Chemnitzer Linux-Tage 2025 talk slides](https://chemnitzer.linux-tage.de/2025/media/programm/folien/183.pdf)
- [Official U-Boot TS-433 board documentation](https://docs.u-boot.org/en/stable/board/qnap/ts433.html)

## TODO

Integrate an open-source DDR training implementation once the community reverse-engineering effort for RK3568 DRAM initialization has matured (see CyReVolt’s ongoing [work](https://mastodon.social/@CyReVolt/114762696953789988) and Pavel Golikov's [18-patch U-Boot RFC series, "rockchip: rk3568: add DRAM controller driver and initialize DRAM at TPL stage"](https://www.mail-archive.com/u-boot@lists.denx.de/msg574495.html), posted May 17, 2026). The series implements blob-free DRAM initialization in TPL; its cover letter reports testing only on RK3568 with 4 GB LPDDR4, with DDR4 support untested. Evaluating and validating it on the supported QNAP boards remains TODO. This would allow replacing the remaining rkbin DDR firmware blobs and complete the transition to a fully open boot chain.

## Related devices

The TS-133 is not currently built because its RK3566 SoC requires a different DDR/TPL binary and maskrom loader.

## Warranty

This project is provided as-is without any warranty. Use at your own risk.
