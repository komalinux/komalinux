# Koma OS

Koma OS é uma distribuição Linux com **kernel próprio**, **`komad` como PID 1**
e organização canônica em `/linux` (base do sistema), `/system` (configuração,
estado e dados) e `/home` (usuários).

> **Estágio atual:** `0.2-alpha`. A **Fase 1**, a **Fase 2A** (pacotes `.deb`
> dos binários Rust), a **Fase 2B** (`koma-base` e `koma-kernel`), a **Fase 2C**
> (repositório APT local e imagem montada via `apt`/`dpkg`) e a **Fase 2D**
> (perfis local/release, retenção de kernel, repositório HTTPS no GitHub Pages,
> workflow de release e helper `gh`) estão implementadas. A primeira
> publicação ainda depende de configurar Pages, Environment `production` e
> Secrets no GitHub. Ainda não há instalador, ISO live ou ambiente gráfico.

Este repositório (`komalinux`) compila o kernel, monta o userland e a imagem
GPT, inicia no QEMU e valida o fluxo completo com `komad` como PID 1.

> **Especificação:** [docs/ARQUITETURA.md](docs/ARQUITETURA.md)  
> **Fases e próximos passos:** [docs/FASES.md](docs/FASES.md)

---

## Começando

Pré-requisitos: Docker ou Podman. O build do kernel, do userland e da imagem
GPT ocupa vários gigabytes em `build/` e `target/`; reserve espaço em disco
antes do primeiro build.

```bash
git clone https://github.com/komalinux/komalinux.git
cd komalinux
./scripts/docker-dev.sh image   # constrói o ambiente de desenvolvimento
./scripts/docker-dev.sh static  # fmt, check, clippy, test, bash -n, shellcheck
./scripts/docker-dev.sh build   # kernel + initramfs + imagem GPT; imprime o Build ID
```

Use o Build ID impresso pelo build (por exemplo `6.18.64-koma.1`) para preparar,
gerar a imagem e rodar os testes E2E:

```bash
BUILD_ID=6.18.64-koma.1
./scripts/docker-dev.sh prepare "$BUILD_ID"
./scripts/docker-dev.sh disk "$BUILD_ID"
./scripts/docker-dev.sh e2e "$BUILD_ID"
```

Para inspecionar o sistema no host, o QEMU pode reutilizar os artefatos gerados
no container:

```bash
KOMA_PREBUILT=1 ./tests/manual/run-qemu.sh "$BUILD_ID"
```

> Os artefatos de kernel/imagem são gerados localmente e anexados a um GitHub
> Release pelo helper `scripts/upload-kernel-release.sh`; o repositório APT é
> publicado no GitHub Pages pelo workflow `.github/workflows/release.yml`.
> Ainda não há ISO nem instalador para download público.

---

## Estado atual

| Elemento | Implementação |
| --- | --- |
| Base | Debian trixie via `mmdebstrap`/`apt`, convertida para `/linux`, `/system` e `/home` |
| Kernel | `6.18.64-koma.<N>`, módulos `.ko.zst` assinados X.509 |
| PID 1 | `komad` estático (`musl`) |
| Serviços | `systemd-udevd`, `dbus`, `iwd`, `NetworkManager`, `tty1`..`tty6` |
| Logs | `/system/data/logs/<serviço>/current.log`, rotação por tamanho |
| IPC | `/run/koma/komad.sock` (JSON por linha) |
| CLI | `komasys status` e `komasys builds` |
| Isolamento | `koma space` com OverlayFS e namespaces |
| Testes | `koma-selftest` + suites QEMU via `tests/run.sh` (inclui `test-qemu-apt`; remoto opt-in `test-qemu-apt-remote`) |
| Pacotes `.deb` | `koma-base`, `komad`, `koma`, `komasys`, `koma-tests` via `make deb`; kernel via `make kernel-deb` |
| Repositório APT | perfis `local` (chave de teste, `file://`) e `release` (chave oficial, HTTPS); `make repo` local e `make publish-repo` curado/assinado para o Pages |
| Imagem | GPT `KOMA-ESP` (FAT32) + `KOMA-ROOT` (ext4), `apt`/`dpkg` administrando `/linux/resources` e `/system/config` |
| `/etc` | `/system/config`, com `koma.sources` habilitado e keyring em `/usr/share/keyrings/koma-archive-keyring.gpg` (pacote em `/linux/resources/share/keyrings/koma-archive-keyring.gpg`) |
| Retenção de kernel | `/system/data/koma/{active-build,previous-build}` + helper `koma-kernel-retention` gerando `APT::NeverAutoRemove` |
| Publicação | `.github/workflows/release.yml` (Pages via Actions artifact), `scripts/build-publish-repo.sh`, `scripts/upload-kernel-release.sh` |

Ainda **não** fazem parte do estado atual: definições de serviço
externalizadas, `komasys` com controle de serviços (`start`/`stop`/`restart`),
ISO live, instalador e ambiente gráfico.

### O que foi descartado do repositório antigo

- `/linux` somente leitura, `unlock`/`lock` e arquivos de estado associados;
- `seed-on-missing` e `src/userland/defaults/`;
- `System Space` e `/system/services`;
- gerenciador de pacotes/upgrade atômico próprio, repositório mock e testes de
  upgrade/kexec;
- scripts experimentais antigos.

`/system/data` é o armazenamento persistente definitivo de estado, logs, caches
e dados. Não existe `/system/state` nem migração planejada: o layout canônico é
`/linux`, `/system` e `/home`.

---

## Hierarquia canônica

```text
/
├── linux/                       # base do sistema (rw)
│   ├── boot/                    # kernel, initramfs, ESP
│   ├── config/                  # koma/, udev/
│   └── resources/               # /usr
├── system/                      # persistente (rw)
│   ├── config/                  # /etc
│   ├── data/                    # /var e /srv
│   ├── spaces/                  # koma space
│   └── temp/                    # /tmp (tmpfs)
└── home/                        # usuários
```

```text
/usr   -> /linux/resources        /etc -> /system/config
/bin   -> /linux/resources/bin     /var -> /system/data
/sbin  -> /linux/resources/sbin    /srv -> /system/data
/lib   -> /linux/resources/lib     /tmp -> /system/temp
/lib64 -> /linux/resources/lib64   /boot -> /linux/boot
/var/run -> /run
```

---

## CLI administrativa

```text
komasys status     # build ativa, builds instaladas, módulos carregados
komasys builds     # lista apenas as builds instaladas
```

O `komasys` fala com o `komad` pelo socket `/run/koma/komad.sock`. Ele **não**
instala pacotes e não possui `unlock`, `upgrade` ou `rollback`.

O `koma space` oferece isolamento opcional:

```text
koma space create <nome>
koma space shell <nome> [--create]
koma space add <caminho-local> [nome]
koma space run <nome> <comando> [args...]
koma space list
koma space rm <nome>
```

---

## Ambiente de desenvolvimento

### Docker (recomendado)

O host precisa apenas de Docker ou Podman. O build do kernel, userland,
initramfs, imagem GPT, testes E2E e verificações estáticas rodam no container.

```bash
./scripts/docker-dev.sh image       # constrói a imagem de desenvolvimento
./scripts/docker-dev.sh static      # fmt, check, clippy, test, bash -n, shellcheck
./scripts/docker-dev.sh build       # compila o kernel e imprime o Build ID
./scripts/docker-dev.sh prepare "$BUILD_ID"
./scripts/docker-dev.sh deb
./scripts/docker-dev.sh kernel-deb "$BUILD_ID"
./scripts/docker-dev.sh repo        # repositório APT local assinado
./scripts/docker-dev.sh rootfs "$BUILD_ID"
./scripts/docker-dev.sh disk "$BUILD_ID"
./scripts/docker-dev.sh e2e "$BUILD_ID"
./scripts/docker-dev.sh publish-repo --build-id "$BUILD_ID"   # repo release para Pages
./scripts/docker-dev.sh upload-release --tag "$TAG" --build-id "$BUILD_ID" --image "$IMAGE"
```

`./scripts/docker-dev.sh all` executa a validação estática, os artefatos, o
initramfs e todos os E2E em sequência. Depois de alterar o `Dockerfile`, rode
`./scripts/docker-dev.sh image` para reconstruir a imagem.

O rootfs da Fase 2C usa `mmdebstrap`. No host, o script usa
`mmdebstrap --mode=unshare`; no container, o passo roda como root do container
com `--mode=root`, porque o perfil seccomp padrão do Docker bloqueia user
namespaces. Não é necessário root no host nem container privilegiado.

O container usa `/dev/kvm` quando disponível. Sem KVM, o QEMU cai para TCG,
que funciona, mas é mais lento.

### Atalhos com Make

O `Makefile` na raiz agrupa o fluxo completo em poucos alvos. Por padrão ele usa
o container de desenvolvimento; use `HOST=1` para rodar direto no host.

```bash
make check   # validação estática (fmt, check, clippy, test, shell)
make build   # kernel + artefatos + pacotes + repo APT + rootfs + imagem GPT
make prepare # recompila crates + initramfs, reaproveitando o kernel atual
make deb     # koma-base + pacotes .deb dos binários Rust (PKG=<nome>)
make kernel-deb # kernel versionado + metapacote (BUILD_ID=<id> opcional)
make repo    # repositório APT local assinado a partir dos .deb
make rootfs  # rootfs Debian da Fase 2C (reaproveita cache)
make disk    # refaz só a imagem GPT (repo + rootfs apt + initramfs atual)
make rebuild # crates + pacotes + repo + rootfs + imagem GPT, sem kernel
make test-packages # valida os .deb de make deb/kernel-deb e perfis local/release
make publish-repo # gera o repositório release curado/assinado para o Pages
make upload-kernel-release TAG=... [BUILD_ID=... IMAGE=... PUBLISH=1]
make test    # suítes E2E no QEMU (inclui test-qemu-apt; remoto é opt-in)
make test-remote # E2E remoto opt-in contra o Pages publicado
make run     # boot interativo no host (após make build ou make rebuild)
make all     # check + build + test
make hooks   # instala o pre-commit local em .git/hooks
```

Para alterações em `komad`, `komasys`, `koma`, `koma-selftest` ou `koma-common`,
use `make rebuild`: ele valida os artefatos, recompila os crates, recria os
pacotes, o repositório, o rootfs e a imagem GPT sem recompilar o kernel. Use
`make build` apenas quando o kernel ou sua configuração mudarem. `make prepare`,
`make repo`, `make rootfs` e `make disk` permitem executar apenas uma das etapas.

`make deb` compila os binários Rust e gera `koma-base`, `koma`, `komad`,
`komasys` e `koma-tests` em `build/output/debs`, com revisão Debian automática
(`-1`, `-2`, ...). `koma-base` usa `KOMA_VERSION`/`KOMA_STAGE` de
`config/release.env`, revisão fixa `-1` e o perfil `KOMA_REPO_PROFILE=local`
(padrão) ou `release`:

- `local`: chave pública de teste e `URIs: file:///system/data/koma/repo`;
- `release`: chave pública oficial e `URIs: https://komalinux.github.io/komalinux/`
  (configurável em `KOMA_REPO_URL`).

Nos dois perfis a chave fica em
`/linux/resources/share/keyrings/koma-archive-keyring.gpg` no pacote (visível
como `/usr/share/keyrings/koma-archive-keyring.gpg`) e o `koma.sources` usa
`Signed-By: /usr/share/keyrings/koma-archive-keyring.gpg`. Use
`make deb PKG=koma` para gerar apenas um pacote. `make kernel-deb` gera o pacote
versionado do kernel e o metapacote `koma-kernel`; o pacote leva apenas
`initramfs.cpio.zst` (comprimido com `zstd -19`, ~28,3 MiB), sem o `cpio` cru,
resultando em ~41,8 MiB no `.deb` atual; `make repo` indexa e assina o
repositório local; `make test-packages` valida todos os `.deb` gerados, os dois
perfis com chaves de fixture e o helper de retenção do kernel.

A chave GPG de teste local fica em `build/cache` (fora do Git). A chave oficial
de release é configurada conforme a seção de publicação abaixo; a chave privada
nunca entra no repositório.

`make release-name` imprime o nome-base da release configurada em
`config/release.env`; use `OUT=build/output EXT=.img` para obter um caminho de
artefato que não sobrescreve builds do mesmo dia.

`make build` imprime o Build ID gerado e já valida os artefatos, prepara o
initramfs, gera os `.deb`, o repositório, o rootfs e cria a imagem GPT com o
nome da release (por exemplo `koma-0.2-alpha-YYYYMMDD.img`). Sem `BUILD_ID`,
`make test` e `make run` usam a última build completa em `build/output`. Para
escolher uma build:

```bash
make test BUILD_ID=6.18.64-koma.2
make run BUILD_ID=6.18.64-koma.2
```

Imagens de teste recebem `koma-tests` quando `KOMA_TEST_IMAGE=1`; os alvos E2E
fazem isso automaticamente. A raiz ext4 de produção gerada por `make build` não
inclui `koma-selftest`; o initramfs de stage 1 ainda o carrega para testes em
memória.

### Versionamento e releases

Os cinco crates (`koma`, `komad`, `komasys`, `koma-selftest` e `koma-common`)
mantêm versões SemVer independentes. O pre-commit chama
`scripts/hooks/pre-commit.sh`, que executa em ordem alfabética os hooks de
`scripts/hooks/pre-commit/`. Se o código de um crate mudar sem que a linha
`version` do respectivo `Cargo.toml` esteja no staging, o hook incrementa o
patch (ou usa a versão digitada no terminal). Sem `/dev/tty`, o incremento de
patch é automático.

```bash
./scripts/install-hooks.sh   # ou: make hooks
```

`config/release.env` centraliza `KOMA_VERSION` e `KOMA_STAGE`. Os estágios
aceitos são `alpha`, `beta`, `rc1`/`rc2`/... e `release`:

```bash
# koma-0.2-alpha-20261210
./scripts/lib/release-name.sh
# koma-0.2-alpha-20261210.img, sem sobrescrever builds do dia
./scripts/lib/release-name.sh build/output .img
# koma-0.2 (com KOMA_STAGE=release)
make release-name
```

`make build` e `make disk` gravam a imagem como
`build/output/<build-id>/koma-<versao>-<estagio>-<data>.img`, sem sobrescrever
imagens anteriores do mesmo dia. O link estável `koma-disk.img` no diretório da
build sempre aponta para a última imagem gerada; é esse caminho que
`make run` e `tests/manual/run-qemu.sh` usam por padrão. Defina
`KOMA_DISK_IMAGE` para escolher um destino próprio.

`make rebuild` não altera `KOMA_VERSION` nem cria novo Build ID de kernel: ele
reaproveita o kernel atual, recompila os crates e regenera pacotes, repositório,
rootfs e imagem com a data do dia (`koma-0.2-alpha-YYYYMMDD.img`, com sufixo
`-vN` em caso de colisão). Para um novo Build ID de kernel, use `make build`.

### Build ID e contador do kernel

`config/versions.env` continua sendo a fonte única de `KERNEL_VERSION`, editada
manualmente. O contador de Build ID é **por versão de kernel**, armazenado em
`build/cache/build-counters/<KERNEL_VERSION>` (fora do Git) e guardando o
próximo número a usar:

- uma versão nova começa em `koma.1` (por exemplo `6.18.69-koma.1`);
- uma versão já existente continua a própria sequência, considerando também o
  maior `build/output/<versão>-koma.<N>` existente como piso;
- o antigo contador global `build/cache/build-counter` não é mais lido nem
  escrito e pode ser removido com segurança após os builds atuais já terem seus
  outputs em `build/output` (ou um estado próprio em `build-counters/`);
- após um build bem-sucedido, o próximo contador da versão é gravado como
  `max(estado_anterior, contador_usado + 1)`; build com falha ou diretório de
  saída já existente não avança o contador;
- builds explícitas continuam aceitas, por exemplo
  `./scripts/build-kernel.sh 6.18.69-koma.5` ou
  `./scripts/build-kernel.sh 6.18.69 5`, sempre com contador inteiro positivo e
  sem permitir regressão do estado da versão.

Fluxo manual para trocar de kernel:

```bash
# Edite config/versions.env e altere KERNEL_VERSION, por exemplo:
# KERNEL_VERSION=6.18.69
make build   # ou ./scripts/build-kernel.sh
# imprime [PASS] kernel-builder 6.18.69-koma.1
```

No estado atual (`6.18.64` com builds `.1`/`.2`/`.3` em `build/output`), a
próxima build de `6.18.64` é `6.18.64-koma.4`; builds de outras versões de
kernel não alteram essa sequência. Para testes isolados,
`scripts/build-kernel.sh` aceita `KOMA_BUILD_CACHE_DIR`,
`KOMA_BUILD_OUTPUT_DIR` e `KOMA_BUILD_SOURCE_DIR` no lugar de `build/cache`,
`build/output` e `build/kernel-source`.

### Publicação e releases (Fase 2D)

O repositório APT publicado fica em GitHub Pages, servido a partir de
`https://komalinux.github.io/komalinux/` (configurável em `KOMA_REPO_URL`). O
workflow `.github/workflows/release.yml` roda em `push` na branch `release/apt`
(merge do PR vindo da `main`) ou manualmente via `workflow_dispatch`. Ele faz
checkout da `release/apt`, procura a Release publicada mais recente (ordenada
por data) que tenha exatamente um pacote versionado
`koma-kernel-<build-id>` e o metapacote
`koma-kernel_<build-id>-1_all.deb` correspondente, baixa esses dois `.deb`,
recompila os cinco pacotes Koma (`koma-base`, `koma`, `komad`, `komasys` e
`koma-tests`) a partir da branch no perfil `release`, monta o repositório
curado do zero (última revisão de cada pacote + 1 kernel), assina
`Release.gpg`/`InRelease` com a chave oficial e publica `dists/`, `pool/` e
`.nojekyll` como artefato do Pages (`upload-pages-artifact` +
`deploy-pages`). O CI **não** compila kernel nem monta a imagem `.img`; uma
Release nova de kernel não dispara o workflow.

A tag do GitHub Release representa a **release da distribuição**, não o Build
ID do kernel: é o nome de `scripts/lib/release-name.sh` com o prefixo `koma-`
trocado por `v`. Exemplos:

| Release | Tag Git | Assets do Release |
| --- | --- | --- |
| `koma-0.2-alpha-20261218` | `v0.2-alpha-20261218` | `koma-kernel-<build-id>_*.deb`, `koma-kernel_<build-id>-1_all.deb`, `koma-0.2-alpha-20261218.img` |
| `koma-0.2-alpha-20261218-v2` | `v0.2-alpha-20261218-v2` | kernel da build correspondente + `koma-0.2-alpha-20261218-v2.img` |
| `koma-0.2` (`KOMA_STAGE=release`) | `v0.2` | kernel + `koma-0.2.img` |

Não há tag própria por build de kernel (`koma.2`, `koma.3`, ...); kernels
antigos ficam arquivados como assets das Releases antigas, fora do `pool/` do
Pages. A Release serve como arquivo dos `.deb` do kernel; a publicação no Pages
acontece pelo push/merge na `release/apt` ou por `workflow_dispatch` manual.

Configuração inicial no GitHub:

1. **Pages:** em *Settings → Pages → Build and deployment*, selecione
   **Source: GitHub Actions** (não usar branch `gh-pages`).
2. **Environment:** crie o environment `production` em
   *Settings → Environments* com as regras de proteção desejadas (por exemplo,
   exigir aprovação e restringir à branch padrão). O job de deploy usa o
   environment `github-pages`; em *Deployment branches and tags*, permita a
   branch `release/apt` (além de `main`/tags `v*` já existentes).
3. **Branch de publicação:** crie `release/apt` e proteja-a para exigir PR
   vindo da `main`, sem push direto nem force-push.
4. **Secrets:** em `production`, cadastre `KOMA_GPG_PRIVATE_KEY` com a chave
   privada ASCII-armored da chave oficial de assinatura do repositório e,
   opcionalmente, `KOMA_GPG_PASSPHRASE`. Nunca faça commit da chave privada.
5. **Chave pública:** versione a chave pública oficial em
   `config/koma-archive-keyring.gpg` (recomendado) ou deixe o workflow
   exportá-la da chave importada no CI. O fingerprint pode ser informado em
   `KOMA_GPG_FINGERPRINT`; se houver uma única chave no keyring, é derivado
   automaticamente.
6. **Workflow:** mantenha o arquivo na branch padrão (necessária para
   `workflow_dispatch`) e na `release/apt` (para o gatilho de `push`); ele já
   declara `contents: read` para baixar assets e `pages: write` +
   `id-token: write` no job do Pages.

Exemplo para gerar a chave oficial em um keyring temporário (fora do
repositório):

```bash
TMPGNUPG="$(mktemp -d)"; chmod 700 "$TMPGNUPG"
GNUPGHOME="$TMPGNUPG" gpg --batch --pinentry-mode loopback \
  --quick-generate-key "Koma OS Release Signing <release@komalinux.org>" rsa4096 sign 0
FPR="$(GNUPGHOME="$TMPGNUPG" gpg --batch --with-colons --list-keys |
  awk -F: '$1 == "fpr" { print $10; exit }')"
GNUPGHOME="$TMPGNUPG" gpg --batch --armor --export-secret-keys "$FPR" \
  > /tmp/koma-gpg-private.asc
GNUPGHOME="$TMPGNUPG" gpg --batch --export "$FPR" \
  > config/koma-archive-keyring.gpg
# Cadastre /tmp/koma-gpg-private.asc em KOMA_GPG_PRIVATE_KEY (environment production)
# e remova o arquivo privado depois de cadastrar o secret.
```

Fluxo local para publicar um Release e o repositório:

```bash
make build                                  # compila o kernel localmente
make kernel-deb BUILD_ID=<build-id>         # gera o kernel versionado + metapacote
make deb                                    # Rust + koma-base (perfil local por padrão)
BASE=$(./scripts/lib/release-name.sh)       # ex.: koma-0.2-alpha-20261218
TAG="v${BASE#koma-}"                        # ex.: v0.2-alpha-20261218
IMAGE="build/output/<build-id>/${BASE}.img"
./scripts/upload-kernel-release.sh --tag "$TAG" --build-id <build-id> \
  --image "$IMAGE"
# Revise e publique o draft no GitHub (ou use --publish).
# A Release publicada não dispara o Pages; faça merge/push na release/apt
# ou rode manualmente workflow_dispatch em Publish APT repository.
```

Sem `--tag`, o helper deriva a tag de `scripts/lib/release-name.sh` (com
prefixo `v`) e usa o próximo sufixo `-v2`, `-v3`, ... se a tag já estiver
ocupada por uma release/tag publicada. Com `--tag` explícito, uma colisão com
Release/tag já publicada falha com mensagem clara; um Release ainda em rascunho
com a mesma tag é atualizado (assets com `--clobber`, tag não é movida). O
helper cria o Release em rascunho apontando para o commit atual
(`--target $(git rev-parse HEAD)`) e anexa somente os assets do kernel
(`koma-kernel-<build-id>_*.deb` e `koma-kernel_<build-id>-1_all.deb`) e, se
informada, a imagem `.img` da mesma release.

Para gerar localmente o repositório curado com a chave oficial e testar o
perfil `release` (sem publicar), exporte a chave oficial em um keyring/prefil
próprio:

```bash
export KOMA_REPO_PROFILE=release
export KOMA_REPO_URL=https://komalinux.github.io/komalinux/
export KOMA_GPG_PRIVATE_KEY_FILE=/caminho/da/chave-privada.asc   # ou já importada em KOMA_APT_GNUPGHOME
make deb
make publish-repo BUILD_ID=<build-id>        # gera build/output/publish-repo
```

O `upload-kernel-release.sh` apenas cria/atualiza um Release em rascunho via
`gh` (verificando `gh auth status`) e anexa os `.deb` do kernel e, se pedido,
a imagem `.img`; use `--publish` para publicar. O E2E remoto é opt-in porque
depende do Pages já publicado:

```bash
KOMA_E2E_REMOTE=1 KOMA_REPO_URL=https://komalinux.github.io/komalinux/ \
  ./tests/e2e/test-qemu-apt-remote.sh <build-id>
# ou: make test-remote BUILD_ID=<build-id>
```

O teste remoto faz polling de `InRelease`/`Release.gpg`/`Packages` até a
assinatura e o pacote esperado ficarem visíveis, sobe uma imagem de perfil
`release` (bootstrap local temporário assinado com a chave oficial, removido
antes de fechar a imagem) e valida `apt update`, download/instalação real,
`apt upgrade`, kernel ativo preservado, builds antigas no GRUB e boot após o
upgrade.

O Pages/CDN pode manter o índice antigo em cache por cerca de 10 minutos. O
workflow atual gera o repositório do zero e não reaproveita o `pool/` antigo;
arquivos antigos não incluídos na nova publicação deixam de existir. Para
preservar arquivos antigos em publicações locais/manuais,
`scripts/build-publish-repo.sh` ainda aceita `--previous-repo`, mas o CI não
usa essa opção. Quando o volume ou a banda justificarem, o fallback documentado
é um repositório *flat*/CDN/VPS ou R2, mantendo o mesmo layout e
`KOMA_REPO_URL`.

### QEMU manual no host

Para testes manuais e inspeção do Koma, o QEMU pode rodar no host usando os
artefatos gerados pelo container:

```bash
KOMA_PREBUILT=1 ./tests/manual/run-qemu.sh "$BUILD_ID"
# ou:
KOMA_PREBUILT=1 ./tests/manual/run-qemu.sh --initramfs "$BUILD_ID"
```

Nesse modo o host só precisa de `qemu-system-x86_64` e OVMF. O script não
recompila nem recria a imagem; ele reutiliza o que foi gerado no Docker.

### Desenvolvimento nativo (opcional)

Sem container, o host precisa de `cargo`, `rustup` com target
`x86_64-unknown-linux-musl` e componentes `clippy`/`rustfmt`, `busybox`,
`cpio`, `zstd`, `curl`, `openssl`, `python3` (com `cryptography`), `kmod`,
`binutils`, `shellcheck`, `mmdebstrap`, `gnupg`, `gpgv`, `dpkg-dev` e
`apt-utils`, e das ferramentas de kernel:

```text
make gcc flex bison bc perl libelf-dev libssl-dev libncurses-dev
qemu-system-x86_64 ovmf grub-efi-amd64-bin grub2-common
sgdisk dosfstools e2fsprogs mtools fakeroot blkid
```

Nesse caso, os comandos de build podem ser executados diretamente no host:

```bash
./tests/run.sh static
./scripts/build-kernel.sh
BUILD_ID=6.18.64-koma.1
./tests/run.sh artifacts "$BUILD_ID"
./tests/run.sh prepare "$BUILD_ID"
./tests/run.sh e2e "$BUILD_ID"
```

### Validação estática

```bash
./tests/run.sh static
```

O runner executa `cargo fmt`, `cargo check`, `cargo clippy`, `cargo test`,
`bash -n`, `git diff --check` e `shellcheck`.

### Kernel e publicação

```bash
./scripts/docker-dev.sh build
./scripts/docker-dev.sh publish-repo --build-id <build-id>
./scripts/docker-dev.sh upload-release --tag <tag> --build-id <build-id> --image <img>
# o script imprime o Build ID, por exemplo: 6.18.64-koma.1
```

### Artefatos da build

```bash
BUILD_ID=6.18.64-koma.1
./scripts/docker-dev.sh artifacts "$BUILD_ID"
```

### Initramfs, imagem GPT e E2E

```bash
./scripts/docker-dev.sh prepare "$BUILD_ID"
./scripts/docker-dev.sh disk "$BUILD_ID"
./scripts/docker-dev.sh e2e "$BUILD_ID"
```

Os testes E2E usam `koma.selftest=<suite>` no kernel command line e encerram a
VM ao final. Eles rodam em sequência: space, disk-boot, state, udev, userland,
network e apt. O `test-qemu-apt` cobre `apt update/install/remove/upgrade`,
`dpkg --verify`, o repositório local assinado, os symlinks canônicos e a
ausência de `systemd`. O `test-qemu-apt-remote` é opt-in
(`KOMA_E2E_REMOTE=1`) e valida o repositório HTTPS publicado no Pages.

### Boot interativo

```bash
KOMA_PREBUILT=1 ./tests/manual/run-qemu.sh "$BUILD_ID"
```

O console serial aparece no terminal. A conta provisória é `koma` com senha
`koma`; `sudo` está disponível para validação.

---

## Estrutura do repositório

```text
Dockerfile      ambiente de desenvolvimento reproduzível
komad/          PID 1, supervisor, udev/rede/TTYs, logs, socket, koma space
koma-selftest/  binário de testes de integração executado no guest
komasys/        CLI administrativa sobre o socket
koma/           koma space (OverlayFS + namespaces)
koma-common/    biblioteca interna compartilhada por komad e koma-selftest
config/         versões fixadas do kernel/userland/rede e identidade de release
src/kernel/     fragmento de configuração do kernel
src/userland/   /etc construído na imagem (sem seed em runtime)
scripts/        build do kernel, userland, initramfs e imagem
tests/          validação de artefatos, E2E QEMU e execução manual
docs/           arquitetura e fases
```

---

## Licença

Apache License 2.0. Veja [LICENSE](LICENSE).
