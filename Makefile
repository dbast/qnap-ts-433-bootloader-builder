SHELL := /bin/bash -o pipefail -o errexit

UBOOT_DIR := u-boot
RKBIN_DIR := rkbin
ATF_DIR := trusted-firmware-a
ATF_PLAT := rk3568
ATF_BUILD_DIR := $(ATF_DIR)/build/$(ATF_PLAT)/release
ATF_BL31 := $(ATF_BUILD_DIR)/bl31/bl31.elf
QNAP_MODELS := ts233 ts433
UBOOT_RECOVERY_ENV := /src/u-boot-recovery.env

DOCKER_IMAGE := qnap-ts233-ts433-uboot-builder:latest
# renovate: datasource=docker depName=debian versioning=regex:^trixie-(?<major>\d{4})(?<minor>\d{2})(?<patch>\d{2})-slim$
RKBIN_TOOLS_IMAGE := debian:trixie-20261218-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979

ARTIFACTS_DIR := artifacts
LICENSES_DIR := $(ARTIFACTS_DIR)/LICENSES
DIST_DIR := dist
BUILD_DIR := .build
DDR_BIN := rk3568_ddr_1560MHz_v1.26.bin
DDR_BIN_PATH := bin/rk35/$(DDR_BIN)
STAGED_DDR_BIN := $(BUILD_DIR)/$(DDR_BIN)
BUILD_SBOM := $(BUILD_DIR)/sbom.cdx.json

# Version embedded in U-Boot and used for naming the release bundle
VERSION := $(shell git describe --tags --always --dirty)
ZIP_NAME := qnap-ts233-ts433-bootloader-$(VERSION).zip
ZIP_PATH := $(DIST_DIR)/$(ZIP_NAME)
UBOOT_URL := https://github.com/u-boot/u-boot
ATF_URL := https://github.com/TrustedFirmware-A/trusted-firmware-a
RKBIN_URL := https://github.com/rockchip-linux/rkbin
BUILDER_URL := https://github.com/dbast/qnap-ts-433-bootloader-builder

# set SOURCE_DATE_EPOCH for reproducible builds, see
# https://docs.u-boot.org/en/stable/build/reproducible.html
SOURCE_DATE_EPOCH := $(shell git log -1 --format=%ct)
BUILD_COMMIT := $(shell git rev-parse HEAD)

DATE_CMD := $(shell which gdate 2>/dev/null || which date)
ATF_BUILD_TIMESTAMP := $(strip $(shell TZ=UTC $(DATE_CMD) -d "@$(SOURCE_DATE_EPOCH)" +'"%H:%M:%S, %b %d %Y"'))
# portable touch timestamp ([[CC]YY]MMDDhhmm.ss) for reproducible zip entries
TOUCH_TS := $(shell TZ=UTC $(DATE_CMD) -d "@$(SOURCE_DATE_EPOCH)" +%Y%m%d%H%M.%S)

# drand freshness token (https://drand.love): a League of Entropy beacon
# round embedded in the bundle as a recorded build *input*. CI fetches one
# round per run and passes it to all build attempts, keeping the bundle
# reproducible: same commit + same beacon -> identical bytes. The beacon
# value is unpredictable before its round time, so its presence proves the
# bundle was assembled no earlier than time(round) = genesis + (round-1)*period.
# Chain constants from https://api.drand.sh/info (default chain).
DRAND_CHAIN_HASH := 8990e7a9aaed2ffed73dbd7092123d6f289930540d7651336225dc172e51b2ce
DRAND_GENESIS := 1595431050
DRAND_PERIOD := 30

clean:
	git clean -fdx
	git submodule foreach --recursive git clean -fdx
	rm -rf $(ARTIFACTS_DIR) $(DIST_DIR)

submodules:
	git submodule update --init --recursive

enable-binfmt:
	docker run --privileged --rm tonistiigi/binfmt --install all

build-image:
	docker build --platform=linux/arm64 -t $(DOCKER_IMAGE) .

patch-rkbin:
	cd $(RKBIN_DIR) && \
	git apply ../ddrbin_param.patch && \
	git apply ../0001-Enable-setting-current_time-from-env-variable.patch

unpatch-rkbin:
	cd $(RKBIN_DIR) && \
	git apply --reverse ../0001-Enable-setting-current_time-from-env-variable.patch && \
	git apply --reverse ../ddrbin_param.patch && \
	git restore -- $(DDR_BIN_PATH)

spl-loader:
	# boot_merger = x86_64 elf linux binary
	mkdir -p $(ARTIFACTS_DIR) $(BUILD_DIR)
	docker run --rm \
	  --platform=linux/amd64 \
	  -v $$PWD:/rkbin-src \
	  -w /rkbin-src/$(RKBIN_DIR) \
	  -e SOURCE_DATE_EPOCH=$(SOURCE_DATE_EPOCH) \
	  -e HOST_UID=$$(id -u) \
	  -e HOST_GID=$$(id -g) \
	  $(RKBIN_TOOLS_IMAGE) \
	  bash -exc '\
	    apt-get update && \
		apt-get install -y --no-install-recommends python3 && \
	    tools/ddrbin_tool.py rk3568 tools/ddrbin_param.txt $(DDR_BIN_PATH) && \
	    tools/boot_merger RKBOOT/RK3568MINIALL.ini && \
	    python3 ../scripts/normalize-rockchip-loader.py rk356x_loader_v1.*.bin && \
		sha256sum rk356x_loader_v1.*.bin | tee rk356x_loader_v1.sha256 && \
	    cp $(DDR_BIN_PATH) /rkbin-src/$(STAGED_DDR_BIN) && \
	    cp rk356x_loader_v1.* /rkbin-src/$(ARTIFACTS_DIR)/ && \
	    chown $$HOST_UID:$$HOST_GID /rkbin-src/$(STAGED_DDR_BIN) /rkbin-src/$(ARTIFACTS_DIR)/rk356x_loader_v1.* \
	  '

build-bl31:
	docker run --rm \
	  --platform=linux/arm64 \
	  -v $$PWD:/src \
	  -e BUILD_MESSAGE_TIMESTAMP='$(ATF_BUILD_TIMESTAMP)' \
	  $(DOCKER_IMAGE) \
	  bash -exc '\
	    cd $(ATF_DIR) && \
	    make PLAT=$(ATF_PLAT) bl31 && \
	    cd build/$(ATF_PLAT)/release/bl31 && sha256sum bl31.elf | tee bl31.elf.sha256 \
	  '
	mkdir -p $(ARTIFACTS_DIR)
	cp $(ATF_BL31)* $(ARTIFACTS_DIR)/

build-u-boot:
	docker run --rm \
	  --platform=linux/arm64 \
	  -v $$PWD:/src \
	  -e SOURCE_DATE_EPOCH=$(SOURCE_DATE_EPOCH) \
	  $(DOCKER_IMAGE) \
	  bash -o pipefail -exc '\
	    cd $(UBOOT_DIR) && \
	    export BL31=../$(RKBIN_DIR)/bin/rk35/rk3568_bl31_v1.46.elf && \
	    export ROCKCHIP_TPL=../$(STAGED_DDR_BIN) && \
	    for model in $(QNAP_MODELS); do \
	      make qnap-ts433-rk3568_defconfig && \
	      scripts/kconfig/merge_config.sh .config ../u-boot-recovery.config && \
	      scripts/config --set-str DEFAULT_DEVICE_TREE "rockchip/rk3568-qnap-$${model}" && \
	      scripts/config --set-str DEFAULT_FDT_FILE "rockchip/rk3568-qnap-$${model}.dtb" && \
	      scripts/config --set-str OF_LIST "rockchip/rk3568-qnap-$${model}" && \
	      scripts/config --set-str SPL_OF_LIST "rockchip/rk3568-qnap-$${model}" && \
	      make olddefconfig && \
	      make ENV_FILE=$(UBOOT_RECOVERY_ENV) LOCALVERSION=-builder-$(VERSION) BUILD_TAG=$(BUILD_COMMIT) && \
	      mv u-boot-rockchip.bin "u-boot-rockchip-$${model}.bin" && \
	      sha256sum "u-boot-rockchip-$${model}.bin" | tee "u-boot-rockchip-$${model}.bin.sha256" || exit; \
	    done \
	  '
	mkdir -p $(ARTIFACTS_DIR)
	rm -f $(ARTIFACTS_DIR)/sbom.cdx.json $(ARTIFACTS_DIR)/uboot.release
	cp $(UBOOT_DIR)/u-boot-rockchip-*.b* $(ARTIFACTS_DIR)/

build-u-boot-tf-a:
	mkdir -p $(BUILD_DIR)
	docker run --rm \
	  --platform=linux/arm64 \
	  -v $$PWD:/src \
	  -e SOURCE_DATE_EPOCH=$(SOURCE_DATE_EPOCH) \
	  $(DOCKER_IMAGE) \
	  bash -o pipefail -exc '\
	    python3 scripts/sbom.py stamp "$(BUILD_COMMIT)" "$(VERSION)" "$(BUILDER_URL)" > "$(BUILD_SBOM)" && \
	    cd $(UBOOT_DIR) && \
	    export BL31=../$(ATF_BL31) && \
	    export ROCKCHIP_TPL=../$(STAGED_DDR_BIN) && \
	    for model in $(QNAP_MODELS); do \
	      make qnap-ts433-rk3568_defconfig && \
	      scripts/kconfig/merge_config.sh .config ../u-boot-upstream-tf-a.config ../u-boot-recovery.config && \
	      scripts/config --set-str DEFAULT_DEVICE_TREE "rockchip/rk3568-qnap-$${model}" && \
	      scripts/config --set-str DEFAULT_FDT_FILE "rockchip/rk3568-qnap-$${model}.dtb" && \
	      scripts/config --set-str OF_LIST "rockchip/rk3568-qnap-$${model}" && \
	      scripts/config --set-str SPL_OF_LIST "rockchip/rk3568-qnap-$${model}" && \
	      make olddefconfig && \
	      make ENV_FILE=$(UBOOT_RECOVERY_ENV) LOCALVERSION=-builder-$(VERSION) BUILD_TAG=$(BUILD_COMMIT) && \
	      python3 ../scripts/sbom.py embed u-boot-rockchip.bin "../$(BUILD_SBOM)" && \
	      mv u-boot-rockchip.bin "u-boot-rockchip-$${model}.bin" && \
	      sha256sum "u-boot-rockchip-$${model}.bin" | tee "u-boot-rockchip-$${model}.bin.sha256" || exit; \
	    done \
	  '
	mkdir -p $(ARTIFACTS_DIR)
	cp $(UBOOT_DIR)/u-boot-rockchip-*.b* $(UBOOT_DIR)/include/config/uboot.release "$(BUILD_SBOM)" $(ARTIFACTS_DIR)/

define NAR_HASH_FUNCTION
nar_hash() ( \
	set -e; \
	tmp=$$(mktemp -d); \
	trap 'rm -rf "$$tmp"' EXIT; \
	git -C "$$1" archive --format=tar HEAD | tar -x -C "$$tmp"; \
	nix hash path --extra-experimental-features nix-command --type sha256 --sri "$$tmp"; \
);
endef

# Walk committed gitlinks so uninitialized submodules cannot be skipped.
licenses:
	mkdir -p $(LICENSES_DIR)
	cp $(UBOOT_DIR)/Licenses/gpl-2.0.txt $(LICENSES_DIR)/u-boot-GPL-2.0.txt
	cp $(ATF_DIR)/docs/license.rst $(LICENSES_DIR)/trusted-firmware-a-BSD-3-Clause.txt
	cp $(RKBIN_DIR)/LICENSE $(LICENSES_DIR)/rkbin-LICENSE.txt
	cp LICENSE $(LICENSES_DIR)/builder-BSD-3-Clause.txt
	$(NAR_HASH_FUNCTION) \
	submodule_hashes() { \
	  local repo=$$1 entry commit path hash; \
	  git -C "$$repo" ls-tree -rdz --full-tree HEAD | while IFS= read -r -d '' entry; do \
	    case "$$entry" in '160000 commit '*) ;; *) continue ;; esac; \
	    commit=$${entry%%$$'\t'*}; \
	    commit=$${commit##* }; \
	    path=$$repo/$${entry#*$$'\t'}; \
	    if [[ ! -e "$$path/.git" || "$$(git -C "$$path" rev-parse HEAD)" != "$$commit" ]]; then \
	      printf 'Expected %s at %s; run make submodules\n' "$$commit" "$$path" >&2; \
	      return 1; \
	    fi; \
	    case "$$path" in \
	      ./$(UBOOT_DIR)|./$(ATF_DIR)|./$(RKBIN_DIR)) ;; \
	      *) hash=$$(nar_hash "$$path"); \
	         printf '  %q\n    Commit   : %s\n    NAR hash : %s\n' "$${path#./}" "$$commit" "$$hash" ;; \
	    esac; \
	    submodule_hashes "$$path"; \
	  done; \
	}; \
	extra_hashes=$$(set -e; export LC_ALL=C; submodule_hashes .); \
	uboot_commit=$$(git -C $(UBOOT_DIR) rev-parse HEAD); \
	atf_commit=$$(git -C $(ATF_DIR) rev-parse HEAD); \
	rkbin_commit=$$(git -C $(RKBIN_DIR) rev-parse HEAD); \
	builder_commit=$$(git rev-parse HEAD); \
	builder_hash=$$(nar_hash .); \
	uboot_hash=$$(nar_hash $(UBOOT_DIR)); \
	atf_hash=$$(nar_hash $(ATF_DIR)); \
	rkbin_hash=$$(nar_hash $(RKBIN_DIR)); \
	{ \
	  echo "QNAP TS-233/TS-433 bootloader artifacts - licensing & source notice"; \
	  echo "==================================================================="; \
	  echo ""; \
	  echo "Generated for builder commit $$builder_commit"; \
	  echo "Builder source: $(BUILDER_URL)"; \
	  echo ""; \
	  echo "Each source NAR hash covers the Git archive of the listed commit."; \
	  echo "Git archives omit submodule contents, so submodules at every depth"; \
	  echo "are hashed separately. To reproduce, extract into an empty directory:"; \
	  echo "  git -C <repo> archive <commit> | tar -x -C tmp && nix hash path tmp"; \
	  echo "Use 'make nar-hash DIR=<repo>' when that commit is checked out."; \
	  echo "Local patches and build outputs do not affect these hashes."; \
	  echo ""; \
	  echo "This release bundles binaries built from / derived from several"; \
	  echo "upstream projects. Each binary and its license terms are listed"; \
	  echo "below. The complete corresponding source for the GPL-licensed"; \
	  echo "U-Boot binary is available at the URL and commit listed; this"; \
	  echo "notice also serves as the written offer for that source."; \
	  echo ""; \
	  echo "License texts are in the LICENSES/ directory next to this file."; \
	  echo ""; \
	  echo "------------------------------------------------------------"; \
	  echo "u-boot-rockchip-ts233.bin and u-boot-rockchip-ts433.bin"; \
	  echo "  Description : Model-specific U-Boot bootloader images"; \
	  echo "                (embed the Rockchip TPL and TF-A BL31 below)"; \
	  echo "  License     : GPL-2.0-or-later (see LICENSES/u-boot-GPL-2.0.txt)"; \
	  echo "  Source      : $(UBOOT_URL)"; \
	  echo "  Commit      : $$uboot_commit"; \
	  echo "  NAR hash    : $$uboot_hash"; \
	  echo ""; \
	  echo "bl31.elf"; \
	  echo "  Description : Trusted Firmware-A BL31 (rk3568)"; \
	  echo "  License     : BSD-3-Clause (see LICENSES/trusted-firmware-a-BSD-3-Clause.txt)"; \
	  echo "  Source      : $(ATF_URL)"; \
	  echo "  Commit      : $$atf_commit"; \
	  echo "  NAR hash    : $$atf_hash"; \
	  echo ""; \
	  echo "rk356x_loader_v1.*.bin"; \
	  echo "  Description : Rockchip USB/maskrom loader (proprietary DDR init +"; \
	  echo "                miniloader blobs, merged via boot_merger)"; \
	  echo "  License     : Rockchip proprietary (see LICENSES/rkbin-LICENSE.txt)"; \
	  echo "  Source      : $(RKBIN_URL) (redistributable binary blobs)"; \
	  echo "  Commit      : $$rkbin_commit"; \
	  echo "  NAR hash    : $$rkbin_hash"; \
	  echo ""; \
	  echo "------------------------------------------------------------"; \
	  echo "Builder scripts/patches in this repository are licensed under"; \
	  echo "BSD-3-Clause (see LICENSES/builder-BSD-3-Clause.txt)."; \
	  echo "  Commit   : $$builder_commit"; \
	  echo "  NAR hash : $$builder_hash"; \
	  if [[ -n "$$extra_hashes" ]]; then \
	    printf '\nAdditional submodule source archives:\n%s\n' "$$extra_hashes"; \
	  fi; \
	} > $(ARTIFACTS_DIR)/NOTICE.txt

# Usage: make nar-hash DIR=u-boot
nar-hash:
	@$(NAR_HASH_FUNCTION) \
	nar_hash "$(DIR)"

# Print the latest drand beacon round as compact JSON on stdout.
# Two independent relays must agree on round, randomness and signature. They
# are fetched concurrently so their responses land close together; a 30s round
# flip can still fall between them, and the relays can lag each other by a few
# seconds after a flip, so the pair is retried at a spacing longer than that
# lag before giving up.
drand-beacon:
	@tmpdir=$$(mktemp -d); trap 'rm -rf "$$tmpdir"' EXIT; \
	for i in 1 2 3 4 5; do \
	  curl -fsSL --retry 3 -o "$$tmpdir/api" https://api.drand.sh/public/latest & pa=$$!; \
	  curl -fsSL --retry 3 -o "$$tmpdir/cf" https://drand.cloudflare.com/public/latest & pb=$$!; \
	  ra=0; rb=0; wait $$pa || ra=$$?; wait $$pb || rb=$$?; \
	  if [[ $$ra -eq 0 && $$rb -eq 0 \
	     && "$$(jq -r .round "$$tmpdir/api")" == "$$(jq -r .round "$$tmpdir/cf")" \
	     && "$$(jq -r .randomness "$$tmpdir/api")" == "$$(jq -r .randomness "$$tmpdir/cf")" \
	     && "$$(jq -r .signature "$$tmpdir/api")" == "$$(jq -r .signature "$$tmpdir/cf")" ]]; then \
	    jq -c '{round, randomness, signature}' "$$tmpdir/api"; \
	    exit 0; \
	  fi; \
	  if [[ $$i -lt 5 ]]; then \
	    echo "drand relays unavailable or disagree; retrying (attempt $$i/5)" >&2; \
	    sleep 10; \
	  fi; \
	done; \
	echo "drand relays unavailable or disagree after 5 attempts" >&2; \
	exit 1

# Usage: make freshness [DRAND_BEACON='{"round":N,"randomness":"..","signature":".."}']
# Without DRAND_BEACON the latest round is fetched via the drand-beacon target.
freshness:
	mkdir -p $(ARTIFACTS_DIR)
	beacon='$(DRAND_BEACON)'; \
	if [[ -z "$$beacon" ]]; then beacon=$$($(MAKE) -s drand-beacon); fi; \
	jq -n -S \
	  --argjson beacon "$$beacon" \
	  --arg chain_hash "$(DRAND_CHAIN_HASH)" \
	  --argjson genesis_time $(DRAND_GENESIS) \
	  --argjson period $(DRAND_PERIOD) \
	  '$$beacon | if (.round|type) != "number" or (.randomness|type) != "string" or (.signature|type) != "string" then error("invalid DRAND_BEACON") else . end | {round, randomness, signature} + {chain_hash: $$chain_hash, genesis_time: $$genesis_time, period: $$period, round_time: ($$genesis_time + ($$beacon.round - 1) * $$period)}' \
	  | tee $(ARTIFACTS_DIR)/DRAND.json

package:
	test -s $(ARTIFACTS_DIR)/sbom.cdx.json || { echo "Run make build-u-boot-tf-a before packaging" >&2; exit 1; }
	jq -e --arg version "$(VERSION)" \
	  '.metadata.component | .type == "firmware" and .version == $$version' \
	  $(ARTIFACTS_DIR)/sbom.cdx.json >/dev/null || { echo "Rebuild firmware for $(VERSION) before packaging" >&2; exit 1; }
	version_file=$(ARTIFACTS_DIR)/uboot.release; \
	[[ -s "$$version_file" && "$$(<"$$version_file")" == *-builder-"$(VERSION)" ]] || { echo "Rebuild firmware for $(VERSION) before packaging" >&2; exit 1; }
	for model in $(QNAP_MODELS); do \
	  image=$(ARTIFACTS_DIR)/u-boot-rockchip-$$model.bin; \
	  test -s "$$image" && test -s "$$image.sha256" || { echo "Missing $$image or its checksum" >&2; exit 1; }; \
	done
	install -m 755 scripts/flash.sh $(ARTIFACTS_DIR)/flash.sh
	install -m 755 scripts/populate-recover.sh $(ARTIFACTS_DIR)/populate-recover.sh
	install -m 755 scripts/kexec-boot.py $(ARTIFACTS_DIR)/kexec-boot.py
	install -m 644 README.md $(ARTIFACTS_DIR)/README.md
	mkdir -p $(DIST_DIR)
	rm -f $(ZIP_PATH)
	find $(ARTIFACTS_DIR) -type f -exec touch -t $(TOUCH_TS) {} +
	cd $(ARTIFACTS_DIR) && \
	  find . -type f | sed 's|^\./||' | LC_ALL=C sort | \
	  zip -X -@ "$(CURDIR)/$(ZIP_PATH)"
	cd $(DIST_DIR) && sha256sum $(ZIP_NAME) | tee $(ZIP_NAME).sha256

.PHONY: all $(MAKECMDGOALS)
