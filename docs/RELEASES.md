# Roadmap & Ciclo de Releases — Koma Linux

Este documento define os marcos de desenvolvimento e a convenção de nomenclatura
de imagens do Koma Linux. Os marcos são diretrizes flexíveis de progresso e
podem ser ajustados conforme a evolução técnica do projeto. O escopo detalhado
de cada fase fica em [FASES](FASES.md).

## Convenção de Nomenclatura (`config/release.env`)

| Estágio | Formato do Artefato | Significado |
| :--- | :--- | :--- |
| **`alpha`** | `koma-<versao>-alpha-YYYYMMDD[-vN]` | Desenvolvimento ativo da arquitetura base; mudanças estruturais frequentes. |
| **`beta`** | `koma-<versao>-beta-YYYYMMDD[-vN]` | Funcionalidades principais do ciclo congeladas; foco em estabilidade, instalação e testes E2E. |
| **`rc1`, `rc2`...** | `koma-<versao>-rcN-YYYYMMDD[-vN]` | Candidata a lançamento; apenas correções críticas antes da release estável. |
| **`release`** | `koma-<versao>` | Lançamento estável do ciclo (ex.: `koma-27`, `koma-27.1`). |

Regras:

- `config/release.env` é a fonte única (`KOMA_VERSION` e `KOMA_STAGE`);
  `scripts/lib/release-name.sh` gera o nome-base e o caminho do artefato.
- `scripts/build-disk-image.sh` grava a imagem com esse nome no diretório da
  build e mantém o link `koma-disk.img` apontando para a última imagem gerada.
- `-vN` só aparece em colisão: a primeira imagem do dia usa o nome base e as
  seguintes recebem `-v2`, `-v3`, ...
- `KOMA_VERSION` é a versão da **distribuição**, independente do SemVer dos
  crates `koma`, `komad`, `komasys`, `koma-selftest` e `koma-common`.
- Enquanto o projeto está na série `0.x`, `KOMA_VERSION` acompanha o marco
  (`0.1`, `0.2`, ...). No congelamento da linha 27, `KOMA_VERSION` passa a
  `27` antes de gerar `27-rc1`; a série `0.x` não continua depois disso.

---

## Marcos Planejados (Rumo ao Koma 27)

### `0.1-alpha` — Migração limpa e base funcional mínima (Concluído)
* **Objetivo:** Consolidar o boot mínimo sem `systemd`, o layout canônico
  (`/linux`, `/system`, `/home`) e a supervisão via `komad` (PID 1) com a CLI
  `komasys`.
* **Critérios de saída:**
  * [x] Workspace Rust e kernel próprio com módulos assinados.
  * [x] Initramfs, imagem GPT, `komad` PID 1 e `koma space` validados no QEMU.
  * [x] Separação de versionamento SemVer independente dos crates (`koma`, `komad`, `komasys`, `koma-selftest`, `koma-common`).
  * [x] Padronização do identificador de builds/imagens via `config/release.env`.
  * [x] Limpeza final de scripts experimentais legados.
  * [x] Suíte `koma-selftest` e E2E validando boot e supervisão básica no QEMU.

### `0.2-alpha` — Integração Debian (`apt`/`dpkg`), `koma-base` e Repositório de Pacotes (2A/2B/2C concluídas; 2D planejada)
* **Objetivo:** Colocar `apt`/`dpkg` no controle do userland, transformando
  identidade, kernel e políticas em pacotes, mantendo o Koma sem `systemd`.
  Dividido em quatro subfases.
* **Critérios de saída:**
  * [x] **2A:** `.deb` de `komad`, `koma`, `komasys` e `koma-tests` gerados com versão SemVer + revisão automática (`-1`, `-2`, ...) e validados com `dpkg-deb -I`/`-c`.
  * [x] **2B:** `koma-base` (os-release/issue, fontes deb822, pinos `-1`, helper `koma-grub-menu` e `dpkg-divert` idempotente sobre `base-files`) e `koma-kernel-6.18.64-koma.<N>` (payload em `/linux/boot/kernel/<build-id>/`, módulos em `/linux/resources/lib/modules/<build-id>/`, registro por symlinks em `/system/data/koma/builds/`) + metapacote `koma-kernel`, validados com `dpkg-deb -I`/`-e` por `make test-packages`.
  * [x] **2C:** repositório APT local assinado (`make repo`), rootfs Debian via `mmdebstrap`/`apt` (`make rootfs`) e imagem `koma-0.2-alpha-20261213.img` montada via `apt`/`dpkg`, com `KOMA_VERSION=0.2`.
  * [x] **2C:** `apt install`, `apt remove`, `apt upgrade` e `dpkg --verify` preservando os symlinks da raiz e sem puxar `systemd` (`test-qemu-apt.sh`).
  * [ ] **2D:** repositório APT remoto assinado em HTTPS e `apt update`/`apt upgrade` reais em QEMU com rede.
    * [ ] chave de assinatura dedicada, privada fora do Git (GitHub Secrets) e pública embarcada no `koma-base`;
    * [ ] repositório completo (`dists/` + `pool/`) publicado no GitHub Pages; Releases reservados a imagens e artefatos;
    * [ ] fontes local (`KOMA_TEST_IMAGE=1`) e remota (produção) separadas no build do rootfs;
    * [ ] publicação curada (últimas revisões + kernels retidos) e fallback documentado para os limites do Pages;
    * [ ] E2E remoto validando assinatura, instalação real e boot após o upgrade.
  * [ ] Kernel ativo nunca removido por atualização; builds antigas seguem selecionáveis no GRUB (critério validado pelo E2E remoto do 2D).
  * [x] E2E verdes, sem reintroduzir `unlock`, `seed-on-missing` ou `System Space`.

### `0.3-alpha` — Serviços Declarativos e Controle do `komad`
* **Objetivo:** Mover a tabela de serviços do Rust do `komad` para arquivos
  versionados e completar o controle de serviços pelo `komasys`, sem
  transformar o `komad` em `systemd`.
* **Critérios de saída:**
  * [ ] Schema estável em `/system/config/koma/services/*.toml` (nome, binário, argumentos, dependências, prontidão, reinício, logs, ambiente e shutdown).
  * [ ] Configuração inválida gera erro claro e fallback seguro, sem derrubar o PID 1.
  * [ ] `status [serviço]`, `start`, `stop` e `restart` operam pelo socket e refletem o estado real.
  * [ ] Logs permanecem em arquivo direto em `/system/data/logs`.
  * [ ] Pilha D-Bus → iwd → NetworkManager sobe na ordem correta; TTYs mantêm o comportamento atual.
  * [ ] Testes unitários cobrem parser, ordem e validação.

### `0.4-alpha` — Usuários, Permissões e Login Completo em Modo Texto
* **Objetivo:** Tornar o sistema utilizável por contas locais com login textual
  funcional, sem `systemd`.
* **Critérios de saída:**
  * [ ] Contas em `/etc/passwd`, `/etc/shadow` e `/etc/group`, com usuário não-root.
  * [ ] Elevação de privilégio via `sudo`/`doas`.
  * [ ] Login funcional nos TTYs, hostname, timezone e layout de teclado.
  * [ ] `koma space` executável com segurança por usuário comum.

### `0.99-beta` — ISO Live e Instalador em Modo Texto
* **Objetivo:** Sistema instalável em hardware real e VMs com experiência
  completa de primeira instalação.
* **Critérios de saída:**
  * [ ] ISO híbrida UEFI com suporte a `non-free-firmware`.
  * [ ] Instalador TUI: seleção de disco, GPT `KOMA-ESP` + `KOMA-ROOT`, base via `apt`/`dpkg`, GRUB e provisionamento inicial (usuário, senha, hostname, fuso, teclado).
  * [ ] Layout `/linux`, `/system` e `/home` congelado; `/system/data` é o armazenamento persistente definitivo.
  * [ ] Nenhuma mudança estrutural pendente no layout e no empacotamento.

### `27-rc1` → `Koma 27` (`release`) — Ambiente Gráfico & Desktop
* **Objetivo:** Primeira release estável oficial da distribuição, com sessão
  gráfica funcional sem `systemd`.
* **Critérios de saída:**
  * [ ] Sessão sem `systemd`: `elogind` + `greetd` no `tty1`, mantendo `tty2`..`tty6` e serial em texto.
  * [ ] Ambiente desktop padrão XFCE e áudio com PipeWire + WirePlumber.
  * [ ] `KOMA_VERSION=27` e `KOMA_STAGE=rc1`/`rc2`/... em `config/release.env`.
  * [ ] Todos os testes E2E e `koma-selftest` passando em VM e hardware de referência.
  * [ ] Fluxo de atualização via `apt upgrade` validado sem quebra de boot ou remoção de kernel ativo.
  * [ ] Publicação da ISO final `koma-27.iso` e documentação de instalação.

---

## Backlog sem fase fixa

Itens registrados em [FASES](FASES.md) §8, sem marco associado:

- testes de falha de energia no QEMU durante `apt`/`dpkg` e recuperação com `dpkg --configure -a`;
- integração opcional do `koma space` na sessão gráfica.
