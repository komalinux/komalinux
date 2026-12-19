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
| Pacotes `koma-base` e `koma-kernel` | Concluído (2B) | `scripts/build-debs.sh`, `scripts/build-kernel-deb.sh`, `tests/packages/run.sh` |
| Imagem montada via `apt`/`dpkg` | Concluída (2C) | `scripts/build-apt-repo.sh`, `scripts/build-rootfs.sh`, `tests/e2e/test-qemu-apt.sh` |
| Repositório remoto em GitHub Pages (Releases para imagens) | Concluída (2D) | `.github/workflows/release.yml`, `scripts/build-publish-repo.sh`, `scripts/upload-kernel-release.sh` (configuração inicial do GitHub pendente) |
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

# 2. kernel (gera o Build ID; contador por versão em build/cache/build-counters/<KERNEL_VERSION>)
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

O contador de Build ID é por versão de kernel
(`build/cache/build-counters/<KERNEL_VERSION>`): uma versão nova começa em
`koma.1` e uma versão existente continua sua própria sequência. O antigo
arquivo global `build/cache/build-counter` não é mais lido nem escrito; builds
já existentes em `build/output` continuam servindo de piso para evitar
colisões. Para
trocar de kernel, edite `KERNEL_VERSION` em `config/versions.env` e rode
`make build` (ou `scripts/build-kernel.sh`); a versão nova gera `koma.1`,
enquanto builds antigas preservam a numeração. O contador só avança depois de
um build bem-sucedido e builds explícitas (`<versão>-koma.<N>` ou segundo
argumento) não podem regredir o estado da versão.

---

## 3. Fase 2 (`0.2-alpha`) — Integração Debian (`apt`/`dpkg`), `koma-base` e Repositório de Pacotes (2A/2B/2C/2D concluídas)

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

Na 2A, `make deb` gera os quatro pacotes Rust; desde a 2B, o mesmo alvo também
gera `koma-base`. `make deb PKG=<nome>` gera apenas um pacote. Os binários são
compilados para `x86_64-unknown-linux-musl`; cada `DEBIAN/control` declara
`Package`, `Version`, `Architecture: amd64`, `Maintainer`, `Description`,
`Installed-Size` e `Depends` quando aplicável (os binários atuais são estáticos
e não declaram dependências).

`koma-common` é uma biblioteca interna linkada estaticamente em `komad` e
`koma-selftest`; não gera `.deb` próprio.

**Critério de aceite 2A (atendido):** gerar os 4 `.deb` no diretório de build e
validar metadados e conteúdo com `dpkg-deb -I` e `dpkg-deb -c`.

### 3.2. Fase 2B — Pacotes de Sistema (`koma-base` e `koma-kernel`) (Concluída)

O script `scripts/build-debs.sh` também gera `koma-base` com a identidade e as
políticas do sistema (na 2B, `koma-base_0.1~alpha-1_all.deb`; desde a 2C,
`koma-base_0.2~alpha-1_all.deb`):

- `/etc/os-release` (`ID=koma`, `VERSION_ID`, `PRETTY_NAME` e `VERSION`
  derivados de `config/release.env`) e `/etc/issue` exibindo a versão humana
  (`0.1-alpha` na 2B, `0.2-alpha` desde a 2C);
- scripts mantenedores (`preinst`/`postrm`) com `dpkg-divert` idempotente para
  assumir `/etc/os-release` e `/etc/issue` sobre `base-files` do Debian,
  desviando o original para `.distrib`; a restauração ocorre apenas em
  `remove`/`purge`;
- `/etc/apt/preferences.d/koma-pins` bloqueando (`Pin-Priority: -1`)
  `systemd`, `systemd-sysv` e `libpam-systemd`;
- fontes APT em deb822: `/etc/apt/sources.list.d/debian.sources` com
  `DEBIAN_SUITE` de `config/versions.env` e
  `/etc/apt/sources.list.d/koma.sources` apontando para
  `file:///system/data/koma/repo` com `Enabled: no` na 2B até o repositório
  local da 2C existir; a 2C removeu `Enabled: no` e adicionou `Signed-By` com a
  chave embutida (na 2C em `/etc/apt/keyrings/koma.gpg`, substituída na 2D por
  `/linux/resources/share/keyrings/koma-archive-keyring.gpg`);
- helper compartilhado `/linux/resources/bin/koma-grub-menu` e a biblioteca
  POSIX `/linux/resources/lib/koma/grub-menu.sh`. O helper fica no `koma-base`
  para que múltiplos kernels possam coexistir sem conflito de arquivo.

A forma `0.1~alpha-1` apareceu somente no campo `Version:` do
`DEBIAN/control` durante a 2B; desde a 2C o campo usa `0.2~alpha-1`. Nomes de
release, `/etc/os-release` e `/etc/issue` continuam usando a forma humana
`0.2-alpha`. A distribuição acompanha o marco (`KOMA_VERSION=0.2`).

O script `scripts/build-kernel-deb.sh` gera o pacote versionado
`koma-kernel-6.18.64-koma.<N>_6.18.64-koma.<N>-1_amd64.deb` (com o Build ID
completo) e o metapacote `koma-kernel`, usando os artefatos assinados de
`build/output/<build-id>`:

- payload imutável em `/linux/boot/kernel/<build-id>/` (`vmlinuz`,
  `initramfs.cpio.zst`, `signing_key.x509`, `manifest.json` e
  `manifest.json.sig`); apenas o initramfs comprimido com `zstd -19` é
  empacotado, sem o `cpio` cru;
- módulos `.ko.zst` em `/linux/resources/lib/modules/<build-id>/`;
- `postinst` que registra o build ativo em
  `/system/data/koma/builds/<build-id>/` por symlinks para `/linux` (sem copiar
  payload para `/var`), grava `/system/data/koma/active-build` e regenera
  `/system/data/koma/boot/grub.cfg` chamando `koma-grub-menu`;
- `postrm` que remove o registro e regenera o menu apenas em `remove`/`purge`.

Os pacotes são validados por `tests/packages/run.sh` (metadados, conteúdo,
`sh -n` dos maintainer scripts, ausência de payload em `/var`/`/system`,
versão humana versus Debian, chave APT embutida e `koma.sources` habilitado).

**Critério de aceite 2B (atendido):** `make deb` gera `koma-base`;
`make kernel-deb` gera o kernel versionado e o metapacote; `make test-packages`
valida metadados e maintainer scripts com `dpkg-deb -I`/`-e`, confirma o payload
em `/linux` e a ausência de kernel em `/var` ou `/system`.

```bash
make deb
make kernel-deb BUILD_ID=<build-id>   # ou sem BUILD_ID para a última build
make test-packages
```

### 3.3. Fase 2C — Montagem da Imagem via `apt`/`dpkg` e Testes E2E Locais (Marco `0.2-alpha`) (Concluída)

- `scripts/build-apt-repo.sh` gera um repositório APT estático local em
  `build/output/repo` (`Packages`, `Packages.gz`, `Release`,
  `Release.gpg`/`InRelease`), com `Suite: koma`, `Component: main` e assinatura
  pela chave de teste local. Na 2C a chave pública era embutida pelo
  `koma-base` em `/etc/apt/keyrings/koma.gpg` (substituída na 2D por
  `/linux/resources/share/keyrings/koma-archive-keyring.gpg`); a privada fica
  em `build/cache` e não é versionada. O `koma.sources` passa a apontar para
  `file:///system/data/koma/repo` com `Signed-By` e sem `Enabled: no`.
- `scripts/build-rootfs.sh` usa `mmdebstrap` (`minbase`, Debian `trixie`,
  `main` + `non-free-firmware`) e uma lista explícita de pacotes de runtime:
  udev, kmod, D-Bus, iwd, NetworkManager, sudo, util-linux, e2fsprogs, fdisk,
  dosfstools, CA, openssl e firmware. `systemd-standalone-sysusers` satisfaz a
  dependência do udev; `systemd`, `systemd-sysv` e `libpam-systemd` permanecem
  ausentes.
- O rootfs é convertido para o layout canônico `/linux`, `/system` e `/home`
  por `scripts/lib/rootfs-canonicalize.sh`, executado **depois** do
  `mmdebstrap` para que o cleanup interno do `apt` não siga os symlinks
  absolutos no host. `/usr`, `/etc` e `/var` viram symlinks; `/var` mapeia em
  `/system/data`; `/etc/udev` e `/etc/ssl` viram symlinks para
  `/linux/config/udev` e `/linux/resources/lib/ssl`; `/bin`, `/sbin`, `/lib` e
  `/lib64` apontam para os mesmos destinos de `/usr`, eliminando o aviso
  `Unmerged usr` do `apt`/`dpkg`; binários de `/usr/sbin` continuam expostos em
  `/linux/resources/bin` para o `komad`.
- A identidade da imagem é fixada em `/system/config/hostname` (`koma`) e
  `/system/config/hosts` (`127.0.0.1 localhost`, `127.0.1.1 koma`), e o `komad`
  aplica o hostname persistente no kernel via `sethostname()` durante o boot.
- O usuário `koma` usa `/bin/bash` e pertence aos grupos `wheel` e `sudo`; o
  shell do console serial inicia em `/bin/bash` com sessão e terminal
  controlador próprios (`setsid` + `TIOCSCTTY`), habilitando histórico,
  autocompletar e `koma space shell` sem o aviso `Cannot set tty process group`.
- Os pacotes Koma são instalados via `apt`/`dpkg` a partir do repositório local
  no `scripts/lib/rootfs-customize.sh`. `koma-base` é instalado primeiro; o
  kernel usa `KOMA_SKIP_GRUB_UPDATE=1` e o menu é renderizado depois por
  `build-disk-image.sh` com o UUID real da raiz. `KOMA_TEST_IMAGE=1` inclui
  `koma-tests`; a imagem de produção não contém `koma-selftest`.
- `scripts/build-disk-image.sh` usa o rootfs APT por padrão
  (`KOMA_ROOTFS_APT=1`); `KOMA_ROOTFS_APT=0` mantém o caminho legado com a
  árvore do initramfs para depuração. O cache do rootfs fica em
  `build/cache/rootfs/<uid>/<hash>` e é reutilizado entre imagens.
- `tests/e2e/test-qemu-apt.sh` cobre o repositório assinado, `apt update`,
  `apt install`/`remove`/`install` de `koma-tests`, `apt upgrade`,
  `dpkg --verify`, os symlinks canônicos e a ausência de `systemd`.
- `KOMA_VERSION=0.2` e a imagem `koma-0.2-alpha-YYYYMMDD.img` foram gerados.

**Critério de aceite 2C (atendido):**
- [x] repositório APT local assinado com `Suite: koma` e `Component: main`;
- [x] imagem `koma-0.2-alpha-20261213.img` no diretório da build;
- [x] `apt install`, `apt remove`, `apt upgrade` e `dpkg --verify` sem quebrar
      os symlinks da raiz e sem `systemd`;
- [x] `koma-tests` instalado apenas no rootfs de imagem de teste (a raiz de
      produção não contém `koma-selftest`);
- [x] toda a suíte E2E verde no QEMU, incluindo `test-qemu-apt`.

```bash
make deb
make kernel-deb BUILD_ID=<build-id>
make repo
make rootfs BUILD_ID=<build-id>   # opcional: build-disk-image.sh reaproveita o cache
make disk BUILD_ID=<build-id>
make test BUILD_ID=<build-id>
```

### 3.4. Fase 2D — Repositório Remoto e Atualização pela Internet (Concluída; publicação inicial depende do GitHub)

O APT trata o campo `Filename` do `Packages` como caminho relativo à raiz do
repositório, não como URL absoluta. Por isso, o desenho de separar "metadados
no GitHub Pages + `.deb` no GitHub Releases" não funciona sem um
proxy/redirect. A 2D adota o caminho mais simples e verificável para
`0.2-alpha`:

- **repositório completo no GitHub Pages**: `dists/`, `pool/` e `.nojekyll`
  publicados juntos como artefato do GitHub Actions
  (`upload-pages-artifact` + `deploy-pages`), preservando o layout gerado por
  `scripts/build-apt-repo.sh`. Não é usada branch `gh-pages`;
- **um único repositório Git** (`komalinux`) nesta etapa. A separação em um
  repositório `koma-packages`, domínio próprio (`repo.komalinux.org`), R2, VPS
  ou CDN fica adiada para depois da primeira ISO;
- **URL inicial do Pages**: `https://komalinux.github.io/komalinux/`,
  configurável em `KOMA_REPO_URL` para permitir migração futura sem refatorar o
  build;
- **GitHub Releases** para imagens de disco, ISO e arquivamento de `.deb` de
  kernel, não como origem do `pool` do APT. Hoje o maior `.deb` (kernel) tem
  ~41,8 MiB (~43,8 MB decimais), após empacotar apenas `initramfs.cpio.zst`
  com `zstd -19` (~28,3 MiB) e remover o `cpio` cru (~78,6 MiB / ~82,5 MB
  antes); o Pages limita 100 MB por arquivo e 1 GiB por site. O fallback para repo *flat*/CDN/VPS fica documentado para quando o
  volume ou a banda (100 GB/mês em limite soft) justificarem.

Escopo:

- **perfis de build do `koma-base`** via `KOMA_REPO_PROFILE=local|release`:
  - `local`: chave pública de teste e `URIs: file:///system/data/koma/repo`;
  - `release`: chave pública oficial e `URIs: https://komalinux.github.io/komalinux/`;
- **caminho único da chave nos dois perfis**:
  - no pacote: `/linux/resources/share/keyrings/koma-archive-keyring.gpg`;
  - no sistema: `/usr/share/keyrings/koma-archive-keyring.gpg` (via
    `/usr -> /linux/resources`);
  - `Signed-By: /usr/share/keyrings/koma-archive-keyring.gpg` no
    `koma.sources`;
  - testes locais continuam usando o fluxo normal do `apt` e o mesmo caminho
    de chave, mudando apenas o material da chave (teste) e a URI (`file://`);
- **chave oficial dedicada ao repositório**: pública versionada no repositório
  (ou exportada da chave importada no CI) e privada apenas em GitHub
  Secrets/Environment `production` protegido; passphrase opcional em Secret.
  A chave privada nunca entra no Git;
- **compilação do kernel continua local**: `make build` compila e
  `make kernel-deb` empacota o kernel em `koma-kernel-<build-id>` e no
  metapacote `koma-kernel`. Na 2D o CI não compila kernel;
- **fluxo de release**: o kernel `.deb` (pacote versionado + metapacote) é
  anexado como asset de um GitHub Release em rascunho. A publicação no Pages
  ocorre por `push` na branch `release/apt` (merge do PR vindo da `main`) ou
  por `workflow_dispatch` manual: o workflow procura a Release publicada mais
  recente com os dois assets do kernel, baixa esses `.deb`, compila os cinco
  pacotes Koma a partir da branch no perfil `release`, monta o repositório
  curado do zero, assina com a chave oficial e publica no Pages. A imagem de
  disco é gerada localmente e anexada ao mesmo Release pelo helper `gh` (o CI
  não recompila kernel nem monta a imagem). Publicar uma Release não dispara o
  workflow;
- **permissões do workflow**: `contents: read` para baixar os assets do
  Release; `pages: write` + `id-token: write` no job do Pages; o workflow
  precisa estar na branch padrão (para `workflow_dispatch`) e na `release/apt`
  (para o gatilho de `push`);
- **curadoria do repositório publicado**: publicar apenas a última revisão de
  cada pacote Koma e **um único kernel** (o da release atual). O sistema já
  instalado mantém o kernel anterior localmente para fallback; kernels antigos
  ficam arquivados como assets de Release, não no `pool/` do Pages. Validar
  que o metapacote `koma-kernel` depende exatamente do kernel versionado
  publicado e que `koma-base` foi gerado no perfil `release`. `koma-tests` pode
  ser publicado no Pages (pequeno) para o E2E remoto, mas nunca é instalado na
  imagem de produção. Tamanho esperado do repo publicado: ~43–44 MiB (um kernel
  de ~41,8 MiB + última revisão dos demais);
- **bootstrap do rootfs no perfil `release`**: durante a montagem da imagem, o
  repositório local temporário deve ser assinado com a mesma chave do perfil
  (oficial) e usado por um `sources.list.d` temporário. O repo e a fonte
  temporários são removidos antes de fechar a imagem; a imagem de produção
  mantém apenas o `koma.sources` HTTPS e não inclui `/system/data/koma/repo`;
- **retenção local do kernel**: manter kernel ativo + 1 anterior por meio de
  `/system/data/koma/active-build` e `/system/data/koma/previous-build`. O
  `postinst` do kernel grava `previous-build` ao trocar a build ativa (sem
  rotacionar em reinstalação da mesma build), o `postrm` recalcula o estado e
  um helper gera `/etc/apt/apt.conf.d/01koma-kernel-retention` com
  `APT::NeverAutoRemove` para os pacotes retidos (regex ancorada e com pontos
  escapados). Em chroot, ignorar `uname -r` do host; em estado ausente ou
  inconsistente, proteger todas as builds instaladas; referências a builds
  removidas são descartadas. Não há bloqueio `prerm`: remoção explícita pelo
  administrador continua possível. O `rootfs-customize.sh` deve definir
  `active-build` deterministicamente para o build primário no chroot;
- **Pages/CDN e assinatura**: gerar `InRelease` e `Release.gpg`, incluir
  `.nojekyll`; o workflow atual gera o repositório do zero e não reaproveita o
  `pool/` antigo (`--previous-repo` permanece disponível apenas para
  publicações locais/manuais). O E2E remoto deve fazer polling/retry até o novo
  `InRelease` ficar visível;
- **E2E remoto no QEMU com rede**: imagem de perfil `release`, `apt update`,
  `apt upgrade` e instalação real de pacote baixado pela internet, validando
  assinatura, kernel ativo preservado, builds antigas ainda presentes no GRUB
  e boot após a atualização.

Fora do escopo da 2D (fase posterior/beta/rc): repositório `koma-packages`,
domínio próprio, canais múltiplos `stable`/`testing`, rotação automatizada de
chaves, CDN/object storage/R2/VPS e política formal de retenção/snapshot. Não é
necessário criar uma "2E" para fechar `0.2-alpha`; a engenharia oficial de
release pode amadurecer depois.

**Implementação entregue:**

- `scripts/lib/apt-key.sh` com chave de teste local e chave oficial release
  (pública versionada em `config/koma-archive-keyring.gpg` ou exportada no CI,
  privada em `KOMA_GPG_PRIVATE_KEY`/`KOMA_GPG_PRIVATE_KEY_FILE` e passphrase
  opcional `KOMA_GPG_PASSPHRASE`);
- `scripts/build-debs.sh` com `KOMA_REPO_PROFILE=local|release`,
  `KOMA_REPO_URL`, keyring em
  `/linux/resources/share/keyrings/koma-archive-keyring.gpg`,
  `Signed-By: /usr/share/keyrings/koma-archive-keyring.gpg`, validações de
  perfil e helpers de GRUB/retenção;
- `scripts/build-apt-repo.sh` nos dois perfis, com `.nojekyll` e assinatura
  `InRelease`/`Release.gpg`;
- `scripts/build-publish-repo.sh` para curadoria (última versão/revisão dos
  cinco pacotes Koma + 1 kernel + metapacote correspondente), validação do
  `koma-base` release e opção local/manual `--previous-repo` (não usada pelo
  workflow);
- `scripts/upload-kernel-release.sh` (usa `gh`, tag de distribuição
  `v<release-name>` sem prefixo `koma-`, não Build ID; cria/atualiza Release em
  rascunho apontando para o commit atual, falha em tag/Release publicada, anexa
  `.deb` do kernel e imagem opcional da mesma release, `--publish`);
- `.github/workflows/release.yml` (`push` em `release/apt` e
  `workflow_dispatch` manual, checkout da `release/apt`, seleção da Release
  publicada mais recente com um kernel versionado + metapacote correspondente,
  recompilação dos cinco pacotes Koma, geração do repo curado do zero,
  `contents: read` no build, `pages: write` + `id-token: write` no deploy,
  environment `production` para secrets);
- `scripts/build-rootfs.sh` + `scripts/lib/rootfs-customize.sh` com bootstrap
  local temporário assinado pela chave do perfil, remoção no perfil `release`
  de `/system/data/koma/repo` e da fonte temporária, `active-build`
  determinístico no chroot e chave acessível em `/usr/share/keyrings` antes da
  canonicalização;
- `scripts/koma-kernel-retention.sh` (POSIX) + `postinst`/`postrm` do kernel
  (`active-build` + `previous-build`, reinstalação idempotente, fail-safe,
  `APT::NeverAutoRemove` com regex ancorada/escapada, sem `prerm`);
- `tests/packages/run.sh` com fixtures local/release, retenção e maintainer
  scripts; `koma-selftest` atualizado; `tests/e2e/test-qemu-apt-remote.sh`
  opt-in com polling de `InRelease`/`Release.gpg` e boot duplo.

Configuração inicial no GitHub e comandos de publicação estão no
[README](../README.md) e em `docs/ARQUITETURA.md` §10.4: Pages com
Source=GitHub Actions, branch `release/apt` protegida com PR vindo da `main`
e permitida no environment `github-pages`, environment `production` protegido
com secrets `KOMA_GPG_PRIVATE_KEY` e `KOMA_GPG_PASSPHRASE` opcional, chave
pública em `config/koma-archive-keyring.gpg` e workflow presente na branch
padrão e na `release/apt`.

**Critério de aceite 2D:** na VM QEMU com rede habilitada e `koma.sources`
apontando para o repositório HTTPS, executar `apt update` e `apt upgrade`
baixando e instalando pacotes reais pela internet, com assinatura válida,
kernel ativo preservado, builds antigas ainda presentes no GRUB e o sistema
bootando normalmente após a atualização. O fluxo está implementado e validado
localmente nos perfis `local`/`release` com fixture de chave e no E2E `apt`
local; a execução contra o Pages real fica pendente da configuração inicial do
GitHub e do primeiro Release publicado
(`KOMA_E2E_REMOTE=1 tests/e2e/test-qemu-apt-remote.sh`).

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

### 9.3. Por entrega de empacotamento

- `make deb` e `make kernel-deb` geram todos os pacotes;
- `make repo` gera e assina o repositório APT local;
- `make publish-repo` gera o repositório curado/assinado do perfil `release`
  (valida `koma-base` HTTPS/chave oficial e um único kernel + metapacote);
- `make test-packages` valida metadados, conteúdo, maintainer scripts, perfis
  local/release com fixture, retenção de kernel e o contrato de
  identidade/políticas do `koma-base`;
- nenhum payload de kernel em `/var` ou `/system`.

### 9.4. Por entrega de sistema

- imagem GPT válida (`koma-0.2-alpha-YYYYMMDD.img`);
- boot OVMF/GRUB até `komad`, com rootfs montado via `apt`/`dpkg`;
- E2E de space, disco, estado, udev, userland, rede e apt verdes;
- `dpkg --verify` sem erros e `systemd` ausente da imagem;
- nenhum `[FAIL]`, kernel panic ou aviso de overlayfs nos logs seriais.

---

## 10. Riscos transversais

| Risco | Mitigação |
| --- | --- |
| Carregar lógica antiga do `komaos-lab` | Fase 1 removeu explicitamente `unlock`, seed, `System Space` e upgrade próprio; revisão de referências antes de fechar a fase. |
| Divergência entre initramfs e imagem | O kernel package carrega o initramfs da build; o rootfs do disco é montado por `apt`/`dpkg` e validado por `dpkg --verify`. |
| Kernel e módulos de builds diferentes | Catálogo por Build ID e validação por `vermagic`/assinatura. |
| `systemd` voltar como init | `komad` é o PID 1 por contrato; pinos `-1` são entregues pelo `koma-base` e o E2E apt confirma que `systemd` não foi instalado. |
| Perda de configuração em upgrade | `koma-base` trata `/etc/os-release`, `/etc/issue`, fontes APT, pinos e sudo; o E2E apt cobre install/remove/upgrade. |
| `apt` quebrar symlinks da raiz | `rootfs-canonicalize.sh` aplica o layout antes da primeira operação de pacote; `dpkg --verify` e `test-qemu-apt` validam os symlinks. |
| Docker bloquear user namespaces | O container usa `mmdebstrap --mode=root` como root do container; o host usa `--mode=unshare`. Nenhum privilégio de host é exigido. |
| Firmware ausente no hardware real | Catálogo completo empacotado na imagem e testado no E2E de rede. |

---

## 11. Referências

- [ARQUITETURA](ARQUITETURA.md) — especificação técnica atual e modelo alvo de
  empacotamento.
- Repositório histórico `komaos-lab` — referência de migração somente leitura;
  não é fonte de verdade deste repositório.
