# QEMU manual run

Os testes automatizados podem ser executados no container:

```bash
./scripts/docker-dev.sh build
./scripts/docker-dev.sh prepare "$BUILD_ID"
./scripts/docker-dev.sh e2e "$BUILD_ID"
```

Para gerar a imagem usada no boot manual:

```bash
./scripts/docker-dev.sh disk "$BUILD_ID"
```

Suba a imagem de forma interativa no host, sem recompilar:

```bash
KOMA_PREBUILT=1 ./tests/manual/run-qemu.sh "$BUILD_ID"
```

Para boot direto por kernel + initramfs já preparado:

```bash
KOMA_PREBUILT=1 ./tests/manual/run-qemu.sh --initramfs "$BUILD_ID"
```

Dicas rápidas:
- `KOMA_PREBUILT=1` reutiliza initramfs/imagem existentes e exige apenas QEMU/OVMF no host.
- Login no console: usuário `koma`, senha `koma` (`sudo` liberado).

## Comandos simples para testar dentro da VM

- **Identidade e kernel:** `uname -a` e `whoami`
- **Montagens e disco:** `lsblk` e `cat /proc/mounts`
- **Rede e serviços:** `ip a`, `nmcli device status` e `iwctl device list`
- **Privilégios e logs:** `sudo -v` e `ls -la /system/data/logs`