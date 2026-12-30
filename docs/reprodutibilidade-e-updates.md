# Entendendo e reduzindo o download do `bootc upgrade`

Este documento explica por que uma imagem bootc pode baixar centenas de MB
mesmo quando **nenhum pacote mudou**, como diagnosticar exatamente quais
camadas estão causando isso e como aplicar as correções em outras imagens.

O caso usado como exemplo é a imagem
`ghcr.io/ferlinuxdebian/bootc-gnome-minimal-f45`, mas os conceitos e as receitas
valem para qualquer imagem bootc/baseada em camadas OCI.

## Sumário

1. [Resumo executivo](#1-resumo-executivo)
2. [Como o `bootc upgrade` funciona](#2-como-o-bootc-upgrade-funciona-o-mínimo-para-entender)
3. [Diagnóstico](#3-diagnóstico-por-que-o-download-era-grande-sem-atualização)
4. [As quatro causas e as correções](#4-as-quatro-causas-e-as-correções)
5. [Resultado no projeto](#5-resultado-no-projeto)
6. [Como aplicar em outra imagem](#6-como-aplicar-em-outra-imagem-checklist)
7. [Alavancas avançadas](#7-alavancas-avançadas-e-quando-usar)
8. [Armadilhas comuns](#8-armadilhas-comuns)
9. [Glossário](#9-glossário)
10. [Apêndice A — Script de diagnóstico](#apêndice-a--script-de-diagnóstico-bash--skopeo--jq)
11. [Apêndice B — Números reais](#apêndice-b--números-reais-do-projeto)
12. [Referências](#referências)

---

## 1. Resumo executivo

O problema não era atualização de pacotes: era **falta de reprodutibilidade do
build**. Pequenas diferenças (timestamps, arquivos temporários, banco de dados
volátil) mudavam o conteúdo de algumas camadas. Como uma camada OCI é atômica,
o `bootc upgrade` baixa a camada inteira mesmo que só um arquivo pequeno tenha
mudado.

As correções aplicadas foram:

| Correção | Camada que estabilizou | Ganho observado |
|---|---|---:|
| `dracut --reproducible` | initramfs | ~141 MB |
| Cache do kmod NVIDIA (pular `akmods` no cache hit) | `kmod-nvidia` | ~88 MB |
| `SOURCE_DATE_EPOCH` | rpmdb (`installtime`/`installtid`) | ~21 MB |
| Remover histórico do dnf5 (`transaction_history.sqlite*`) | grupo de 20 componentes | ~52 MB |
| Isolar voláteis da base (`user.component`) | camada initramfs/base-db | ~146 MB (entre dias) |

O que ainda pode restar é o metadado OSTree (commit/dirtree, ~4 MB), que muda
quando a versão/timestamp do commit muda. Para zerar, seria necessário pinar a
base/versão; 4 MB é ruído.

Resultado prático:

- antes: **300–400 MB** por build mesmo sem mudança;
- depois dos três primeiros: **55,9 MB**;
- depois da limpeza do dnf5: **~4 MB** em builds no mesmo dia;
- entre dias diferentes (base flutuante): **~172 MB**;
- com isolamento dos voláteis da base: **~37 MB** entre dias;
- com a base pinada: **~0**.

A primeira build após cada mudança ainda paga um custo único (as camadas mudam
de digest). O número estável aparece na **segunda** build.

---

## 2. Como o `bootc upgrade` funciona (o mínimo para entender)

Uma imagem OCI é uma pilha de **camadas**. Cada camada tem um **digest**
(SHA-256 do conteúdo). O cliente (bootc/ostree) mantém as camadas que já tem e
baixa apenas as que não tem.

No `bootc upgrade` você vê algo assim:

```text
layers already present: 63; layers needed: 2 (55.9 MB)
Total new layers: 65    Size: 2.4 GB
Removed layers:   2     Size: 55.9 MB
Added layers:     2     Size: 55.9 MB
```

Interpretação:

- `layers already present`: camadas da imagem nova que já existem localmente.
- `layers needed`: camadas cujo digest mudou (ou que são novas) — **é o que será
  baixado**.
- `Total new layers` / `Size`: a imagem nova inteira, não o download.
- `Removed/Added layers`: diff entre a implantação atual e a nova.

**Ponto crucial:** a camada é atômica. Se um arquivo de 1 KB dentro de uma
camada de 50 MB muda, o digest da camada muda e o cliente baixa os 50 MB. Não
existe download parcial de camada no modo tradicional (só com `zstd:chunked`).

Por isso a estratégia é dupla:

1. **Não gerar mudanças falsas** (reprodutibilidade do build).
2. **Isolar o que muda de verdade** (granularidade de camadas).

Este documento foca no item 1, que é onde estava o desperdício.

---

## 3. Diagnóstico: por que o download era grande sem atualização

O primeiro passo é provar que não houve mudança de pacote. No sistema:

```bash
sudo bootc status
rpm-ostree db diff
```

Se o `rpm-ostree db diff` não lista pacotes, a mudança está em conteúdo não
empacotado ou em metadados.

Depois, compare **duas imagens publicadas** e veja quais camadas mudaram. O
script do Apêndice A faz isso, mas o raciocínio é:

1. pegar o manifesto OCI das duas tags;
2. pegar o `config` (histórico de build) de cada uma;
3. casar cada camada do manifesto com a entrada correspondente do histórico
   (o histórico diz de qual pacote/grupo a camada veio);
4. comparar os digests e somar o tamanho das camadas novas/alteradas.

No caso real, o resultado foi:

```text
idx  0    4.1 MB  ostree export of commit ...
idx 12   88.4 MB  kmod-nvidia-...
idx 17   21.4 MB  rpm-6.1.0-...
idx 51   51.8 MB  20 components
idx 63  141.6 MB  initramfs (kernel ...) and rpmostree-unpackaged-content
Total: ~307 MB
```

Cada linha dessas virou uma investigação e uma correção.

---

## 4. As quatro causas e as correções

### 4.1 Initramfs não reprodutível (~141 MB)

**Sintoma:** a camada `initramfs (kernel ...)` mudava a cada build, mesmo com o
mesmo kernel.

**Causa:** o `dracut` grava timestamps, ordem de arquivos e outros dados que
variam entre execuções. O initramfs herdado da imagem base era regenerado no
build da base de forma não determinística.

**Correção:** regenerar o initramfs no estágio final, depois de todos os pacotes
e do kmod NVIDIA, com `--reproducible`:

```dockerfile
# depois de instalar kernel-modules-extra, kmod NVIDIA, GNOME, etc.
RUN export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH}" && \
    kver="$(rpm -q kernel-core --queryformat '%{VERSION}-%{RELEASE}.%{ARCH}')" && \
    dracut --force --reproducible --no-hostonly \
      --kver "$kver" "/usr/lib/modules/${kver}/initramfs.img" && \
    rm -rfv /var/log/* /tmp/* /var/tmp/*
```

Observações:

- No Fedora/bootc o initramfs fica em
  `/usr/lib/modules/<kver>/initramfs.img`; passar o caminho explicitamente
  evita depender do default do dracut (`/boot/...`).
- `--no-hostonly` gera um initramfs genérico, adequado para imagem.
- O tamanho pode mudar **uma vez** (no caso, 141,6 → 145,9 MB). Depois fica
  estável.
- Se a sua imagem usa os módulos NVIDIA no initramfs (early KMS), confira se o
  `dracut` os incluiu. Se não quiser incluí-los, use `--omit` para os módulos
  que não devem entrar.
- Rode o `dracut` **depois** de instalar todos os pacotes que afetam o
  initramfs; caso contrário, uma instalação posterior pode deixá-lo
  desatualizado.

### 4.2 kmod NVIDIA recompilado a cada build (~88 MB)

**Sintoma:** a camada `kmod-nvidia-<kver>-<driver>` mudava em todo build, mesmo
com a mesma versão de kernel e driver.

**Causa:** o `akmods`, num container limpo, **sempre recompila**. A função
`check_kmod_up2date` verifica se o módulo está *instalado* no sistema
(`modinfo`/`rpm -qf`), não se o RPM está no cache. O cache
`/var/cache/akmods` é apenas onde o RPM é deixado; ele não é consultado para
pular a compilação. Além disso, a compilação em si pode não ser reproduzível
(assinatura/chave, `__DATE__`/`__TIME__`, etc.).

**Correção (a parte mais delicada):**

1. No `builder`, antes de rodar `akmods`, procure um RPM no cache que case com
   **kernel + versão do driver**. Se existir, **não rode `akmods`**.
2. Se não existir, rode `akmods` (compila) e pegue o RPM recém-gerado.
3. Copie o RPM para um caminho que **não seja um mount** (ex.: `/run/kmod-out`),
   porque `COPY --from=builder` não enxerga conteúdo de bind mount.
4. No estágio final, copie de `/run/kmod-out` e instale.
5. No CI, persista `/var/cache/akmods` com `actions/cache` e monte no build com
   `podman build -v`.

Trecho do `Containerfile`:

```dockerfile
    dnf5 install -y nvidia-driver nvidia-driver-cuda && \
    nvver="$(rpm -q --qf '%{VERSION}' nvidia-kmod-common)" && \
    kmodrpm="$(find /var/cache/akmods/nvidia -maxdepth 1 \
      -name "kmod-nvidia-${KERNEL_VERSION}-${nvver}-*.rpm" -print -quit 2>/dev/null || true)" && \
    if [ -z "$kmodrpm" ]; then \
      touch /tmp/akmods-start && \
      akmods --kernels "$KERNEL_VERSION" && \
      kmodrpm="$(find /var/cache/akmods/nvidia -maxdepth 1 \
        -name "kmod-nvidia-${KERNEL_VERSION}-*.rpm" -newer /tmp/akmods-start -print -quit 2>/dev/null || true)"; \
    fi && \
    if [ -z "$kmodrpm" ]; then \
      kmodrpm="$(find /var/cache/akmods/nvidia -maxdepth 1 \
        -name "kmod-nvidia-${KERNEL_VERSION}-*.rpm" -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -n1 | cut -d' ' -f2-)"; \
    fi && \
    test -n "$kmodrpm" && \
    mkdir -p /run/kmod-out && \
    cp "$kmodrpm" /run/kmod-out/
```

No estágio final:

```dockerfile
COPY --from=builder /etc/yum.repos.d/fedora-nvidia-580.repo \
    /run/kmod-out/kmod-nvidia*.rpm \
    /run/build-inputs/
```

No workflow (GitHub Actions):

```yaml
- name: Cache do akmods (kmod NVIDIA reprodutível)
  uses: actions/cache@v4
  with:
    path: ${{ runner.temp }}/akmods-cache
    # chave única por execução permite o cache acumular kernels/drivers novos
    key: akmods-${{ runner.os }}-${{ github.run_id }}
    restore-keys: |
      akmods-${{ runner.os }}-

- name: Preparar cache do akmods
  run: mkdir -p "$RUNNER_TEMP/akmods-cache"

- name: Build da imagem inicial (como root)
  run: |
    sudo podman build \
      --skip-unused-stages=false \
      --security-opt label=disable \
      -t "localhost/bootc-raw:latest" \
      -f Containerfile \
      -v "$(pwd):/run/src" \
      -v "$RUNNER_TEMP/akmods-cache:/var/cache/akmods" \
      .

- name: Ajustar permissões do cache do akmods
  run: sudo chmod -R a+rX "$RUNNER_TEMP/akmods-cache"
```

**Cuidado importante:** `podman build -v` vale para **todos** os `RUN`,
inclusive do estágio final. Um `rm -rf /var/cache/*` no estágio final apagaria
o cache no host. Por isso a limpeza usa:

```dockerfile
find /var/cache -mindepth 1 -maxdepth 1 ! -name akmods -exec rm -rf {} +
```

**Detalhes do cache:**

- O nome do RPM inclui kernel e versão do driver; se qualquer um mudar, o match
  falha e o `akmods` compila — que é o comportamento correto para atualização
  real.
- O cache é por branch no GitHub Actions. Um cache frio (primeira execução,
  branch novo, expiração) recompila uma vez.
- `github.run_id` na chave permite que o cache acumule kernels novos; o
  `restore-keys` sempre pega o mais recente.

### 4.3 rpmdb não determinístico (~21 MB)

**Sintoma:** a camada `rpm-6.1.0` (que contém
`/usr/lib/sysimage/rpm/rpmdb.sqlite`) mudava a cada build.

**Causa:** toda instalação grava `INSTALLTIME` e `INSTALLTID` no rpmdb. Sem um
relógio fixo, esses campos recebem a hora atual e o arquivo muda de bytes. Além
disso, o cabeçalho do RPM do kmod muda quando o `.ko` é recompilado.

**Correção:** fixar `SOURCE_DATE_EPOCH`:

```dockerfile
ARG SOURCE_DATE_EPOCH=1764038400

FROM ... AS builder
ARG SOURCE_DATE_EPOCH

RUN export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH}" && \
    dnf5 ...

FROM ... AS final
ARG SOURCE_DATE_EPOCH

RUN export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH}" && \
    dnf5 ...
```

O RPM honra `SOURCE_DATE_EPOCH` para `INSTALLTIME`/`INSTALLTID` (fake clock)
desde 2021. O GCC também usa o valor para `__DATE__`/`__TIME__`, o que ajuda em
compilações.

Observações:

- Use `export` dentro dos `RUN`, não `ENV`. Assim o valor **não fica no ambiente
  da imagem final** (o que poderia afetar instalações futuras no sistema).
- `SOURCE_DATE_EPOCH` **não congela atualizações**. Ele só fixa timestamps.
  Se houver pacote novo no repo, ele continua entrando na imagem.
- O `dnf5` tem um histórico separado; veja o item 4.4.

### 4.4 Histórico do dnf5 invalidando uma camada grande (~52 MB)

**Sintoma:** uma camada de **51,8 MB** ("20 components") mudava a cada build.
Comparando o conteúdo, apenas dois arquivos diferiam:

```text
740,3 KB  /usr/lib/sysimage/libdnf5/transaction_history.sqlite-wal
 32,0 KB  /usr/lib/sysimage/libdnf5/transaction_history.sqlite-shm
```

**Causa:** o dnf5 grava o histórico de transações em
`/usr/lib/sysimage/libdnf5/`. Os arquivos WAL/SHM mudam a cada transação. Como
eles caem numa camada grande, 0,8 MB de dados voláteis invalidam 51,8 MB.

**Correção:** remover o histórico no final do build, depois de todos os `dnf5`:

```dockerfile
rm -f /usr/lib/sysimage/libdnf5/transaction_history.sqlite*
```

Observações:

- É seguro em bootc: o `bootc`/`rpm-ostree` não usa esse histórico; `dnf5
  history` simplesmente fica vazio.
- Se a sua imagem usa dnf5 no runtime e você quer o histórico, remova só o
  `-wal`/`-shm` ou aceite o custo. Em bootc, o recomendado é não usar dnf no
  sistema.
- O caminho pode variar em outras distros; confirme com:
  `find / -name 'transaction_history.sqlite*' 2>/dev/null`.

### 4.5 Arquivos voláteis da base (churn entre dias)

**Sintoma:** builds no mesmo dia ficam em ~4 MB, mas builds em dias diferentes
baixam ~172 MB mesmo sem mudança de pacote (`rpm-ostree db diff` vazio).

**Causa:** a tag `fedora-bootc:45` é reconstruída diariamente. Mesmo com os
mesmos pacotes, arquivos **não-RPM** gerados no build da base mudam:

```text
35,0 MB   usr/lib/sysimage/rpm-ostree-base-db/rpmdb.sqlite
 0,13 MB  etc/pki/ca-trust/extracted/java/cacerts
 0,01 MB  usr/share/rpm-ostree/treefile.json
 0,0002 MB usr/lib/bootupd/updates/EFI.json
 0,0002 MB usr/lib/bootupd/updates/BIOS.json
```

Esses arquivos caem na mesma camada do initramfs (~146 MB). Então ~35 MB de
mudança invalidam a camada inteira. O initramfs em si (`.img`) não muda — o
problema é a convivência na mesma camada.

**Atenção:** é preciso isolar **todos** os arquivos voláteis; se um único
arquivo pequeno ficar de fora (por exemplo, `BIOS.json`), ele continua na
camada do initramfs e invalida os ~136 MB dela a cada rebuild da base. Foi
exatamente o que aconteceu no build de 26/12: o `EFI.json` estava isolado,
mas o `BIOS.json` (timestamp diário) ficou na camada do initramfs.

**Correção A — isolar em camada própria (mantém a base flutuante):**

Marcar os arquivos/diretórios voláteis com o xattr `user.component` **antes do
rechunk**. O `rpm-ostree build-chunked-oci` (e o chunkah) colocam tudo com o
mesmo valor em uma camada separada:

```dockerfile
RUN for p in \
      /usr/lib/sysimage/rpm-ostree-base-db \
      /etc/pki/ca-trust/extracted/java/cacerts \
      /usr/share/rpm-ostree/treefile.json \
      /usr/lib/bootupd/updates/EFI.json \
      /usr/lib/bootupd/updates/BIOS.json \
      /usr/lib/sysimage/libdnf5/nevras.toml; do \
      if [ -e "$p" ]; then \
        setfattr -n user.component -v "base-volatil" "$p" || exit 1; \
        setfattr -n user.update-interval -v "daily" "$p" || exit 1; \
      else \
        echo "AVISO: caminho volátil não encontrado: $p"; \
      fi; \
    done
```

O pacote `attr` (que fornece `setfattr`) já vem na base Fedora; não precisa
instalar. Em outras distros, verifique com `command -v setfattr`.

O `nevras.toml` do libdnf5 entra na mesma componente porque muda a cada
atualização real de pacote; sem isolá-lo, ele arrastava uma camada de ~23 MB
(`13 components`) mesmo quando só duas linhas do arquivo mudavam.
O xattr `user.update-interval` é opcional para o rpm-ostree, mas é usado pelo
chunkah para agrupar componentes de mesma frequência de atualização.

Resultado esperado: a camada de ~146 MB estabiliza; sobra uma camada pequena
(~12 MB comprimidos) + rpmdb (~21 MB) + metadado (~4 MB) ≈ **37 MB entre dias**.

Observação: quando a tag flutuante `fedora-bootc:45` passa a já incluir a mesma
versão de kernel que o `Containerfile` instalava via `dnf5 upgrade 'kernel*'`,
acontece um custo único de transição (~45 MB, além do churn diário): mudam os
mtimes dos módulos dentro do `initramfs.img` (conteúdo idêntico), some o
`/boot/symvers-*.xz` da camada `kernel-core` e mudam os TOMLs de estado do
libdnf5 (`packages.toml`/`nevras.toml`/`system.toml`). Nos builds seguintes,
com a mesma base, isso estabiliza.

**Correção B — pinar a base (zera de vez):**

Usar uma tag datada/digest no `FROM` e subir o pin deliberadamente:

```dockerfile
FROM quay.io/fedora/fedora-bootc:45.20261129.0 AS builder
...
FROM quay.io/fedora/fedora-bootc:45.20261129.0 AS final
```

Aí o `rpm-ostree-base-db`, o rpmdb e os metadados da base param de mudar.
Mantenha o upgrade de kernel para o `kernel-devel` continuar disponível (veja a
seção 7.2).

---

## 5. Resultado no projeto

| Cenário | Download |
|---|---:|
| Antes | ~300–400 MB |
| Após dracut + cache do akmods (efetivo) | 165,7 MB |
| Após pular `akmods` no cache hit | 55,9 MB |
| Após remover histórico do dnf5 (mesmo dia) | ~4 MB |
| Entre dias diferentes (base flutuante) | ~172 MB |
| Com isolamento dos voláteis da base | ~37 MB entre dias |
| Com a base pinada | ~0 |

Detalhe do caso entre dias diferentes (28/11 → 29/11, mesmo kernel,
`rpm-ostree db diff` vazio):

| Camada | Tamanho | O que mudou |
|---|---:|---|
| idx 63 (initramfs + unpackaged) | 146,5 MB | initramfs estável; mudaram `rpm-ostree-base-db/rpmdb.sqlite` (35 MB), `cacerts`, `treefile.json`, `EFI.json` |
| idx 17 (rpm) | 21,4 MB | rpmdb da base (installtime diário) |
| idx 0 (ostree) | 4,1 MB | commit/dirtree |
| **Total** | **172,0 MB** | |

O que restou de 55,9 MB era:

- 4,1 MB de metadado OSTree (commit/dirtree);
- 51,8 MB do grupo com o histórico do dnf5.

O kmod e o rpmdb já estavam estáveis nesse ponto.

Quando o metadado OSTree ainda muda ~4 MB, é porque o commit inclui metadados
(versão da base/timestamp). Para zerar, seria necessário pinar a base/versão —
mas 4 MB é ruído.

---

## 6. Como aplicar em outra imagem (checklist)

### Passo 1 — Entenda o conteúdo da imagem

Pergunte:

- É baseada em RPM? (dnf/rpmdb)
- Tem initramfs gerado no build? (`/usr/lib/modules/*/initramfs.img`)
- Compila módulos de kernel? (`akmods`, DKMS, etc.)
- Tem bancos/caches voláteis? (`/var/lib/dnf`, `/usr/lib/sysimage/libdnf5`,
  caches de fontes/ícones, etc.)
- Usa multi-stage com artefatos copiados do builder? (o artefato é que importa)

### Passo 2 — Meça antes de otimizar

Publique duas builds sem mudar nada e compare as camadas (Apêndice A). Sem
medir, você não sabe o que está mudando.

### Passo 3 — Aplique determinismo

- `SOURCE_DATE_EPOCH` fixo nos estágios que instalam pacotes.
- Gere initramfs com `dracut --reproducible` depois de tudo.
- Se compila módulos, cache o artefato e pule o build no cache hit.
- Remova bancos voláteis no final (dnf5, caches de build, etc.).
- Se a base for flutuante, isole arquivos voláteis da base com `user.component`
  para não invalidarem camadas grandes (seção 4.5).

### Passo 4 — Cuidado com mounts de cache

Se usar `podman build -v` para persistir cache:

- copie o artefato para um caminho **fora do mount** antes de `COPY --from`;
- ajuste as limpezas para não apagar o mount (`find ... ! -name ...`).

### Passo 5 — Valide em duas builds

- Build 1: pagará o custo único da mudança.
- Build 2: deve mostrar o delta estável (0–4 MB ou o que restar).
- Teste boot, `bootc container lint`, upgrade e rollback em VM.

### Passo 6 — Só então ajuste camadas

Se o delta estável ainda for grande por causa de pacotes que mudam juntos,
considere `--max-layers` (veja a seção 7). Não use isso para mascarar
não-determinismo.

---

## 7. Alavancas avançadas (e quando usar)

### 7.1 `--max-layers` no rechunk

- Default do `bootc-base-imagectl rechunk`/rpm-ostree: **64** camadas.
- Aumentar (ex.: **128**) dá granularidade maior: um pacote pequeno que muda
  afeta menos “vizinhos”.
- Trade-offs: imagem um pouco maior (mais camadas comprimidas separadamente),
  mais requisições no pull e download **serial** no bootc/rpm-ostree (pode
  ficar mais lento em tempo, mesmo baixando menos bytes).
- Não resolve não-determinismo; só melhora a distribuição quando há mudança
  real.
- O workflow deste projeto atualmente usa **chunkah** (`chunkah build
  --max-layers=128`) em vez do rechunker do rpm-ostree; veja a seção 7.4.
  O `--max-layers` continua sendo 128.

### 7.2 Pinar a base

Trocar `fedora-bootc:45` por uma tag datada (`45.20261125.0`) ou digest:

```dockerfile
ARG BASE=quay.io/fedora/fedora-bootc:45.20261125.0
FROM ${BASE} AS builder
...
FROM ${BASE} AS final
```

- Elimina o churn diário da base (rpmdb/commit/initramfs).
- Atualizações passam a ser deliberadas: você decide quando subir o pin.
- **Cuidado com kernel-devel:** `kernel-devel` acompanha o NEVRA do kernel; se
  você pinar a base e remover o upgrade de kernel, o `kernel-devel` daquele
  kernel pode não existir mais no repo. Se pinar, **mantenha o upgrade de
  kernel** (ou pine também o kernel) e garanta um `kver` robusto.
- Com múltiplos kernels instalados, `rpm -q kernel-core` retorna várias linhas.
  Use:
  ```bash
  kver="$(rpm -q --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' kernel-core | sort -V | tail -n1)"
  ```
  e, se quiser um só kernel, `dnf5 --setopt=installonly_limit=1 upgrade 'kernel*'`.

### 7.3 `zstd:chunked`

- Compressão zstd com índice de chunks no build.
- Permite download parcial por `Range` **se** o cliente e o registry suportarem.
- No bootc, o ganho de chunks dentro da camada depende de **unified storage**
  (`bootc image set-unified` / `--experimental-unified-storage`), ainda
  experimental em 2026.
- No backend OSTree “puro”, o bootc consegue consumir zstd:chunked, mas não
  necessariamente faz o partial pull.
- GHCR suporta `Range`; a assinatura cosign continua funcionando.
- Custo: primeira atualização baixa tudo de novo (digests mudam); o tamanho no
  registry pode aumentar um pouco (chunks comprimidos separadamente).

### 7.4 `--chunkah` (usado atualmente no workflow)

- Muda o formato para plain OCI e usa chunkah para dividir camadas
  (remove `/sysroot/` e os labels `ostree.commit`/`ostree.final-diffid`).
- O workflow roda `chunkah build --rootfs=/chunkah --max-layers=128 --prune
  /sysroot/ --label ostree.commit- --label ostree.final-diffid-` dentro de
  `quay.io/fedora/fedora-bootc:45`, passando `CHUNKAH_CONFIG_STR` para manter
  a configuração da imagem e `SOURCE_DATE_EPOCH=1764038400` (mesmo valor do
  `ARG` do `Containerfile`) para canonicalizar os mtimes das camadas.
- Sem `SOURCE_DATE_EPOCH`, o chunkah usa o horário real do build e grava o
  mtime corrente no tar; mesmo com conteúdo idêntico (initramfs/SELinux), o
  digest da camada muda todo dia e o `bootc upgrade` baixa de novo. Com a
  variável, o primeiro build pode trocar muitas camadas de uma só vez, mas os
  builds seguintes ficam estáveis.
- Vantagem sobre o rechunker do rpm-ostree: packing estatístico por
  estabilidade/size, com atribuição determinística por hash de nome. Isso
  evita o “rechunk” de pacotes vizinhos quando um pacote muda de tamanho —
  no caso real, `gnutls` trocava de camada com `just` e invalidava ~24 MB
  extras.
- `user.component` é respeitado, mas **não garante camada única** por
  componente; `user.update-interval` (ex.: `daily` para `base-volatil`) ajuda
  o chunkah a agrupar os voláteis corretamente.
- **Atenção:** como o formato muda de OSTree para plain OCI, é obrigatório
  validar em VM o `bootc upgrade` a partir de uma instalação existente
  (OSTree) para a nova imagem plain, além de rollback e bootc lint. Imagens
  plain exigem bootc atualizado (mínimo v1.1.3 para ≤128 camadas).
- Também não é necessário publicar anotações `ostree.components` nesse modo;
  a estabilidade vem do packing determinístico do chunkah.

### 7.5 Reduzir conteúdo

Se o objetivo for tamanho de imagem (não só delta):

- revisar `kernel-modules-extra`;
- revisar firmware (`linux-firmware`, `nvidia-gpu-firmware`, etc.);
- enxugar o initramfs com `dracut --omit`;
- revisar pacotes do desktop.

Isso reduz o tamanho absoluto, mas não substitui as correções de
reprodutibilidade.

---

## 8. Armadilhas comuns

1. **Achar que `SOURCE_DATE_EPOCH` congela atualizações.** Não congela; só fixa
   timestamps.
2. **Rodar só uma build e concluir que não funcionou.** A primeira build paga o
   custo da mudança; a segunda é a prova.
3. **Usar `ENV SOURCE_DATE_EPOCH` na imagem final.** Isso afeta instalações
   futuras; prefira `export` nos `RUN`.
4. **Montar cache em `/var/cache/*` e depois limpar `/var/cache/*`.** O mount é
   global; a limpeza apaga o cache no host.
5. **`COPY --from=builder` de um caminho que é bind mount.** Não funciona; copie
   para fora do mount.
6. **Achar que `akmods` reutiliza o cache sozinho.** Ele checa o módulo
   instalado, não o RPM no cache; em container limpo, recompila.
7. **Pinar a base e remover o upgrade de kernel sem checar `kernel-devel`.**
   Pode quebrar o build; mantenha alinhamento.
8. **Confundir `Total new layers` com download.** O download é `layers needed`.
9. **Aumentar `--max-layers` esperando resolver não-determinismo.** Não resolve;
   só muda a granularidade.
10. **Remover o histórico do dnf5 e esperar usá-lo no sistema.** Em bootc, não é
    necessário; se precisar, não remova.
11. **Comparar builds de dias diferentes achando que é o mesmo cenário.** A base
    flutuante muda metadados diariamente; o mesmo-dia testa determinismo, o
    entre-dias inclui a base.
12. **Esquecer que `podman build -v` vale para todos os estágios.** Ajuste as
    limpezas para preservar o mount do cache.

---

## 9. Glossário

- **Camada (layer):** unidade atômica de conteúdo OCI, identificada por digest.
- **Digest:** SHA-256 do conteúdo; muda se qualquer byte da camada mudar.
- **rpmdb:** banco SQLite com os pacotes instalados, incluindo `INSTALLTIME` e
  `INSTALLTID`.
- **rpm-ostree-base-db:** banco rpm da imagem base usado pelo rpm-ostree; é
  reconstruído quando a base é reconstruída e muda mesmo sem mudança de pacote.
- **`user.component`:** xattr usado pelo rechunk (rpm-ostree/chunkah) para
  colocar arquivos/diretórios em uma camada específica.
- **initramfs:** imagem de boot inicial gerada pelo dracut.
- **akmods:** ferramenta que compila e empacota módulos de kernel (kmod).
- **kmod:** RPM com o módulo de kernel compilado.
- **ostree commit:** objeto que representa a árvore de arquivos e metadados de
  uma imagem bootc baseada em OSTree.
- **rechunk:** reprocessar a imagem para dividir o conteúdo em camadas melhores.
- **unified storage:** modo experimental do bootc que usa o storage de
  containers para pull/deploy, habilitando `zstd:chunked` parcial.

---

## Apêndice A — Script de diagnóstico (bash + skopeo + jq)

Salve como `compare-layers.sh` (opcional; não é necessário no build):

```bash
#!/usr/bin/env bash
# Compara duas imagens OCI e estima o download de um upgrade.
# Uso: ./compare-layers.sh <imagem:tagA> <imagem:tagB>
set -euo pipefail

[ "$#" -eq 2 ] || { echo "uso: $0 <imagem:tagA> <imagem:tagB>" >&2; exit 2; }
command -v skopeo >/dev/null || { echo "skopeo não encontrado" >&2; exit 1; }
command -v jq >/dev/null || { echo "jq não encontrado" >&2; exit 1; }

REF_A="$1"; REF_B="$2"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

fetch() {
  local ref="$1" out="$2" raw="$TMP/raw.json" cfg="$TMP/cfg.json"
  skopeo inspect --raw --override-arch amd64 --override-os linux "docker://${ref}" > "$raw"
  skopeo inspect --config --override-arch amd64 --override-os linux "docker://${ref}" > "$cfg"

  if jq -e 'has("manifests")' "$raw" >/dev/null 2>&1; then
    local digest repo last
    digest="$(jq -r '[.manifests[]|select(.platform.architecture=="amd64" and .platform.os=="linux")][0].digest // empty' "$raw")"
    [ -n "$digest" ] || { echo "sem manifesto amd64 em $ref" >&2; exit 1; }
    if [[ "$ref" == *"@"* ]]; then repo="${ref%@*}"
    else last="${ref##*:}"; [[ "$last" != */* && "$last" != "$ref" ]] && repo="${ref%:*}" || repo="$ref"; fi
    skopeo inspect --raw "docker://${repo}@${digest}" > "$raw"
    skopeo inspect --config "docker://${repo}@${digest}" > "$cfg"
  fi

  jq -r --slurpfile cfg "$cfg" '
    (.layers // []) as $layers
    | ($cfg[0].history // [] | map(select(.empty_layer != true))) as $hist
    | range(0; $layers|length) as $i
    | [ ($layers[$i].size // 0), $layers[$i].digest, (($hist[$i] // {}).created_by // "") ]
    | @tsv' "$raw" > "$out"
}

fetch "$REF_A" "$TMP/a.tsv"
fetch "$REF_B" "$TMP/b.tsv"
awk -F '\t' 'NR==FNR { seen[$2]=1; next } !($2 in seen)' "$TMP/a.tsv" "$TMP/b.tsv" > "$TMP/changed.tsv"
total="$(awk -F '\t' '{s+=$1} END {printf "%.1f", s/1000000}' "$TMP/changed.tsv")"
echo "A: $REF_A ($(wc -l < "$TMP/a.tsv") camadas)"
echo "B: $REF_B ($(wc -l < "$TMP/b.tsv") camadas)"
echo "Camadas novas/alteradas: $(wc -l < "$TMP/changed.tsv") | download estimado: ${total} MB"
echo
sort -t $'\t' -k1,1 -nr "$TMP/changed.tsv" | awk -F '\t' '{printf "%8.1f MB  %s\n", $1/1000000, $3}'
echo; echo "Total: ${total} MB"
```

---

## Apêndice B — Números reais do projeto

Transições observadas no GHCR:

```text
45-20261124-1205 -> 45-20261125-1147: 443.9 MB em 15 camadas
  141.6 MB  initramfs
   88.4 MB  kmod-nvidia
   50.6 MB  19 components
   21.3 MB  rpm
   ...
    4.1 MB  ostree export
```

Após dracut + cache efetivo:

```text
45-20261126-1110 -> 45-20261126-1506: 55.9 MB em 2 camadas
    4.1 MB  ostree export
   51.8 MB  20 components  (WAL/SHM do dnf5)
```

Após a limpeza do dnf5, a expectativa é que a camada de 51,8 MB estabilize e
fique apenas o metadado (~4 MB) ou zero.

---

## Referências

- bootc: <https://bootc.dev/>
- rpm-ostree build-chunked-oci:
  <https://coreos.github.io/rpm-ostree/build-chunked-oci/>
- dracut `--reproducible`: <https://dracut-ng.github.io/dracut.html>
- SOURCE_DATE_EPOCH no RPM:
  <https://github.com/rpm-software-management/rpm/pull/1803>
- akmods (RPM Fusion):
  <https://rpmfusion.org/Packaging/KernelModules/Akmods>
- containers/storage zstd:chunked:
  <https://github.com/containers/storage/blob/main/docs/containers-storage-zstd-chunked.md>
- chunkah: <https://github.com/coreos/chunkah>
- GHCR (Range requests): <https://ghcr.io>
