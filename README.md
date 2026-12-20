# Koma OS

Koma OS é uma distribuição Linux experimental para `x86_64`, com **kernel
próprio**, **`komad` como PID 1** e uma organização de sistema simples e
explicável:

- `/linux` — base do sistema (kernel, bibliotecas e programas);
- `/system` — configuração, estado, logs e dados persistentes;
- `/home` — arquivos dos usuários.

O Koma não usa `systemd`: o `komad` supervisiona os serviços do sistema, e o
gerenciamento de pacotes é feito com `apt` e `dpkg` normalmente. O sistema é
administrado em modo texto e usa console serial/TTYs.

> **Status atual: `0.3-alpha`.** É um sistema em desenvolvimento e testes.
> Boot, rede, pacotes, serviços básicos e isolamento com `koma space` já
> funcionam. Ainda **não há** ambiente gráfico, instalador ou ISO live.

---

## Download e uso

As imagens são publicadas em [GitHub Releases](https://github.com/komalinux/komalinux/releases).
O arquivo de imagem tem nome no formato:

```text
koma-0.3-alpha-YYYYMMDD.img.zst
```

A imagem é uma imagem de disco GPT (`KOMA-ESP` + `KOMA-ROOT`) pronta para
placa/VM com firmware UEFI. Ela vem comprimida com `zstd`.

### 1. Descompactar

```bash
zstd -d koma-0.3-alpha-YYYYMMDD.img.zst -o koma-0.3-alpha-YYYYMMDD.img
```

### 2. Iniciar no QEMU

É necessário ter QEMU e OVMF (UEFI). Os caminhos do OVMF variam conforme a
distribuição; ajuste se necessário:

```bash
cp /usr/share/OVMF/OVMF_VARS_4M.fd /tmp/koma-ovmf-vars.fd

qemu-system-x86_64 \
  -enable-kvm -m 1024M -smp 2 \
  -display none -monitor none -serial stdio \
  -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
  -drive if=pflash,format=raw,file=/tmp/koma-ovmf-vars.fd \
  -drive file=koma-0.3-alpha-YYYYMMDD.img,if=virtio,format=raw
```

Sem KVM disponível, remova `-enable-kvm` (o QEMU usará emulação por software).

### 3. Gravar em disco ou pendrive

Também é possível gravar a imagem descompactada em um disco ou pendrive e
iniciar em hardware real com UEFI. Use `dd`, Etcher, Rufus ou ferramenta
equivalente:

```bash
sudo dd if=koma-0.3-alpha-YYYYMMDD.img of=/dev/sdX bs=4M status=progress conv=fsync
```

> **Atenção:** substitua `/dev/sdX` pelo dispositivo correto. A gravação apaga
> todo o conteúdo do destino.

### Primeiro acesso

No console serial ou nos TTYs, entre com a conta provisória de testes:

```text
usuário: koma
senha:   koma
```

O usuário `koma` tem `sudo`. Essa conta é temporária e existe para testes e
avaliação da distribuição; não use uma imagem alpha como sistema principal nem
a exponha diretamente na internet.

---

## O que tem na imagem

- Kernel Linux `6.18.69-koma` com módulos assinados.
- `komad` como PID 1, com supervisão de serviços e logs em texto.
- `systemd-udevd` + `kmod` para gerenciamento de dispositivos e módulos.
- Rede com D-Bus, `iwd` e NetworkManager (`nmcli`/`iwctl` disponíveis).
- `apt`/`dpkg` com repositório Koma via HTTPS e repositório Debian para
  bibliotecas e utilitários.
- Ferramentas de disco (`cfdisk`, `mkfs.ext4`, `mkfs.fat`, `fsck`, `mount`).
- `koma space`: ambientes isolados com OverlayFS e namespaces.
- Firmware de rede e suporte a Wi-Fi/Ethernet comum.

### Serviços e administração

O `komad` expõe uma interface simples pelo socket `/run/koma/komad.sock`. A CLI
`komasys` consulta o estado do sistema:

```bash
komasys status   # build ativa, builds instaladas e módulos carregados
komasys builds   # lista as builds instaladas
```

Para pacotes, use o `apt` normalmente:

```bash
sudo apt update
sudo apt install <pacote>
```

### `koma space`

O `koma space` permite criar ambientes isolados para executar programas ou
testar alterações sem modificar o sistema principal:

```bash
koma space create dev
koma space shell dev
koma space run dev <comando> [argumentos...]
koma space list
koma space rm dev
```

---

## Organização do sistema

```text
/
├── linux/                 # base do sistema
│   ├── boot/              # kernel, initramfs e ponto de montagem da ESP
│   ├── config/            # configuração de udev e do Koma
│   └── resources/         # bibliotecas, programas e dados do sistema (/usr)
├── system/                # dados persistentes
│   ├── config/            # configuração (/etc)
│   ├── data/              # dados e estado (/var e /srv)
│   ├── spaces/            # koma space
│   └── temp/              # tmpfs para /tmp
└── home/                  # usuários
```

Os caminhos tradicionais do Linux continuam funcionando por meio de links
simbólicos:

```text
/usr -> /linux/resources     /etc -> /system/config
/bin -> /linux/resources/bin /var -> /system/data
/sbin -> /linux/resources/sbin
/lib -> /linux/resources/lib
/lib64 -> /linux/resources/lib64
/boot -> /linux/boot         /tmp -> /system/temp
```

As builds de kernel ficam registradas em `/system/data/koma/builds/` e podem
ser selecionadas no menu do GRUB. Os logs dos serviços ficam em
`/system/data/logs/`.

---

## Desenvolvimento

Para compilar a distribuição e gerar uma imagem local, são necessários Docker ou
Podman (recomendado) e espaço em disco para os artefatos em `build/` e `target/`.

```bash
git clone https://github.com/komalinux/komalinux.git
cd komalinux

./scripts/docker-dev.sh image    # constrói o ambiente de desenvolvimento
./scripts/docker-dev.sh build    # compila o kernel e imprime o Build ID

BUILD_ID=6.18.69-koma.1          # use o Build ID impresso pelo build
./scripts/docker-dev.sh prepare "$BUILD_ID"
./scripts/docker-dev.sh disk "$BUILD_ID"
./scripts/docker-dev.sh e2e "$BUILD_ID"
```

O build imprime o Build ID (por exemplo `6.18.69-koma.1`) e gera a imagem em:

```text
build/output/<build-id>/koma-0.3-alpha-YYYYMMDD.img
build/output/<build-id>/koma-0.3-alpha-YYYYMMDD.img.zst
build/output/<build-id>/koma-disk.img -> última imagem gerada
```

### Comandos úteis

```bash
make check          # validação estática (fmt, check, clippy, test, shell)
make build          # kernel + userland + imagem
make rebuild        # recompila sem refazer o kernel
make disk           # refaz a imagem com o rootfs atual
make test           # testes E2E no QEMU
make test-packages  # valida os pacotes .deb
make run            # boot interativo da última imagem
```

Por padrão, os alvos do `Makefile` usam o container de desenvolvimento; use
`HOST=1` para rodar diretamente no host com as dependências instaladas.

Para inspecionar uma imagem já gerada pelo container sem rodar o build de novo:

```bash
KOMA_PREBUILT=1 ./tests/manual/run-qemu.sh <build-id>
```

### Testes

Os testes E2E sobem imagens reais no QEMU com OVMF/GRUB e verificam boot,
`komad` como PID 1, TTYs, logs, udev/módulos, rede, `koma space` e operações
`apt`/`dpkg`.

---

## Documentação

- [Arquitetura](docs/ARQUITETURA.md) — layout, boot, serviços, segurança e
  detalhes técnicos.
- [Fases e roadmap](docs/FASES.md) — próximos passos do projeto.
- [Releases](docs/RELEASES.md) — versionamento, imagens e repositório APT.
- [Uso manual e testes](tests/manual/README.md) — roteiro de inspeção e QEMU
  manual.

---

## Estrutura do repositório

```text
komad/          PID 1, supervisão de serviços, udev, rede, logs e socket
koma/           CLI e implementação do koma space
komasys/        CLI administrativa do sistema
koma-common/    biblioteca compartilhada entre os componentes Rust
koma-selftest/  testes de integração executados na imagem
config/         versões fixadas e identidade da release
src/            configuração do kernel e arquivos de /etc da imagem
scripts/        build do kernel, userland, initramfs, imagem e publicação
tests/          validação de artefatos, E2E e uso manual
docs/           arquitetura, fases e releases
```

---

## Licença

Apache License 2.0. Veja [LICENSE](LICENSE).
