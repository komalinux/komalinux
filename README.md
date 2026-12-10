# Koma OS

Koma OS é uma distribuição Linux com **kernel próprio**, **`komad` como PID 1**
e organização canônica em `/linux` (base do sistema), `/system` (configuração,
estado e dados) e `/home` (usuários).

Este repositório (`komalinux`) inicia a **Fase 1 — Migração limpa e base
funcional mínima**: apenas o necessário para compilar o kernel, montar o
userland e a imagem GPT, iniciar no QEMU e validar o fluxo básico.

> **Especificação:** [docs/ARQUITETURA.md](docs/ARQUITETURA.md)  
> **Fases e próximos passos:** [docs/FASES.md](docs/FASES.md)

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
| Imagem | GPT `KOMA-ESP` (FAT32) + `KOMA-ROOT` (ext4), OVMF/GRUB2 |
| `/etc` | construído na imagem a partir de `src/userland/etc` |

Ainda **não** fazem parte desta fase: `apt`/`dpkg`, `koma-base`, kernel `.deb`,
definições de serviço externalizadas, `komasys start/stop/logs/kernel/diag`,
ISO live, instalador e ambiente gráfico.

### O que foi descartado do repositório antigo

- `/linux` somente leitura, `unlock`/`lock` e arquivos de estado associados;
- `seed-on-missing` e `src/userland/defaults/`;
- `System Space` e `/system/services`;
- gerenciador de pacotes/upgrade atômico próprio, repositório mock e testes de
  upgrade/kexec;
- scripts experimentais antigos.

`/system/data` foi mantido exatamente como está implementado no código e nos
testes. A migração para `/system/state` fica para uma fase futura.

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
./scripts/docker-dev.sh e2e "$BUILD_ID"
```

`./scripts/docker-dev.sh all` executa a validação estática, os artefatos, o
initramfs e todos os E2E em sequência. Depois de alterar o `Dockerfile`, rode
`./scripts/docker-dev.sh image` para reconstruir a imagem.

O container usa `/dev/kvm` quando disponível. Sem KVM, o QEMU cai para TCG,
que funciona, mas é mais lento.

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
config/         versões fixadas do kernel, userland e rede
src/kernel/     fragmento de configuração do kernel
src/userland/   /etc construído na imagem (sem seed em runtime)
scripts/        build do kernel, userland, initramfs e imagem
tests/          validação de artefatos, E2E QEMU e execução manual
docs/           arquitetura e fases
```

---

## Licença

Apache License 2.0. Veja [LICENSE](LICENSE).
