# c4u-workflows-lib

Workflows reutilizáveis do GitHub Actions. Hoje há três: `build-image.yml`, que
constrói a imagem de um serviço, confere, publica por digest e pede a implantação a um
repositório de estado; `check-observability.yml`, que confere se a imagem de um
serviço segue o padrão de observabilidade; e `request-promotion.yml`, que pede ao
repositório de estado a promoção de um serviço.

## O que o `build-image.yml` faz

| Passo | O que faz |
| :--- | :--- |
| Conferir o Dockerfile | Toda imagem trazida de um registro vem por digest (`@sha256:`): em `FROM`, em `COPY --from`, em `RUN --mount` e na linha `# syntax=` |
| Reaproveitar | Só com `reuse_paths` e `push`: soma o conteúdo de que a imagem é feita e, se já há uma imagem publicada com essa soma, construída e atestada por este workflow no mesmo ref, usa-a no lugar da construção. Ver [Reaproveitar a imagem](#reaproveitar-a-imagem) |
| Construir | `docker build`, com os argumentos de quem chama. O commit de origem é gravado na etiqueta `org.opencontainers.image.revision` pelo workflow: o Dockerfile não precisa colaborar |
| Conferir a imagem | O usuário declarado é um número, e não é zero |
| Varrer | Também a imagem reaproveitada. Vulnerabilidades conhecidas, com o grype baixado por soma fixada. Falha em vulnerabilidade crítica que já tem correção |
| Publicar | `docker push`, e a leitura do digest. Com `reuse_paths`, a imagem construída ganha uma atestação de procedência e, depois dela, a marca `in-<soma>` |
| Pedir | Dispara o workflow `deploy.yml` no ramo `main` do repositório de estado, com o token de um aplicativo do GitHub |
| Esperar | Acompanha a execução disparada e termina com o resultado dela |

## O que ele recusa

- Imagem sem digest, inclusive a que vem por argumento (`FROM ${BASE}`), por
  `COPY --from`, por `RUN --mount` ou pela linha `# syntax=`.
- Imagem sem `USER`, com `USER 0` ou com usuário por nome (`USER nonroot`).
- Vulnerabilidade crítica com correção publicada.
- Entrada fora do formato: nome de imagem, marca, argumento de construção, `reuse_paths`,
  serviço, ambiente e repositório de estado são conferidos antes de qualquer uso.

## Como um produto chama

```yaml
name: image

on:
  push:
    branches: [stg]

jobs:
  api:
    permissions:
      contents: read
      packages: write
      id-token: write
    uses: c4u-tech/c4u-workflows-lib/.github/workflows/build-image.yml@<commit> # v1.0.0
    with:
      context: services/api
      image: ghcr.io/<dono>/<produto>-api
      tag: ${{ github.sha }}
      service: <produto>-api
      state_repository: <dono>/<repositório de estado>
      deploy_request_app_client_id: ${{ vars.DEPLOY_REQUEST_APP_CLIENT_ID }}
    secrets:
      deploy_request_app_private_key: ${{ secrets.DEPLOY_REQUEST_APP_PRIVATE_KEY }}
```

Um job por serviço. A chamada é fixada por commit, com a versão no comentário, e o
Dependabot do produto (ecossistema `github-actions`) abre o PR quando sai versão nova.
Com `reuse_paths`, o job dá também `attestations: write`: ver
[Reaproveitar a imagem](#reaproveitar-a-imagem).

### Nos PRs do produto

O mesmo workflow serve para conferir um PR sem publicar nada: com `push: false`, ele
constrói, confere o Dockerfile e a imagem e varre, sem publicar e sem pedir implantação.
Não precisa de segredo. Um PR de fork não recebe `id-token: write` no `pull_request`, e
ali o workflow falha ao descobrir a própria versão: o job deve rodar só em PR do próprio
repositório.

```yaml
on:
  pull_request:

jobs:
  api:
    permissions:
      contents: read
      id-token: write
    uses: c4u-tech/c4u-workflows-lib/.github/workflows/build-image.yml@<commit> # v3.0.0
    with:
      context: services/api
      image: ghcr.io/<dono>/<produto>-api
      tag: ${{ github.sha }}
      push: false
```

As permissões são só `contents: read` e `id-token: write`: o `id-token` serve para o
workflow achar a própria versão. Sem `push`, o workflow não faz login no registro e não
usa o aplicativo.

### Ramos

A implantação em staging acontece em push no ramo `stg` do produto, e só nele: é o
`on:` de quem chama que garante isso. Um PR, inclusive de fork, não recebe o segredo
do aplicativo e não deve chamar este workflow com `push` ligado. A produção não passa
por aqui: é promoção por PR no repositório de estado.

### Entradas

| Entrada | Padrão | O que é |
| :--- | :--- | :--- |
| `context` | `.` | Diretório de contexto da construção |
| `dockerfile` | `<context>/Dockerfile` | Caminho do Dockerfile |
| `image` | obrigatória | Nome da imagem, com o registro e sem marca |
| `tag` | obrigatória | Marca publicada. A implantação usa o digest |
| `build_args` | vazio | Argumentos de construção, um `NOME=valor` por linha |
| `reuse_paths` | vazio | Existe desde a `v2.0.0`. Caminhos de que a imagem é feita, um por linha, relativos à raiz. Vazio, sempre constrói. Ver [Reaproveitar a imagem](#reaproveitar-a-imagem) |
| `service` | vazio | Nome do serviço no repositório de estado |
| `env` | `stg` | Ambiente da implantação |
| `state_repository` | vazio | Repositório de estado, como `<dono>/<nome>` |
| `runner` | `ubuntu-latest` | Um rótulo, ou uma lista JSON de rótulos, como `'["self-hosted", "x"]'` |
| `push` | `true` | Desligado, só constrói e confere |
| `deploy` | `true` | Pedir a implantação depois de publicar |
| `wait` | `true` | Esperar a implantação e terminar com o resultado dela |
| `deploy_request_app_client_id` | vazio | Client ID do aplicativo que pede a implantação |

Segredo: `deploy_request_app_private_key`, a chave privada do mesmo aplicativo.
Saída: `digest`.

O registro é o primeiro trecho de `image`, e o login usa o token do próprio job. Na
prática isso é o `ghcr.io`, com `packages: write` no job que chama.

### Reaproveitar a imagem

Serve a um serviço cuja imagem muda pouco: um commit que não toca no que a imagem é
feita não precisa de uma imagem nova. Com `reuse_paths` preenchida e `push` ligado, o
workflow soma o Dockerfile, os arquivos rastreados dos caminhos listados, o `context` e
os `build_args`, e procura no registro a marca `in-<soma>`.

```yaml
    permissions:
      contents: read
      packages: write
      id-token: write
      attestations: write
    with:
      context: services/api
      reuse_paths: |
        services/api
        packages/shared
        .dockerignore
```

- **Quem chama lista tudo de que a imagem é feita.** Só o Dockerfile entra sozinho: o
  diretório de contexto não entra, e o exemplo o traz na lista. O `.dockerignore` e o
  `<Dockerfile>.dockerignore` entram na lista quando existem. Um caminho esquecido não
  entra na soma, e uma mudança nele reaproveita uma imagem velha: a lista é
  responsabilidade de quem chama. O workflow só confere que cada caminho tem arquivo
  rastreado e recusa o que não é caminho relativo.
- **O que faz a soma.** O Dockerfile, os caminhos listados, o `context` e os
  `build_args`. Quem passa como argumento algo que muda a cada execução (um commit, uma
  data) nunca reaproveita. O workflow já grava o commit na etiqueta
  `org.opencontainers.image.revision`, então o commit não precisa ser argumento. A
  imagem reaproveitada guarda a etiqueta da execução que a construiu.
- **Duas marcas.** `<tag>` é a que a implantação conhece. `in-<soma>` guarda a imagem
  das entradas: quando a busca acha, a imagem achada recebe também a `<tag>` e é
  publicada de novo sob ela; quando não acha ou recusa, o workflow constrói como sempre,
  publica a `<tag>` e, se a atestação da imagem nova dá certo, também a `in-<soma>`.
  `in-` seguido de 64 dígitos hexadecimais é reservado: com `reuse_paths`, uma `tag` desse
  formato é recusada; sem `reuse_paths`, o workflow não confere, e quem chama não deve
  publicar uma `tag` assim.
- **O que é conferido antes de reaproveitar.** A imagem achada sob `in-<soma>` só é
  usada se as duas coisas valem: a etiqueta `tech.coding4u.input-sum` dela é a soma
  buscada; e o digest dela tem uma atestação de procedência assinada por este
  workflow, feita no mesmo repositório e no mesmo ref da execução atual (o
  `GITHUB_REF`, como `refs/heads/stg`). A conferência é feita com
  `gh attestation verify`, sobre o digest, e não sobre a marca. Qualquer recusa,
  inclusive uma falha da própria conferência ou um `gh` que não responde em dois
  minutos, quer dizer construir: o job não falha por isso, e
  o resumo diz qual conferência recusou a imagem. O job falha, sim, com argumento fora
  do formato, com um `REUSE_IMAGE_GH_TIMEOUT` inválido no ambiente do runner, com um
  veredito ilegível da busca, com uma marca local que não pôde ser dada à imagem
  conferida e com um digest publicado diferente do conferido. Quem chama em runner do
  GitHub não provoca nem o `REUSE_IMAGE_GH_TIMEOUT` inválido nem o veredito ilegível. O
  digest publicado é o que o próprio `docker push` informa, e o job confere que o
  digest entregue à implantação é o conferido.
- **Mesmo ref, e não só mesmo ramo.** Quem chama em push num ramo reaproveita o que
  foi feito nesse ramo. Quem chama em push de etiqueta (`refs/tags/v1.2.3`) não
  reaproveita de uma etiqueta para outra, porque cada etiqueta é um ref diferente; só
  uma execução repetida na mesma etiqueta reaproveita.
- **A imagem reaproveitada é conferida e varrida** como uma nova. Uma imagem publicada
  há semanas pode ter ganhado vulnerabilidade conhecida desde então.
- **`in-<soma>` continua sendo uma marca mutável no pacote do produto**, mas uma imagem
  posta nela por outro caminho é recusada: sem a atestação deste workflow, do mesmo
  repositório e do mesmo ref, ela não passa; e uma imagem atestada de verdade, mas
  feita de outras entradas, não tem a etiqueta da soma buscada. O que sobra:
  - quem pode rodar este workflow com `push` ligado no ramo que implanta já escolhe o
    que vai para o ar, com ou sem reaproveitamento. Um pull request roda sob
    `refs/pull/<n>/merge`, então o que ele atesta não é aceito no ramo;
  - um chamador que expõe entradas de `workflow_dispatch` que chegam a `image`,
    `context` ou `build_args` deixa quem pode disparar o workflow escolhê-las no ref
    que implanta;
  - rodar de novo uma execução antiga no ref que implanta constrói e implanta de novo
    um commit antigo, já revisado. Isso já era assim antes do reaproveitamento;
  - podem existir duas imagens legítimas com a mesma soma (por exemplo, depois de o
    serviço de atestações ficar fora do ar), e a `in-<soma>` pode voltar a apontar para
    a mais velha: mesmas entradas, talvez camadas mais velhas que não se reproduzem, e
    ainda assim varrida;
  - um runner próprio (`runner`) é de confiança para o que constrói: a atestação diz
    onde e por qual workflow a imagem foi feita, e não que a máquina era honesta;
  - a conferência depende do serviço de atestações do GitHub. Fora do ar, a imagem é
    construída, e não reaproveitada;
  - um repositório público assina na instância pública do Sigstore, que publica num
    registro de transparência público o repositório, o workflow, o ref e o digest.
- **O que é preciso.** O job que chama dá `attestations: write`, além das permissões de
  sempre. As atestações de artefato existem em repositório público em todos os planos
  atuais, e em repositório privado ou interno só no GitHub Enterprise Cloud. Num
  repositório privado fora desse plano, deixe `reuse_paths` vazia. Se ela estiver
  preenchida ali, a imagem é construída e publicada sob a `<tag>`, a atestação falha
  depois da publicação e o job segue, com um aviso, para a implantação; a marca
  `in-<soma>` não é publicada, e cada execução constrói de novo. O runner precisa de
  um `gh` recente, que aceite `--signer-workflow`, `--source-ref` e `--limit` em
  `gh attestation verify`, e do `timeout`. Os runners do GitHub têm os dois.
- **Imagens publicadas antes desta versão** não têm atestação nem etiqueta: a primeira
  execução depois da atualização constrói de novo, e daí em diante reaproveita.
- **Refazer sem mudar os arquivos.** Mude um argumento de construção (por exemplo
  `REBUILD=<n>`): ele está na soma. Rodar uma vez com `reuse_paths` vazia não troca a
  `in-<soma>`. Isso é preciso quando uma imagem reaproveitada passa a falhar na
  varredura: ela continua falhando até a soma mudar.
- **Precisa de `push`.** Sem ele não há registro de onde reaproveitar: a entrada é
  ignorada, o resumo diz isso e a imagem é construída.
- Uma soma que não se calcula (caminho sem arquivo rastreado, por exemplo) derruba o
  job. Uma busca que falha por outro motivo que não a ausência da imagem leva à
  construção, com um aviso no resumo.

### O aplicativo que pede a implantação

Um aplicativo do GitHub com uma permissão só, Actions com leitura e escrita, instalado
só no repositório de estado. O token que o workflow emite com ele é restrito a esse
repositório e a essa permissão: dispara workflow, e não lê nem escreve conteúdo.

### A prova de origem

O aplicativo só dispara o workflow: quem pede é qualquer job que tenha a chave dele, e a
revisão de origem é um texto que o pedido escolhe. Por isso o pedido leva também o token
OIDC do job que pediu (entrada `origin_token`), com o repositório de estado por
audiência (escrita como em `state_repository`, que deve ser o nome exato do
repositório, com a mesma caixa). O GitHub assina esse token e ele diz o repositório, o commit e o workflow do
job. O que conferir nele é decisão do repositório de estado. Para isso o job que chama
precisa de `id-token: write`, que o `build-image.yml` já exige.

**`v3.0.0`.** O pedido passa a levar `origin_token`. Um repositório de estado que não
declara essa entrada recusa o pedido: ele precisa aceitá-la antes de o produto subir para
a `v3.0.0`.

### O que o runner precisa ter

Linux em `amd64`, com `docker`, `git`, `curl`, `node`, `tar` e `sha256sum`; com
`reuse_paths`, também o `timeout` e um `gh` recente, que aceite `--signer-workflow`,
`--source-ref` e `--limit`. Os runners do GitHub têm todos. A varredura usa um pacote fixado
por soma, que só existe aqui para `amd64`: noutra arquitetura o passo recusa, com o
motivo.

O job guarda a credencial do registro numa pasta de configuração do Docker só dele
(`DOCKER_CONFIG`, dentro do `RUNNER_TEMP`), apagada no fim, e não na `~/.docker` do
usuário do runner: dois jobs ao mesmo tempo no mesmo runner não leem o token um do outro,
e o `docker logout` de um não derruba o login do outro. Por isso, num runner próprio, o
plugin `buildx` do Docker tem de estar instalado para todos os usuários (como em
`/usr/libexec/docker/cli-plugins`), e não em `~/.docker/cli-plugins`, e o contexto atual
do Docker tem de ser o `default`; senão o job para logo no começo, com o motivo. Isso não
isola o daemon: as imagens, os contêineres e o cache de construção continuam
compartilhados entre os jobs da mesma máquina.

### O texto do produto e do registro no log

O Dockerfile, a construção e a imagem são do produto, e o registro é o que quem chama
escolheu. O que eles escrevem chega ao log do job: nos achados sobre o Dockerfile e sobre
a imagem, na saída do `docker build`, do `docker login`, do `docker push` e do grype, e
na saída de erro da busca da imagem de entradas iguais. Todo passo que mostra esse texto
o mostra por `scripts/untrusted-output.sh`, como no `check-observability.yml`, e pelo
mesmo motivo: está em [O texto do produto no log](#o-texto-do-produto-no-log), com o
que não é garantido. O `push-image.sh` e o `reuse-image.sh` desarmam eles mesmos o que
as ferramentas imprimem, com `| ` na frente de cada linha.

## O que o `check-observability.yml` faz

Roda a imagem do serviço ao lado de um coletor OpenTelemetry que grava em arquivo, faz
alguns pedidos, para o serviço com `SIGTERM` e lê o que ele enviou e o que escreveu na
saída padrão. A conferência é pelo lado de fora: não depende da linguagem do serviço
nem da biblioteca que ele usa.

O serviço recebe as variáveis que a plataforma injeta, com valores de teste:
`OTEL_SERVICE_NAME`, `OTEL_RESOURCE_ATTRIBUTES`, `OTEL_EXPORTER_OTLP_ENDPOINT`,
`OTEL_EXPORTER_OTLP_PROTOCOL` (`http/protobuf`), `PORT` e `POD_NAME`.

| O que é conferido | A regra |
| :--- | :--- |
| Recurso | Todo trace e toda métrica trazem `service.name`, `service.namespace`, `service.version`, `service.instance.id` e `deployment.environment.name`, com exatamente os valores que o workflow injetou: identidade escrita no código não passa |
| Sinais | Chega pelo menos um span de servidor e um ponto de `http.server.request.duration` |
| Registro | Toda linha da saída padrão é um objeto JSON com `time`, `level` e `msg`, e pelo menos uma traz o `trace_id` de um trace recebido, com o `span_id` |
| Perfil `static` | Sem coletor: só a saída padrão e a saúde são conferidas, e não há span nem métrica. Um registro de pedido é a linha com `msg` igual a `request`, e traz `time`, `level`, `http.request.method`, `url.path`, `http.response.status_code` (número) e `duration_ms` (número); `trace_id` e `span_id` vêm juntos, na forma de 32 e 16 hex minúsculos e não nulos, e são omitidos, não vazios, quando não veio um cabeçalho válido. O workflow faz três pedidos: o primeiro com um `traceparent`, e o registro tem de trazer o par dele; o segundo com `?check=1` na URL e sem cabeçalho, e o `url.path` do registro não pode trazer a consulta; o terceiro com um `traceparent` malformado (o mesmo par com o trace id em maiúsculas), que o servidor não pode copiar. Tem de haver pelo menos um registro de pedido sem `trace_id`. Pedido de `/healthz` e de `/readyz` não é registrado. A imagem tem de silenciar o próprio texto de partida (na imagem oficial do nginx, `ENV NGINX_ENTRYPOINT_QUIET_LOGS=1`), porque o workflow não injeta nada além das variáveis listadas acima. `/healthz` e `/readyz` respondem 200 |
| Saúde | `/healthz` e `/readyz` respondem 200, e não geram span nem ponto de métrica |
| O que não sai do serviço | Cabeçalho de autorização ou de cookie e valor de parâmetro de consulta ao banco, em span, em métrica e no registro; no registro, também o endereço de quem pediu e a consulta da URL |

### Como um produto chama

```yaml
jobs:
  observability:
    permissions:
      contents: read
      packages: read
      id-token: write
    uses: c4u-tech/c4u-workflows-lib/.github/workflows/check-observability.yml@<commit> # v1.1.0
    with:
      image: ghcr.io/<dono>/<produto>-api@sha256:<digest>
      service: <produto>-api
      request_path: /api/version
```

| Entrada | Padrão | O que é |
| :--- | :--- | :--- |
| `image` | obrigatória | A imagem, com o registro e por digest |
| `service` | obrigatória | Nome do serviço: é o `service.name` esperado |
| `port` | `8080` | Porta HTTP do serviço dentro do contêiner |
| `request_path` | `/` | Caminho de um pedido `GET` que o serviço atende com 2xx, sem consulta |
| `env` | vazio | Variáveis de ambiente de teste, um `NOME=valor` por linha. Nunca um segredo: o valor fica à vista na definição do workflow. As que o padrão define são recusadas |
| `compose_file` | vazio | Arquivo do Docker Compose com as dependências do serviço. Cada uma entra na rede do teste com o nome que tem no arquivo |
| `login` | `true` | Entrar no `ghcr.io` com o token do job, para baixar a imagem. Com imagem de outro registro, o workflow recusa: passe `false` |
| `runner` | `ubuntu-latest` | Um rótulo, ou uma lista JSON de rótulos |
| `profile` | `service` | Existe a partir da `v1.2.0`. `service` confere traces, métricas e registro. `static` é para o contêiner que só serve arquivos, sem lógica por pedido e sem dependência: não sobe coletor e confere só o registro e a saúde |

Para um contêiner que só serve arquivos:

```yaml
jobs:
  observability:
    permissions:
      contents: read
      packages: read
      id-token: write
    uses: c4u-tech/c4u-workflows-lib/.github/workflows/check-observability.yml@<commit> # v1.2.0
    with:
      image: ghcr.io/<dono>/<produto>-web@sha256:<digest>
      service: <produto>-web
      profile: static
```

O runner precisa de `docker`, `git`, `curl` e `node`, e de `docker compose` quando há
`compose_file`. Nenhum diretório do runner é montado em contêiner.

O job guarda a credencial do registro numa pasta de configuração do Docker só dele
(`DOCKER_CONFIG`, dentro do `RUNNER_TEMP`), apagada no fim, e não na `~/.docker` do
usuário do runner: dois jobs ao mesmo tempo no mesmo runner não leem o token um do outro,
e o `docker logout` de um não derruba o login do outro. Por isso, num runner próprio, o
plugin `compose` do Docker tem de estar instalado para todos os usuários (como em
`/usr/libexec/docker/cli-plugins`), e não em `~/.docker/cli-plugins`, e o contexto atual
do Docker tem de ser o `default`; senão o job para logo no começo, com o motivo. Isso não
isola o daemon: as imagens, os contêineres, as redes e os volumes continuam
compartilhados entre os jobs da mesma máquina.

### O texto do produto no log

A imagem conferida pode ser de um estranho, num PR vindo de fork, e o que ela escreve
chega ao log do job: nos achados do script, na saída de erro do serviço, no fim do log
do coletor e no que o Docker diz do login, da imagem e das dependências. Uma linha que começa com
`::` é lida pelo runner como comando do workflow, e com ela o produto forjaria um erro,
esconderia texto do log (`::add-mask::`) ou desligaria os comandos. Por isso todo passo
que mostra esse texto o mostra por `scripts/untrusted-output.sh`: antes vem
`::stop-commands::` com uma marca aleatória gerada ali, depois a retomada com a mesma
marca, também quando o comando falha, e o script sai com o código do comando. No meio, o
`\r` e o `##[` saem à vista. O script, por sua vez, escapa todo valor lido do produto, e
um achado é sempre uma linha só. O veredito não depende disso: é o código de saída.

O que não é garantido: o mecanismo de parar os comandos é o documentado pelo GitHub, e
os testes daqui não rodam num runner de verdade; a primeira execução real tem de mostrar
que o texto do produto aparece como texto, sem anotação, e que os erros do workflow
depois dele ainda viram anotação. Uma dependência do `compose_file` que se dê acesso ao
host (`privileged`, o socket do Docker ou um diretório do host montado) escapa a tudo
isso: ela lê o que quiser do runner e escreve direto no log. Num PR vindo de fork, o
workflow que chama também é do fork: o isolamento protege o log da imagem, e não de quem
escreve o workflow que chama. E o passo que baixa a cópia do produto, uma ação do
GitHub, escreve no log a saída do git fora de qualquer trecho isolado.

O script também roda à mão, sobre um diretório com `traces.jsonl`, `metrics.jsonl`,
`stdout.log`, `healthz` e `readyz`. Com `--profile=static`, o diretório tem `stdout.log`,
`healthz`, `readyz` e `traceparent`, e o script não lê `traces.jsonl` nem `metrics.jsonl`:

```bash
node scripts/check-telemetry.mjs [--profile=service|static] <diretório> <service.name esperado> [atributo=valor ...]
```

## O que o `request-promotion.yml` faz

Pede ao repositório de estado a promoção de um serviço e espera a resposta:

1. Confere as entradas.
2. Dispara o workflow `promote.yml` no ramo `main` do repositório de estado, com o nome
   do serviço e a revisão de origem de quem chama (`<dono>/<repositório>@<commit>`).
3. Acompanha a execução disparada e só termina verde se ela termina em sucesso. Uma
   recusa do repositório de estado derruba o job, e o resumo dá o endereço da execução,
   onde está o motivo.

O pedido nunca leva uma imagem. Qual imagem é promovida, e se o pedido é aceito, decide
o repositório de estado: este workflow não conhece as regras dele.

### Como um produto chama

```yaml
name: promote

on:
  push:
    branches: [prd]

jobs:
  api:
    permissions:
      contents: read
      id-token: write
    uses: c4u-tech/c4u-workflows-lib/.github/workflows/request-promotion.yml@<commit> # v2.1.0
    with:
      service: <produto>-api
      state_repository: <dono>/<repositório de estado>
      deploy_request_app_client_id: ${{ vars.DEPLOY_REQUEST_APP_CLIENT_ID }}
    secrets:
      deploy_request_app_private_key: ${{ secrets.DEPLOY_REQUEST_APP_PRIVATE_KEY }}
```

Um job por serviço, e o `on:` de quem chama diz em que ramo o pedido acontece. O
aplicativo é o mesmo [que pede a implantação](#o-aplicativo-que-pede-a-implantação), e
um PR de fork não recebe o segredo dele.

| Entrada | Obrigatória | Padrão | O que é |
| :--- | :--- | :--- | :--- |
| `service` | sim | | Nome do serviço no repositório de estado |
| `state_repository` | sim | | Repositório de estado, como `<dono>/<nome>` |
| `deploy_request_app_client_id` | sim | | Client ID do aplicativo que faz o pedido |
| `runner` | não | `ubuntu-latest` | Um rótulo, ou uma lista JSON de rótulos |

O runner precisa de `bash`, `curl` e `node`. O prazo da espera é de 30 minutos.

## Desenvolver

```bash
tests/run.sh
```

```bash
shellcheck scripts/*.sh tests/run.sh tests/check-identifiers.sh
```

Os testes não usam Docker nem rede, e o `tests/run.sh` roda também a tabela de casos do
portão do idioma dos nomes (`tests/check-identifiers.sh`) e o portão sobre este
repositório. A CI roda os dois comandos acima e mais o `build-image.yml`
inteiro sobre `tests/dockerfiles/good`, sem publicar. O `check-observability.yml` não
roda na CI daqui: precisa de uma imagem que siga o padrão, e é provado por quem chama.
O `request-promotion.yml` também não: precisa de um repositório de estado, e o script
dele é coberto pelo `tests/run.sh` com uma API de mentira.

Uma versão nova é uma etiqueta `vX.Y.Z` sobre um commit do `dev`.

### O idioma dos nomes

O que uma máquina lê fica em inglês; o que uma pessoa lê (comentário, documento,
mensagem ao operador) fica em português. O `scripts/check-identifiers.py` confere a
primeira metade. Ele tira dos arquivos rastreados pelo git os nomes de contrato: o
nome, os jobs, as entradas, as saídas, os segredos e os `id:` de passo de cada
workflow em `.github/workflows/`; as variáveis `vars.X` e `secrets.X`; o nome de todo
`.sh`, `.py` e `.mjs` e de tudo em `scripts/`; e as linhas de
`scripts/output-markers.txt`, as linhas de saída que outro programa procura. Cada nome
vira palavras (`reuse_paths`, `input-sum`, `imageURLs`), e cada palavra tem de estar em
`scripts/identifier-words.txt`. Uma palavra da lista que nenhum nome usa também é
achado. Sai com 0 se está tudo certo, 1 com achado e 2 com uso errado ou arquivo que
não se lê; `--list` mostra os nomes sem conferir.

O portão falha alto quando não consegue ler: um arquivo em `.github/workflows/` que não
é `.yml` ou `.yaml`, ou numa subpasta; um workflow sem `name:` ou sem job; e o estilo de
fluxo (`{…}`, `[…]`) nas chaves que ele lê e nos itens da lista de passos.

Para resolver um achado, renomeie o nome. Se a palavra é inglês, ela entra em
`# english`, no mesmo PR; nome de produto, marca ou ferramenta entra em
`# proper-names`. Palavra em português não entra na lista. Se o nome já é contrato
público (entrada, saída, segredo ou job de um workflow que outro repositório chama), a
palavra vai para `# pending` enquanto se decide a troca: o nome passa, com um aviso.

O que ele não vê: action composta, arquivo que ainda não foi adicionado ao git, os
nomes em `env:`, o `name:` de um job, `environment:` e `concurrency`, o nome que um
passo escreve em `$GITHUB_OUTPUT` e outro lê como `steps.X.outputs.Y` (`hit=`,
`digest=`), o nome de um diretório (só o nome do arquivo é conferido), as árvores de
exemplo em `tests/identifiers/`, uma linha de saída que outro programa procura e não
foi declarada em `scripts/output-markers.txt`, e uma palavra em português que alguém
aceitou na revisão.

## Licença

MIT. Ver [LICENSE](LICENSE).
