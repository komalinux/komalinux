# QEMU manual run

Suba a imagem de forma interativa (após gerar o kernel e anotar o `BUILD_ID`):

```bash
./tests/manual/run-qemu.sh 6.18.64-koma.1
```

Para boot direto por kernel + initramfs:

```bash
./tests/manual/run-qemu.sh --initramfs 6.18.64-koma.1
```

Dicas rápidas:
- Use `KOMA_DISK_REUSE=1` para reaproveitar a imagem existente sem recriar.
- Login no console: usuário `koma`, senha `koma` (`sudo` liberado).

## Comandos simples para testar dentro da VM

- **Identidade e kernel:** `uname -a` e `whoami`
- **Montagens e disco:** `lsblk` e `cat /proc/mounts`
- **Rede e serviços:** `ip a`, `nmcli device status` e `iwctl device list`
- **Privilégios e logs:** `sudo -v` e `ls -la /system/data/logs`