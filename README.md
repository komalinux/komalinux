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
koma space run <nome> <comando> [args...]
koma space list
koma space rm <nome>
```

---

## Build e validação

### Dependências do host

Além de `cargo`, `rustup` com target `x86_64-unknown-linux-musl`, `busybox`,
`cpio`, `zstd`, `curl`, `openssl`, `python3` (com `cryptography`), o build do
kernel requer `make`, `gcc`, `flex`, `bison`, `bc`, `perl`, `libelf-dev` e
`libssl-dev`. Para a imagem e o QEMU:

```text
qemu-system-x86_64  ovmf  grub-efi-amd64-bin  grub2-common
sgdisk  dosfstools  e2fsprogs  mtools  fakeroot  blkid
```

### 1. Validação estática

```bash
cargo check --workspace
cargo test --workspace
bash -n scripts/*.sh scripts/lib/*.sh tests/artifacts/*.sh tests/e2e/*.sh tests/manual/*.sh
```

### 2. Kernel

```bash
./scripts/build-kernel.sh
# o script imprime o Build ID, por exemplo: 6.18.64-koma.1
```

### 3. Artefatos da build

```bash
BUILD_ID=6.18.64-koma.1
./tests/artifacts/run.sh "build/output/$BUILD_ID"
```

### 4. Initramfs e imagem GPT

```bash
./scripts/build-initramfs.sh "$BUILD_ID"
./scripts/build-disk-image.sh "$BUILD_ID"
```

### 5. Testes E2E no QEMU

```bash
./tests/e2e/test-qemu-disk-boot.sh "$BUILD_ID"
./tests/e2e/test-qemu-state.sh "$BUILD_ID"
./tests/e2e/test-qemu-udev.sh "$BUILD_ID"
./tests/e2e/test-qemu-userland.sh "$BUILD_ID"
./tests/e2e/test-qemu-network.sh "$BUILD_ID"
```

### 6. Boot interativo

```bash
./tests/manual/run-qemu.sh "$BUILD_ID"
# ou: ./tests/manual/run-qemu.sh --initramfs "$BUILD_ID"
```

O console serial aparece no terminal. A conta provisória é `koma` com senha
`koma`; `sudo` está disponível para validação.

---

## Estrutura do repositório

```text
komad/          PID 1, supervisor, udev/rede/TTYs, logs, socket, koma space
komasys/        CLI administrativa sobre o socket
koma/           koma space (OverlayFS + namespaces)
src/kernel/     fragmento de configuração do kernel
src/userland/   /etc construído na imagem (sem seed em runtime)
scripts/        build do kernel, userland, initramfs e imagem
tests/          validação de artefatos, E2E QEMU e execução manual
docs/           arquitetura e fases
```

---

## Licença

Apache License 2.0. Veja [LICENSE](LICENSE).
