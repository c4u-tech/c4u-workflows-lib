# c4u-workflows-lib

Workflows reutilizáveis do GitHub Actions. Hoje há dois: `build-image.yml`, que
constrói a imagem de um serviço, confere, publica por digest e pede a implantação a um
repositório de estado; e `check-observability.yml`, que confere se a imagem de um
serviço segue o padrão de observabilidade.

## O que o `build-image.yml` faz

| Passo | O que faz |
| :--- | :--- |
| Conferir o Dockerfile | Toda imagem trazida de um registro vem por digest (`@sha256:`): em `FROM`, em `COPY --from`, em `RUN --mount` e na linha `# syntax=` |
| Construir | `docker build`, com os argumentos de quem chama. O commit de origem é gravado na etiqueta `org.opencontainers.image.revision` pelo workflow: o Dockerfile não precisa colaborar |
| Conferir a imagem | O usuário declarado é um número, e não é zero |
| Varrer | Vulnerabilidades conhecidas, com o grype baixado por soma fixada. Falha em vulnerabilidade crítica que já tem correção |
| Publicar | `docker push`, e a leitura do digest |
| Pedir | Dispara o workflow `deploy.yml` no ramo `main` do repositório de estado, com o token de um aplicativo do GitHub |
| Esperar | Acompanha a execução disparada e termina com o resultado dela |

## O que ele recusa

- Imagem sem digest, inclusive a que vem por argumento (`FROM ${BASE}`), por
  `COPY --from`, por `RUN --mount` ou pela linha `# syntax=`.
- Imagem sem `USER`, com `USER 0` ou com usuário por nome (`USER nonroot`).
- Vulnerabilidade crítica com correção publicada.
- Entrada fora do formato: nome de imagem, marca, argumento de construção, serviço,
  ambiente e repositório de estado são conferidos antes de qualquer uso.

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

### O aplicativo que pede a implantação

Um aplicativo do GitHub com uma permissão só, Actions com leitura e escrita, instalado
só no repositório de estado. O token que o workflow emite com ele é restrito a esse
repositório e a essa permissão: dispara workflow, e não lê nem escreve conteúdo.

### O que o runner precisa ter

Linux em `amd64`, com `docker`, `git`, `curl`, `node`, `tar` e `sha256sum`. Os runners
do GitHub têm todos. A varredura usa um pacote fixado por soma, que só existe aqui
para `amd64`: noutra arquitetura o passo recusa, com o motivo.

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
do coletor e no que o Docker diz da imagem e das dependências. Uma linha que começa com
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

## Desenvolver

```bash
tests/run.sh
```

```bash
shellcheck scripts/*.sh tests/run.sh
```

Os testes não usam Docker nem rede. A CI roda os dois e mais o `build-image.yml`
inteiro sobre `tests/dockerfiles/good`, sem publicar. O `check-observability.yml` não
roda na CI daqui: precisa de uma imagem que siga o padrão, e é provado por quem chama.

Uma versão nova é uma etiqueta `vX.Y.Z` sobre um commit do `dev`.

## Licença

MIT. Ver [LICENSE](LICENSE).
