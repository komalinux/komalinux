# Koma OS — Arquitetura Técnica

> **Fase:** 1 concluída; Fase 2 concluída (2A, 2B, 2C e 2D implementadas; a
> publicação inicial no GitHub depende da configuração de Pages, Environment e
> Secrets).
>
> **Escopo:** descrever o que já está implementado no `komalinux` nesta fase, as
> regras que os próximos trabalhos devem respeitar e o modelo alvo de
> empacotamento. Funcionalidades de fases futuras aparecem marcadas como
> **alvo** e não como comportamento atual.

---

## 1. Visão geral

O Koma OS é uma distribuição Linux que mantém o controle do que é próprio —
kernel, boot, PID 1, supervisão de serviços e identidade — e delega o userland
ao ecossistema Debian.

Nesta fase, o sistema já é capaz de:

- compilar um kernel Linux próprio com assinatura de módulos X.509;
- gerar um initramfs com userland selecionado;
- montar uma imagem de disco GPT (`KOMA-ESP` + `KOMA-ROOT`);
- iniciar por OVMF/GRUB2;
- executar o `komad` como PID 1;
- supervisionar `systemd-udevd`, `dbus`, `iwd`, `NetworkManager` e TTYs;
- manter logs rotativos por serviço;
- responder a comandos administrativos pelo socket `/run/koma/komad.sock`;
- oferecer isolamento opcional com `koma space` (OverlayFS + namespaces);
- instalar e atualizar pacotes pelo `apt`/`dpkg` a partir de um repositório
  APT local assinado (perfil `local`) ou remoto HTTPS no GitHub Pages (perfil
  `release`), com `/usr` em `/linux/resources` e `/etc` em `/system/config`;
- manter o kernel ativo e o anterior protegidos de `apt autoremove` e publicar
  pacotes/imagens via GitHub Releases e GitHub Pages.

O que ainda **não** faz parte desta fase:

- externalização das definições de serviço do `komad` em arquivos;
- `komasys start/stop/restart/logs`;
- ISO live, instalador e ambiente gráfico.

Esses itens estão descritos em [FASES.md](FASES.md) e, quando necessário, como
especificação alvo neste documento.

### 1.1. Princípios

1. **Sem compilação obrigatória no cliente.** Kernel, módulos e userland são
   entregues prontos.
2. **Catálogo completo de módulos.** O kernel entrega os módulos configurados,
   assinados e comprimidos com zstd; não há poda por hardware.
3. **`udev` + `kmod` nativos.** Não existe taxonomia própria de capabilities.
4. **Base previsível.** O layout canônico é `/linux`, `/system` e `/home`.
5. **Atomicidade por Build ID.** Kernel, initramfs e módulos de uma build não se
   misturam com os de outra.
6. **Confiança criptográfica.** Módulos são assinados com X.509 e o kernel usa
   `CONFIG_MODULE_SIG_FORCE=y`; o manifesto da build é assinado com Ed25519.
7. **`systemd` não é init.** O `komad` é o PID 1.
8. **Sem seed em runtime.** A configuração inicial é construída na imagem.

---

## 2. Hierarquia canônica

```text
/
├── linux/                       # base do sistema (rw)
│   ├── boot/                    # kernel, initramfs, ESP
│   ├── config/                  # configuração de fábrica
│   │   ├── koma/                # chaves e configuração do Koma
│   │   └── udev/                # regras e udev.conf
│   └── resources/               # /usr
│       ├── bin/
│       ├── lib/
│       ├── libexec/
│       └── share/
├── system/                      # persistente (rw)
│   ├── config/                  # /etc
│   ├── data/                    # /var e /srv
│   ├── spaces/                  # koma space
│   └── temp/                    # /tmp (tmpfs)
└── home/                        # dados dos usuários
```

Symlinks de compatibilidade:

```text
/usr    -> /linux/resources        /etc   -> /system/config
/bin    -> /linux/resources/bin     /var   -> /system/data
/sbin   -> /linux/resources/sbin    /srv   -> /system/data
/lib    -> /linux/resources/lib     /tmp   -> /system/temp
/lib64  -> /linux/resources/lib64   /boot  -> /linux/boot
```

`/bin`, `/sbin`, `/lib` e `/lib64` apontam para os mesmos inodes que
`/usr/bin`, `/usr/sbin`, `/usr/lib` e `/usr/lib64`. Sem esse alinhamento o
`apt`/`dpkg` do Debian emitem `Unmerged usr` e
`resolved to a different inode` em toda operação de pacote.

`/system/data` é o armazenamento persistente definitivo de estado, logs, caches
e dados. Não existe `/system/state` e não há migração planejada; qualquer
menção a esse caminho em documentos antigos é histórica.

### 2.1. `/linux`

`/linux` é a base do sistema e é montada em `rw`. Contém o kernel, o initramfs,
o userland Debian recortado pelos scripts de build, as bibliotecas, o firmware,
as regras `udev` e a configuração de fábrica.

Subdiretórios relevantes:

- `/linux/boot`: `vmlinuz`, `initramfs.cpio.zst`, `grub-stub.cfg`, o ponto de
  montagem da ESP em `/linux/boot/efi` e, a partir da Fase 2B, o payload
  imutável de cada kernel empacotado em `/linux/boot/kernel/<build-id>/`.
- `/linux/resources`: árvore equivalente a `/usr` (`bin`, `lib`, `libexec`,
  `share`).
- `/linux/config/udev`: `udev.conf`, `rules.d` e helpers.
- `/linux/config/koma`: chave de assinatura de módulos de fallback e arquivos de
  identidade do Koma.

### 2.2. `/system`

- `/system/config` (`/etc`): configuração persistente. No initramfs é criada a
  partir de `src/userland/etc`; na imagem de disco da 2C os arquivos são
  administrados pelo `dpkg` (base Debian + `koma-base`). Não há cópia
  automática em runtime.
- `/system/data` (`/var`, `/srv`): logs, caches, builds, estado de rede,
  `machine-id` do D-Bus e dados de serviços. O alias `/var/run -> /run` é
  obrigatório para clientes que ainda usam o caminho legado do soquete do
  system bus.
- `/system/spaces`: armazenamento dos `koma space`.
- `/system/temp` (`/tmp`): `tmpfs` montado em modo `1777,nosuid,nodev`.

O `komad` cria apenas o que é estritamente de runtime em `/system/config`
(notadamente `machine-id`, quando ausente) e os diretórios privados em
`/system/data/lib` exigidos por D-Bus, iwd e NetworkManager.

---

## 3. Kernel, boot e imagem

### 3.1. Kernel

O kernel padrão é `6.18.64` com `LOCALVERSION=-koma.<N>`, resultando no Build ID
`6.18.64-koma.<N>`. O contador `<N>` é por versão de kernel, guardado em
`build/cache/build-counters/<KERNEL_VERSION>`: uma versão nova começa em
`koma.1` e uma versão existente continua a própria sequência (com o maior build
já presente em `build/output/<versão>-koma.<N>` como piso). O antigo arquivo
global `build/cache/build-counter` não é mais lido nem escrito. O fragmento de
configuração vive em `src/kernel/base.config` e o script
`scripts/build-kernel.sh` garante, entre outros:

- `CONFIG_MODULES=y`, `CONFIG_MODULE_UNLOAD=y`;
- `CONFIG_MODULE_SIG=y`, `CONFIG_MODULE_SIG_FORCE=y`,
  `CONFIG_MODULE_SIG_SHA512=y`;
- suporte a zstd, OverlayFS, ext4, VFAT, virtio, e1000, ATA/PIIX;
- `CONFIG_KEXEC`/`CONFIG_KEXEC_FILE` como capacidade de recuperação e crash
  dump; o antigo mecanismo de upgrade via kexec não faz parte do Koma;
- suporte criptográfico exigido pela pilha de rede e pelos testes;
- watchdog desabilitado.

Cada build gera uma chave X.509 efêmera para assinar módulos e um par Ed25519
para assinar o manifesto Schema v2. O manifesto contém hashes de `vmlinuz`,
initramfs, certificado e arquivo de módulos, além da contagem total de módulos.

O pipeline não impõe limite artificial de tamanho para `vmlinuz`. O teste de
artefatos valida existência, hash, assinatura e config efetiva; o limite real de
boot é o espaço da ESP e da raiz, não um número fixo no teste.

### 3.2. Artefatos por Build ID

```text
build/output/<build-id>/
├── vmlinuz
├── manifest.json
├── manifest.json.sig
├── ed25519-public.pem
├── signing_key.x509
├── modules.tar.zst
├── modules/<build-id>/...
├── mvp-initramfs/            # árvore de userland
├── initramfs.cpio.zst        # único initramfs empacotado (zstd -19, ~28,3 MiB)
├── userland-manifest.json
├── userland-base-manifest.json
└── userland-firmware/        # stash de firmware para o disco
```

O initramfs de stage 1 continua sendo montado a partir de `mvp-initramfs/` e
comprimido com `zstd -19 -T0` em `initramfs.cpio.zst`; o kernel tem
`CONFIG_RD_ZSTD=y` e o boot direto (`-initrd`) usa esse arquivo. Apenas a forma
comprimida é mantida como artefato e empacotada; o `cpio` cru não é publicado
nem incluído no `.deb`. Desde a 2C, a imagem de disco usa um rootfs Debian
separado, produzido por `scripts/build-rootfs.sh` e administrado pelo `dpkg`; o
kernel package leva o initramfs comprimido da build. A árvore `mvp-initramfs/`
não é mais copiada para a raiz ext4 no modo APT.

### 3.3. Imagem GPT

`scripts/build-disk-image.sh` produz uma imagem GPT sem exigir root no host:

| Partição | Tipo | FS | Label | Conteúdo |
| --- | --- | --- | --- | --- |
| 1 | `EF00` | FAT32 | `KOMA-ESP` | `BOOTX64.EFI`, stub do GRUB |
| 2 | `8300` | ext4 | `KOMA-ROOT` | rootfs Debian com `dpkg`, repositório APT local e registro de builds |

A raiz ext4 é montada a partir do rootfs produzido por
`scripts/build-rootfs.sh` (Fase 2C). O script usa `mmdebstrap` com Debian
`trixie` minbase e uma lista explícita de pacotes de runtime, instala os
pacotes Koma pelo `apt` a partir de `build/output/repo` e converte a árvore para
o layout canônico com `scripts/lib/rootfs-canonicalize.sh`. O cache fica em
`build/cache/rootfs/<uid>/<hash>` e é reutilizado entre imagens. A variável
`KOMA_ROOTFS_APT=0` mantém o caminho legado baseado na árvore do initramfs para
depuração.

O stub do GRUB usa o UUID do sistema de arquivos raiz e carrega o menu em
`/system/data/koma/boot/grub.cfg`. O menu lista cada build instalada e aponta
para o registro em:

```text
/system/data/koma/builds/<build-id>/vmlinuz
/system/data/koma/builds/<build-id>/initramfs.cpio.zst
```

O `postinst` do kernel cria esses caminhos como symlinks para o payload
imutável em `/linux/boot/kernel/<build-id>/` e para os módulos em
`/linux/resources/lib/modules/<build-id>/`. Nenhum payload de kernel é copiado
para `/system/data`.

`KOMA-ESP` é montada somente leitura em `/linux/boot/efi`. `/linux` e `/system`
permanecem graváveis.

### 3.4. Fluxo de boot

1. OVMF executa `BOOTX64.EFI`.
2. O stub do GRUB carrega o menu persistente.
3. O kernel inicia com `root=UUID=<uuid> rootfstype=ext4 rdinit=/init`.
4. O `/init` do initramfs monta `KOMA-ROOT` em `/sysroot`, monta a ESP em
   `/sysroot/linux/boot/efi` (ro), monta `/system/temp` como tmpfs, move
   `/proc`, `/sys`, `/dev` e `/run` e executa
   `switch_root /sysroot /linux/resources/bin/komad`.
5. O `komad` assume como PID 1.

---

## 4. `komad` — PID 1 e supervisor

### 4.1. Binário

`komad` é um binário Rust estático (`x86_64-unknown-linux-musl`) instalado em
`/linux/resources/bin/komad`. Em `/linux/resources/bin/init` existe um symlink
para ele.

Os testes de integração vivem em um binário separado,
`/linux/resources/bin/koma-selftest`. O `komad` apenas interpreta
`koma.selftest=<suite>` no kernel command line e executa esse binário; o código
de teste não faz parte do PID 1. Desde a 2C, `koma-selftest` vem do pacote
`koma-tests`, instalado apenas quando `KOMA_TEST_IMAGE=1`; a raiz ext4 de
produção não o contém. O initramfs de stage 1 ainda carrega o binário para
testes em memória, mas o boot normal faz `switch_root` e usa a raiz do disco.

A imagem de desenvolvimento/teste atual inclui esse binário. A imagem de
produção não deve incluí-lo. Na próxima fase, o empacotamento Debian terá um
pacote `koma-tests`, instalado apenas em imagens de teste/CI; o binário poderá
ser movido para `/linux/resources/libexec/koma-selftest` nessa etapa.

### 4.2. Sequência de inicialização

1. Monta `/proc`, `/sys`, `/dev` (devtmpfs) e `/run` (tmpfs).
2. Monta `/dev/pts` e `/dev/shm`.
3. Valida a raiz definitiva (ext4) e monta `/system/temp`.
4. Valida `/etc -> /system/config`, gera `machine-id` se necessário e prepara os
   diretórios de estado de rede.
5. Inicializa o supervisor e os logs por serviço.
6. Instala handlers de desligamento.
7. Inicia `systemd-udevd` e dispara `udevadm trigger/settle`.
8. Inicia a pilha de rede e a supervisão dos TTYs.
9. Inicia o coletor de `dmesg` em `/system/data/logs/kernel/`.
10. Publica o socket `/run/koma/komad.sock`.
11. Em boot automatizado (`koma.selftest=`), executa
    `/linux/resources/bin/koma-selftest <suite>`; caso contrário, abre um shell
    serial de recuperação.

### 4.3. Serviços supervisionados

Nesta fase as definições vivem no código Rust (`komad/src/main.rs`). A
externalização para arquivos de configuração é uma melhoria futura, não um
requisito da Fase 1.

| Serviço | Binário | Ordem |
| --- | --- | --- |
| `komad` | o próprio PID 1 | — |
| `systemd-udevd` | `/linux/resources/lib/systemd/systemd-udevd` | inicialização |
| `dbus` | `/linux/resources/bin/dbus-daemon --system --nofork ...` | primeiro da rede |
| `iwd` | `/linux/resources/libexec/iwd` | após D-Bus |
| `NetworkManager` | `/linux/resources/bin/NetworkManager --no-daemon` | após iwd |
| `tty1`..`tty6` | `agetty` | após a rede |
| `kernel` | coletor de `/dev/kmsg` | após a rede |

O desligamento segue a ordem inversa: `NetworkManager`, `iwd`, `dbus`,
`systemd-udevd`, demais serviços.

### 4.4. Logs

Cada serviço escreve em `/system/data/logs/<serviço>/current.log`. Um symlink
`/system/data/logs/<serviço>.log` aponta para o arquivo atual.

A política é lida de `/system/config/koma/logs.toml`:

```toml
max_bytes = 1048576
retention = 3
```

Quando `current.log` atinge `max_bytes`, o supervisor rotaciona para
`current.log.1`, `.2`, ... e mantém apenas `retention` arquivos rotacionados.

### 4.5. Socket administrativo

`/run/koma/komad.sock` é um `UnixListener` que aceita uma linha JSON por
conexão. O único comando implementado nesta fase é:

```json
{"command":"status"}
```

A resposta contém:

```json
{
  "ok": true,
  "message": "status",
  "status": {
    "build_id": "6.18.64-koma.1",
    "installed_builds": ["6.18.64-koma.1"],
    "modules": ["..."]
  }
}
```

O `komasys` consome esse socket. Não há `upgrade`, `unlock`, `lock` ou
instalação de pacotes pelo socket.

---

## 5. `komasys` — CLI atual

Comandos implementados na Fase 1:

```text
komasys status
komasys builds
```

- `status`: mostra a build ativa, as builds instaladas e os módulos carregados.
- `builds`: lista apenas as builds instaladas.

Comandos como `start`, `stop`, `restart` e `logs` pertencem à próxima etapa de
refinamento do `komasys`. Comandos antigos como `unlock`, `upgrade` e
`rollback` são rejeitados com código de uso.

---

## 6. `koma space` — isolamento opcional

O `koma space` cria um ambiente com OverlayFS e namespaces de mount/PID.

Armazenamento:

```text
/system/spaces/<nome>/
├── metadata.json
├── upper/
└── work/
```

Camadas sobrepostas na entrada:

- `/linux/resources`;
- `/linux/config`;
- `/system/config`;
- `/system/data`;
- `/system/temp`.

Regras:

- `/home` é compartilhado (bind) quando existe;
- `/sys`, `/dev` e `/run` são compartilhados;
- `/linux/boot` é exposto somente leitura dentro do space;
- `/system/data/koma` é isolado para que o space não acesse o cache de builds
  do host;
- não é permitido criar ou entrar em um space a partir de outro space ativo.

Comandos:

```text
koma space create <nome>
koma space shell <nome> [--create]
koma space add <caminho-local>
koma space run <nome> <comando> [args...]
koma space list
koma space rm <nome>
```

O `space` é opcional. Ele não substitui `apt`/`dpkg` e não deve ser usado como
mecanismo de atualização do sistema.

---

## 7. Hardware, rede e TTYs

### 7.1. Descoberta de hardware

`systemd-udevd` e `udevadm` vêm do subconjunto empacotado do systemd; o `kmod`
fornece `modprobe`, `depmod`, `insmod`, `rmmod`, `lsmod` e `modinfo`. Os módulos
são `.ko.zst` assinados e organizados por Build ID em
`/linux/resources/lib/modules/<build-id>/`.

### 7.2. Rede

A pilha é composta por:

1. `dbus-daemon` como barramento de sistema;
2. `iwd` para Wi-Fi, comunicando-se por D-Bus;
3. `NetworkManager` para perfis, DHCP e configuração de interface.

Não há `systemd-networkd`, `wpa_supplicant`, `dhcpcd`, `dhclient`, `connman` ou
`netctl` concorrentes. O initramfs não configura endereço, rota ou DHCP; isso é
responsabilidade do `NetworkManager` já no sistema definitivo.

O `dbus-daemon-launch-helper` é instalado com modo `4754` e grupo `messagebus`,
permitindo a ativação de `org.freedesktop.nm_dispatcher`.

### 7.3. TTYs

O `komad` supervisiona `agetty` em `tty1`..`tty6`. Se um processo de login
termina, o supervisor o reinicia e registra o evento em
`/system/data/logs/tty<N>/current.log`.

---

## 8. Configuração, identidade e dados

### 8.1. `/etc` construído na imagem

`/etc` é o symlink persistente para `/system/config`. No initramfs, a
configuração inicial vem de `src/userland/etc` e é copiada para
`/system/config` durante `scripts/build-initramfs.sh`. Na imagem de disco da
Fase 2C, os arquivos são de propriedade do `dpkg`: a base Debian fornece
`passwd`, `group`, `shadow`, `gshadow`, `hostname`, `hosts`, `shells`,
`nsswitch.conf` e `pam.d/*`; o `koma-base` fornece `/etc/os-release`,
`/etc/issue`, as fontes e
pinos do APT, o keyring em `/usr/share/keyrings/koma-archive-keyring.gpg`
(pacote em `/linux/resources/share/keyrings/koma-archive-keyring.gpg`),
`/etc/koma/logs.toml` e `/etc/sudoers.d/koma`. Não existe cópia automática de
defaults nem reconciliação de contas em runtime.

Arquivos mínimos desta fase:

```text
/system/config/
├── passwd, group, shadow, gshadow
├── hostname, hosts, shells, nsswitch.conf
├── sudoers, sudoers.d/koma
├── apt/{sources.list.d,preferences.d,apt.conf.d}
├── koma/logs.toml
├── pam.d/{login,sudo,other}
├── udev -> /linux/config/udev
└── ssl  -> /linux/resources/lib/ssl
```

A conta de desenvolvimento é `koma` (UID/GID 1000), com senha inicial `koma`.
Na imagem APT ela é criada durante a construção do rootfs; o instalador de uma
fase futura substituirá esse provisionamento.

### 8.2. `machine-id`

`machine-id` é a única identidade gerada em runtime. O `komad` cria
`/system/config/machine-id` quando o arquivo está ausente, vazio ou inválido e
nunca sobrescreve um valor válido. `/system/data/lib/dbus/machine-id` aponta
para esse arquivo.

### 8.3. Estado persistente

- builds e menus: `/system/data/koma/`;
- logs: `/system/data/logs/`;
- estado de rede: `/system/data/lib/`;
- marcadores de testes: `/system/data/koma/*`.

---

## 9. Pipeline de build e testes

### 9.1. Scripts canônicos

| Script | Função |
| --- | --- |
| `scripts/build-kernel.sh` | baixa/compila o kernel, assina módulos, gera manifesto e catálogo |
| `scripts/lib/kernel-build-counter.sh` | resolve e grava o contador de Build ID por versão de kernel |
| `scripts/build-udev-kmod.sh` | empacota `kmod` e o subconjunto udev do systemd |
| `scripts/build-userland-base.sh` | empacota uutils, sudo-rs, PAM/shadow, util-linux, e2fsprogs, dbus, iwd, NetworkManager, CA e firmware |
| `scripts/build-initramfs.sh` | monta a árvore de userland, `/etc`, os binários Rust e o initramfs |
| `scripts/build-debs.sh` | gera `koma-base` e os pacotes `.deb` dos binários Rust com revisão Debian automática |
| `scripts/build-kernel-deb.sh` | gera o kernel versionado por Build ID e o metapacote `koma-kernel` |
| `scripts/build-apt-repo.sh` | gera e assina o repositório APT (`Packages`, `Release`, `InRelease`, `.nojekyll`) nos perfis local/release |
| `scripts/build-publish-repo.sh` | cura os `.deb` (última revisão + 1 kernel), valida o `koma-base` release e gera o repo assinado para o Pages |
| `scripts/upload-kernel-release.sh` | cria/atualiza um GitHub Release em rascunho via `gh` e anexa os `.deb` do kernel (e imagem opcional) |
| `scripts/koma-kernel-retention.sh` | helper POSIX `APT::NeverAutoRemove` (ativo + anterior, fail-safe, sem apagar pacotes) |
| `scripts/lib/apt-key.sh` | chave GPG de teste local e chave oficial release (pública versionada/exportada, privada via `KOMA_GPG_PRIVATE_KEY`) |
| `scripts/build-rootfs.sh` | monta o rootfs Debian via `mmdebstrap` e instala os pacotes Koma com `apt`/`dpkg` (bootstrap local/release) |
| `scripts/lib/rootfs-customize.sh` | hook de instalação do rootfs (bootstrap local temporário, contas, identidade, estado determinístico) |
| `.github/workflows/release.yml` | workflow de publicação do repo curado no Pages (`push` em `release/apt`/`workflow_dispatch`) |
| `scripts/lib/rootfs-canonicalize.sh` | converte o rootfs Debian para `/linux`, `/system` e `/home` |
| `config/versions.env` | fonte única das versões fixadas de kernel, userland e rede |
| `scripts/build-disk-image.sh` | monta a imagem GPT, ESP, raiz ext4 e menu GRUB (rootfs APT por padrão) |
| `scripts/lib/grub-menu.sh` | renderiza o menu GRUB em POSIX sh (imagem e pacote) |
| `scripts/koma-grub-menu.sh` | helper instalado em `/linux/resources/bin/koma-grub-menu` |
| `scripts/lib/ovmf.sh` | localiza OVMF para QEMU |
| `Dockerfile` | ambiente de desenvolvimento reproduzível para build e E2E |
| `scripts/docker-dev.sh` | executa build, testes e imagens no container |

### 9.2. Testes

| Teste | Cobertura |
| --- | --- |
| `cargo test --workspace` | unidade de `komad`, `komasys`, `koma`, `koma-selftest` e `koma-common` |
| `tests/artifacts/run.sh <build-dir>` | manifesto, assinaturas, módulos e config efetiva |
| `tests/build-counter/run.sh` | contador de Build ID por versão (migração, sequência, falha, output existente e contador explícito) |
| `tests/packages/run.sh` | metadados, conteúdo, maintainer scripts, perfis local/release com fixture, contrato do `koma-base` e retenção de kernel (2A/2B/2C/2D) |
| `tests/e2e/test-qemu-space.sh` | OverlayFS, namespaces, isolamento do host e bloqueio de space aninhado |
| `tests/e2e/test-qemu-disk-boot.sh` | GPT, OVMF, GRUB, switch_root, montagens, persistência |
| `tests/e2e/test-qemu-state.sh` | build ativa, builds instaladas, menu, escrita em `/linux`/`/system` |
| `tests/e2e/test-qemu-udev.sh` | udev/kmod, bind de drivers, catálogo por Build ID |
| `tests/e2e/test-qemu-userland.sh` | PAM/sudo, coreutils, TTYs, logs, ferramentas de disco |
| `tests/e2e/test-qemu-network.sh` | D-Bus, iwd, NetworkManager, DHCP, perfil persistente |
| `tests/e2e/test-qemu-apt.sh` | repo local assinado, `apt update/install/remove/upgrade`, `dpkg --verify`, symlinks e ausência de `systemd` |
| `tests/e2e/test-qemu-apt-remote.sh` | opt-in (`KOMA_E2E_REMOTE=1`): polling do Pages, `InRelease`/HTTPS, `apt update/upgrade/install` reais, retenção do kernel ativo, GRUB e boot após upgrade |

Os testes E2E usam `koma.selftest=<suite>` no kernel command line e encerram a
VM ao final. `tests/e2e/lib.sh` centraliza descoberta de build, OVMF, QEMU e
asserções de log; `tests/run.sh` prepara a build e executa os suites em
sequência. Os suites usam `KOMA_TEST_IMAGE=1`, que instala `koma-tests`; a
imagem de produção não inclui `koma-selftest`.

O ambiente recomendado é o container definido no `Dockerfile`:

```bash
./scripts/docker-dev.sh static
./scripts/docker-dev.sh build
./scripts/docker-dev.sh prepare <build-id>
./scripts/docker-dev.sh disk <build-id>
./scripts/docker-dev.sh e2e <build-id>
```

Para inspeção interativa, o QEMU pode continuar no host usando os artefatos
gerados no container:

```bash
KOMA_PREBUILT=1 ./tests/manual/run-qemu.sh <build-id>
```

Sem `/dev/kvm`, os E2E usam TCG.

---

## 10. Empacotamento Debian (2A/2B/2C/2D implementadas)

As seções 10.1 a 10.3 descrevem o que já é gerado por `make deb`,
`make kernel-deb`, `make repo`, `make rootfs` e `make publish-repo` e validado
por `make test-packages`, pelo E2E local e pelo E2E remoto opt-in. A seção
10.4 registra o fluxo de publicação e a ordem do pipeline.

### 10.1. `koma-base` (implementado)

Pacote Debian (`Architecture: all`) que mantém a identidade, as políticas, a
chave do repositório e o helper compartilhado do Koma:

- `/etc/os-release` e `/etc/issue` com a versão humana `0.2-alpha` (derivada de
  `KOMA_VERSION` e `KOMA_STAGE`);
- chave pública do repositório em
  `/linux/resources/share/keyrings/koma-archive-keyring.gpg` (visível como
  `/usr/share/keyrings/koma-archive-keyring.gpg`); o `koma.sources` usa
  `Signed-By: /usr/share/keyrings/koma-archive-keyring.gpg` nos perfis `local`
  e `release`;
- fontes `apt` do repositório Debian (main e non-free-firmware) e do
  repositório Koma conforme `KOMA_REPO_PROFILE`: `local` usa a chave de teste e
  `file:///system/data/koma/repo`; `release` usa a chave oficial e
  `https://komalinux.github.io/komalinux/` (`KOMA_REPO_URL` configurável);
- `dpkg-divert` idempotente em `preinst`/`postrm` para impedir que `base-files`
  sobrescreva `/etc/os-release` e `/etc/issue`; a restauração de `.distrib`
  ocorre apenas em `remove`/`purge`;
- bloqueio de `systemd`, `systemd-sysv` e `libpam-systemd` por pin `-1` em
  `/etc/apt/preferences.d/koma-pins`;
- `/etc/koma/logs.toml` e `/etc/sudoers.d/koma` (política de `wheel` e `sudo`,
  além de `secure_path`);
- `/linux/resources/bin/koma-grub-menu` e a biblioteca POSIX
  `/linux/resources/lib/koma/grub-menu.sh`; `/linux/resources/bin/koma-kernel-retention`
  e o `postinst` do `koma-base` que atualiza a política de retenção. Os helpers
  ficam no `koma-base` para permitir múltiplos kernels instalados sem conflito
  de arquivo.

O campo `Version:` do `DEBIAN/control` usa a forma Debian
`0.2~alpha-1` (com `~` para ordenação correta no `apt`) apenas para a
comparação de versões; nomes de release, `/etc/os-release`, `/etc/issue` e
mensagens para humanos continuam usando `0.2-alpha`.

As fontes APT usam o formato deb822 em `/etc/apt/sources.list.d/`:
`debian.sources` para `DEBIAN_SUITE` e `koma.sources` para o repositório Koma.
Na 2B, `koma.sources` era criado desabilitado; a 2C removeu `Enabled: no` e
adicionou `Signed-By`; a 2D trocou o caminho da chave para
`/usr/share/keyrings/koma-archive-keyring.gpg` e separou os perfis `local`
(testes/imagem offline) e `release` (imagem de produção HTTPS).

### 10.2. Kernel versionado e metapacote (implementado)

Cada build vira um pacote versionado no estilo Debian/Ubuntu, com o Build ID
completo no nome e na versão:

```text
koma-kernel-6.18.64-koma.15
koma-kernel-6.18.64-koma.16
koma-kernel                 # metapacote que depende da versão mais recente
```

Conteúdo do pacote versionado, seguindo estritamente `/linux` e `/system`:

```text
/linux/boot/kernel/<build-id>/     vmlinuz, initramfs.cpio.zst, manifesto e certificado
/linux/resources/lib/modules/<build-id>/   módulos .ko.zst assinados
```

O helper `/linux/resources/bin/koma-grub-menu` pertence ao `koma-base`, não a
cada pacote de kernel, porque o caminho é compartilhado por todas as versões.

O `postinst` do `koma-kernel-*` publica o estado ativo em
`/system/data/koma/builds/<build-id>/` por symlinks para `/linux` (sem copiar o
payload para `/var`), grava `/system/data/koma/active-build` e regenera
`/system/data/koma/boot/grub.cfg` chamando `/linux/resources/bin/koma-grub-menu`.
O `komad` não gerencia o GRUB nesta fase; o menu é responsabilidade do
empacotamento.

O metapacote `koma-kernel` acompanha a política de atualização: instalar ou
remover a dependência move o kernel padrão, enquanto builds antigas continuam
selecionáveis no GRUB. O `postinst` grava `/system/data/koma/previous-build`
ao trocar a build ativa sem rotacionar em reinstalação da mesma build; o
`postrm` recalcula o estado. O helper `koma-kernel-retention` gera
`/etc/apt/apt.conf.d/01koma-kernel-retention` com `APT::NeverAutoRemove` para
`active-build` + `previous-build` (regex ancorada e pontos escapados). Em
estado ausente/inconsistente/referências removidas ele protege todas as builds
instaladas; em chroot ignora o `uname -r` do host. Não há `prerm` bloqueando a
remoção explícita do administrador.

### 10.3. `apt`/`dpkg` (implementado na 2C)

`apt` e `dpkg` administram:

- `/linux/resources` como árvore de sistema (`/usr`);
- `/system/config` para `conffiles` (`/etc`);
- `/system/data` como `/var` (banco do `dpkg`, caches e logs).

Regras implementadas:

- `/etc -> /system/config`, `/var -> /system/data`, `/var/run -> /run` e
  `/usr -> /linux/resources` são aplicados por
  `scripts/lib/rootfs-canonicalize.sh` antes da primeira operação de pacote;
- em `/etc` entram apenas arquivos exigidos pelo `apt`/userland (`os-release`,
  `issue`, `preferences.d`, `sources.list.d`, keyring, `koma/logs.toml` e
  `sudoers.d`); payload de kernel e helpers ficam sob `/linux`;
- `koma-base` é instalado primeiro no rootfs; os demais pacotes Koma vêm do
  bootstrap local temporário assinado com a chave do perfil (teste no `local`,
  oficial no `release`). No perfil `release` o repo/bootstrap é removido antes
  de fechar a imagem e só permanece o `koma.sources` HTTPS; o `active-build` do
  build primário é gravado deterministicamente no chroot;
- o kernel ativo é instalado com `KOMA_SKIP_GRUB_UPDATE=1`; o menu é
  renderizado depois com o UUID real da raiz;
- `komasys` não instala pacotes; ele apenas consulta estado e controla serviços
  pelo socket.

O rootfs é construído por `scripts/build-rootfs.sh` com `mmdebstrap` e uma
lista explícita de pacotes (`udev`, `kmod`, `dbus`, `iwd`, `network-manager`,
`sudo`, `util-linux`, `e2fsprogs`, `fdisk`, `dosfstools`, `ca-certificates`,
`openssl` e firmware). `systemd-standalone-sysusers` satisfaz o `udev` sem
instalar `systemd`. `KOMA_TEST_IMAGE=1` inclui `koma-tests`; a imagem de
produção não inclui `koma-selftest`. O `test-qemu-apt` valida
`apt update/install/remove/upgrade` contra o repositório local, `dpkg --verify`,
os symlinks e a ausência de `systemd`. O `test-qemu-apt-remote` (opt-in com
`KOMA_E2E_REMOTE=1`) valida o repositório HTTPS publicado, a assinatura, o
upgrade real, a retenção do kernel ativo, o GRUB e o boot após o upgrade.

### 10.4. Fase 2D — repositório remoto e publicação (implementada)

O repositório APT remoto usa um único repositório Git (`komalinux`) e GitHub
Pages publicado como artefato do Actions (`upload-pages-artifact` +
`deploy-pages`), sem branch `gh-pages`. URL inicial:
`https://komalinux.github.io/komalinux/`, configurável em `KOMA_REPO_URL`.
`koma-packages`, domínio próprio, R2, VPS e CDN ficam adiados para depois da
primeira ISO.

Componentes implementados:

- **perfis do `koma-base`:** `KOMA_REPO_PROFILE=local|release` em
  `scripts/build-debs.sh`, com validação HTTPS/chave oficial no `release` e o
  mesmo keyring em `/linux/resources/share/keyrings/koma-archive-keyring.gpg`
  (`Signed-By: /usr/share/keyrings/koma-archive-keyring.gpg`);
- **chave oficial:** `scripts/lib/apt-key.sh` aceita chave pública versionada
  em `config/koma-archive-keyring.gpg` (ou `KOMA_APT_RELEASE_PUBLIC_KEY` /
  exportada do keyring importado no CI), fingerprint via `KOMA_GPG_FINGERPRINT`
  e importação da chave privada por `KOMA_GPG_PRIVATE_KEY_FILE` ou
  `KOMA_GPG_PRIVATE_KEY`, com `KOMA_GPG_PASSPHRASE` opcional. O perfil local
  continua gerando/reutilizando a chave de teste em `build/cache`;
- **kernel e Release:** a compilação continua local (`make build` +
  `make kernel-deb`). A tag do Release é a release da distribuição com prefixo
  `v` (`koma-0.2-alpha-20261218` -> `v0.2-alpha-20261218`, colisão `-v2`), não
  o Build ID do kernel; não há tag por build de kernel.
  `scripts/upload-kernel-release.sh` cria/atualiza um Release em rascunho via
  `gh` (verificando `gh auth status`, `--target` no commit atual, falha se a
  tag/Release já estiver publicada) e anexa o pacote versionado, o metapacote
  `koma-kernel` e, opcionalmente, a imagem `.img` da mesma release.
  `make publish-repo` gera localmente o repo curado/assinado;
- **workflow `.github/workflows/release.yml`:** dispara em `push` na branch
  `release/apt` (merge do PR vindo da `main`) e em `workflow_dispatch` manual,
  faz checkout da `release/apt`, procura a Release publicada mais recente
  (ordenada por data) com exatamente um pacote versionado
  `koma-kernel-<build-id>` e o metapacote
  `koma-kernel_<build-id>-1_all.deb` correspondente, baixa esses dois `.deb`,
  recompila Rust + `koma-base` release a partir da branch, monta e assina o
  repo curado do zero e publica no Pages via Actions artifact. `contents: read`
  no job de build; `pages: write` + `id-token: write` no job de deploy;
  environment `production` para os secrets;
- **curadoria (`scripts/build-publish-repo.sh`):** última versão/revisão de
  `koma-base`, `koma`, `komad`, `komasys` e `koma-tests`, mais um único kernel
  (o selecionado/mais recente) e o metapacote `koma-kernel`; falha se o
  metapacote não depender exatamente de `koma-kernel-<build-id> (= versão)` ou
  se o `koma-base` não tiver sido gerado no perfil `release` (URI HTTPS e chave
  oficial). Gera `dists/`, `pool/`, `.nojekyll`, `InRelease` e `Release.gpg`;
  `koma-tests` pode ser publicado para E2E, mas nunca entra na imagem de
  produção. O repo publicado tem ~43–44 MiB (1 kernel ~41,8 MiB + demais
  pacotes);
- **bootstrap do rootfs `release`:** `scripts/build-rootfs.sh` gera um repo
  local temporário assinado com a chave oficial (ou de teste no local),
  instala os pacotes via chroot e remove o repo/fonte/bootstrap antes de
  fechar a imagem; a imagem de produção fica só com `koma.sources` HTTPS e sem
  `/system/data/koma/repo`. A chave é exposta temporariamente em
  `/usr/share/keyrings/koma-archive-keyring.gpg` enquanto `/usr` ainda não é
  symlink; o `active-build` é gravado deterministicamente para o build primário
  no chroot e a retenção é recalculada;
- **retenção local do kernel:** `scripts/koma-kernel-retention.sh` instalado
  pelo `koma-base`; `postinst`/`postrm` do kernel descritos em §10.2; sem
  bloqueio `prerm`;
- **Pages/CDN:** `InRelease` e `Release.gpg` são assinados; o workflow gera o
  repositório do zero a cada publicação e não reaproveita o `pool/` antigo. A
  opção `build-publish-repo.sh --previous-repo` continua disponível para
  publicações locais/manuais, mas não é usada pelo CI;
- **E2E remoto:** `tests/e2e/test-qemu-apt-remote.sh` (opt-in
  `KOMA_E2E_REMOTE=1`, também via `make test-remote`) faz polling/retry até
  `InRelease`/`Release.gpg`/`Packages` assinados ficarem visíveis, sobe uma
  imagem `release` e valida `apt update`, download/instalação real,
  `apt upgrade`, kernel ativo preservado, builds antigas no GRUB e boot após o
  upgrade.

Configuração inicial no GitHub (detalhada no [README](../README.md)): Pages
com Source=GitHub Actions; branch `release/apt` protegida com PR vindo da
`main` e sem push direto; environment `production` protegido com segredo
`KOMA_GPG_PRIVATE_KEY` (e `KOMA_GPG_PASSPHRASE` opcional); branch
`release/apt` permitida no environment `github-pages`; chave pública em
`config/koma-archive-keyring.gpg`; workflow presente na branch padrão e na
`release/apt`.

### 10.5. Ordem recomendada

1. Empacotar os binários Rust (`koma`, `komad`, `komasys`) e o `koma-tests`
   (2A, concluída).
2. Empacotar `koma-base` e o kernel versionado (2B, concluída).
3. Integrar `apt`/`dpkg` e validar instalação, remoção e upgrade (2C,
   concluída).
4. Publicar o repositório remoto (2D): perfis local/release, chave oficial em
   Secrets, Pages via Actions artifact, curadoria, retenção do kernel,
   E2E remoto e publicação de imagens via GitHub Releases (implementado em
   §10.4; configuração inicial do GitHub pendente).
5. Externalizar as definições de serviço do `komad`.
6. Refinar o `komasys` (`status/start/stop/restart/logs`).
7. Construir ISO live, instalador e camadas superiores.

---

## 11. Segurança e confiança

- **Módulos:** assinatura X.509 por build, verificação forçada pelo kernel e
  catálogo exclusivo por Build ID.
- **Manifesto:** Schema v2 assinado com Ed25519; hashes de kernel, initramfs,
  certificado e arquivo de módulos.
- **Build ID:** `validate_build_id_format` rejeita formatos ambíguos.
- **Contas:** `shadow` usa hash SHA-512; `koma` usa `/bin/bash` e pertence aos
  grupos `wheel` e `sudo`; `sudoers` autoriza ambos.
- **Sem watchdog gerenciado:** falhas críticas exigem intervenção no bootloader.
- **Sem remontagem `ro` da base:** `/linux` e `/system` são graváveis nesta
  fase; o `test-qemu-apt` executa `dpkg --verify` e valida os symlinks após
  operações de pacote.

---

## 12. Limites conhecidos da fase atual

- O initramfs ainda contém o userland completo; a separação em pacotes vale
  para o rootfs do disco, não para o stage 1.
- A imagem de produção usa o repositório HTTPS no GitHub Pages (um único repo
  Git, deploy via Actions artifact, URL inicial
  `https://komalinux.github.io/komalinux/`); o perfil `local` continua usando
  `file:///system/data/koma/repo`. A curadoria publica a última revisão de cada
  pacote + 1 kernel (~43–44 MiB; o `.deb` do kernel tem ~41,8 MiB com apenas
  `initramfs.cpio.zst`); os limites do Pages (100 MB por arquivo e 1 GiB por
  site) e o limite soft de 100 GB/mês de banda exigem monitoramento e fallback
  documentado para repo *flat*/CDN/VPS. Domínio próprio e repositório separado
  `koma-packages` ficam adiados para depois da primeira ISO. A primeira
  publicação depende de configurar Pages, Environment `production` e Secrets no
  GitHub; o E2E remoto é opt-in.
- As definições de serviço estão no Rust, não em arquivos.
- O `komasys` é somente leitura (`status`, `builds`).
- A conta `koma`/senha `koma` é provisória e criada na construção do rootfs.
- O `koma-tests` é instalado apenas em imagens de teste; a raiz ext4 de
  produção não inclui `koma-selftest`. O initramfs de stage 1 ainda carrega o
  binário para testes em memória.
- A retenção do kernel é feita por `APT::NeverAutoRemove` (ativo + anterior) e
  sem `prerm`: a remoção explícita pelo administrador continua permitida por
  desenho; o `postrm` recalcula o estado e estado inconsistente falha de forma
  segura protegendo todas as builds instaladas.
- Não há ISO, instalador ou ambiente gráfico.

Esses limites são intencionais: a base atual é testável e evolui sem carregar o
modelo antigo de `unlock`, `seed-on-missing`, `System Space` ou gerenciador de
pacotes próprio.
