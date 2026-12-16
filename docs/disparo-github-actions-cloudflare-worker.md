# Disparar workflows do GitHub Actions com Cloudflare Worker

Guia de referência para agendar o disparo de um workflow do GitHub Actions
(`workflow_dispatch`) usando um Cloudflare Worker no plano gratuito, sem
servidor próprio, sem domínio e sem depender de dispositivo pessoal.

A solução serve para qualquer repositório cujo workflow aceite
`workflow_dispatch`: o Worker acorda em um horário definido por gatilho cron,
chama a API do GitHub e inicia o workflow na branch desejada.

## Sumário

1. [Como funciona](#como-funciona)
2. [Pré-requisitos](#pré-requisitos)
3. [Conceitos e nomenclatura](#conceitos-e-nomenclatura)
4. [Configuração do Worker](#configuração-do-worker)
5. [Código do Worker](#código-do-worker)
6. [Token no GitHub](#token-no-github)
7. [Secret na Cloudflare](#secret-na-cloudflare)
8. [Gatilho cron](#gatilho-cron)
9. [Verificação](#verificação)
10. [Operação e renovação do token](#operação-e-renovação-do-token)
11. [Solução de problemas](#solução-de-problemas)
12. [Referência e adaptação](#referência-e-adaptação)

---

## Como funciona

O Worker não expõe página pública nem handler `fetch`. Ele declara apenas o
handler `scheduled()`, executado pela Cloudflare quando um gatilho cron
dispara. A cada execução, o Worker envia uma requisição `POST` autenticada para
a API do GitHub, solicitando o `workflow_dispatch` do workflow informado.

```text
Cloudflare Cron Trigger (horário em UTC)
        ↓
Worker — handler scheduled()
        ↓ POST /repos/{owner}/{repo}/actions/workflows/{arquivo}/dispatches
        ↓ Authorization: Bearer <token>
GitHub API — cria um run com evento workflow_dispatch
        ↓
Workflow é executado na branch indicada em "ref"
```

Características:

- **Gratuito** no plano da Cloudflare para este uso; não exige domínio próprio
  nem cartão de crédito.
- **Sem infraestrutura**: o Worker é código serverless e o agendamento é feito
  pelo cron da própria Cloudflare.
- **Segredo protegido**: o token do GitHub fica em uma variável do tipo
  *secret* na Cloudflare, criptografada e sem exibição posterior do valor.
- **Independente de dispositivo**: não depende de celular, bateria, rede local
  ou automação em app de terceiros.

## Pré-requisitos

- Conta gratuita na Cloudflare.
- Conta no GitHub com permissão de administração (ou capacidade de criar
  *fine-grained personal access tokens*) no repositório de destino.
- Workflow do GitHub Actions com `workflow_dispatch` habilitado:

  ```yaml
  on:
    workflow_dispatch:
    # outros gatilhos podem coexistir
  ```

- Um token *fine-grained* exclusivo para esta automação.
- Higiene de segredos: o token nunca deve ser escrito em código, commit,
  documentação, captura de tela, chat ou issue. Deve existir apenas no GitHub
  (momento da criação) e no secret da Cloudflare.

## Conceitos e nomenclatura

| Placeholder | Significado | Exemplo |
| --- | --- | --- |
| `OWNER` | Usuário ou organização dona do repositório | `octocat` |
| `REPO` | Nome do repositório | `meu-projeto` |
| `WORKFLOW_FILE` | Nome do arquivo YAML do workflow (dentro de `.github/workflows/`) | `build.yml` |
| `BRANCH` | Branch usada no disparo | `main` |
| `SECRET_NAME` | Nome do secret na Cloudflare | `GH_DISPATCH_TOKEN` |
| `WORKER_NAME` | Nome do Worker | `build-trigger` |

Os exemplos de código deste guia usam esses placeholders; substitua todos antes
de publicar. O nome do secret é usado dentro do código (`env.GH_DISPATCH_TOKEN`)
e precisa ser idêntico nos dois lugares.

## Configuração do Worker

A configuração pode ser feita pelo painel da Cloudflare:

1. Acesse <https://dash.cloudflare.com> e autentique-se.
2. No menu lateral, em **Build**, abra **Compute** e escolha **Workers & Pages**
   (em português, *Workers e Pages*).
3. Clique em **+ Create application**.
4. Escolha **Start with Hello World!** (não é necessário conectar um repositório
   Git).
5. Defina o nome do Worker (`WORKER_NAME`) e clique em **Deploy**. O código
   inicial será substituído em seguida.
6. Na página do Worker, clique em **Edit code** (*Editar código*).
7. Selecione todo o conteúdo do editor (`Ctrl+A`) e substitua pelo código da
   seção [Código do Worker](#código-do-worker).
8. Clique em **Deploy** para publicar.

O *Preview* do Worker pode exibir o Hello World ou um erro: é esperado, pois não
existe handler `fetch()` nem rota pública. O Worker só é executado pelo gatilho
cron.

## Código do Worker

```javascript
export default {
  async scheduled(controller, env, ctx) {
    const res = await fetch(
      "https://api.github.com/repos/OWNER/REPO/actions/workflows/WORKFLOW_FILE/dispatches",
      {
        method: "POST",
        headers: {
          "Authorization": `Bearer ${env.GH_DISPATCH_TOKEN}`,
          "Accept": "application/vnd.github+json",
          "Content-Type": "application/json",
          "User-Agent": "build-trigger",
        },
        body: JSON.stringify({ ref: "BRANCH" }),
      }
    );

    if (!res.ok) {
      throw new Error(`GitHub respondeu ${res.status}: ${await res.text()}`);
    }

    console.log(`Disparo aceito pelo GitHub: HTTP ${res.status}`);
  },
};
```

Pontos de atenção:

- **Somente** o handler `scheduled()`. Não adicione `fetch()`.
- O token é lido de `env.GH_DISPATCH_TOKEN`; o valor nunca aparece no código.
- `OWNER`, `REPO`, `WORKFLOW_FILE` e `BRANCH` devem ser substituídos pelos
  valores reais.
- O `User-Agent` é obrigatório para a API do GitHub e pode ser qualquer valor
  descritivo.
- `res.ok` cobre respostas 2xx; em falha, o erro é registrado nos logs do
  Worker com o status e o corpo da resposta do GitHub.

## Token no GitHub

Crie um **fine-grained personal access token** exclusivo para a Cloudflare.

1. Acesse <https://github.com/settings/personal-access-tokens/new>.
2. **Token name**: um nome descritivo, por exemplo `disparo-build-cloudflare`.
3. **Expiration**: defina uma validade (por exemplo, 1 ano) e programe um
   lembrete para renovar antes do vencimento.
4. **Repository access**: selecione **Only select repositories** e marque apenas
   o repositório `OWNER/REPO`.
5. Em **Permissions → Repository permissions**, adicione **Actions** com
   **Read and write**.
6. Se **Metadata: Read-only** aparecer automaticamente, mantenha; é
   obrigatória e somente leitura.
7. Não conceda outras permissões.
8. Clique em **Generate token** e copie o valor. Use-o apenas para cadastrar o
   secret na Cloudflare; não armazene o valor em outro lugar.

Observações:

- É possível pré-preencher parte do formulário via URL, mas a permissão
  *Actions* pode precisar ser adicionada manualmente:
  `https://github.com/settings/personal-access-tokens/new?name=disparo-build-cloudflare&target_name=OWNER&expires_in=365&actions=write`
- Tokens *fine-grained* têm escopo por repositório; não use um token de conta
  com acesso amplo quando o escopo reduzido resolve.

## Secret na Cloudflare

O secret fica nas configurações **do Worker**, não nas configurações da conta.

1. No painel da Cloudflare, vá em **Compute → Workers & Pages** e abra o Worker
   (`WORKER_NAME`).
2. Abra a aba **Configurações** (*Settings*) do Worker — na mesma fileira de
   *Visão geral*, *Métricas* e *Implantações*.
3. Localize a seção **Variáveis e segredos** (*Variables and Secrets*) e clique
   em **Adicionar**.
4. Em **Tipo**, escolha **Segredo** (*Secret*).
5. Em **Nome da variável**, informe exatamente `GH_DISPATCH_TOKEN` (ou o nome
   usado no código).
6. Em **Valor**, cole o token do GitHub.
7. Clique em **Implantar** (*Deploy*).

Após salvar, o valor não é mais exibido — comportamento esperado. Para trocar o
token, edite o mesmo secret com o novo valor e publique novamente.

> **Evite a tela errada:** as configurações da conta levam a *Chaves de API*
> (*API Keys*), que incluem a *Chave da API Global* (*Global API Key*). Essa
> chave não é usada por este fluxo e não deve ser alterada ou copiada.

## Gatilho cron

O gatilho é configurado também nas configurações do Worker.

1. Em **Configurações** do Worker, localize **Eventos de gatilho**
   (*Trigger Events*).
2. Em **Gatilhos cron** (*Cron Triggers*), clique em **Adicionar**.
3. Escolha a opção **Agenda** (*Schedule*) e selecione os dias da semana
   desejados (por exemplo, todos os dias).
4. Informe o horário em **UTC** no campo *No horário UTC*.
5. Confira na lista *Eventos futuros previstos (UTC)* se a próxima execução
   corresponde ao horário esperado.
6. Clique em **Adicionar**.

Alternativamente, o gatilho pode ser definido por expressão cron. As duas
formas são equivalentes; a expressão final aparece no Worker:

| Horário local (UTC−3) | Horário UTC | Expressão cron |
| --- | --- | --- |
| 05:00 | 08:00 | `0 8 * * *` |
| 19:55 | 22:55 | `55 22 * * *` |

Cálculo do fuso: para converter um horário de Brasília (UTC−3) para UTC, some
3 horas. Esse deslocamento vale enquanto o fuso local estiver em UTC−3; se o
horário de verão local passar a UTC−2, o cron deve ser ajustado (por exemplo,
`0 7 * * *` para continuar às 05:00 locais).

**Recomendação de implantação:** comece com um horário de teste próximo (com
acompanhamento), valide que o run foi criado e só então substitua pelo horário
definitivo. Durante a migração, evite manter duas automações ativas disparando o
mesmo workflow no mesmo horário — isso gera builds duplicados.

## Verificação

1. No GitHub, abra a aba **Actions** do repositório.
2. Confira se foi criado um run com evento **workflow_dispatch** na branch
   esperada, no horário do gatilho (lembrando a diferença UTC/local).
3. O run pode aparecer como em andamento, concluído ou cancelado; o que valida o
   disparo é a existência do run com evento `workflow_dispatch`.
4. Se nenhum run aparecer, consulte os logs/observabilidade do Worker na
   Cloudflare e a seção [Solução de problemas](#solução-de-problemas).

## Operação e renovação do token

O Worker e o gatilho cron não expiram por si. O único item com validade é o
token do GitHub.

| Item | Prazo/ação |
| --- | --- |
| Worker e cron | Sem expiração; permanecem ativos até serem removidos |
| Token fine-grained | Expira na data escolhida na criação |

Rotina de renovação:

1. Crie um novo token fine-grained com o mesmo escopo (repositório e permissão
   *Actions: Read and write*).
2. Na Cloudflare, abra o Worker → **Configurações** → **Variáveis e segredos**.
3. Atualize o valor do secret com o novo token e clique em **Implantar**.
4. Opcionalmente, faça um teste com gatilho próximo para confirmar.
5. Depois de confirmado, revogue o token antigo no GitHub.
6. Registre a nova data de validade e programe o próximo lembrete.

Para desativar a automação: remova o gatilho cron no Worker (ou o Worker
inteiro) e revogue o token no GitHub.

## Solução de problemas

| Sintoma | Causa provável | Correção |
| --- | --- | --- |
| Preview mostra Hello World ou erro | O Worker não tem página pública | Comportamento esperado; confira o código e o Deploy |
| Primeiro evento do cron cai no dia seguinte | Horário digitado em fuso local no campo UTC | Converta para UTC (Brasília UTC−3: some 3 horas) |
| GitHub responde 401 | Token inválido, expirado, revogado ou secret com erro | Gere novo token e atualize `GH_DISPATCH_TOKEN` |
| GitHub responde 403 | Permissão insuficiente ou sem acesso ao repositório | Verifique *Only select repositories* e *Actions: Read and write* |
| GitHub responde 404 | Repositório, workflow ou branch incorretos, ou token sem acesso | Confira a URL do `fetch`, o nome do arquivo do workflow e o `ref` |
| GitHub responde 422 | Corpo inválido ou workflow sem `workflow_dispatch` | Verifique `JSON.stringify({ ref: ... })` e o YAML do workflow |
| Nenhum run no horário | Gatilho ausente ou horário UTC incorreto | Confira os gatilhos cron, a próxima execução prevista e os logs do Worker |
| Dois runs no mesmo horário | Duas automações ativas (ex.: cron + app no celular) | Desative a automação redundante |
| Não encontra "Variáveis e segredos" | Está nas configurações da conta, não do Worker | Vá em **Compute → Workers & Pages → Worker → Configurações** |

## Referência e adaptação

| Item | Valor |
| --- | --- |
| Método e endpoint | `POST https://api.github.com/repos/OWNER/REPO/actions/workflows/WORKFLOW_FILE/dispatches` |
| Cabeçalhos | `Authorization: Bearer <token>`; `Accept: application/vnd.github+json`; `Content-Type: application/json`; `User-Agent: <identificador>` |
| Corpo | `{"ref":"BRANCH"}` |
| Secret | `GH_DISPATCH_TOKEN` (nome definido no código via `env.GH_DISPATCH_TOKEN`) |
| Resposta de sucesso | `204 No Content` |

Para adaptar:

- **Outro horário:** converta para UTC e ajuste o cron.
- **Outro repositório ou workflow:** altere `OWNER`, `REPO` e `WORKFLOW_FILE`
  na URL, crie um token limitado ao novo repositório e atualize o secret.
- **Outra branch:** altere o valor de `ref` no corpo da requisição.
- **Outro nome de secret:** atualize o nome na Cloudflare e a referência
  `env.<NOME>` no código.
- **Mais de um workflow:** duplique a chamada `fetch` no handler `scheduled()`
  ou crie um Worker por workflow; mantenha os tokens com o menor escopo
  necessário.

Referências oficiais:

- GitHub REST API — *Create a workflow dispatch event*:
  <https://docs.github.com/en/rest/actions/workflows#create-a-workflow-dispatch-event>
- GitHub — *Managing your personal access tokens*:
  <https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/managing-your-personal-access-tokens>
- Cloudflare Workers — *Cron Triggers*:
  <https://developers.cloudflare.com/workers/configuration/cron-triggers/>
- Cloudflare Workers — *Scheduled handler*:
  <https://developers.cloudflare.com/workers/runtime-apis/handlers/scheduled/>
- Cloudflare Workers — *Secrets*:
  <https://developers.cloudflare.com/workers/configuration/secrets/>
