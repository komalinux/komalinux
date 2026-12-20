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
- `scripts/build-disk-image.sh` grava a imagem crua com esse nome no diretório
  da build, gera a versão comprimida `.img.zst` para publicação e mantém o link
  `koma-disk.img` apontando para a última imagem crua gerada.
- `-vN` só aparece em colisão: a primeira imagem do dia usa o nome base e as
  seguintes recebem `-v2`, `-v3`, ...
- `KOMA_VERSION` é a versão da **distribuição**, independente do SemVer dos
  crates `koma`, `komad`, `komasys`, `koma-selftest` e `koma-common`.
- Enquanto o projeto está na série `0.x`, `KOMA_VERSION` acompanha o marco
  (`0.1`, `0.2`, ...). No congelamento da linha 27, `KOMA_VERSION` passa a
  `27` antes de gerar `27-rc1`; a série `0.x` não continua depois disso.

---

## Tags Git e GitHub Releases (Fase 2D)

Cada Release do GitHub tem uma tag Git que representa a **release da
distribuição** (não o Build ID do kernel):

- a tag é o nome-base de `scripts/lib/release-name.sh` com o prefixo `koma-`
  substituído por `v`: `koma-0.3-alpha-20261220` → `v0.3-alpha-20261220`;
- em colisão no mesmo dia, o sufixo `-vN` acompanha a release:
  `v0.3-alpha-20261220-v2`, `v0.3-alpha-20261220-v3`, ...;
- com `KOMA_STAGE=release`, `koma-0.3` → `v0.3`;
- a tag **não** é o Build ID do kernel: `6.18.69-koma.<N>` é apenas a versão
  do pacote `koma-kernel-<build-id>`. Não são criadas tags por build de kernel
  (`koma.2`, `koma.3`, ...); kernels antigos ficam arquivados como assets das
  Releases antigas, nunca no `pool/` do Pages.

Relação tag → assets de um Release:

- `koma-kernel-<build-id>_<build-id>-1_amd64.deb` e o metapacote
  `koma-kernel_<build-id>-1_all.deb` correspondente (exatamente um pacote
  versionado por Release; o metapacote deve depender exatamente dele);
- opcionalmente a imagem `.img.zst` com o mesmo nome da release derivado da tag:
  tag `v0.3-alpha-20261220` → `koma-0.3-alpha-20261220.img.zst` (e
  `v0.3-alpha-20261220-v2` → `koma-0.3-alpha-20261220-v2.img.zst`); o `.img`
  cru continua local para QEMU/E2E e não é publicado;
- o workflow de publicação roda em `push` na branch `release/apt` (merge do
  PR vindo da `main`) ou em `workflow_dispatch` manual; ele seleciona a Release
  publicada mais recente que tenha os dois assets do kernel, compila os pacotes
  Koma a partir da `release/apt` e publica no Pages o repositório curado.
  Publicar uma Release não dispara o workflow.

Exemplo com o helper `gh` local:

```bash
BASE=$(./scripts/lib/release-name.sh)   # koma-0.3-alpha-20261220
TAG="v${BASE#koma-}"                    # v0.3-alpha-20261220
./scripts/upload-kernel-release.sh --tag "$TAG" \
  --build-id 6.18.69-koma.1 \
  --image "build/output/6.18.69-koma.1/${BASE}.img.zst"
# Revisar e publicar o draft (ou acrescentar --publish).
# Em colisão no mesmo dia: --tag "${TAG}-v2" e imagem "...-v2.img.zst".
```

O helper cria/atualiza um Release em rascunho apontando para o commit atual
(`--target`), anexa os `.deb` do kernel e a imagem, e falha se a tag/Release já
estiver publicada (não move nem reutiliza uma tag publicada). Sem `--tag`, ele
deriva a tag de `release-name.sh` e usa `-v2`, `-v3`, ... se necessário. O
workflow usa `KOMA_GPG_PRIVATE_KEY` (e `KOMA_GPG_PASSPHRASE` opcional) do
environment `production`; a chave pública oficial pode ficar versionada em
`config/koma-archive-keyring.gpg`. A configuração inicial do GitHub (Pages com
Source=GitHub Actions, branch `release/apt` protegida e permitida no environment
`github-pages`, environment `production`, Secrets) está detalhada no
[README](../README.md).

Se a Release já está publicada e só falta anexar ou substituir a imagem
`.img.zst`, o asset pode ser enviado manualmente sem mover a tag nem reenviar o
kernel:

```bash
gh release upload v0.3-alpha-20261220 \
  build/output/6.18.69-koma.1/koma-0.3-alpha-20261220.img.zst
# --clobber apenas quando for substituir um asset existente com o mesmo nome.
```

A imagem publicada é uma imagem GPT crua comprimida com zstd; para QEMU ou
gravação em mídia, descompacte antes:

```bash
zstd -d koma-0.3-alpha-20261220.img.zst -o koma-0.3-alpha-20261220.img
```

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

### `0.2-alpha` — Integração Debian (`apt`/`dpkg`), `koma-base` e Repositório de Pacotes (2A/2B/2C/2D concluídas)
* **Objetivo:** Colocar `apt`/`dpkg` no controle do userland, transformando
  identidade, kernel e políticas em pacotes, mantendo o Koma sem `systemd`.
  Dividido em quatro subfases.
* **Critérios de saída:**
  * [x] **2A:** `.deb` de `komad`, `koma`, `komasys` e `koma-tests` gerados com versão SemVer + revisão automática (`-1`, `-2`, ...) e validados com `dpkg-deb -I`/`-c`.
  * [x] **2B:** `koma-base` (os-release/issue, fontes deb822, pinos `-1`, helper `koma-grub-menu` e `dpkg-divert` idempotente sobre `base-files`) e `koma-kernel-6.18.64-koma.<N>` (payload em `/linux/boot/kernel/<build-id>/` com apenas `initramfs.cpio.zst` comprimido com `zstd -19`, módulos em `/linux/resources/lib/modules/<build-id>/`, registro por symlinks em `/system/data/koma/builds/`) + metapacote `koma-kernel`, validados com `dpkg-deb -I`/`-e` por `make test-packages`.
  * [x] **2C:** repositório APT local assinado (`make repo`), rootfs Debian via `mmdebstrap`/`apt` (`make rootfs`) e imagem `koma-0.2-alpha-20261213.img` montada via `apt`/`dpkg`, com `KOMA_VERSION=0.2`.
  * [x] **2C:** `apt install`, `apt remove`, `apt upgrade` e `dpkg --verify` preservando os symlinks da raiz e sem puxar `systemd` (`test-qemu-apt.sh`).
  * [x] **2D:** repositório APT remoto assinado em HTTPS e `apt update`/`apt upgrade` reais em QEMU com rede (implementado e publicado no GitHub Pages).
    * [x] um único repositório Git (`komalinux`); Pages via GitHub Actions artifact (`upload-pages-artifact` + `deploy-pages`), sem branch `gh-pages`; URL inicial `https://komalinux.github.io/komalinux/`;
    * [x] perfis `KOMA_REPO_PROFILE=local|release` no `koma-base`, com a mesma chave em `/usr/share/keyrings/koma-archive-keyring.gpg` (pacote em `/linux/resources/share/keyrings/koma-archive-keyring.gpg`); `local` usa chave de teste + `file:///system/data/koma/repo`, `release` usa chave oficial + HTTPS;
    * [x] chave de assinatura dedicada: pública versionada/exportada no CI, privada somente em GitHub Secrets/Environment `production` protegido, nunca no Git;
    * [x] compilação do kernel local; `.deb` do kernel (pacote versionado + metapacote) e a imagem `.img.zst` gerada localmente são anexados como assets de um Release em rascunho; workflow em `push` na `release/apt`/`workflow_dispatch` manual seleciona a Release publicada mais recente com os dois assets do kernel, compila os cinco pacotes Koma no perfil `release`, assina e publica no Pages (o CI não compila kernel nem monta imagem);
    * [x] curadoria do repo publicado: última revisão de cada pacote + 1 kernel mais recente; validar correspondência `koma-kernel` × `koma-kernel-<build-id>` e `koma-base` no perfil `release`; `koma-tests` pode ir ao Pages para E2E, mas nunca à imagem de produção; kernels antigos ficam arquivados em Releases, não no Pages;
    * [x] bootstrap do rootfs `release` usa repo local temporário assinado com a chave local de bootstrap, remove repo/fonte/chave temporários e não inclui `/system/data/koma/repo` na imagem de produção; a imagem final mantém apenas a chave pública oficial embutida pelo `koma-base`; `active-build` gravado deterministicamente no chroot;
    * [x] retenção local do kernel: `active-build` + `previous-build`, helper de `APT::NeverAutoRemove` (regex ancorada, fail-safe, recalculado no `postrm`, sem `prerm`); ignorar `uname -r` do host em chroot;
    * [x] publicação com `InRelease`/`Release.gpg`, `.nojekyll` e polling/retry no E2E remoto; o CI gera o repo do zero sem reaproveitar o `pool/` antigo;
    * [x] fallback documentado para repo *flat*/CDN/VPS quando o volume/banda justificar; domínio próprio e `koma-packages` adiados para depois da primeira ISO;
    * [x] E2E remoto validando assinatura, instalação real e boot após o upgrade (implementado como opt-in `KOMA_E2E_REMOTE=1`; execução contra o Pages real pendente da configuração inicial do GitHub).
  * [x] Kernel ativo nunca removido por atualização; builds antigas seguem selecionáveis no GRUB (retenção e E2E local/remoto opt-in implementados).
  * [x] E2E verdes, sem reintroduzir `unlock`, `seed-on-missing` ou `System Space`.

### `0.3-alpha` — Serviços Declarativos e Controle do `komad` (Em andamento)
* **Kernel atual:** `6.18.69-koma.<N>` (`config/versions.env`).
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
