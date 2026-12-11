# Koma OS — Fases

> **Leia junto com:** [ARQUITETURA](ARQUITETURA.md).
>
> **Convenções:**
> - **Atual**: escopo desta sessão/repositório.
> - **Concluído**: implementado e validado no `komalinux`.
> - **Próxima**: escopo fechado em alto nível, detalhado após a Fase 1 rodar.
> - **Futura**: direção registrada, sem detalhamento nesta fase.

---

## 1. Estado em uma página

| Área | Estado | Evidência |
| --- | --- | --- |
| Workspace Rust (`komad`, `komasys`, `koma`, `koma-selftest`) | Concluído | `cargo check/test --workspace` verdes |
| Kernel próprio e assinatura de módulos | Concluído | `scripts/build-kernel.sh`, `src/kernel/base.config` |
| Initramfs e árvore de userland | Concluído | `scripts/build-initramfs.sh` |
| Imagem GPT + OVMF + GRUB2 | Concluído | `scripts/build-disk-image.sh` |
| `komad` PID 1, udev, rede, TTYs, logs, socket | Concluído | testes E2E de disco/udev/rede/userland |
| `koma space` OverlayFS + namespaces | Concluído | testes unitários e `test-qemu-space.sh` |
| Ambiente Docker de desenvolvimento | Concluído | `Dockerfile`, `scripts/docker-dev.sh` |
| Imagem de produção sem `koma-selftest` | Próxima | hoje a imagem é de desenvolvimento/teste |
| Pacote `koma-tests` | Próxima | empacotamento Debian, somente em imagens de teste |
| Documentação de arquitetura e fases | Concluído | este documento + `ARQUITETURA.md` |
| `apt`/`dpkg` + `koma-base` | Próxima | especificação em `ARQUITETURA.md` §10 |
| Definições de serviço externalizadas | Próxima | hoje no Rust do `komad` |
| `komasys` completo | Próxima | hoje `status`/`builds` |
| ISO live, instalador, ambiente gráfico | Futura | depende das etapas anteriores |

---

## 2. Fase 1 — Migração limpa e base funcional mínima (concluída)

### 2.1. Objetivo

Partir do repositório novo `komalinux` com apenas o necessário para compilar,
montar a imagem e validar o fluxo completo de boot no QEMU, sem carregar o
modelo antigo do `komaos-lab`.

### 2.2. Entregas

- workspace Rust com `komad`, `komasys`, `koma` e `koma-selftest`;
- kernel próprio com `src/kernel/base.config` e pipeline de assinatura;
- scripts independentes de build do kernel, userland, initramfs e imagem;
- imagem GPT com ESP FAT32 e raiz ext4;
- boot por OVMF/GRUB2 com `switch_root` para o `komad`;
- PID 1 com supervisão de `systemd-udevd`, D-Bus, iwd, NetworkManager e TTYs;
- logs rotativos por serviço em `/system/data/logs`;
- socket `/run/koma/komad.sock` e CLI `komasys status|builds`;
- `koma space` com OverlayFS, namespaces e bloqueio de space aninhado;
- `/etc` construído na imagem a partir de `src/userland/etc`;
- testes unitários e E2E migrados e adaptados;
- ambiente Docker reproduzível para build, testes estáticos e E2E.

### 2.3. Removido definitivamente

- modelo de `/linux` somente leitura;
- `unlock`, `lock`, `unlocked`, `remount_linux` e arquivos de estado
  correspondentes;
- `seed-on-missing` e cópia de defaults em runtime;
- `src/userland/defaults/`;
- `System Space` e `/system/services`;
- gerenciador de pacotes/upgrade atômico próprio (`upgrade`, `kexec` de
  atualização, repositório mock, download/instalação de builds pelo `komad`);
  o suporte de kernel a kexec permanece apenas como capacidade de recuperação;
- scripts experimentais antigos em `scripts/vibe/`;
- spikes, testes de repositório mock e testes de upgrade via kexec.

### 2.4. Decisões mantidas nesta fase

- `/system/data` é o armazenamento persistente definitivo de estado, logs,
  caches e dados. Não existe `/system/state` nem migração planejada; o layout
  `/linux` + `/system` é estável.
- As definições de serviço do `komad` permanecem no Rust. Externalizá-las para
  arquivos de configuração é melhoria futura, não bloqueante.
- O kernel versionado e o `koma-base` são especificados agora, mas
  implementados na próxima fase.
- `koma-selftest` é um binário separado do PID 1 e existe apenas para testes.
  A imagem de produção não deve incluí-lo; o pacote `koma-tests` entra na fase
  de empacotamento Debian e será instalado apenas em imagens de teste/CI.
- O ambiente de desenvolvimento recomendado é Docker. O QEMU manual continua
  podendo rodar no host com `KOMA_PREBUILT=1`, usando artefatos gerados no
  container.

### 2.5. Critérios de aceite

- [x] `cargo check --workspace` passa.
- [x] `cargo test --workspace` passa.
- [x] `bash -n` passa em todos os scripts migrados.
- [x] nenhum script referencia `komaos-lab`, `src/userland/defaults`,
      `src/repo-mock` ou `/system/services`.
- [x] build do kernel gera `build/output/<build-id>` completo.
- [x] `tests/artifacts/run.sh <build-dir>` passa.
- [x] `tests/e2e/test-qemu-space.sh <build-id>` passa.
- [x] `tests/e2e/test-qemu-disk-boot.sh <build-id>` passa.
- [x] `tests/e2e/test-qemu-udev.sh <build-id>` passa.
- [x] `tests/e2e/test-qemu-userland.sh <build-id>` passa.
- [x] `tests/e2e/test-qemu-network.sh <build-id>` passa.
- [x] `tests/e2e/test-qemu-state.sh <build-id>` passa.
- [x] `tests/manual/run-qemu.sh <build-id>` validado manualmente no QEMU.

Os itens de build/QEMU dependem do host ter kernel sources, QEMU, OVMF, GRUB,
`mtools`, `sgdisk`, `fakeroot` e o target Rust `musl`.

### 2.6. Comandos de validação

```bash
# 1. estático
./tests/run.sh static

# 2. kernel (gera o Build ID e incrementa build/cache/build-counter)
./scripts/build-kernel.sh
BUILD_ID=6.18.64-koma.1   # substitua pelo ID impresso pelo build-kernel.sh

# 3. artefatos
./tests/run.sh artifacts "$BUILD_ID"

# 4. initramfs + imagem
./tests/run.sh prepare "$BUILD_ID"
./scripts/build-disk-image.sh "$BUILD_ID"

# 5. QEMU (executa os suites em sequência)
./tests/run.sh e2e "$BUILD_ID"

# 6. interativo
./tests/manual/run-qemu.sh "$BUILD_ID"
```

> O `BUILD_ID` acima é ilustrativo. Use exatamente o ID impresso por
> `build-kernel.sh` (`[PASS] kernel-builder <build-id>`) ou o diretório criado
> em `build/output/`.

---

## 3. Próxima fase — integração Debian e `koma-base`

### 3.1. Objetivo

Colocar `apt`/`dpkg` no controle do userland e transformar identidade, kernel e
políticas em pacotes.

### 3.2. Escopo em alto nível

- criar o pacote `koma-base` com `os-release`, `issue`, fontes, pinos,
  `dpkg-divert` e `Provides`;
- empacotar o kernel como `koma-kernel-<versão>` e o metapacote `koma-kernel`;
- criar o pacote `koma-tests` com o `koma-selftest`, sem instalá-lo na imagem
  de produção;
- montar a imagem com `apt`/`dpkg` operando sobre `/linux/resources` e
  `/system/config`;
- usar `/system/data` como `/var` (banco do `dpkg`, caches, logs);
- validar instalação, remoção, upgrade e `dpkg --verify`;
- manter builds antigas selecionáveis no GRUB.

### 3.3. Critérios preliminares

- `apt install`, `apt remove` e `apt upgrade` não quebram os symlinks da raiz.
- `koma-base` instalado e verificável com `dpkg -S`/`dpkg --verify`.
- `systemd`, `systemd-sysv` e `libpam-systemd` bloqueados por pin.
- kernel ativo nunca removido por uma atualização.
- testes E2E existentes continuam verdes.
- nenhum `unlock`, `seed-on-missing` ou `System Space` reintroduzido.

---

## 4. Fase seguinte — externalização de serviços do `komad`

### 4.1. Objetivo

Mover a tabela de serviços do código Rust para arquivos de configuração
versionados, sem transformar o `komad` em `systemd`.

### 4.2. Escopo em alto nível

- formato declarativo em `/system/config/koma/services/*.toml`;
- campos: nome, binário, argumentos, dependências, prontidão, reinício, logs,
  ambiente e política de shutdown;
- validação de configuração inválida sem derrubar o PID 1;
- migração transparente da tabela atual;
- documentação do contrato.

### 4.3. Critérios preliminares

- a pilha D-Bus → iwd → NetworkManager continua subindo na ordem correta;
- TTYs e logs mantêm o comportamento atual;
- configuração inválida gera diagnóstico claro e fallback seguro;
- testes unitários cobrem parser, ordem e validação.

---

## 5. Fase seguinte — refinamento do `komasys`

### 5.1. Objetivo

Transformar o `komasys` em CLI administrativa completa sobre o socket do
`komad`.

### 5.2. Escopo em alto nível

```text
komasys status [serviço]
komasys start <serviço>
komasys stop <serviço>
komasys restart <serviço>
komasys logs <serviço> [--lines N] [-f]
komasys kernel list
komasys kernel default <build_id>
komasys kernel verify [<build_id>]
komasys diag
```

### 5.3. Critérios preliminares

- comandos de serviço operam pelo socket e refletem o estado real;
- `kernel` lista e valida assinaturas sem instalar pacotes;
- `diag` verifica layout, mounts, `/etc`, `/var`, serviços, `dpkg`/`apt` e
  pinos quando existirem;
- comandos removidos continuam rejeitados com código de uso.

---

## 6. Fases futuras — camadas superiores

### 6.1. ISO live e instalador

- ISO híbrida UEFI em modo texto;
- particionamento GPT `KOMA-ESP` + `KOMA-ROOT`;
- cópia da base, kernel, initramfs, firmware e menu GRUB;
- provisionamento de conta administrativa, hostname, fuso e teclado;
- validação de boot offline e recuperação.

### 6.2. Ambiente gráfico

- login gráfico em `tty1` com `elogind` + `greetd` + UI;
- `tty2`..`tty6` e console serial para recuperação;
- ambiente inicial XFCE; KDE/Cinnamon instaláveis por `apt`;
- áudio com PipeWire + WirePlumber;
- `koma space` como `User Space` gráfico opcional;
- nenhum `systemd` como init.

### 6.3. Backlog sem fase fixa

- drivers out-of-tree casados por Build ID;
- `komasys diag --audit`;
- repositório deb822 de teste;
- observabilidade do `komad` em JSON;
- testes de falha de energia e recuperação do `dpkg`;
- documentação de recuperação passo a passo.

---

## 7. Gates de qualidade

### 7.1. Por sessão de código

- `./scripts/docker-dev.sh static` (ou `./tests/run.sh static` no host);
- o gate cobre fmt, check, clippy, test, `bash -n`, `git diff --check` e
  `shellcheck`.

### 7.2. Por build de kernel

- artefatos completos e hashes consistentes;
- módulos assinados e catálogo não vazio;
- `./tests/run.sh artifacts <build-id>` verde;
- config efetiva sem watchdog.

### 7.3. Por entrega de sistema

- imagem GPT válida;
- boot OVMF/GRUB até `komad`;
- E2E de space, disco, estado, udev, userland e rede verdes;
- nenhum `[FAIL]`, kernel panic ou aviso de overlayfs nos logs seriais.

---

## 8. Riscos transversais

| Risco | Mitigação |
| --- | --- |
| Carregar lógica antiga do `komaos-lab` | Fase 1 removeu explicitamente `unlock`, seed, `System Space` e upgrade próprio; revisão de referências antes de fechar a fase. |
| Divergência entre initramfs e imagem | Ambos reutilizam a mesma árvore `mvp-initramfs/`. |
| Kernel e módulos de builds diferentes | Catálogo por Build ID e validação por `vermagic`/assinatura. |
| `systemd` voltar como init | `komad` é o PID 1 por contrato; pinos entram na fase `koma-base`. |
| Perda de configuração em upgrade | Próxima fase trata `conffiles` e `/system/config` explicitamente. |
| `apt` quebrar symlinks da raiz | Validar layout e `dpkg --verify` na fase de integração. |
| Firmware ausente no hardware real | Catálogo completo empacotado na imagem e testado no E2E de rede. |

---

## 9. Referências

- [ARQUITETURA](ARQUITETURA.md) — especificação técnica atual e modelo alvo de
  empacotamento.
- `../komaos-lab` — referência histórica somente leitura; não é fonte de
  verdade deste repositório.
