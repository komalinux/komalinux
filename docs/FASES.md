# Koma OS — Fases

> **Leia junto com:** [ARQUITETURA](ARQUITETURA.md).
>
> **Convenções:**
> - **Concluída**: implementada e validada no `komalinux`.
> - **Próxima**: escopo fechado, dividido em subfases executáveis.
> - **Futura**: direção registrada, sem detalhamento nesta fase.

---

## 1. Estado em uma página

| Área | Estado | Evidência |
| --- | --- | --- |
| Workspace Rust (`komad`, `komasys`, `koma`, `koma-selftest`, `koma-common`) | Concluído | `cargo check/test --workspace` verdes |
| Kernel próprio e assinatura de módulos | Concluído | `scripts/build-kernel.sh`, `src/kernel/base.config` |
| Initramfs e árvore de userland | Concluído | `scripts/build-initramfs.sh` |
| Imagem GPT + OVMF + GRUB2 | Concluído | `scripts/build-disk-image.sh` |
| `komad` PID 1, udev, rede, TTYs, logs, socket | Concluído | testes E2E de disco/udev/rede/userland |
| `koma space` OverlayFS + namespaces | Concluído | testes unitários e `test-qemu-space.sh` |
| Versionamento SemVer dos crates via `pre-commit` | Concluído | `scripts/hooks/pre-commit.sh` |
| Nomenclatura de release via `config/release.env` | Concluído | `scripts/lib/release-name.sh` |
| Suíte E2E no QEMU | Concluído | `tests/run.sh e2e <build-id>` |
| Ambiente Docker de desenvolvimento | Concluído | `Dockerfile`, `scripts/docker-dev.sh` |
| Pacotes `.deb` dos binários Rust | Concluído (2A) | `scripts/build-debs.sh`, `make deb` |
| Pacotes `koma-base` e `koma-kernel` | Próxima (2B) | integração `apt`/`dpkg` |
| Imagem montada via `apt`/`dpkg` | Próxima (2C) | marco `0.2-alpha` |
| Repositório remoto GitHub Pages + Releases | Próxima (2D) | atualização pela internet |
| Definições de serviço externalizadas | Futura (Fase 3) | hoje no Rust do `komad` |
| `komasys` com controle de serviços | Futura (Fase 3) | hoje `status`/`builds` |
| Usuários, login textual e permissões | Futura (Fase 4) | contas locais e TTYs |
| ISO live e instalador textual | Futura (Fase 5) | `0.99-beta` |
| Ambiente gráfico e desktop | Futura (Fase 6) | `27-rc1` → `Koma 27` |

### 1.1. Correspondência com `config/release.env`

`config/release.env` é a fonte única de `KOMA_VERSION` e `KOMA_STAGE`. A série
`0.x` acompanha os marcos; no congelamento da linha 27, `KOMA_VERSION` passa a
`27`.

| Fase | `KOMA_VERSION` | `KOMA_STAGE` | Marco |
| --- | --- | --- | --- |
| 1 | `0.1` | `alpha` | `0.1-alpha` |
| 2 | `0.2` | `alpha` | `0.2-alpha` |
| 3 | `0.3` | `alpha` | `0.3-alpha` |
| 4 | `0.4` | `alpha` | `0.4-alpha` |
| 5 | `0.99` | `beta` | `0.99-beta` |
| 6 | `27` | `rc1`/`rc2`/... → `release` | `27-rc1` → `Koma 27` |

---

## 2. Fase 1 (`0.1-alpha`) — Migração limpa e base funcional mínima (Concluída)

### 2.1. Objetivo

Partir do repositório novo `komalinux` com apenas o necessário para compilar,
montar a imagem e validar o fluxo completo de boot no QEMU, sem carregar o
modelo antigo do `komaos-lab`.

### 2.2. Entregas

- workspace Rust com `komad`, `komasys`, `koma`, `koma-selftest` e a biblioteca
  interna `koma-common`;
- kernel próprio com `src/kernel/base.config` e pipeline de assinatura;
- scripts independentes de build do kernel, userland, initramfs e imagem;
- imagem GPT com ESP FAT32 e raiz ext4;
- boot por OVMF/GRUB2 com `switch_root` para o `komad`;
- PID 1 com supervisão de `systemd-udevd`, D-Bus, iwd, NetworkManager e TTYs;
- logs rotativos por serviço em `/system/data/logs`;
- socket `/run/koma/komad.sock` e CLI `komasys status|builds`;
- `koma space` com OverlayFS, namespaces e bloqueio de space aninhado;
- `/etc` construído na imagem a partir de `src/userland/etc`;
- versionamento SemVer independente dos crates via `pre-commit`;
- nomenclatura de release centralizada em `config/release.env`;
- testes unitários e suíte E2E migrados e adaptados;
- ambiente Docker reproduzível para build, testes estáticos e E2E.

### 2.3. Removido definitivamente

- modelo de `/linux` somente leitura;
- `unlock`, `lock`, `unlocked`, `remount_linux` e arquivos de estado
  correspondentes;
- `seed-on-missing` e cópia de defaults em runtime;
- `src/userland/defaults/`;
- `System Space` e `/system/services`;
- gerenciador de pacotes/upgrade atômico próprio (`upgrade`, `kexec` de
  atualização, repositório mock, download/instalação de builds pelo `komad`);
- scripts experimentais antigos em `scripts/vibe/`;
- spikes, testes de repositório mock e testes de upgrade via kexec.

### 2.4. Decisões mantidas nesta fase

- `/system/data` é o armazenamento persistente definitivo de estado, logs,
  caches e dados. Não existe `/system/state` nem migração planejada; o layout
  `/linux` + `/system` é estável.
- As definições de serviço do `komad` permanecem no Rust. Externalizá-las para
  arquivos de configuração é a Fase 3.
- O kernel versionado e o `koma-base` entram na Fase 2.
- `koma-selftest` é um binário separado do PID 1 e existe apenas para testes.
  A imagem de produção não deve incluí-lo; o pacote `koma-tests` entra na Fase
  2A e será instalado apenas em imagens de teste/CI.
- O ambiente de desenvolvimento recomendado é Docker. O QEMU manual continua
  podendo rodar no host com `KOMA_PREBUILT=1`, usando artefatos gerados no
  container.

### 2.5. Critérios de aceite

- [x] `cargo check --workspace` passa.
- [x] `cargo test --workspace` passa.
- [x] `bash -n` passa em todos os scripts migrados.
- [x] nenhum script referencia `komaos-lab`, `src/userland/defaults`,
      `src/repo-mock` ou `/system/services`.
- [x] build do kernel gera `build/output/<build-id>` completo.
- [x] `tests/artifacts/run.sh <build-dir>` passa.
- [x] `tests/e2e/test-qemu-space.sh <build-id>` passa.
- [x] `tests/e2e/test-qemu-disk-boot.sh <build-id>` passa.
- [x] `tests/e2e/test-qemu-udev.sh <build-id>` passa.
- [x] `tests/e2e/test-qemu-userland.sh <build-id>` passa.
- [x] `tests/e2e/test-qemu-network.sh <build-id>` passa.
- [x] `tests/e2e/test-qemu-state.sh <build-id>` passa.
- [x] `tests/manual/run-qemu.sh <build-id>` validado manualmente no QEMU.

Os itens de build/QEMU dependem do host ter kernel sources, QEMU, OVMF, GRUB,
`mtools`, `sgdisk`, `fakeroot` e o target Rust `musl`.

### 2.6. Comandos de validação

```bash
# 1. estático
./tests/run.sh static

# 2. kernel (gera o Build ID e incrementa build/cache/build-counter)
./scripts/build-kernel.sh
BUILD_ID=6.18.64-koma.1   # substitua pelo ID impresso pelo build-kernel.sh

# 3. artefatos
./tests/run.sh artifacts "$BUILD_ID"

# 4. initramfs + imagem
./tests/run.sh prepare "$BUILD_ID"
./scripts/build-disk-image.sh "$BUILD_ID"

# 5. QEMU (executa os suites em sequência)
./tests/run.sh e2e "$BUILD_ID"

# 6. interativo
./tests/manual/run-qemu.sh "$BUILD_ID"
```

> O `BUILD_ID` acima é ilustrativo. Use exatamente o ID impresso por
> `build-kernel.sh` (`[PASS] kernel-builder <build-id>`) ou o diretório criado
> em `build/output/`.

---

## 3. Fase 2 (`0.2-alpha`) — Integração Debian (`apt`/`dpkg`), `koma-base` e Repositório de Pacotes (Próxima)

Colocar `apt`/`dpkg` no controle do userland e transformar identidade, kernel e
políticas em pacotes. A fase é dividida em quatro subfases com critérios de
aceite próprios.

### 3.1. Fase 2A — Geradores de `.deb` dos binários Rust (Concluída)

O script `scripts/build-debs.sh` empacota os binários Rust com `dpkg-deb`,
lendo a versão SemVer diretamente da seção `[package]` do `Cargo.toml` de cada
crate. A revisão Debian é calculada automaticamente a partir dos `.deb` já
presentes em `build/output/debs`: sem pacote anterior usa `-1`, depois
incrementa para `-2`, `-3`, ... O diretório pode ser trocado com
`KOMA_DEB_OUT`.

- `komad_<ver>-<rev>_amd64.deb` (binário PID 1 em
  `/linux/resources/bin/komad`);
- `koma_<ver>-<rev>_amd64.deb` (CLI `koma space` em
  `/linux/resources/bin/koma`, instalada junto com o `komad` na imagem de
  produção);
- `komasys_<ver>-<rev>_amd64.deb` (binário CLI em
  `/linux/resources/bin/komasys`);
- `koma-tests_<ver>-<rev>_amd64.deb` (contendo apenas `koma-selftest` em
  `/linux/resources/bin/koma-selftest`, instalado apenas em imagens de teste e
  excluído da imagem de produção).

`make deb` gera os quatro pacotes e `make deb PKG=<nome>` gera apenas um. Os
binários são compilados para `x86_64-unknown-linux-musl`; cada `DEBIAN/control`
declara `Package`, `Version`, `Architecture: amd64`, `Maintainer`,
`Description`, `Installed-Size` e `Depends` quando aplicável (os binários
atuais são estáticos e não declaram dependências).

`koma-common` é uma biblioteca interna linkada estaticamente em `komad` e
`koma-selftest`; não gera `.deb` próprio.

**Critério de aceite 2A (atendido):** gerar os 4 `.deb` no diretório de build e
validar metadados e conteúdo com `dpkg-deb -I` e `dpkg-deb -c`.

### 3.2. Fase 2B — Pacotes de Sistema (`koma-base` e `koma-kernel`)

Criar o pacote `koma-base_0.1~alpha-1_all.deb` com a identidade e as políticas
do sistema:

- `/etc/os-release` (`ID=koma`, `VERSION_ID` e `PRETTY_NAME` derivados de
  `config/release.env`) e `/etc/issue` exibindo a versão humana `0.1-alpha`;
- scripts mantenedores (`preinst`/`postrm`) com `dpkg-divert` idempotente para
  assumir `/etc/os-release` e `/etc/issue` sobre `base-files` do Debian;
- `/etc/apt/preferences.d/koma-pins` bloqueando (`Pin-Priority: -1`)
  `systemd`, `systemd-sysv` e `libpam-systemd`;
- fontes APT em deb822: `/etc/apt/sources.list.d/debian.sources` e
  `/etc/apt/sources.list.d/koma.sources` (este com `Enabled: no` na 2B, até o
  repositório local da 2C existir).

A forma `0.1~alpha-1` aparece somente no campo `Version:` do
`DEBIAN/control`; nomes de release, `/etc/os-release` e `/etc/issue` continuam
usando `0.1-alpha`. A distribuição permanece em `0.1` durante a 2B; o
`KOMA_VERSION=0.2` só entra no marco `0.2-alpha` ao final da 2C.

Criar o pacote versionado `koma-kernel-6.18.64-koma.<N>_6.18.64-koma.<N>-1_amd64.deb`
(com o Build ID completo) e o metapacote `koma-kernel`, usando os artefatos
assinados de `build/output/<build-id>`:

- payload imutável em `/linux/boot/kernel/<build-id>/` (`vmlinuz`, initramfs,
  manifesto e certificado);
- módulos `.ko.zst` em `/linux/resources/lib/modules/<build-id>/`;
- helper `/linux/resources/bin/koma-grub-menu` para renderizar o menu;
- `postinst` que publica o estado ativo em
  `/system/data/koma/builds/<build-id>/` e regenera
  `/system/data/koma/boot/grub.cfg` sem remover builds anteriores. O `komad`
  não gerencia o GRUB.

**Critério de aceite 2B:** gerar `koma-base` e `koma-kernel-*`, validar
metadados e maintainer scripts com `dpkg-deb -I` e `dpkg-deb -e`, e confirmar
que o payload usa `/linux`/`/system` (nada de kernel em `/var` ou `/etc`).

### 3.3. Fase 2C — Montagem da Imagem via `apt`/`dpkg` e Testes E2E Locais (Marco `0.2-alpha`)

- Gerar repositório APT estático local (`Packages`, `Packages.gz`, `Release` +
  assinatura GPG de teste) a partir dos `.deb` criados em 2A e 2B.
- Construir o rootfs e a imagem GPT (`koma-0.2-alpha-YYYYMMDD.img`, atualizando
  `KOMA_VERSION=0.2` em `config/release.env`) instalando a base Debian +
  pacotes Koma via `apt`/`dpkg` sobre `/linux/resources` e `/system/config`,
  com `/var` mapeado em `/system/data` (e `koma-tests` presente apenas quando
  flag de build de teste estiver ativa).
- **Critério de aceite 2C:** imagem `koma-0.2-alpha-YYYYMMDD.img` gerada,
  `apt install`/`apt remove`/`apt upgrade` e `dpkg --verify` funcionando sem
  quebrar symlinks da raiz ou puxar `systemd`, e toda a suíte E2E existente
  verde no QEMU.

### 3.4. Fase 2D — Repositório Remoto (GitHub Pages + GitHub Releases)

- Configurar chave GPG oficial do repositório (chave pública embarcada no
  `koma-base` em `/etc/apt/keyrings/koma.gpg` e chave privada fora do Git / em
  GitHub Secrets para assinar `Release`).
- Configurar publicação dos arquivos `.deb` no **GitHub Releases**
  (especialmente `koma-kernel-*.deb`) e dos metadados leves (`Release`,
  `Release.gpg`, `Packages.gz`, chave pública) no **GitHub Pages**,
  compatíveis com `koma.sources` (`deb822`).

**Critério de aceite 2D:** na VM QEMU com rede habilitada e `koma.sources`
apontando para o GitHub Pages, executar `apt update` e `apt upgrade` baixando e
instalando pacotes reais pela internet.

---

## 4. Fase 3 (`0.3-alpha`) — Serviços Declarativos e Controle do `komad`

- Externalizar a tabela de serviços do código Rust para
  `/system/config/koma/services/*.toml` (binário, args, dependências,
  readiness, restart, logs, env, shutdown) com validação estrita sem derrubar o
  PID 1.
- Completar os comandos essenciais do `komasys` via `/run/koma/komad.sock`:
  `status [serviço]`, `start <serviço>`, `stop <serviço>` e
  `restart <serviço>` (mantendo logs em arquivo direto em
  `/system/data/logs`).

---

## 5. Fase 4 (`0.4-alpha`) — Usuários, Permissões e Login Completo em Modo Texto

- Gerenciamento de contas locais (`/etc/passwd`, `/etc/shadow`, `/etc/group`),
  elevação de privilégio (`sudo`/`doas`), criação de usuário não-root, login
  funcional nos TTYs sem `systemd`, hostname, timezone e layout de teclado.
- Execução segura de `koma space` por usuário comum.

---

## 6. Fase 5 (`0.99-beta`) — ISO Live e Instalador em Modo Texto

- ISO híbrida UEFI com suporte a `non-free-firmware`.
- Instalador TUI em modo texto: seleção de disco, particionamento GPT
  (`KOMA-ESP` + `KOMA-ROOT`), instalação da base via `apt`/`dpkg`, GRUB e
  provisionamento inicial (usuário, senha, hostname, fuso, teclado).

---

## 7. Fase 6 (`27-rc1` → `Koma 27`) — Ambiente Gráfico & Desktop

- Gerenciamento de sessão sem `systemd`: `elogind` + `greetd` no `tty1`
  (mantendo `tty2`..`tty6` e serial em texto), ambiente desktop padrão XFCE,
  áudio com PipeWire + WirePlumber.

---

## 8. Backlog sem fase fixa

- Testes de falha de energia no QEMU durante `apt`/`dpkg` e recuperação com
  `dpkg --configure -a`.
- Integração opcional do `koma space` na sessão gráfica.

---

## 9. Gates de qualidade

### 9.1. Por sessão de código

- `./scripts/docker-dev.sh static` (ou `./tests/run.sh static` no host);
- o gate cobre fmt, check, clippy, test, `bash -n`, `git diff --check` e
  `shellcheck`.

### 9.2. Por build de kernel

- artefatos completos e hashes consistentes;
- módulos assinados e catálogo não vazio;
- `./tests/run.sh artifacts <build-id>` verde;
- config efetiva sem watchdog.

### 9.3. Por entrega de sistema

- imagem GPT válida;
- boot OVMF/GRUB até `komad`;
- E2E de space, disco, estado, udev, userland e rede verdes;
- nenhum `[FAIL]`, kernel panic ou aviso de overlayfs nos logs seriais.

---

## 10. Riscos transversais

| Risco | Mitigação |
| --- | --- |
| Carregar lógica antiga do `komaos-lab` | Fase 1 removeu explicitamente `unlock`, seed, `System Space` e upgrade próprio; revisão de referências antes de fechar a fase. |
| Divergência entre initramfs e imagem | Ambos reutilizam a mesma árvore `mvp-initramfs/`. |
| Kernel e módulos de builds diferentes | Catálogo por Build ID e validação por `vermagic`/assinatura. |
| `systemd` voltar como init | `komad` é o PID 1 por contrato; pinos entram na Fase 2B. |
| Perda de configuração em upgrade | Fase 2 trata `conffiles` e `/system/config` explicitamente. |
| `apt` quebrar symlinks da raiz | Validar layout e `dpkg --verify` na Fase 2C. |
| Firmware ausente no hardware real | Catálogo completo empacotado na imagem e testado no E2E de rede. |

---

## 11. Referências

- [ARQUITETURA](ARQUITETURA.md) — especificação técnica atual e modelo alvo de
  empacotamento.
- Repositório histórico `komaos-lab` — referência de migração somente leitura;
  não é fonte de verdade deste repositório.
