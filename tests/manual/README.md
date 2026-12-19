# Testes manuais no QEMU

Este guia descreve o que você pode validar manualmente no Koma usando a imagem
GPT e o QEMU, sem depender da suíte automatizada. Os testes automatizados
continuam sendo a referência (`tests/run.sh e2e`); aqui o objetivo é explorar o
sistema e confirmar o comportamento com comandos seus.

Checklist rápido do que dá para testar:

- boot OVMF/GRUB, kernel próprio e `switch_root`;
- layout canônico e symlinks de compatibilidade;
- `komad` como PID 1, socket administrativo e `komasys`;
- logs por serviço e política de rotação;
- udev/kmod, módulos assinados por Build ID e firmware;
- D-Bus, iwd, NetworkManager e conectividade da VM;
- `apt`/`dpkg`, repositório local assinado e `dpkg --verify`;
- discos, filesystems e ferramentas de manutenção;
- `koma space` (OverlayFS + namespaces);
- persistência em `/linux`, `/system/data` e `/home`;
- conta `koma`, `su`, `sudo` e TTYs supervisionados;
- imagem de teste com `koma-selftest`;
- boot pelo initramfs (stage 1).

## 1. Pré-requisitos

No host:

- `qemu-system-x86_64`;
- OVMF (pacote `ovmf` ou `KOMA_OVMF_CODE`/`KOMA_OVMF_VARS`/`KOMA_OVMF_BIOS`);
- opcional: `/dev/kvm` para aceleração. Sem KVM o QEMU usa TCG (mais lento).

Para construir a imagem, use o container de desenvolvimento:

```bash
make build
```

O `make build` compila o kernel, gera os `.deb`, o repositório APT local, o
rootfs Debian (via `mmdebstrap`/`apt`) e a imagem GPT. O primeiro build baixa
pacotes Debian e demora mais. A saída fica em:

```text
build/output/<build-id>/koma-0.2-alpha-YYYYMMDD.img
build/output/<build-id>/koma-disk.img -> imagem mais recente
```

Descubra o Build ID usado:

```bash
BUILD_ID="$(ls build/output | grep -E '^[0-9]+\.[0-9]+\.[0-9]+-koma\.[0-9]+$' | sort -V | tail -1)"
echo "$BUILD_ID"
```

> A imagem gerada por `make build` é de **produção**: ela não instala o pacote
> `koma-tests`. Para testar `koma-selftest`, veja a seção 11.

## 2. Subir a VM

Recomendado: reutilizar os artefatos já gerados no container, sem recompilar:

```bash
KOMA_PREBUILT=1 ./tests/manual/run-qemu.sh "$BUILD_ID"
```

Atalho equivalente:

```bash
make run BUILD_ID="$BUILD_ID"
```

O script sobe OVMF/GRUB2, usa o console serial no terminal (`-nographic`) e grava
o transcript em:

```text
build/output/<build-id>/manual-qemu-disk-serial.log
```

Se você quiser testar sem alterar a imagem principal, use uma cópia:

```bash
cp --reflink=auto "build/output/$BUILD_ID/koma-disk.img" /tmp/koma-manual.img
KOMA_PREBUILT=1 KOMA_DISK_IMAGE=/tmp/koma-manual.img \
  ./tests/manual/run-qemu.sh "$BUILD_ID"
```

`cp --reflink=auto` é só uma otimização; em filesystems sem reflink ele copia
normalmente.

## 3. O que observar no boot

O console deve mostrar, em ordem aproximada:

- `[KOMA] GRUB stub loaded` e `[KOMA] loading mutable menu`;
- `[KOMA] booting <build-id>`;
- `Run /init as init process`;
- montagem de `KOMA-ROOT`, `KOMA-ESP` e `/system/temp`;
- `[KOMA] switch_root to /linux/resources/bin/komad`;
- `[INFO] komad: raiz definitiva ext4 detectada; switch_root não será repetido`;
- `[INFO] udev: systemd-udevd iniciado`;
- `[INFO] network: ...` para D-Bus, iwd e NetworkManager;
- `[INFO] tty: supervisão ativa em tty1..tty6`;
- `[INFO] komad listening on /run/koma/komad.sock`;
- `[INFO] launching interactive shell (/bin/bash) on serial console`.

O prompt do console serial é um shell **root** `/bin/bash` iniciado pelo
`komad`, com sessão e terminal controlador próprios (`setsid` + `TIOCSCTTY`).
Isso habilita histórico, setas, `Tab` e o uso de `koma space shell`:

```text
koma#
```

Isso é diferente da conta `koma`: o console serial não passa por `login`. A
conta `koma`/`koma` usa `/bin/bash` e existe para os TTYs, `su` e `sudo`
(seção 9). O hostname padrão da imagem é `koma` e `/etc/hosts` contém
`127.0.1.1 koma`.

Antes dos comandos seguintes, defina o Build ID dentro da VM:

```bash
BUILD_ID="$(cat /system/data/koma/active-build)"
```

## 4. Identidade, layout e boot

Dentro do shell serial:

```bash
uname -a
cat /etc/os-release
cat /proc/cmdline
cat /proc/1/comm
cat /system/data/koma/active-build
komasys status
komasys builds
```

O `cat /proc/1/comm` deve mostrar `komad`. O `komasys status` consulta o socket
`/run/koma/komad.sock` e mostra a build ativa, as builds instaladas e os módulos
carregados.

Confira os symlinks canônicos:

```bash
readlink /usr /etc /var /bin /sbin /lib /lib64 /boot /srv /tmp
findmnt -R /
df -h
```

Valores esperados:

```text
/usr    -> /linux/resources
/etc    -> /system/config
/var    -> /system/data
/bin    -> /linux/resources/bin
/sbin   -> /linux/resources/bin
/lib    -> /linux/resources/lib
/lib64  -> /linux/resources/lib
/boot   -> /linux/boot
/srv    -> /system/data
/tmp    -> /system/temp
```

Também confira o registro da build e o menu:

```bash
ls -la /system/data/koma/builds
ls -la "/system/data/koma/builds/$BUILD_ID"
cat /system/data/koma/boot/grub.cfg
readlink "/system/data/koma/builds/$BUILD_ID/vmlinuz"
readlink "/system/data/koma/builds/$BUILD_ID/initramfs.cpio.zst"
```

O `vmlinuz` do registro deve apontar para
`/linux/boot/kernel/<build-id>/vmlinuz` e o `initramfs.cpio.zst` para
`/linux/boot/kernel/<build-id>/initramfs.cpio.zst`; o menu GRUB deve carregar
`initrd /system/data/koma/builds/<build-id>/initramfs.cpio.zst`.

## 5. Pacotes, dpkg e APT

O rootfs é administrado por `apt`/`dpkg` sobre `/linux/resources` e
`/system/config`, com `/var` em `/system/data`.

```bash
dpkg -l | grep -E 'koma|systemd'
dpkg-query -W -f='${Package} ${Status}\n' systemd systemd-sysv libpam-systemd
dpkg --verify
apt-cache policy koma-base
ls -la /system/data/koma/repo/dists/koma
cat /etc/apt/sources.list.d/koma.sources
```

Observações:

- `systemd` e `systemd-sysv` **não** devem estar instalados; `libsystemd0` e
  `systemd-standalone-sysusers` podem aparecer como dependências.
- `dpkg --verify` deve terminar sem saída. Qualquer linha é uma divergência.
- O repositório local fica em `/system/data/koma/repo`.

### 5.1. Instalar/remover/atualizar pelo repositório local

Para testar o APT sem depender da internet, use somente o `koma.sources`:

```bash
apt-get -o Dir::Etc::sourcelist=/etc/apt/sources.list.d/koma.sources \
        -o Dir::Etc::sourceparts=/dev/null \
        -o APT::Get::List-Cleanup=0 update

apt-get -o Dir::Etc::sourcelist=/etc/apt/sources.list.d/koma.sources \
        -o Dir::Etc::sourceparts=/dev/null \
        -o APT::Get::List-Cleanup=0 install -y koma-tests

ls -l /linux/resources/bin/koma-selftest
apt-get remove -y koma-tests
apt-get -o Dir::Etc::sourcelist=/etc/apt/sources.list.d/koma.sources \
        -o Dir::Etc::sourceparts=/dev/null \
        -o APT::Get::List-Cleanup=0 install -y koma-tests

apt-get -o Dir::Etc::sourcelist=/etc/apt/sources.list.d/koma.sources \
        -o Dir::Etc::sourceparts=/dev/null \
        -o APT::Get::List-Cleanup=0 upgrade -y

dpkg --verify
```

A imagem de produção não traz `koma-tests` instalado, mas o pacote está no
repositório local para esse teste. Remover `koma-base` ou `koma-kernel` pode
quebrar a identidade/boot; se quiser testar remoção agressiva, use uma cópia da
imagem.

### 5.2. Instalar ferramentas Debian (opcional)

O rootfs é mínimo e não inclui `ps`, `ip`, `ping`, `curl` ou `wget`. Com a rede
funcionando (seção 7), você pode instalar ferramentas para inspeção:

```bash
apt-get update
apt-get install -y procps iproute2 iputils-ping
```

Isso exercita também o `debian.sources`. Se estiver sem rede, use os comandos
baseados em `/proc` mostrados abaixo.

## 6. Serviços, logs e processos

Sem `ps`, use `/proc`:

```bash
cat /proc/1/comm
for p in /proc/[0-9]*; do
  read -r c < "$p/comm" 2>/dev/null || continue
  printf '%s\n' "$c"
done | sort | uniq -c | sort -nr
```

Você deve ver `komad`, `systemd-udevd`, `dbus-daemon`, `iwd`,
`NetworkManager`, `agetty` (6 instâncias) e processos auxiliares.

Logs por serviço:

```bash
ls -la /system/data/logs
tail -n 30 /system/data/logs/komad/current.log
tail -n 30 /system/data/logs/NetworkManager/current.log
tail -n 30 /system/data/logs/kernel/current.log
cat /system/config/koma/logs.toml
```

Cada serviço tem `current.log` e o alias `<serviço>.log`. A rotação por tamanho
é aplicada pelo `komad`; a suíte automatizada cobre a rotação, mas você pode
inspecionar a política e os arquivos.

D-Bus e serviços de rede:

```bash
dbus-send --system --print-reply \
  --dest=org.freedesktop.DBus / org.freedesktop.DBus.ListNames
```

A saída deve conter `org.freedesktop.NetworkManager` e `net.connman.iwd`.

## 7. Rede

O QEMU sobe duas interfaces: `e1000` e `virtio-net-pci`. O `NetworkManager` deve
configurá-las por DHCP na rede user-mode do QEMU (`10.0.2.0/24`).

```bash
nmcli general status
nmcli device status
nmcli connection show
nmcli device show
cat /proc/net/dev
cat /proc/net/route
cat /etc/resolv.conf
```

Esperado: uma interface `connected` com endereço `10.0.2.15` (ou similar),
gateway `10.0.2.2` e DNS `10.0.2.3`. O `iwctl` existe, mas não há hardware
Wi-Fi no QEMU:

```bash
iwctl device list
```

Se você instalou `iproute2`/`iputils-ping` (seção 5.2):

```bash
ip a
ip route
ping -c 3 10.0.2.2
```

O user-mode do QEMU pode não responder a ICMP; nesse caso, valide a
conectividade com `apt-get update` (seção 5.2) ou com `nmcli device show`.

## 8. udev, módulos e firmware

```bash
cat /proc/sys/kernel/osrelease
uname -r
lsmod
lsmod | grep -E 'e1000|virtio_net|ata_piix'
modinfo e1000 | grep -E '^(filename|signer|sig_key|vermagic):'
modprobe -n -v e1000
udevadm info --query=property --name=/dev/vda
udevadm info --attribute-walk --name=/dev/vda | head -40
dmesg | tail -60
```

O kernel usa módulos `.ko.zst` assinados e organizados por Build ID:

```bash
ls "/linux/resources/lib/modules/$BUILD_ID" | head
cat "/linux/resources/lib/modules/$BUILD_ID/modules.dep" | head
```

Não remova `e1000`, `virtio_net` ou `ata_piix` com `rmmod`: eles são usados
pelo disco/rede da VM.

Firmware e CA:

```bash
ls -l /lib/firmware
ls /lib/firmware/rtl_nic/rtl8168h-2.fw
ls /lib/firmware/iwlwifi-*.ucode | head
ls -l /etc/ssl
ls -l /etc/ssl/certs/ca-certificates.crt
```

`/lib` e `/etc/ssl` são symlinks para `/linux/resources/lib` e
`/linux/resources/lib/ssl`.

## 9. Conta `koma`, `su`, `sudo` e TTYs

No shell root do console serial:

```bash
id
su - koma
```

Dentro da conta `koma`:

```bash
id
sudo -v
sudo -l
sudo id
exit
```

A senha inicial de `koma` é `koma`. O `sudoers.d/koma` autoriza os grupos
`wheel` e `sudo`, e `koma` pertence a `adm`, `audio`, `video`, `input`,
`netdev`, `wheel` e `sudo`.

Alternativa não interativa para executar como `koma`:

```bash
setpriv --reuid=1000 --regid=1000 --init-groups id
```

Os TTYs `tty1`..`tty6` têm `agetty` supervisionado. O console serial é o shell
root do `komad`, não um TTY de login. Para interagir com os TTYs, é necessário
um console VGA (por exemplo, QEMU com display gráfico, fora do modo
`-nographic`) e alternar com `Ctrl+Alt+F2`..`F6`; a suíte automatizada valida
esse fluxo.

## 10. Discos, filesystems e operações seguras

```bash
lsblk -o NAME,SIZE,FSTYPE,LABEL,MOUNTPOINTS
blkid
findmnt -R /
cat /proc/mounts
df -h
fdisk -l /dev/vda
cfdisk --version
```

Esperado: `vda1` FAT32 `KOMA-ESP`, `vda2` ext4 `KOMA-ROOT`; `/linux/boot/efi`
montado `ro`; `/system/temp` como `tmpfs`.

Evite `cfdisk /dev/vda` interativo na imagem principal: ele altera a tabela de
partições. Para testar ferramentas de filesystem sem risco, use arquivos em
`/system/temp`:

```bash
cd /system/temp

dd if=/dev/zero of=ext4.img bs=1M count=16
mke2fs -q -F -t ext4 ext4.img
e2fsck -fn ext4.img

dd if=/dev/zero of=fat.img bs=1M count=16
mkfs.fat -F 32 fat.img
fsck.fat -n fat.img

mkdir -p mnt
mount -t tmpfs tmpfs mnt
touch mnt/probe
umount mnt
```

`/system/temp` é `tmpfs`; os arquivos somem após o reboot.

## 11. `koma space`

```bash
koma space create dev
koma space list
koma space run dev cat /etc/os-release
koma space shell dev
```

Dentro do space, confira o isolamento:

```bash
echo "$KOMA_SPACE"
mount | grep overlay
touch /system/data/space-marker
exit
```

Depois:

```bash
koma space list
koma space rm dev
```

O `/home` é compartilhado; `/sys`, `/dev` e `/run` são compartilhados;
`/linux/boot` é somente leitura; `/system/data/koma` é isolado. Criar um space
dentro de outro deve falhar (proteção contra aninhamento).

## 12. Persistência e reboot

```bash
printf 'manual\n' > /system/data/koma/manual-marker
printf 'manual\n' > /home/koma/manual-marker
printf 'manual\n' > /linux/manual-marker
printf 'temporario\n' > /system/temp/manual-marker
cat /system/config/machine-id
sync
```

Encerre e suba de novo:

```bash
kill -TERM 1
```

O `komad` trata o sinal, para os serviços e desliga a VM. Depois, suba novamente
com `KOMA_PREBUILT=1` e confira:

```bash
cat /system/data/koma/manual-marker
cat /home/koma/manual-marker
cat /linux/manual-marker
ls /system/temp/manual-marker   # deve não existir
cat /system/config/machine-id   # deve ser o mesmo valor
```

## 13. Encerrar a VM

Não existe o comando `poweroff` no rootfs mínimo. Use uma destas opções:

- **Encerramento gracioso:** `sync` e depois `kill -TERM 1`; o `komad` para os
  serviços e desliga.
- **Sair do QEMU:** no modo `-nographic`, `Ctrl-A` seguido de `x`.
- **Interromper o script:** `Ctrl-C` no terminal do host; o script trata o
  status 130 como encerramento normal.

## 14. Testar uma imagem de teste (koma-selftest)

A imagem de produção não instala `koma-tests`. Para assistir a uma suíte
automatizada manualmente, gere uma imagem de teste com o argumento de selftest
no menu e instale `koma-tests`:

```bash
KOMA_TEST_IMAGE=1 KOMA_GRUB_TIMEOUT=0 \
KOMA_DISK_IMAGE="$PWD/build/output/$BUILD_ID/manual-test.img" \
KOMA_GRUB_EXTRA_CMDLINE="koma.selftest=qemu-apt-$BUILD_ID" \
  ./scripts/docker-dev.sh disk "$BUILD_ID"
```

Depois:

```bash
KOMA_PREBUILT=1 KOMA_DISK_IMAGE="$PWD/build/output/$BUILD_ID/manual-test.img" \
  ./tests/manual/run-qemu.sh "$BUILD_ID"
```

A suíte roda sozinha e desliga a VM; o serial fica em
`build/output/$BUILD_ID/manual-qemu-disk-serial.log`. Troque o prefixo do
`koma.selftest` para `qemu-space-`, `qemu-disk-boot-`, `qemu-state-`,
`qemu-udev-`, `qemu-userland-` ou `qemu-network-` para assistir outra suíte.

## 15. Boot pelo initramfs (stage 1)

Além do disco, é possível iniciar apenas kernel + initramfs:

```bash
KOMA_PREBUILT=1 ./tests/manual/run-qemu.sh --initramfs "$BUILD_ID"
```

O modo direto usa `build/output/$BUILD_ID/initramfs.cpio.zst` (zstd), que o
kernel descompacta com `CONFIG_RD_ZSTD=y`.

Esse modo não usa o rootfs ext4; serve para inspecionar o stage 1 e o shell do
`komad` no initramfs. APT, persistência, `koma space` e os serviços do sistema
definitivo não são representativos nesse modo.

## 16. Múltiplas builds e menu GRUB

A imagem manual padrão lista a build usada no build. Para instalar uma segunda
build e escolher no GRUB, é preciso ter os artefatos e o `.deb` de kernel das
duas builds:

```bash
make kernel-deb BUILD_ID=<outra-build>
make repo
KOMA_DISK_IMAGE="$PWD/build/output/<principal>/manual-multi.img" \
KOMA_GRUB_DEFAULT_BUILD=<principal> \
  ./scripts/docker-dev.sh disk <principal> <outra-build>
```

O menu em `/system/data/koma/boot/grub.cfg` lista as duas entradas e o
`komasys builds` mostra as builds instaladas. Essa é uma operação avançada;
para o fluxo normal, use uma build por imagem.

## 17. Problemas comuns

- **`qemu-system-x86_64` não encontrado:** instale QEMU no host.
- **OVMF não encontrado:** instale `ovmf` ou defina `KOMA_OVMF_CODE` e
  `KOMA_OVMF_VARS` (ou `KOMA_OVMF_BIOS`).
- **Sem `/dev/kvm`:** o QEMU cai para TCG; funciona, mas é mais lento.
- **Imagem não encontrada:** rode `make build` ou confira
  `build/output/<build-id>/koma-disk.img`. Com `KOMA_PREBUILT=1`, o host não
  recompila nada.
- **QEMU não sai:** `Ctrl-A x` no `-nographic`.
- **Console sem prompt:** aguarde a pilha de rede e os TTYs; confira o serial
  em busca de `[FAIL]`.
- **`nmcli` sem conexão:** aguarde o `komad` iniciar D-Bus/iwd/NetworkManager;
  confira `/system/data/logs/NetworkManager/current.log`.
- **`apt update` falha:** use o comando restrito ao `koma.sources` (seção 5.1)
  ou confira a rede.
- **`dpkg --verify` mostra linhas:** registre a saída; o esperado é silêncio.
- **`koma-selftest` desconhecido:** use um prefixo válido de suíte e confirme
  que a imagem foi gerada com `KOMA_TEST_IMAGE=1`.

## 18. Segurança e limpeza

- A imagem manual é descartável; use uma cópia se for testar remoção de
  pacotes, `cfdisk` ou comandos destrutivos.
- Não remova `koma-base`/`koma-kernel` da única imagem; isso pode afetar a
  identidade e o boot.
- A conta `koma`/`koma` é provisória e será substituída pelo instalador em uma
  fase futura.
- Artefatos em `build/` são gerados localmente e não são versionados.
