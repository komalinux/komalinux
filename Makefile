# Koma OS — atalhos de desenvolvimento.
#
# Fluxo principal:
#   make check   # validação estática (fmt, check, clippy, test, shell)
#   make build   # kernel + artefatos + initramfs + imagem GPT
#   make rebuild # recompila crates + initramfs + imagem (sem kernel)
#   make test    # suítes E2E no QEMU
#   make deb     # pacotes .deb dos binários Rust
#   make publish-repo / upload-kernel-release  # publicação release (2D)
#   make run     # boot interativo no host
#   make all     # check + build + test
#
# Tudo roda no container de desenvolvimento por padrão.
# Use HOST=1 para executar direto no host.
# Sem BUILD_ID, os alvos usam a última build completa.

SHELL := /bin/bash
.SHELLFLAGS := -Eeuo pipefail -c
.DEFAULT_GOAL := help

BUILD_OUTPUT := build/output
DOCKER := ./scripts/docker-dev.sh
HOST ?= 0
BUILD_ID ?=
PKG ?=
TAG ?=
IMAGE ?=
PUBLISH ?=

export KOMA_CONTAINER_ENGINE
export KOMA_DEV_IMAGE
export KOMA_DISK_IMAGE
export KOMA_DISK_SIZE
export KOMA_ESP_SIZE
export KOMA_DISK_COMPRESS
export KOMA_GRUB_TIMEOUT
export KOMA_REPO_PROFILE
export KOMA_REPO_URL
export KOMA_PUBLISH_OUT
export KOMA_E2E_REMOTE
export KOMA_REPO_POLL_ATTEMPTS
export KOMA_REPO_POLL_INTERVAL_SECONDS
export KOMA_REMOTE_DISK_IMAGE
export KOMA_REMOTE_SECONDARY_BUILD_ID
export KOMA_GPG_FINGERPRINT
export KOMA_GPG_PRIVATE_KEY_FILE
export KOMA_GPG_PRIVATE_KEY
export KOMA_GPG_PASSPHRASE
export KOMA_APT_GNUPGHOME
export KOMA_APT_RELEASE_PUBLIC_KEY
export KOMA_APT_PUBLIC_KEY
export KOMA_APT_KEY_CACHE
export KOMA_APT_KEY_FINGERPRINT_FILE

ifeq ($(HOST),1)
  CARGO := cargo
  do_check := ./tests/run.sh static
  do_kernel := ./scripts/build-kernel.sh
  do_artifacts := ./tests/run.sh artifacts
  do_prepare := ./tests/run.sh prepare
  do_deb := ./scripts/build-debs.sh
  do_kernel_deb := ./scripts/build-kernel-deb.sh
  do_repo := ./scripts/build-apt-repo.sh
  do_rootfs := ./scripts/build-rootfs.sh
  do_disk := ./scripts/build-disk-image.sh
  do_test_packages := ./tests/run.sh packages
  do_e2e := ./tests/run.sh e2e
  do_e2e_remote := ./tests/run.sh e2e-remote
  do_publish_repo := ./scripts/build-publish-repo.sh
  do_upload_release := ./scripts/upload-kernel-release.sh
else
  CARGO := $(DOCKER) run cargo
  do_check := $(DOCKER) static
  do_kernel := $(DOCKER) build
  do_artifacts := $(DOCKER) artifacts
  do_prepare := $(DOCKER) prepare
  do_deb := $(DOCKER) deb
  do_kernel_deb := $(DOCKER) kernel-deb
  do_repo := $(DOCKER) repo
  do_rootfs := $(DOCKER) rootfs
  do_disk := $(DOCKER) disk
  do_test_packages := $(DOCKER) packages
  do_e2e := $(DOCKER) e2e
  do_e2e_remote := KOMA_E2E_REMOTE=1 $(DOCKER) e2e-remote
  do_publish_repo := $(DOCKER) publish-repo
  do_upload_release := $(DOCKER) upload-release
endif

# The release profile builds its temporary bootstrap repository internally;
# it does not use build/output/repo or need the official signing private key.
ifneq ($(filter release,$(KOMA_REPO_PROFILE)),)
  do_repo_for_image := :
else
  do_repo_for_image := $(do_repo)
endif

.PHONY: help setup hooks release-name check build prepare disk repo rootfs rebuild test deb kernel-deb test-packages publish-repo upload-kernel-release test-remote run all clean

help: ## Mostra esta ajuda
	@echo "Koma OS — comandos principais"
	@echo
	@awk 'BEGIN {FS = ":.*## "}; /^[a-zA-Z0-9_.-]+:.*## / {printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)
	@echo
	@echo "  ambiente: HOST=$(HOST) (0=container, 1=nativo)  BUILD_ID=$(if $(BUILD_ID),$(BUILD_ID),última build completa)"
	@echo "  nativo:   make HOST=1 <alvo>"

setup: ## Reconstrói a imagem Docker (após mudar o Dockerfile)
	$(DOCKER) image

hooks: ## Instala os hooks locais do git (.git/hooks/pre-commit)
	@./scripts/install-hooks.sh

release-name: ## Nome da release atual (OUT=dir EXT=.img para artefato único)
	@./scripts/lib/release-name.sh "$(OUT)" "$(EXT)"

check: ## Validação estática completa
	$(do_check)

build: ## Kernel + artefatos + pacotes + rootfs apt + imagem GPT
	@build_id="$$( $(do_kernel) | tee /dev/stderr | sed -n 's/^\[PASS\] kernel-builder //p' | tail -n 1 )"; \
	[ -n "$$build_id" ] || { echo "[FAIL] não foi possível obter o Build ID" >&2; exit 1; }; \
	echo "[INFO] build: $$build_id"; \
	$(do_artifacts) "$$build_id"; \
	$(do_prepare) "$$build_id"; \
	$(do_deb); \
	$(do_kernel_deb) "$$build_id"; \
	$(do_repo_for_image); \
	$(do_disk) "$$build_id"

prepare: ## Recompila crates + initramfs, reaproveitando o kernel atual
	$(do_prepare) $(if $(BUILD_ID),"$(BUILD_ID)")

repo: ## Gera o repositório APT local assinado a partir dos .deb
	$(do_repo)

rootfs: ## Gera/reaproveita o rootfs Debian da Fase 2C
	@$(do_repo_for_image)
	$(do_rootfs) $(if $(BUILD_ID),"$(BUILD_ID)")

disk: ## Refaz só a imagem GPT (rootfs apt + initramfs atual)
	@$(do_repo_for_image)
	$(do_disk) $(if $(BUILD_ID),"$(BUILD_ID)")

rebuild: ## Recompila crates + pacotes + rootfs apt + imagem GPT (sem kernel)
	$(do_artifacts) $(if $(BUILD_ID),"$(BUILD_ID)")
	$(do_prepare) $(if $(BUILD_ID),"$(BUILD_ID)")
	$(do_deb)
	$(do_kernel_deb) $(if $(BUILD_ID),"$(BUILD_ID)")
	@$(do_repo_for_image)
	$(do_disk) $(if $(BUILD_ID),"$(BUILD_ID)")

test: ## Suítes E2E no QEMU (última build por padrão)
	$(do_repo)
	$(do_e2e) $(if $(BUILD_ID),"$(BUILD_ID)")

deb: ## Pacotes .deb dos binários Rust + koma-base (PKG=<nome> para um só)
	$(do_deb) $(PKG)

kernel-deb: ## Pacote .deb do kernel + metapacote (BUILD_ID=<id> opcional)
	$(do_kernel_deb) $(if $(BUILD_ID),"$(BUILD_ID)")

test-packages: ## Valida os .deb de make deb e make kernel-deb
	$(do_test_packages)

publish-repo: ## Gera o repositório release curado/assinado para GitHub Pages
	$(do_publish_repo) $(if $(BUILD_ID),--build-id "$(BUILD_ID)")

upload-kernel-release: ## Cria/atualiza Release rascunho e anexa .deb do kernel e imagem (TAG= IMAGE= PUBLISH=1)
	$(do_upload_release) --tag "$(TAG)" $(if $(BUILD_ID),--build-id "$(BUILD_ID)") $(if $(IMAGE),--image "$(IMAGE)") $(if $(filter 1,$(PUBLISH)),--publish)

test-remote: ## E2E remoto opt-in contra GitHub Pages (KOMA_REPO_URL=...)
	KOMA_E2E_REMOTE=1 $(do_e2e_remote) $(if $(BUILD_ID),"$(BUILD_ID)")

run: ## Boot interativo no QEMU do host (requer make build)
	KOMA_PREBUILT=1 ./tests/manual/run-qemu.sh --disk $(if $(BUILD_ID),"$(BUILD_ID)")

all: ## Fluxo completo: check + build + test
	$(MAKE) check
	$(MAKE) build
	$(MAKE) test

clean: ## Remove artefatos de build e o target Rust
	$(CARGO) clean
	rm -rf "$(BUILD_OUTPUT)"
