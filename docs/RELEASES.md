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
  crates `koma`, `komad`, `komasys` e `koma-selftest`.
- Enquanto o projeto está na série `0.x`, `KOMA_VERSION` acompanha o marco
  (`0.1`, `0.2`, ...). No congelamento da linha 27, `KOMA_VERSION` passa a
  `27` antes de gerar `27-rc1`; a série `0.x` não continua depois disso.

---

## Marcos Planejados (Rumo ao Koma 27)

### `0.1-alpha` — Fundação & Arquitetura Base (Concluído)
* **Objetivo:** Consolidar o boot mínimo sem `systemd`, o layout canônico
  (`/linux`, `/system`, `/home`) e a supervisão via `komad` (PID 1) com a CLI
  `komasys`.
* **Critérios de saída:**
  * [x] Separação de versionamento SemVer independente dos crates (`koma`, `komad`, `komasys`, `koma-selftest`).
  * [x] Padronização do identificador de builds/imagens via `config/release.env`.
  * [x] Limpeza final de scripts experimentais legados (Fase 1).
  * [x] Suíte `koma-selftest` validando boot e supervisão básica no QEMU.

### `0.2-alpha` — Integração Debian (`apt` / `dpkg`) (Atual)
* **Objetivo:** Colocar `apt`/`dpkg` no controle do userland, transformando
  identidade, kernel e políticas em pacotes, mantendo o Koma sem `systemd`.
* **Critérios de saída:**
  * [ ] `koma-base` empacotado (os-release, issue, fontes, pinos, `dpkg-divert` sobre `base-files` e `Provides`).
  * [ ] `koma-kernel-<versao>` empacotado, com o metapacote `koma-kernel`.
  * [ ] Pacote `koma-tests` com o `koma-selftest`, instalado apenas em imagens de teste/CI.
  * [ ] Imagem de produção gerada sem `koma-selftest`.
  * [ ] `apt`/`dpkg` operando sobre `/linux/resources` e `/system/config`, com `/system/data` como `/var`.
  * [ ] `apt install`, `apt remove` e `apt upgrade` preservando os symlinks da raiz.
  * [ ] `systemd`, `systemd-sysv` e `libpam-systemd` bloqueados por pin.
  * [ ] Kernel ativo nunca removido por atualização; builds antigas seguem selecionáveis no GRUB.
  * [ ] `koma-base` verificável com `dpkg -S` e `dpkg --verify`.
  * [ ] E2E existentes verdes, sem reintroduzir `unlock`, `seed-on-missing` ou `System Space`.

### `0.3-alpha` — Serviços Declarativos
* **Objetivo:** Mover a tabela de serviços do Rust do `komad` para arquivos
  versionados, sem transformar o `komad` em `systemd`.
* **Critérios de saída:**
  * [ ] Schema estável em `/system/config/koma/services/*.toml` (nome, binário, argumentos, dependências, prontidão, reinício, logs, ambiente e shutdown).
  * [ ] Configuração inválida gera diagnóstico claro e fallback seguro, sem derrubar o PID 1.
  * [ ] Pilha D-Bus → iwd → NetworkManager sobe na ordem correta.
  * [ ] TTYs e logs mantêm o comportamento atual.
  * [ ] Testes unitários cobrem parser, ordem e validação.

### `0.4-alpha` — `komasys` completo
* **Objetivo:** Transformar o `komasys` em CLI administrativa completa sobre o
  socket do `komad`.
* **Critérios de saída:**
  * [ ] `status`, `start`, `stop`, `restart` e `logs` operam pelo socket e refletem o estado real.
  * [ ] `kernel list`, `kernel default` e `kernel verify` validam assinaturas sem instalar pacotes.
  * [ ] `diag` verifica layout, mounts, `/etc`, `/var`, serviços, `dpkg`/`apt` e pinos quando existirem.
  * [ ] Comandos removidos continuam rejeitados com código de uso.

### `0.99-beta` — Instalador, ISO & Congelamento de Arquitetura
* **Objetivo:** Sistema instalável em hardware real e VMs com experiência
  completa de primeira instalação.
* **Critérios de saída:**
  * [ ] Instalador TUI funcional (particionamento, gravação do sistema, bootloader).
  * [ ] Geração de ISO híbrida com suporte a `non-free-firmware`.
  * [ ] Layout `/linux`, `/system` e `/home` congelado; `/system/data` é o armazenamento persistente definitivo.
  * [ ] Nenhuma mudança estrutural pendente no layout e no empacotamento.

### `27-rc1` → `Koma 27` (`release`)
* **Objetivo:** Primeira release estável oficial da distribuição.
* **Critérios de saída:**
  * [ ] `KOMA_VERSION=27` e `KOMA_STAGE=rc1`/`rc2`/... em `config/release.env`.
  * [ ] Todos os testes E2E e `koma-selftest` passando em VM e hardware de referência.
  * [ ] Fluxo de atualização via `apt upgrade` validado sem quebra de boot ou remoção de kernel ativo.
  * [ ] Publicação da ISO final `koma-27.iso` e documentação de instalação.

---

## Backlog sem fase fixa

Itens registrados em [FASES](FASES.md) §6.3, sem marco associado:

- repositório `deb822` de teste (quando o fluxo local de `apt`/`dpkg` estiver estável);
- drivers out-of-tree casados por Build ID;
- `komasys diag --audit`;
- observabilidade do `komad` em JSON;
- testes de falha de energia e recuperação do `dpkg`;
- documentação de recuperação passo a passo.
