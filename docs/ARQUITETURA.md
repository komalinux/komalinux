# Koma OS — Arquitetura Técnica

> **Fase:** 1 concluída; Fase 2 (`0.2-alpha`) em preparação.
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
- oferecer isolamento opcional com `koma space` (OverlayFS + namespaces).

O que ainda **não** faz parte desta fase:

- `apt`/`dpkg` operando sobre a base;
- pacote `koma-base`;
- kernel empacotado como `.deb`;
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
/usr    -> /linux/resources      /etc   -> /system/config
/bin    -> /linux/resources/bin   /var   -> /system/data
/sbin   -> /linux/resources/bin   /srv   -> /system/data
/lib    -> /linux/resources/lib   /tmp   -> /system/temp
/lib64  -> /linux/resources/lib   /boot  -> /linux/boot
```

`/system/data` é o armazenamento persistente definitivo de estado, logs, caches
e dados. Não existe `/system/state` e não há migração planejada; qualquer
menção a esse caminho em documentos antigos é histórica.

### 2.1. `/linux`

`/linux` é a base do sistema e é montada em `rw`. Contém o kernel, o initramfs,
o userland Debian recortado pelos scripts de build, as bibliotecas, o firmware,
as regras `udev` e a configuração de fábrica.

Subdiretórios relevantes:

- `/linux/boot`: `vmlinuz`, `initramfs.cpio`, `grub-stub.cfg`, o ponto de
  montagem da ESP em `/linux/boot/efi` e, a partir da Fase 2B, o payload
  imutável de cada kernel empacotado em `/linux/boot/kernel/<build-id>/`.
- `/linux/resources`: árvore equivalente a `/usr` (`bin`, `lib`, `libexec`,
  `share`).
- `/linux/config/udev`: `udev.conf`, `rules.d` e helpers.
- `/linux/config/koma`: chave de assinatura de módulos de fallback e arquivos de
  identidade do Koma.

### 2.2. `/system`

- `/system/config` (`/etc`): configuração persistente. É criada na montagem da
  imagem a partir de `src/userland/etc`; não há cópia automática em runtime.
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
`6.18.64-koma.<N>`. O fragmento de configuração vive em
`src/kernel/base.config` e o script `scripts/build-kernel.sh` garante, entre
outros:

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
├── mvp-initramfs.cpio
├── initramfs.cpio.zst
├── userland-manifest.json
├── userland-base-manifest.json
└── userland-firmware/        # stash de firmware para o disco
```

O initramfs e a imagem de disco reutilizam a mesma árvore
`mvp-initramfs/`, evitando divergência entre o boot em memória e o sistema
instalado.

### 3.3. Imagem GPT

`scripts/build-disk-image.sh` produz uma imagem GPT sem exigir root no host:

| Partição | Tipo | FS | Label | Conteúdo |
| --- | --- | --- | --- | --- |
| 1 | `EF00` | FAT32 | `KOMA-ESP` | `BOOTX64.EFI`, stub do GRUB |
| 2 | `8300` | ext4 | `KOMA-ROOT` | árvore canônica + cache de builds |

O stub do GRUB usa o UUID do sistema de arquivos raiz e carrega o menu em
`/system/data/koma/boot/grub.cfg`. O menu lista cada build instalada e aponta
para:

```text
/system/data/koma/builds/<build-id>/vmlinuz
/system/data/koma/builds/<build-id>/initramfs.cpio
```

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
de teste não faz parte do PID 1.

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

A configuração inicial vive em `src/userland/etc` e é copiada para
`/system/config` durante `scripts/build-initramfs.sh`. A imagem de disco herda
essa árvore. Não existe cópia automática de defaults nem reconciliação de
contas em runtime.

Arquivos mínimos desta fase:

```text
/system/config/
├── passwd, group, shadow, gshadow
├── hostname, shells, nsswitch.conf
├── sudoers
├── koma/logs.toml
├── pam.d/{login,sudo,other}
├── udev -> /linux/config/udev
└── ssl  -> /linux/resources/lib/ssl
```

A conta de desenvolvimento é `koma` (UID/GID 1000), com senha inicial `koma`.
Essa conta existe para validação em QEMU e deve ser substituída pelo instalador
em uma fase futura.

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
| `scripts/build-udev-kmod.sh` | empacota `kmod` e o subconjunto udev do systemd |
| `scripts/build-userland-base.sh` | empacota uutils, sudo-rs, PAM/shadow, util-linux, e2fsprogs, dbus, iwd, NetworkManager, CA e firmware |
| `scripts/build-initramfs.sh` | monta a árvore de userland, `/etc`, os binários Rust e o initramfs |
| `scripts/build-debs.sh` | gera os pacotes `.deb` dos binários Rust com revisão Debian automática |
| `config/versions.env` | fonte única das versões fixadas de kernel, userland e rede |
| `scripts/build-disk-image.sh` | monta a imagem GPT, ESP, raiz ext4 e menu GRUB |
| `scripts/lib/grub-menu.sh` | renderiza o menu GRUB |
| `scripts/lib/ovmf.sh` | localiza OVMF para QEMU |
| `Dockerfile` | ambiente de desenvolvimento reproduzível para build e E2E |
| `scripts/docker-dev.sh` | executa build, testes e imagens no container |

### 9.2. Testes

| Teste | Cobertura |
| --- | --- |
| `cargo test --workspace` | unidade de `komad`, `komasys`, `koma`, `koma-selftest` e `koma-common` |
| `tests/artifacts/run.sh <build-dir>` | manifesto, assinaturas, módulos e config efetiva |
| `tests/e2e/test-qemu-space.sh` | OverlayFS, namespaces, isolamento do host e bloqueio de space aninhado |
| `tests/e2e/test-qemu-disk-boot.sh` | GPT, OVMF, GRUB, switch_root, montagens, persistência |
| `tests/e2e/test-qemu-state.sh` | build ativa, builds instaladas, menu, escrita em `/linux`/`/system` |
| `tests/e2e/test-qemu-udev.sh` | udev/kmod, bind de drivers, catálogo por Build ID |
| `tests/e2e/test-qemu-userland.sh` | PAM/sudo-rs, TTYs, logs, ferramentas de disco |
| `tests/e2e/test-qemu-network.sh` | D-Bus, iwd, NetworkManager, DHCP, perfil persistente |

Os testes E2E usam `koma.selftest=<suite>` no kernel command line e encerram a
VM ao final. `tests/e2e/lib.sh` centraliza descoberta de build, OVMF, QEMU e
asserções de log; `tests/run.sh` prepara a build e executa os suites em
sequência.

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

## 10. Modelo alvo de empacotamento (próxima etapa)

Esta seção é **especificação**, não implementação atual.

### 10.1. `koma-base`

Pacote Debian (`Architecture: all`) que mantém a identidade e as políticas do
Koma:

- `/etc/os-release` e `/etc/issue` com a versão humana `0.1-alpha` (derivada de
  `KOMA_VERSION` e `KOMA_STAGE`);
- fontes `apt` do repositório Koma e pinos;
- prioridade superior do repositório Koma;
- `dpkg-divert` idempotente em `preinst`/`postrm` para impedir que `base-files`
  sobrescreva `/etc/os-release` e `/etc/issue`;
- `Provides` apropriados e bloqueio de `systemd`, `systemd-sysv` e
  `libpam-systemd` por pin `-1` em `/etc/apt/preferences.d/koma-pins`;
- dependências mínimas do userland e do kernel.

O campo `Version:` do `DEBIAN/control` usa a forma Debian
`0.1~alpha-1` (com `~` para ordenação correta no `apt`) apenas para a
comparação de versões; nomes de release, `/etc/os-release`, `/etc/issue` e
mensagens para humanos continuam usando `0.1-alpha`.

As fontes APT usam o formato deb822 em `/etc/apt/sources.list.d/`:
`debian.sources` para `DEBIAN_SUITE` e `koma.sources` para o repositório Koma.
Na Fase 2B, `koma.sources` é criado desabilitado (`Enabled: no`) até o
repositório local da Fase 2C existir.

### 10.2. Kernel versionado e metapacote

Cada build deve virar um pacote versionado no estilo Debian/Ubuntu, com o Build
ID completo no nome e na versão:

```text
koma-kernel-6.18.64-koma.15
koma-kernel-6.18.64-koma.16
koma-kernel                 # metapacote que depende da versão mais recente
```

Conteúdo do pacote versionado, seguindo estritamente `/linux` e `/system`:

```text
/linux/boot/kernel/<build-id>/     vmlinuz, initramfs e manifesto assinado
/linux/resources/lib/modules/<build-id>/   módulos .ko.zst assinados
/linux/resources/bin/koma-grub-menu        helper de renderização do menu
```

O `postinst` do `koma-kernel-*` publica o estado ativo em
`/system/data/koma/builds/<build-id>/` e regenera
`/system/data/koma/boot/grub.cfg` chamando `/linux/resources/bin/koma-grub-menu`.
O `komad` não gerencia o GRUB nesta fase; o menu é responsabilidade do
empacotamento.

O metapacote `koma-kernel` acompanha a política de atualização: instalar ou
remover a dependência move o kernel padrão, enquanto builds antigas continuam
selecionáveis no GRUB.

### 10.3. `apt`/`dpkg`

Na próxima fase, `apt` e `dpkg` passam a administrar:

- `/linux/resources` como árvore de sistema;
- `/system/config` para `conffiles`;
- `/system/data` como `/var` (banco do `dpkg`, caches e logs).

Regras:

- `/etc -> /system/config`, `/var -> /system/data`, `/var/run -> /run` e
  `/usr -> /linux/resources` precisam estar estáveis antes da primeira
  instalação;
- em `/etc` entram apenas arquivos exigidos pelo `apt`/userland (`os-release`,
  `issue`, `preferences.d` e `sources.list.d`); payload de kernel e helpers
  ficam sob `/linux`;
- `koma-base` deve ser instalado cedo na construção da imagem;
- o kernel ativo não pode ser removido por uma atualização;
- `komasys` não instala pacotes; ele apenas consulta estado e controla serviços
  pelo socket.

### 10.4. Ordem recomendada

1. Empacotar os binários Rust (`koma`, `komad`, `komasys`) e o `koma-tests`.
2. Empacotar `koma-base` e o kernel versionado.
3. Integrar `apt`/`dpkg` e validar instalação, remoção e upgrade.
4. Externalizar as definições de serviço do `komad`.
5. Refinar o `komasys` (`status/start/stop/restart/logs`).
6. Construir ISO live, instalador e camadas superiores.

---

## 11. Segurança e confiança

- **Módulos:** assinatura X.509 por build, verificação forçada pelo kernel e
  catálogo exclusivo por Build ID.
- **Manifesto:** Schema v2 assinado com Ed25519; hashes de kernel, initramfs,
  certificado e arquivo de módulos.
- **Build ID:** `validate_build_id_format` rejeita formatos ambíguos.
- **Contas:** `shadow` usa hash SHA-512; `sudoers` autoriza o grupo `wheel`.
- **Sem watchdog gerenciado:** falhas críticas exigem intervenção no bootloader.
- **Sem remontagem `ro` da base:** `/linux` e `/system` são graváveis nesta
  fase; controle de integridade será responsabilidade do empacotamento e da
  verificação do `dpkg` em fases futuras.

---

## 12. Limites conhecidos da Fase 1

- Não há `apt`/`dpkg` na imagem.
- Não há pacote `koma-base` nem kernel `.deb`.
- As definições de serviço estão no Rust, não em arquivos.
- O `komasys` é somente leitura (`status`, `builds`).
- O initramfs contém o userland completo; a separação em pacotes ainda não
  existe.
- A conta `koma`/senha `koma` é provisória.
- O menu GRUB é gerado pelo script de imagem e não é sincronizado pelo `komad`.
- Não há ISO, instalador ou ambiente gráfico.

Esses limites são intencionais: a Fase 1 fecha a base limpa e testável para que
as próximas etapas evoluam sem carregar o modelo antigo de `unlock`,
`seed-on-missing`, `System Space` ou gerenciador de pacotes próprio.
