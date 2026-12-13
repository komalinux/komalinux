# Koma OS

Koma OS é uma distribuição Linux com **kernel próprio**, **`komad` como PID 1**
e organização canônica em `/linux` (base do sistema), `/system` (configuração,
estado e dados) e `/home` (usuários).

> **Estágio atual:** `0.1-alpha`. A **Fase 1** e a **Fase 2A** (pacotes `.deb`
> dos binários Rust) estão concluídas. O próximo passo é a **Fase 2B**
> (`koma-base` e `koma-kernel`). Ainda não há instalador, ISO live ou ambiente
> gráfico, e este repositório não distribui imagens ou pacotes prontos.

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

> **Não há `.img`, `.deb`, ISO ou instalador para download público nesta
> etapa.** Todos os artefatos são gerados localmente pelos scripts acima; o
> repositório remoto (GitHub Pages/Releases) entra apenas na Fase 2D.

---

## Estado atual

| Elemento | Implementação |
| --- | --- |
| Base | Debian recortado pelos scripts de build |
| Kernel | `6.18.64-koma.<N>`, módulos `.ko.zst` assinados X.509 |
| PID 1 | `komad` estático (`musl`) |
| Serviços | `systemd-udevd`, `dbus`, `iwd`, `NetworkManager`, `tty1`..`tty6` |
| Logs | `/system/data/logs/<serviço>/current.log`, rotação por tamanho |
| IPC | `/run/koma/komad.sock` (JSON por linha) |
| CLI | `komasys status` e `komasys builds` |
| Isolamento | `koma space` com OverlayFS e namespaces |
| Testes | `koma-selftest` + suites QEMU via `tests/run.sh` |
| Pacotes `.deb` | `komad`, `koma`, `komasys`, `koma-tests` via `make deb` (Fase 2A) |
| Imagem | GPT `KOMA-ESP` (FAT32) + `KOMA-ROOT` (ext4), OVMF/GRUB2 |
| `/etc` | construído na imagem a partir de `src/userland/etc` |

Ainda **não** fazem parte do estado atual: `koma-base` e `koma-kernel` (Fase 2B),
imagem montada via `apt`/`dpkg` (Fase 2C), definições de serviço externalizadas,
`komasys` com controle de serviços (`start`/`stop`/`restart`), ISO live,
instalador e ambiente gráfico.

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
/usr   -> /linux/resources    /etc -> /system/config
/bin   -> /linux/resources/bin  /var -> /system/data
/sbin  -> /linux/resources/bin  /srv -> /system/data
/lib   -> /linux/resources/lib  /tmp -> /system/temp
/lib64 -> /linux/resources/lib  /boot -> /linux/boot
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
./scripts/docker-dev.sh disk "$BUILD_ID"
./scripts/docker-dev.sh deb
./scripts/docker-dev.sh e2e "$BUILD_ID"
```

`./scripts/docker-dev.sh all` executa a validação estática, os artefatos, o
initramfs e todos os E2E em sequência. Depois de alterar o `Dockerfile`, rode
`./scripts/docker-dev.sh image` para reconstruir a imagem.

O container usa `/dev/kvm` quando disponível. Sem KVM, o QEMU cai para TCG,
que funciona, mas é mais lento.

### Atalhos com Make

O `Makefile` na raiz agrupa o fluxo completo em poucos alvos. Por padrão ele usa
o container de desenvolvimento; use `HOST=1` para rodar direto no host.

```bash
make check   # validação estática (fmt, check, clippy, test, shell)
make build   # kernel + artefatos + initramfs + imagem GPT
make prepare # recompila crates + initramfs, reaproveitando o kernel atual
make disk    # refaz só a imagem GPT a partir da initramfs atual
make rebuild # crates + initramfs + imagem GPT, sem rebuild do kernel
make deb     # pacotes .deb dos binários Rust (PKG=<nome> para um só)
make test    # suítes E2E no QEMU
make run     # boot interativo no host (após make build ou make rebuild)
make all     # check + build + test
make hooks   # instala o pre-commit local em .git/hooks
```

Para alterações em `komad`, `komasys`, `koma`, `koma-selftest` ou `koma-common`,
use `make rebuild`: ele valida os artefatos, recompila os crates, recria a
initramfs e a imagem GPT sem recompilar o kernel. Use `make build` apenas quando
o kernel ou sua configuração mudarem. `make prepare` e `make disk` permitem
executar apenas uma das etapas.

`make deb` compila os binários Rust e gera `koma`, `komad`, `komasys` e
`koma-tests` em `build/output/debs`, com revisão Debian automática (`-1`, `-2`,
...). Use `make deb PKG=koma` para gerar apenas um pacote.

`make release-name` imprime o nome-base da release configurada em
`config/release.env`; use `OUT=build/output EXT=.img` para obter um caminho de
artefato que não sobrescreve builds do mesmo dia.

`make build` imprime o Build ID gerado e já valida os artefatos, prepara o
initramfs e cria a imagem GPT. Sem `BUILD_ID`, `make test` e `make run` usam a
última build completa em `build/output`. Para escolher uma build:

```bash
make test BUILD_ID=6.18.64-koma.2
make run BUILD_ID=6.18.64-koma.2
```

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
# koma-0.1-alpha-20261210
./scripts/lib/release-name.sh
# koma-0.1-alpha-20261210.img, sem sobrescrever builds do dia
./scripts/lib/release-name.sh build/output .img
# koma-0.1 (com KOMA_STAGE=release)
make release-name
```

`make build` e `make disk` gravam a imagem como
`build/output/<build-id>/koma-<versao>-<estagio>-<data>.img`, sem sobrescrever
imagens anteriores do mesmo dia. O link estável `koma-disk.img` no diretório da
build sempre aponta para a última imagem gerada; é esse caminho que
`make run` e `tests/manual/run-qemu.sh` usam por padrão. Defina
`KOMA_DISK_IMAGE` para escolher um destino próprio.

`make rebuild` não altera `KOMA_VERSION` nem cria novo Build ID de kernel: ele
reaproveita o kernel atual, recompila os crates e regenera initramfs e imagem
com a data do dia (`koma-0.1-alpha-YYYYMMDD.img`, com sufixo `-vN` em caso de
colisão). Para um novo Build ID de kernel, use `make build`.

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
`binutils`, `shellcheck`, e das ferramentas de kernel:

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

### Kernel

```bash
./scripts/docker-dev.sh build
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
VM ao final. Eles rodam em sequência: space, disk-boot, state, udev, userland e
network.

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
