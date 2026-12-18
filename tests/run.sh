#!/usr/bin/env bash
# Testes dos scripts, sem Docker e sem rede: o curl e o sleep são de mentira, postos
# na frente no PATH. Todos os casos rodam; o script falha se algum falhar.
set -uo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
failures=0
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

digest=sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
revision=example-org/example@0123456789abcdef0123456789abcdef01234567

mkdir -p "$tmp/bin"

# curl de mentira, com três papéis, pelo endereço pedido:
#   .../dispatches        -> guarda os argumentos em $FIXTURES/dispatch-args e devolve
#                            o arquivo $FIXTURES/dispatch
#   .../actions/runs/<id> -> devolve a primeira linha de $FIXTURES/runs e a tira da
#                            fila; a última linha se repete para sempre
#   ...audience=...       -> o pedido do token do job: guarda o endereço em
#                            $FIXTURES/token-url, os argumentos em $FIXTURES/token-args
#                            e devolve $FIXTURES/token, ou um token de mentira
#   qualquer outro, com -o -> é o download: copia $FIXTURES/download para o destino
cat >"$tmp/bin/curl" <<'MOCK'
#!/usr/bin/env bash
out=""
prev=""
for arg in "$@"; do
  [ "$prev" = "-o" ] && out="$arg"
  prev="$arg"
done
url="$prev"
case "$url" in
  */dispatches)
    printf '%s\n' "$@" >"$FIXTURES/dispatch-args"
    # O corpo que vai por --data-binary @<arquivo> é lido aqui, enquanto o descritor existe.
    p2=""
    for arg in "$@"; do
      case "$p2" in --data-binary) case "$arg" in @*) cat "${arg#@}" >"$FIXTURES/dispatch-body" ;; esac ;; esac
      p2="$arg"
    done
    # Com o arquivo dispatch-fail, o pedido é recusado, como num 401 ou num 404.
    [ -f "$FIXTURES/dispatch-fail" ] && exit 22
    cat "$FIXTURES/dispatch"
    ;;
  *audience=*)
    printf '%s\n' "$url" >"$FIXTURES/token-url"
    printf '%s\n' "$@" >"$FIXTURES/token-args"
    if [ -f "$FIXTURES/token" ]; then cat "$FIXTURES/token"; else echo '{"value":"aaa.bbb.ccc"}'; fi
    ;;
  */actions/runs/*)
    # Com o arquivo slow, cada consulta demora dois segundos de verdade e é contada.
    if [ -f "$FIXTURES/slow" ]; then
      echo x >>"$FIXTURES/calls"
      /bin/sleep 2
    fi
    head -n 1 "$FIXTURES/runs"
    if [ "$(wc -l <"$FIXTURES/runs")" -gt 1 ]; then
      tail -n +2 "$FIXTURES/runs" >"$FIXTURES/runs.next" && mv "$FIXTURES/runs.next" "$FIXTURES/runs"
    fi
    ;;
  *)
    touch "$FIXTURES/downloaded"
    cp "$FIXTURES/download" "$out"
    ;;
esac
MOCK
printf '%s\n' '#!/usr/bin/env bash' 'exit 0' >"$tmp/bin/sleep"
# uname de mentira: os testes rodam em qualquer máquina, e a arquitetura é a do
# arquivo $FIXTURES/machine, ou x86_64.
cat >"$tmp/bin/uname" <<'MOCK'
#!/usr/bin/env bash
if [ "$1" = "-m" ]; then
  if [ -f "$FIXTURES/machine" ]; then cat "$FIXTURES/machine"; else echo x86_64; fi
else
  echo Linux
fi
MOCK
chmod +x "$tmp/bin/uname"
chmod +x "$tmp/bin/curl" "$tmp/bin/sleep"

# Lê a saída do último caso como o runner do GitHub a lê: quebra a linha em \n, em \r\n
# e em \r sozinho, e tira do começo o espaço, inclusive o do Unicode. Acusa a linha que
# o runner tomaria por comando do workflow (começa com ::), o \r sozinho e o ##[.
# Com --wrapped, a saída tem de ser a de untrusted-output.sh: a primeira linha para os
# comandos com uma marca de 32 hex, a última os retoma com a mesma marca, e entre as
# duas o ::, que o runner não lê ali, é aceito; a marca não aparece no meio.
cat >"$tmp/commands.mjs" <<'CHECK'
import { readFileSync } from "node:fs";
const wrapped = process.argv[2] === "--wrapped";
const text = readFileSync(process.argv[wrapped ? 3 : 2], "utf8");
const problems = [];
if (/\r(?!\n)/.test(text)) problems.push("um \\r sozinho");
if (text.includes("##[")) problems.push("um ##[");
const lines = text.split(/\r\n|\r|\n/);
if (lines.at(-1) === "") lines.pop();
let inner = lines;
if (wrapped) {
  const stop = /^::stop-commands::([0-9a-f]{32})$/.exec(lines[0] ?? "");
  if (!stop) problems.push("a primeira linha não para os comandos com uma marca de 32 hex");
  const token = stop ? stop[1] : "";
  if (lines.at(-1) !== "::" + token + "::") problems.push("a última linha não retoma os comandos com a mesma marca");
  inner = lines.slice(1, -1);
  if (token && inner.some((line) => line.includes(token))) problems.push("a marca aparece no meio");
} else {
  for (const line of inner) {
    if (line.replace(/^[\s\u0085]+/u, "").startsWith("::")) problems.push("linha que o runner lê como comando: " + JSON.stringify(line));
  }
}
if (problems.length > 0) {
  console.log(problems.join("\n"));
  process.exit(1);
}
CHECK

# no_commands confere que a saída do último caso não traz nada que o runner tome por
# comando do workflow.
no_commands() {
  if ! node "$tmp/commands.mjs" "$@" "$tmp/log" >"$tmp/commands.log" 2>&1; then
    echo "FALHOU: a saída do último caso forja comando do workflow"
    sed 's/^/    /' "$tmp/commands.log"
    sed 's/^/    /' "$tmp/log"
    failures=$((failures + 1))
  fi
}

expect() {
  local want="$1" title="$2" got
  shift 2
  PATH="$tmp/bin:$PATH" FIXTURES="$tmp/fixtures" GH_TOKEN=fake \
    ACTIONS_ID_TOKEN_REQUEST_URL="https://token.example.test/id?api=1" ACTIONS_ID_TOKEN_REQUEST_TOKEN=idfake \
    "$@" >"$tmp/log" 2>&1
  got=$?
  if [ "$got" -eq "$want" ]; then
    echo "ok: $title"
  else
    echo "FALHOU: $title (esperado $want, veio $got)"
    sed 's/^/    /' "$tmp/log"
    failures=$((failures + 1))
  fi
}

# said confere que a saída do último caso traz o trecho: um script que sai com o
# código certo pelo motivo errado não passa.
said() {
  if ! grep -qF -- "$1" "$tmp/log"; then
    echo "FALHOU: a saída não diz \"$1\""
    sed 's/^/    /' "$tmp/log"
    failures=$((failures + 1))
  fi
}

fixtures() {
  rm -rf "$tmp/fixtures"
  mkdir -p "$tmp/fixtures"
}

check_dockerfile="$root/scripts/check-dockerfile.sh"
check_image="$root/scripts/check-image.sh"
install_grype="$root/scripts/install-grype.sh"
request_deploy="$root/scripts/request-deploy.sh"
check_telemetry="$root/scripts/check-telemetry.mjs"
untrusted_output="$root/scripts/untrusted-output.sh"

echo "== check-dockerfile"
expect 0 "todo FROM com digest" "$check_dockerfile" "$root/tests/dockerfiles/good/Dockerfile"
expect 1 "um FROM por etiqueta" "$check_dockerfile" "$root/tests/dockerfiles/by-tag/Dockerfile"
expect 0 "FROM de um estágio anterior, com --platform e em minúsculas" "$check_dockerfile" "$root/tests/dockerfiles/stage/Dockerfile"
expect 0 "FROM scratch" "$check_dockerfile" "$root/tests/dockerfiles/scratch/Dockerfile"
expect 1 "FROM por argumento" "$check_dockerfile" "$root/tests/dockerfiles/by-arg/Dockerfile"
expect 2 "arquivo que não existe" "$check_dockerfile" "$root/tests/dockerfiles/none/Dockerfile"
# O Docker junta as linhas terminadas em barra antes de ler a instrução.
expect 1 "FROM continuado na linha seguinte" "$check_dockerfile" "$root/tests/dockerfiles/continued/Dockerfile"
expect 1 "FROM partido no meio da palavra" "$check_dockerfile" "$root/tests/dockerfiles/split-keyword/Dockerfile"
# Uma imagem também entra por COPY --from, por RUN --mount=from e pela linha syntax.
expect 1 "COPY --from de imagem por etiqueta" "$check_dockerfile" "$root/tests/dockerfiles/copy-from/Dockerfile"
expect 0 "COPY --from de estágio, de índice e de imagem por digest" "$check_dockerfile" "$root/tests/dockerfiles/copy-from-stage/Dockerfile"
expect 1 "RUN --mount com from de imagem por etiqueta" "$check_dockerfile" "$root/tests/dockerfiles/mount-from/Dockerfile"
expect 1 "linha syntax por etiqueta" "$check_dockerfile" "$root/tests/dockerfiles/syntax/Dockerfile"
expect 0 "linha syntax por digest" "$check_dockerfile" "$root/tests/dockerfiles/syntax-pinned/Dockerfile"

echo "== check-image"
expect 0 "usuário 65532:65532" "$check_image" "65532:65532"
expect 0 "usuário 1000" "$check_image" "1000"
expect 1 "usuário por nome" "$check_image" "nonroot"
expect 1 "usuário vazio" "$check_image" ""
expect 1 "usuário 0" "$check_image" "0"
expect 1 "usuário 0:0" "$check_image" "0:0"
expect 1 "usuário 00" "$check_image" "00"

echo "== docker-config"
# docker de mentira, numa pasta só dele: anota cada chamada com o DOCKER_CONFIG que viu,
# responde ao context show com o arquivo $FIXTURES/context, ou default, e acha o plugin
# <nome> só com o arquivo $FIXTURES/plugin-<nome>.
docker_config="$root/scripts/docker-config.sh"
mkdir -p "$tmp/docker-config-bin"
cat >"$tmp/docker-config-bin/docker" <<'MOCK'
#!/usr/bin/env bash
echo "$* DOCKER_CONFIG=${DOCKER_CONFIG:-}" >>"$FIXTURES/docker-calls"
case "$1 ${2:-}" in
  "context show")
    if [ -f "$FIXTURES/context" ]; then cat "$FIXTURES/context"; else echo default; fi
    ;;
  "buildx version" | "compose version")
    [ -f "$FIXTURES/plugin-$1" ] || { echo "docker: '$1' is not a docker command." >&2; exit 1; }
    ;;
  *) exit 1 ;;
esac
MOCK
chmod +x "$tmp/docker-config-bin/docker"
docker_config_run() {
  local want="$1" title="$2"
  shift 2
  rm -rf "$tmp/runner-temp"
  mkdir -p "$tmp/runner-temp"
  : >"$tmp/github-env"
  expect "$want" "$title" env PATH="$tmp/docker-config-bin:$PATH" \
    RUNNER_TEMP="$tmp/runner-temp" GITHUB_ENV="$tmp/github-env" "$docker_config" "$@"
}
# no_config_left confere que o caso que falhou não registrou nem deixou pasta.
no_config_left() {
  if [ -s "$tmp/github-env" ] || [ -n "$(ls -A "$tmp/runner-temp")" ]; then
    echo "FALHOU: o caso que falhou registrou ou deixou a pasta"
    failures=$((failures + 1))
  fi
}

fixtures
docker_config_run 0 "sem plugin pedido"
config="$(sed -n 's/^DOCKER_CONFIG=//p' "$tmp/github-env")"
case "$config" in
  "$tmp/runner-temp"/docker-config.*) ;;
  *)
    echo "FALHOU: o GITHUB_ENV não traz uma pasta no RUNNER_TEMP: $(cat "$tmp/github-env")"
    failures=$((failures + 1))
    ;;
esac
if [ "$(wc -l <"$tmp/github-env" | tr -d ' ')" -ne 1 ]; then
  echo "FALHOU: o GITHUB_ENV ganhou mais de uma linha"
  failures=$((failures + 1))
fi
if [ ! -d "$config" ] || [ -z "$(find "$config" -maxdepth 0 -perm 700)" ]; then
  echo "FALHOU: a pasta não existe ou não tem modo 700"
  failures=$((failures + 1))
fi
first_config="$config"
docker_config_run 0 "outra execução"
if [ "$(sed -n 's/^DOCKER_CONFIG=//p' "$tmp/github-env")" = "$first_config" ]; then
  echo "FALHOU: duas execuções usaram a mesma pasta"
  failures=$((failures + 1))
fi

fixtures
touch "$tmp/fixtures/plugin-buildx" "$tmp/fixtures/plugin-compose"
docker_config_run 0 "buildx e compose achados" buildx compose
config="$(sed -n 's/^DOCKER_CONFIG=//p' "$tmp/github-env")"
for plugin in buildx compose; do
  if ! grep -qxF "$plugin version DOCKER_CONFIG=$config" "$tmp/fixtures/docker-calls"; then
    echo "FALHOU: o $plugin não foi conferido com a pasta nova"
    sed 's/^/    /' "$tmp/fixtures/docker-calls"
    failures=$((failures + 1))
  fi
done

fixtures
touch "$tmp/fixtures/plugin-compose"
docker_config_run 1 "buildx que só a configuração do usuário acharia" buildx
said "instale-o no runner para todos os usuários"
said "plugin buildx"
no_config_left

fixtures
touch "$tmp/fixtures/plugin-buildx"
docker_config_run 1 "compose que falta" buildx compose
said "plugin compose"
no_config_left

fixtures
echo remote >"$tmp/fixtures/context"
touch "$tmp/fixtures/plugin-buildx"
docker_config_run 1 "contexto atual que não é o default" buildx
said "usa o contexto remote"
no_config_left

# O nome do contexto vem da configuração do usuário do runner, que outro job pode ter
# escrito: um nome fora da forma dos nomes de contexto não é copiado para o ::error::.
fixtures
printf 'remote\n::add-mask::x\r::warning::y ##[group]z\n' >"$tmp/fixtures/context"
touch "$tmp/fixtures/plugin-buildx"
docker_config_run 1 "contexto atual com nome que forja comando" buildx
said "usa um contexto que não é o default"
if [ "$(tr '\r' '\n' <"$tmp/log" | grep -c '^[[:space:]]*::')" -ne 1 ] || grep -qF '##[' "$tmp/log"; then
  echo "FALHOU: o nome do contexto forjou um comando do workflow"
  sed 's/^/    /' "$tmp/log"
  failures=$((failures + 1))
fi
no_config_left

fixtures
docker_config_run 2 "plugin desconhecido" buildx other
said "uso:"
no_config_left
expect 2 "sem RUNNER_TEMP" env -u RUNNER_TEMP PATH="$tmp/docker-config-bin:$PATH" \
  GITHUB_ENV="$tmp/github-env" "$docker_config"
said "RUNNER_TEMP"

echo "== check-telemetry"
telemetry="$root/tests/telemetry"
expect 0 "telemetria no padrão, com um span de banco sem parâmetro" node "$check_telemetry" "$telemetry/good" acme-api
# Os valores que a plataforma injeta, conferidos um a um: um serviço que escreve a
# própria versão ou o próprio ambiente no código não passa.
expect 0 "atributos de recurso iguais aos injetados" node "$check_telemetry" "$telemetry/good" acme-api \
  service.namespace=acme service.version=0123456789ab service.instance.id=acme-api-7d9f8c6b5-x2x4z deployment.environment.name=test
expect 1 "ambiente diferente do injetado" node "$check_telemetry" "$telemetry/good" acme-api deployment.environment.name=staging
said 'deployment.environment.name é "test", esperado "staging"'
expect 1 "versão diferente da injetada" node "$check_telemetry" "$telemetry/good" acme-api service.version=ffffffffffff
said 'service.version é "0123456789ab", esperado "ffffffffffff"'
expect 2 "atributo esperado sem valor" node "$check_telemetry" "$telemetry/good" acme-api service.version
said "uso:"
expect 1 "linha de registro com trace_id e sem span_id" node "$check_telemetry" "$telemetry/log-without-span" acme-api
said "nenhuma linha do registro tem o trace_id"
expect 1 "nome de serviço diferente do esperado" node "$check_telemetry" "$telemetry/good" acme-web
said 'service.name é "acme-api"'
expect 1 "recurso sem service.version" node "$check_telemetry" "$telemetry/missing-attribute" acme-api
said 'falta service.version'
expect 1 "ambiente fora da lista fechada" node "$check_telemetry" "$telemetry/wrong-environment" acme-api
said 'deployment.environment.name é "prod"'
expect 1 "linha de registro que não é JSON" node "$check_telemetry" "$telemetry/log-not-json" acme-api
said 'stdout.log, linha 1'
expect 1 "nenhuma linha de registro com o trace_id de um trace recebido" node "$check_telemetry" "$telemetry/log-without-trace" acme-api
said 'nenhuma linha do registro tem o trace_id'
expect 1 "span de um pedido de saúde" node "$check_telemetry" "$telemetry/health-traced" acme-api
said '/healthz'
expect 1 "campo de registro na lista de recusa" node "$check_telemetry" "$telemetry/forbidden-attribute" acme-api
said 'client.address'
expect 1 "span de banco com o valor de um parâmetro" node "$check_telemetry" "$telemetry/sql-parameter" acme-api
said 'db.query.parameter.0'
expect 1 "saúde que não responde 200" node "$check_telemetry" "$telemetry/healthz-down" acme-api
said 'healthz respondeu 503'
expect 2 "falta o arquivo de traces" node "$check_telemetry" "$telemetry/no-traces" acme-api
said 'traces.jsonl'
expect 2 "falta o nome do serviço" node "$check_telemetry" "$telemetry/good"
said 'uso:'

# Perfil static: um contêiner que só serve arquivos, sem SDK, e por isso só com o registro.
expect 0 "perfil static que segue" node "$check_telemetry" --profile=static "$telemetry/static-good" acme-web
expect 1 "static: linha em texto" node "$check_telemetry" --profile=static "$telemetry/static-text-line" acme-web
said 'não é um objeto JSON'
expect 1 "static: saúde no registro" node "$check_telemetry" --profile=static "$telemetry/static-health-logged" acme-web
said 'pedido de saúde (/healthz) não gera linha'
expect 1 "static: falta campo do pedido" node "$check_telemetry" --profile=static "$telemetry/static-missing-field" acme-web
said 'falta o campo http.response.status_code'
expect 1 "static: campo recusado" node "$check_telemetry" --profile=static "$telemetry/static-refused-field" acme-web
said 'o campo client.address não pode sair do serviço'
expect 1 "static: traceparent ignorado" node "$check_telemetry" --profile=static "$telemetry/static-no-traceparent-line" acme-web
said 'nenhuma linha traz o trace_id e o span_id do traceparent enviado'
expect 1 "static: trace_id fora da forma" node "$check_telemetry" --profile=static "$telemetry/static-bad-trace-id" acme-web
said 'trace_id fora da forma'
expect 1 "static: id sem cabeçalho" node "$check_telemetry" --profile=static "$telemetry/static-id-without-header" acme-web
said 'nenhuma linha de pedido sem trace_id'
expect 1 "static: trace_id em maiúsculas" node "$check_telemetry" --profile=static "$telemetry/static-uppercase-trace-id" acme-web
said 'trace_id fora da forma'
expect 1 "static: span_id fora da forma" node "$check_telemetry" --profile=static "$telemetry/static-bad-span-id" acme-web
said 'span_id fora da forma'
expect 1 "static: duration_ms em texto" node "$check_telemetry" --profile=static "$telemetry/static-duration-text" acme-web
said 'duration_ms não é um número'
expect 2 "static: traceparent fora da forma" node "$check_telemetry" --profile=static "$telemetry/static-bad-traceparent" acme-web
said 'traceparent: fora da forma'
expect 2 "static: falta o arquivo traceparent" node "$check_telemetry" --profile=static "$telemetry/static-no-traceparent-file" acme-web
said 'falta o arquivo traceparent'
expect 0 "static: linha que não é pedido" node "$check_telemetry" --profile=static "$telemetry/static-non-request-line" acme-web
expect 1 "static: o par só numa linha que não é pedido" node "$check_telemetry" --profile=static "$telemetry/static-echo-outside-request" acme-web
said 'nenhuma linha traz o trace_id e o span_id do traceparent enviado'
expect 0 "static: atributos de recurso são aceitos e ignorados" node "$check_telemetry" --profile=static "$telemetry/static-good" acme-web service.namespace=acme deployment.environment.name=test
expect 1 "static: nenhuma linha de pedido" node "$check_telemetry" --profile=static "$telemetry/static-no-request-line" acme-web
said 'registro: nenhuma linha com msg igual a request'
if [ "$(grep -c 'nenhuma linha' "$tmp/log")" -ne 1 ]; then
  echo "FALHOU: sem linha de pedido, o achado é um só"
  sed 's/^/    /' "$tmp/log"
  failures=$((failures + 1))
fi
expect 1 "static: consulta no url.path" node "$check_telemetry" --profile=static "$telemetry/static-query-in-path" acme-web
said 'url.path traz a consulta da URL'
expect 1 "static: saúde com consulta" node "$check_telemetry" --profile=static "$telemetry/static-health-query" acme-web
said 'pedido de saúde (/healthz) não gera linha'
expect 1 "static: status em texto" node "$check_telemetry" --profile=static "$telemetry/static-status-text" acme-web
said 'http.response.status_code não é um número'
expect 1 "static: span_id sem trace_id" node "$check_telemetry" --profile=static "$telemetry/static-span-without-trace" acme-web
said 'trace_id e span_id vêm juntos'
expect 1 "static: trace_id sem span_id" node "$check_telemetry" --profile=static "$telemetry/static-trace-without-span" acme-web
said 'trace_id e span_id vêm juntos'
expect 1 "static: trace_id só de zeros" node "$check_telemetry" --profile=static "$telemetry/static-zero-trace-id" acme-web
said 'trace_id fora da forma'
expect 1 "static: span_id só de zeros" node "$check_telemetry" --profile=static "$telemetry/static-zero-span-id" acme-web
said 'span_id fora da forma'
expect 1 "static: chave recusada com quebra de linha" node "$check_telemetry" --profile=static "$telemetry/static-forged-key" acme-web
said 'o campo "db.query.parameter.x\n::error::forged" não pode sair do serviço'
if grep -q '^::' "$tmp/log"; then
  echo "FALHOU: uma chave da telemetria forjou uma linha de comando do workflow"
  sed 's/^/    /' "$tmp/log"
  failures=$((failures + 1))
fi
no_commands
# Um valor lido da telemetria do produto vai para o achado escapado, numa linha só: com
# \n, \r e espaço do Unicode antes do ::, não forja comando, e o achado ainda se lê.
expect 1 "valores da telemetria com quebra de linha" node "$check_telemetry" "$telemetry/forged-values" acme-api deployment.environment.name=test
said 'traces: deployment.environment.name é "test\n::error::forged\r::add-mask::x\n'
said 'esperado "test"'
said 'fora de production, staging, test, development'
said 'span "GET /\n::error::span": o atributo http.request.header.cookie não pode sair do serviço'
said 'métrica "x\r::error::metric": o atributo http.request.header.authorization não pode sair do serviço'
no_commands
expect 1 "static: valor de campo com quebra de linha" node "$check_telemetry" --profile=static "$telemetry/static-forged-value" acme-web
said 'stdout.log, linha 4: url.path traz a consulta da URL'
no_commands
expect 2 "perfil desconhecido" node "$check_telemetry" --profile=other "$telemetry/good" acme-api
expect 0 "sem perfil, o de serviço" node "$check_telemetry" "$telemetry/good" acme-api

echo "== untrusted-output"
# A saída do produto passa pelo log do job entre ::stop-commands:: e a retomada, com o
# \r e o ##[ à vista, e a última linha sem quebra não engole a retomada.
expect 0 "saída do produto entre a parada e a retomada" "$untrusted_output" \
  printf 'a\n::error::x\r::add-mask::y\r\n\302\240::warning::z ##[group]g\n###[endgroup]\nsem quebra'
no_commands --wrapped
said 'a'
said '::error::x\r::add-mask::y'
said '::warning::z #\u0023[group]g'
said '##\u0023[endgroup]'
said 'sem quebra'
first="$(head -n 1 "$tmp/log")"
expect 0 "outra execução, outra marca" "$untrusted_output" printf 'b\n'
no_commands --wrapped
if [ "$(head -n 1 "$tmp/log")" = "$first" ]; then
  echo "FALHOU: duas execuções usaram a mesma marca"
  failures=$((failures + 1))
fi
# O comando que falha sai com o próprio código, e a retomada vem mesmo assim: os
# ::error:: do workflow, depois, voltam a valer. A saída de erro passa pelo mesmo lugar.
expect 7 "o comando falha" "$untrusted_output" sh -c 'echo saída; echo ::error::erro >&2; exit 7'
no_commands --wrapped
said '::error::erro'
expect 127 "o comando não existe" "$untrusted_output" command-that-does-not-exist
no_commands --wrapped
expect 0 "comando sem saída" "$untrusted_output" true
no_commands --wrapped
if [ "$(wc -l <"$tmp/log" | tr -d ' ')" -ne 2 ]; then
  echo "FALHOU: sem saída, o log tem só a parada e a retomada"
  sed 's/^/    /' "$tmp/log"
  failures=$((failures + 1))
fi
expect 2 "sem comando" "$untrusted_output"
said 'uso:'
# A marca não chega ao comando: nem no ambiente, nem nos argumentos dele e do processo
# que o roda. A conferência --wrapped acusa a marca no meio da saída.
cat >"$tmp/show-process" <<'SHOW'
#!/usr/bin/env bash
env
printf 'argumento: %s\n' "$0" "$@"
ps -ww -o args= -p "$$" -p "$PPID" 2>/dev/null || true
SHOW
chmod +x "$tmp/show-process"
expect 0 "a marca não chega ao comando" "$untrusted_output" "$tmp/show-process" um dois
no_commands --wrapped
said 'argumento: um'
# Cada linha sai quando chega, e não no fim do comando: o comando escreve a primeira
# linha e espera o arquivo release, que só é criado depois de a linha aparecer na saída.
cat >"$tmp/two-lines" <<'TWO'
#!/usr/bin/env bash
echo primeira
while [ ! -e "$1" ]; do /bin/sleep 0.1; done
echo segunda
TWO
chmod +x "$tmp/two-lines"
rm -f "$tmp/release"
"$untrusted_output" "$tmp/two-lines" "$tmp/release" >"$tmp/log" 2>&1 &
streamer=$!
streamed=false
for _ in $(seq 1 50); do
  if grep -q '^primeira$' "$tmp/log"; then
    streamed=true
    break
  fi
  /bin/sleep 0.1
done
touch "$tmp/release"
wait "$streamer"
if [ "$streamed" = "true" ] && grep -q '^segunda$' "$tmp/log"; then
  echo "ok: a saída sai linha a linha"
else
  echo "FALHOU: a primeira linha só apareceu no fim do comando"
  sed 's/^/    /' "$tmp/log"
  failures=$((failures + 1))
fi
no_commands --wrapped

# A entrada padrão chega ao comando: é por ela que o docker login recebe o token.
# shellcheck disable=SC2016  # o $0 é do sh de dentro
expect 0 "a entrada padrão chega ao comando" sh -c 'printf "entrada\n" | "$0" cat' "$untrusted_output"
no_commands --wrapped
said 'entrada'
# Os scripts que citam no achado um texto do produto (o nome de uma imagem do
# Dockerfile, o usuário da imagem) não o escapam: o workflow os roda por aqui.
expect 1 "achado do check-dockerfile com ##[" "$untrusted_output" "$check_dockerfile" "$root/tests/dockerfiles/forged/Dockerfile"
no_commands --wrapped
said 'imagem de base sem digest: example.test/base:1#\u0023[error]forged'
expect 1 "achado do check-image com comando do workflow" "$untrusted_output" "$check_image" $'x\n::error::forged\r::add-mask::y ##[group]z'
no_commands --wrapped
said '::error::forged\r::add-mask::y #\u0023[group]z'

echo "== workflows"
# Todo comando de um workflow cuja saída traz texto de fora (do produto, do registro, do
# que o Docker e o grype dizem de uma imagem) vem logo depois de untrusted-output.sh. As
# linhas continuadas com barra são juntadas, e os comentários ficam de fora. O
# push-image.sh e o reuse-image.sh não entram na lista: desarmam o que imprimem.
cat >"$tmp/workflows.mjs" <<'CHECK'
import { readFileSync } from "node:fs";
const commands = [
  /docker (build|pull|push|login|run) /g,
  /docker network connect /g,
  /docker compose [^|;&]* up /g,
  /docker logs --tail /g,
  /"[^" ]*\/grype" /g,
  /"[^" ]*\/check-dockerfile\.sh" /g,
  /"[^" ]*\/check-image\.sh" /g,
  /node "[^" ]*\/check-telemetry\.mjs" /g,
  /cat "\$errors"/g,
  /tail -n /g,
];
const behind = /("\$untrusted"|\/untrusted-output\.sh") +$/;
const problems = [];
let seen = 0;
for (const file of process.argv.slice(2)) {
  const lines = readFileSync(file, "utf8").replace(/\\\n\s*/g, "").split("\n");
  lines.forEach((line) => {
    if (/^\s*#/.test(line)) return;
    for (const command of commands) {
      for (const match of line.matchAll(command)) {
        seen += 1;
        if (!behind.test(line.slice(0, match.index))) problems.push(`${file}: ${line.trim()}`);
      }
    }
  });
}
if (seen === 0) problems.push("nenhum comando da lista foi achado nos workflows");
if (problems.length > 0) {
  console.log(problems.join("\n"));
  process.exit(1);
}
CHECK
expect 0 "a saída com texto de fora passa por untrusted-output.sh" node "$tmp/workflows.mjs" \
  "$root/.github/workflows/build-image.yml" "$root/.github/workflows/check-observability.yml"
# A conferência acusa o comando solto, e não acusa o que vem depois do script.
# shellcheck disable=SC2016  # o $untrusted é texto do workflow de exemplo
printf '%s\n' '        run: docker build -t x .' '          "$untrusted" docker push x' >"$tmp/workflow-raw.yml"
expect 1 "a conferência dos workflows acusa o comando solto" node "$tmp/workflows.mjs" "$tmp/workflow-raw.yml"
said 'docker build -t x .'
if grep -qF 'docker push' "$tmp/log"; then
  echo "FALHOU: a conferência acusou um comando que vem depois de untrusted-output.sh"
  failures=$((failures + 1))
fi

echo "== install-grype"
# A soma fixada é a do pacote amd64: noutra arquitetura, recusa antes de baixar.
fixtures
echo aarch64 >"$tmp/fixtures/machine"
echo "não é o grype" >"$tmp/fixtures/download"
expect 2 "arquitetura que não é amd64" "$install_grype" "$tmp/grype"
if [ -e "$tmp/fixtures/downloaded" ]; then
  echo "FALHOU: baixou o pacote mesmo sem servir à arquitetura"
  failures=$((failures + 1))
fi
fixtures
echo "não é o grype" >"$tmp/fixtures/download"
expect 1 "soma diferente da fixada" "$install_grype" "$tmp/grype"
if [ -e "$tmp/grype/grype" ]; then
  echo "FALHOU: o binário ficou no destino mesmo com a soma errada"
  failures=$((failures + 1))
fi

echo "== request-deploy"
run() { printf '{"id":42,"status":"%s","conclusion":%s,"html_url":"https://example.test/runs/42"}\n' "$1" "$2"; }

fixtures
echo '{"workflow_run_id":42,"run_url":"https://api.example.test/runs/42"}' >"$tmp/fixtures/dispatch"
{ run queued null; run in_progress null; run completed '"success"'; } >"$tmp/fixtures/runs"
expect 0 "pede e acompanha até success" "$request_deploy" example-org/state example stg "$digest" "$revision" true
args="$(cat "$tmp/fixtures/dispatch-args" 2>/dev/null)"
body="$(cat "$tmp/fixtures/dispatch-body" 2>/dev/null)"
if grep -qE 'aaa\.bbb\.ccc|origin_token' <<<"$args"; then
  echo "FALHOU: o token de origem foi a argumento do curl, visível na lista de processos"
  failures=$((failures + 1))
fi
if ! grep -q '^@/' <<<"$(grep -A1 -x -- '--data-binary' <<<"$args")"; then
  echo "FALHOU: o corpo do pedido não vai por descritor de arquivo"
  failures=$((failures + 1))
fi
for piece in '"ref":"main"' '"return_run_details":true' '"service":"example"' '"env":"stg"' "\"digest\":\"$digest\"" "\"source_revision\":\"$revision\"" '"origin_token":"aaa.bbb.ccc"'; do
  if ! grep -qF -- "$piece" <<<"$body"; then
    echo "FALHOU: o pedido não leva $piece"
    failures=$((failures + 1))
  fi
done
if ! grep -qF -- 'repos/example-org/state/actions/workflows/deploy.yml/dispatches' <<<"$args"; then
  echo "FALHOU: o pedido não vai ao deploy.yml do repositório de estado"
  failures=$((failures + 1))
fi
if ! grep -q '^@/' <<<"$args"; then
  echo "FALHOU: o pedido não leva o cabeçalho de autorização por descritor de arquivo"
  failures=$((failures + 1))
fi
if grep -q fake "$tmp/log" || grep -q fake <<<"$args"; then
  echo "FALHOU: o token apareceu na saída ou nos argumentos do curl"
  failures=$((failures + 1))
fi
if grep -qx 'https://token.example.test/id?api=1&audience=example-org/state' "$tmp/fixtures/token-url"; then
  echo "ok: o token do job pede a audiência do repositório de estado"
else
  echo "FALHOU: o endereço do token não leva audience=example-org/state"
  sed 's/^/    /' "$tmp/fixtures/token-url"
  failures=$((failures + 1))
fi
if ! grep -q '^@/' "$tmp/fixtures/token-args"; then
  echo "FALHOU: o pedido do token não leva o cabeçalho por descritor de arquivo"
  failures=$((failures + 1))
fi
if grep -q idfake "$tmp/fixtures/token-args"; then
  echo "FALHOU: o token de pedido do job apareceu nos argumentos do curl"
  failures=$((failures + 1))
fi
if grep -q aaa.bbb.ccc <<<"$(grep -v '^::add-mask::' "$tmp/log")"; then
  echo "FALHOU: o token do job apareceu na saída"
  failures=$((failures + 1))
fi
if grep -qx '::add-mask::aaa.bbb.ccc' "$tmp/log"; then
  echo "ok: o token do job é mascarado"
else
  echo "FALHOU: o token do job não é mascarado"
  failures=$((failures + 1))
fi

fixtures
echo '{"workflow_run_id":42}' >"$tmp/fixtures/dispatch"
run completed '"failure"' >"$tmp/fixtures/runs"
expect 1 "a execução termina em failure" "$request_deploy" example-org/state example stg "$digest" "$revision" true

fixtures
echo '{"workflow_run_id":42}' >"$tmp/fixtures/dispatch"
run completed '"cancelled"' >"$tmp/fixtures/runs"
expect 1 "a execução é cancelada" "$request_deploy" example-org/state example stg "$digest" "$revision" true

fixtures
echo '{"workflow_run_id":42}' >"$tmp/fixtures/dispatch"
run in_progress null >"$tmp/fixtures/runs"
expect 3 "a execução não termina até o prazo" env REQUEST_DEPLOY_DEADLINE_SECONDS=1 "$request_deploy" example-org/state example stg "$digest" "$revision" true

# O prazo é de relógio: o tempo das consultas conta. Cada consulta leva dois
# segundos; com prazo de dois, só cabe uma.
fixtures
echo '{"workflow_run_id":42}' >"$tmp/fixtures/dispatch"
run in_progress null >"$tmp/fixtures/runs"
touch "$tmp/fixtures/slow"
expect 3 "prazo com a API lenta" env REQUEST_DEPLOY_DEADLINE_SECONDS=2 REQUEST_DEPLOY_POLL_SECONDS=1 "$request_deploy" example-org/state example stg "$digest" "$revision" true
calls="$(wc -l <"$tmp/fixtures/calls" | tr -d ' ')"
if [ "$calls" -le 1 ]; then
  echo "ok: a API lenta não estica o prazo ($calls consulta)"
else
  echo "FALHOU: a API lenta esticou o prazo ($calls consultas, esperado 1)"
  failures=$((failures + 1))
fi

fixtures
echo '{}' >"$tmp/fixtures/dispatch"
touch "$tmp/fixtures/dispatch-fail"
expect 1 "o pedido é recusado pela API" "$request_deploy" example-org/state example stg "$digest" "$revision" true

fixtures
echo '{}' >"$tmp/fixtures/dispatch"
expect 1 "resposta sem workflow_run_id" "$request_deploy" example-org/state example stg "$digest" "$revision" true

fixtures
echo '{"workflow_run_id":42}' >"$tmp/fixtures/dispatch"
run completed '"failure"' >"$tmp/fixtures/runs"
expect 0 "sem esperar, termina ao pedir" "$request_deploy" example-org/state example stg "$digest" "$revision" false

fixtures
expect 2 "recusa digest por etiqueta" "$request_deploy" example-org/state example stg v1 "$revision" true
expect 2 "recusa serviço com aspas" "$request_deploy" example-org/state 'a"b' stg "$digest" "$revision" true
expect 2 "recusa repositório com caminho" "$request_deploy" ../state example stg "$digest" "$revision" true
expect 2 "recusa ambiente desconhecido" "$request_deploy" example-org/state example dev "$digest" "$revision" true
expect 2 "recusa revisão sem commit" "$request_deploy" example-org/state example stg "$digest" example-org/example true
if [ -e "$tmp/fixtures/dispatch-args" ]; then
  echo "FALHOU: um pedido recusado chegou à API"
  failures=$((failures + 1))
fi

# Sem o token do job não há prova de origem: recusa antes do pedido.
fixtures
echo '{"workflow_run_id":42}' >"$tmp/fixtures/dispatch"
expect 2 "request-deploy recusa sem o token do job, antes do pedido" \
  env -u ACTIONS_ID_TOKEN_REQUEST_URL -u ACTIONS_ID_TOKEN_REQUEST_TOKEN "$request_deploy" example-org/state example stg "$digest" "$revision" true
expect 2 "request-deploy recusa só com o endereço do token" \
  env -u ACTIONS_ID_TOKEN_REQUEST_TOKEN "$request_deploy" example-org/state example stg "$digest" "$revision" true
if [ -e "$tmp/fixtures/dispatch-args" ]; then
  echo "FALHOU: o pedido sem token do job chegou à API"
  failures=$((failures + 1))
fi
fixtures
echo '{"workflow_run_id":42}' >"$tmp/fixtures/dispatch"
echo '{"value":"não-é-jwt"}' >"$tmp/fixtures/token"
expect 2 "request-deploy recusa token fora da forma de três partes" "$request_deploy" example-org/state example stg "$digest" "$revision" true
echo '{}' >"$tmp/fixtures/token"
expect 2 "request-deploy recusa resposta do token sem value" "$request_deploy" example-org/state example stg "$digest" "$revision" true
if [ -e "$tmp/fixtures/dispatch-args" ]; then
  echo "FALHOU: o pedido com token malformado chegou à API"
  failures=$((failures + 1))
fi

echo "== request-promotion"
request_promotion="$root/scripts/request-promotion.sh"

fixtures
echo '{"workflow_run_id":42}' >"$tmp/fixtures/dispatch"
{ run queued null; run completed '"success"'; } >"$tmp/fixtures/runs"
expect 0 "pede a promoção e acompanha até success" "$request_promotion" example-org/state example "$revision"
body="$(cat "$tmp/fixtures/dispatch-args" 2>/dev/null)"
for piece in '"ref":"main"' '"return_run_details":true' '"service":"example"' "\"source_revision\":\"$revision\"" 'repos/example-org/state/actions/workflows/promote.yml/dispatches'; do
  if ! grep -qF -- "$piece" <<<"$body"; then
    echo "FALHOU: o pedido de promoção não leva $piece"
    failures=$((failures + 1))
  fi
done
# O pedido escolhe o serviço e a revisão, e nunca a imagem.
for piece in digest '"env"' sha256; do
  if grep -qF -- "$piece" <<<"$body"; then
    echo "FALHOU: o pedido de promoção leva $piece"
    failures=$((failures + 1))
  fi
done
if ! grep -q '^@/' <<<"$body"; then
  echo "FALHOU: o pedido de promoção não leva o cabeçalho de autorização por descritor de arquivo"
  failures=$((failures + 1))
fi
if grep -q fake "$tmp/log" || grep -q fake <<<"$body"; then
  echo "FALHOU: o token apareceu na saída ou nos argumentos do curl"
  failures=$((failures + 1))
fi

fixtures
echo '{"workflow_run_id":42}' >"$tmp/fixtures/dispatch"
run completed '"failure"' >"$tmp/fixtures/runs"
expect 1 "a promoção é recusada pelo repositório de estado" "$request_promotion" example-org/state example "$revision"
if grep -q 'actions/runs/42' "$tmp/log"; then
  echo "ok: a recusa diz onde ler o motivo"
else
  echo "FALHOU: a recusa não diz onde ler o motivo"
  failures=$((failures + 1))
fi

fixtures
echo '{"workflow_run_id":42}' >"$tmp/fixtures/dispatch"
run in_progress null >"$tmp/fixtures/runs"
expect 3 "a promoção não termina até o prazo" env REQUEST_PROMOTION_DEADLINE_SECONDS=1 "$request_promotion" example-org/state example "$revision"

fixtures
echo '{}' >"$tmp/fixtures/dispatch"
touch "$tmp/fixtures/dispatch-fail"
expect 1 "o pedido de promoção é recusado pela API" "$request_promotion" example-org/state example "$revision"

fixtures
echo '{}' >"$tmp/fixtures/dispatch"
expect 1 "resposta sem workflow_run_id na promoção" "$request_promotion" example-org/state example "$revision"

fixtures
expect 2 "recusa serviço com aspas na promoção" "$request_promotion" example-org/state 'a"b' "$revision"
expect 2 "recusa repositório com caminho na promoção" "$request_promotion" ../state example "$revision"
expect 2 "recusa revisão sem commit na promoção" "$request_promotion" example-org/state example example-org/example
expect 2 "recusa um digest no lugar da revisão" "$request_promotion" example-org/state example "$digest"
expect 2 "recusa argumento a mais na promoção" "$request_promotion" example-org/state example "$revision" true
if [ -e "$tmp/fixtures/dispatch-args" ]; then
  echo "FALHOU: um pedido de promoção recusado chegou à API"
  failures=$((failures + 1))
fi

echo "== input-sum"
input_sum="$root/scripts/input-sum.sh"
repo="$tmp/sumrepo"
mkdir -p "$repo/app/src" "$repo/other"
git -C "$repo" init -q
git -C "$repo" config user.name "Teste"
git -C "$repo" config user.email "teste@example.test"
git -C "$repo" config commit.gpgsign false
echo "FROM scratch" >"$repo/Dockerfile"
echo "um" >"$repo/app/src/a.txt"
echo "dois" >"$repo/app/b.txt"
echo "fora" >"$repo/other/c.txt"
git -C "$repo" add -A
git -C "$repo" commit -q -m inicial
# Roda o script na raiz do repositório de teste.
in_dir() ( cd "$1" && shift && "$@" )
in_repo() { in_dir "$repo" "$@"; }
sum_of() { in_repo "$input_sum" "$@" 2>/dev/null; }
commit_all() { git -C "$repo" add -A && git -C "$repo" commit -q -m "$1"; }
differs() {
  if [ "$1" != "$2" ]; then echo "ok: $3"; else
    echo "FALHOU: $3"
    failures=$((failures + 1))
  fi
}
same() {
  if [ "$1" = "$2" ]; then echo "ok: $3"; else
    echo "FALHOU: $3"
    failures=$((failures + 1))
  fi
}

base="$(sum_of Dockerfile app)"
if [[ "$base" =~ ^[0-9a-f]{64}$ ]]; then echo "ok: imprime 64 dígitos hexadecimais"; else
  echo "FALHOU: imprime 64 dígitos hexadecimais (veio '$base')"
  failures=$((failures + 1))
fi
expect 0 "uma soma sai com zero" in_repo "$input_sum" Dockerfile app
same "$base" "$(sum_of Dockerfile app)" "a mesma árvore dá a mesma soma"
same "$base" "$(sum_of Dockerfile app/src app/b.txt)" "dividir o caminho em arquivos dá a mesma soma"
same "$(sum_of Dockerfile app/src app/b.txt)" "$(sum_of Dockerfile app/b.txt app/src)" "a ordem dos caminhos não muda a soma"
echo "fora 2" >"$repo/other/c.txt" && commit_all fora
same "$base" "$(sum_of Dockerfile app)" "mudar um arquivo fora dos caminhos não muda a soma"
echo "um 2" >"$repo/app/src/a.txt" && commit_all dentro
changed="$(sum_of Dockerfile app)"
differs "$base" "$changed" "mudar um arquivo dentro de um caminho muda a soma"
echo "FROM scratch # 2" >"$repo/Dockerfile" && commit_all dockerfile
differs "$changed" "$(sum_of Dockerfile app)" "mudar só o Dockerfile muda a soma"
committed="$(sum_of Dockerfile app)"
echo "solto" >"$repo/app/novo.txt"
same "$committed" "$(sum_of Dockerfile app)" "arquivo não rastreado não entra"
rm "$repo/app/novo.txt"

echo "mexido" >"$repo/app/b.txt"
expect 2 "recusa arquivo rastreado com mudança não commitada" in_repo "$input_sum" Dockerfile app
said "input-sum:"
said "não commitada"
git -C "$repo" checkout -q -- app/b.txt

expect 2 "recusa menos de dois argumentos" in_repo "$input_sum" Dockerfile
said "input-sum:"
said "uso:"
expect 2 "recusa sem argumentos" in_repo "$input_sum"
expect 2 "recusa caminho com .." in_repo "$input_sum" Dockerfile ../app
said "input-sum:"
expect 2 "recusa .. no meio do caminho" in_repo "$input_sum" Dockerfile app/../other
expect 2 "recusa caminho absoluto" in_repo "$input_sum" Dockerfile /etc
expect 2 "recusa argumento que começa com hífen" in_repo "$input_sum" Dockerfile -app
expect 2 "recusa caminho sem arquivo rastreado" in_repo "$input_sum" Dockerfile naoexiste
said "input-sum:"
said "naoexiste"
echo "solto" >"$repo/untracked.txt"
expect 2 "recusa caminho só com arquivo não rastreado" in_repo "$input_sum" Dockerfile untracked.txt
said "untracked.txt"
expect 2 "recusa Dockerfile que não existe" in_repo "$input_sum" Nada app
said "Nada"
# Magia de pathspec não vale: o argumento é um caminho literal.
expect 2 "recusa pathspec com exclude por extenso" in_repo "$input_sum" Dockerfile app ':(exclude)app/b.txt'
said "input-sum:"
expect 2 "recusa pathspec com exclude abreviado" in_repo "$input_sum" Dockerfile ':!app/b.txt'
expect 2 "trata o asterisco como literal" in_repo "$input_sum" Dockerfile 'ap*'
said "ap*"

# O Dockerfile conta como Dockerfile: trocar os papéis de dois arquivos muda a soma.
same "$(sum_of Dockerfile app/b.txt other)" "$(sum_of Dockerfile other app/b.txt)" "a ordem dos caminhos, depois do Dockerfile, não muda a soma"
differs "$(sum_of app/b.txt other/c.txt)" "$(sum_of other/c.txt app/b.txt)" "trocar o Dockerfile pelo caminho muda a soma"

# Mudança no índice, ainda sem commit, também é recusada.
echo "indexado" >"$repo/app/b.txt"
git -C "$repo" add app/b.txt
expect 2 "recusa mudança no índice sem commit" in_repo "$input_sum" Dockerfile app
said "não commitada"
git -C "$repo" reset -q --hard

same "$(sum_of Dockerfile app)" "$(sum_of Dockerfile app/)" "a barra final dá a mesma soma"

# A soma não depende da configuração de aspas do git da máquina.
echo "acento" >"$repo/app/açaí.txt"
commit_all acento
git -C "$repo" config core.quotePath true
quoted="$(sum_of Dockerfile app)"
git -C "$repo" config core.quotePath false
same "$quoted" "$(sum_of Dockerfile app)" "o core.quotePath não muda a soma"
git -C "$repo" config --unset core.quotePath

# Só roda na raiz do repositório.
expect 2 "recusa rodar de um subdiretório" in_dir "$repo/app" "$input_sum" Dockerfile .
said "raiz"

mkdir "$tmp/semgit"
expect 2 "recusa fora de um repositório git" in_dir "$tmp/semgit" "$input_sum" Dockerfile app
said "input-sum:"

# Barras depois do ./ também caem; o que sobra continua sob as mesmas recusas.
same "$(sum_of Dockerfile app)" "$(sum_of .//Dockerfile .//app)" ".// na frente não muda a soma"
same "$(sum_of Dockerfile app)" "$(sum_of ././/Dockerfile ././/app)" "./.// na frente não muda a soma"
expect 2 "./-x continua recusado" in_repo "$input_sum" Dockerfile ./-x
expect 2 "./../x continua recusado" in_repo "$input_sum" Dockerfile ./../x

# --extra: texto que entra na soma, sempre como texto.
plain="$(sum_of Dockerfile app)"
ea="$(sum_of --extra a=1 Dockerfile app)"
differs "$plain" "$ea" "um --extra muda a soma"
same "$ea" "$(sum_of --extra a=1 Dockerfile app)" "o mesmo --extra dá a mesma soma"
differs "$ea" "$(sum_of --extra a=2 Dockerfile app)" "outro --extra muda a soma"
differs "$(sum_of --extra a=1 --extra b=2 Dockerfile app)" "$(sum_of --extra b=2 --extra a=1 Dockerfile app)" "a ordem dos --extra conta"
differs "$ea" "$(sum_of --extra a=1 --extra a=1 Dockerfile app)" "um --extra repetido muda a soma"
multi="$(sum_of --extra $'x=1\ny=2 z' Dockerfile app)"
if [[ "$multi" =~ ^[0-9a-f]{64}$ ]]; then echo "ok: --extra com quebra de linha, espaço e igual"; else
  echo "FALHOU: --extra com quebra de linha, espaço e igual (veio '$multi')"
  failures=$((failures + 1))
fi
looks="$(sum_of --extra ':(exclude)app/b.txt' Dockerfile app)"
if [[ "$looks" =~ ^[0-9a-f]{64}$ ]]; then echo "ok: --extra que parece pathspec é só texto"; else
  echo "FALHOU: --extra que parece pathspec é só texto (veio '$looks')"
  failures=$((failures + 1))
fi
differs "$plain" "$looks" "o --extra de aparência de pathspec entra na soma"
if [[ "$(sum_of --extra '../x' Dockerfile app)" =~ ^[0-9a-f]{64}$ ]]; then echo "ok: --extra com .. é só texto"; else
  echo "FALHOU: --extra com .. é só texto"
  failures=$((failures + 1))
fi
expect 2 "recusa --extra sem valor" in_repo "$input_sum" Dockerfile app --extra
expect 2 "recusa --extra sem valor e sem caminhos" in_repo "$input_sum" --extra
said "input-sum:"
expect 2 "--extra depois dos posicionais vale como caminho e é recusado" in_repo "$input_sum" Dockerfile app --extra a=1
# Um ./ na frente não muda a soma.
same "$plain" "$(sum_of ./Dockerfile ./app)" "./ na frente dos argumentos não muda a soma"
same "$plain" "$(sum_of ././Dockerfile ././app)" "./ repetido na frente não muda a soma" 

echo "== reuse-image"
reuse_image="$root/scripts/reuse-image.sh"
mkdir -p "$tmp/dockerbin"
# docker e gh de mentira, que anotam cada chamada, na ordem, em $FIXTURES/calls.
# docker: o pull anota a referência em $FIXTURES/pulled, imprime PULL_OUTPUT (ou
# "pulled <ref>") e falha com PULL_ERROR. O inspect devolve, pela fórmula pedida, o ID
# (IMAGE_ID), a etiqueta da soma (LABEL, ou a soma da marca puxada; falha com
# LABEL_FAIL) ou os digests do repositório (REPO_DIGESTS, ou um digest de um nome
# vizinho e um da imagem).
image_id="sha256:$(printf 'e%.0s' $(seq 64))"
cat >"$tmp/dockerbin/docker" <<'MOCK'
#!/usr/bin/env bash
printf 'docker %s\n' "$*" >>"$FIXTURES/calls"
pulled="$(cat "$FIXTURES/pulled" 2>/dev/null)"
case "$1" in
  pull)
    printf '%s' "$2" >"$FIXTURES/pulled"
    if [ -n "${PULL_ERROR:-}" ]; then printf '%s\n' "$PULL_ERROR" >&2; exit 1; fi
    printf '%s\n' "${PULL_OUTPUT:-pulled $2}"
    ;;
  inspect)
    case "$*" in
      *'{{.Id}}'*) printf '%s\n' "${IMAGE_ID-sha256:$(printf 'e%.0s' $(seq 64))}" ;;
      *Labels*)
        if [ -n "${LABEL_FAIL:-}" ]; then echo "inspect falhou" >&2; exit 1; fi
        printf '%s\n' "${LABEL-${pulled##*:in-}}"
        ;;
      *RepoDigests*)
        if [ -n "${REPO_DIGESTS+x}" ]; then
          [ -n "$REPO_DIGESTS" ] && printf '%s\n' "$REPO_DIGESTS"
        else
          printf '%s\n' "${pulled%%:in-*}-other@sha256:$(printf 'c%.0s' $(seq 64))" "${pulled%%:in-*}@sha256:$(printf 'b%.0s' $(seq 64))"
        fi
        ;;
    esac
    ;;
  tag)
    if [ -n "${TAG_FAIL:-}" ]; then echo "tag falhou" >&2; exit 1; fi
    ;;
  push)
    if [ -n "${PUSH_FAIL:-}" ]; then echo "push falhou" >&2; exit 1; fi
    printf '%s\n' "${PUSH_OUTPUT-${2##*:}: digest: sha256:$(printf 'f%.0s' $(seq 64)) size: 528}"
    ;;
esac
MOCK
# gh: também guarda os argumentos, um por linha, em $FIXTURES/gh-args; imprime
# GH_OUTPUT, falha com GH_FAIL, demora GH_SLEEP segundos e, com GH_MISSING, sai 127
# como um comando que não existe.
cat >"$tmp/dockerbin/gh" <<'MOCK'
#!/usr/bin/env bash
[ -n "${GH_MISSING:-}" ] && { echo "gh: command not found" >&2; exit 127; }
printf 'gh %s\n' "$*" >>"$FIXTURES/calls"
printf '%s\n' "$@" >"$FIXTURES/gh-args"
[ -n "${GH_SLEEP:-}" ] && /bin/sleep "$GH_SLEEP"
[ -n "${GH_OUTPUT:-}" ] && printf '%s\n' "$GH_OUTPUT"
[ -n "${GH_FAIL:-}" ] && exit 1
exit 0
MOCK
chmod +x "$tmp/dockerbin/docker" "$tmp/dockerbin/gh"
img=ghcr.io/example-org/app
hex="$(printf 'a%.0s' $(seq 64))"
pulled_digest="sha256:$(printf 'b%.0s' $(seq 64))"
# O repositório que chama, o repositório deste workflow e o ref da execução.
ctx=(example-org/example example-org/workflows refs/heads/stg)
id_format='{{.Id}}'
label_format='{{index .Config.Labels "tech.coding4u.input-sum"}}'
digests_format='{{range .RepoDigests}}{{println .}}{{end}}'
signer=example-org/workflows/.github/workflows/build-image.yml
# Roda o script com o docker e o gh de mentira na frente; stdout e stderr ficam em
# arquivos.
reuse() {
  rm -f "$tmp/reuse.out" "$tmp/reuse.err"
  PATH="$tmp/dockerbin:$PATH" FIXTURES="$tmp/fixtures" "$reuse_image" "$@" >"$tmp/reuse.out" 2>"$tmp/reuse.err"
}
reuse_check() {
  local want="$1" title="$2" got
  shift 2
  reuse "$@"
  got=$?
  if [ "$got" -eq "$want" ]; then echo "ok: $title"; else
    echo "FALHOU: $title (esperado $want, veio $got)"
    sed 's/^/    /' "$tmp/reuse.err"
    failures=$((failures + 1))
  fi
}
stdout_is() {
  if [ "$(cat "$tmp/reuse.out")" = "$1" ]; then echo "ok: stdout é '$1'"; else
    echo "FALHOU: stdout devia ser '$1' e é '$(cat "$tmp/reuse.out")'"
    failures=$((failures + 1))
  fi
}
stderr_has() {
  if grep -qF -- "$1" "$tmp/reuse.err"; then echo "ok: stderr diz '$1'"; else
    echo "FALHOU: stderr não diz '$1'"
    sed 's/^/    /' "$tmp/reuse.err"
    failures=$((failures + 1))
  fi
}
stderr_lacks() {
  if grep -qF -- "$1" "$tmp/reuse.err"; then
    echo "FALHOU: stderr diz '$1'"
    failures=$((failures + 1))
  else echo "ok: stderr não diz '$1'"; fi
}
# Nenhuma linha da saída de erro vira comando do workflow quando o job a imprime. O
# runner corta linhas também num \r sozinho e tira do começo qualquer espaço, inclusive
# o não separável: a conferência corta e tira do mesmo jeito.
stderr_inert() {
  if grep -qE '^::|##\[' <<<"$(tr '\r' '\n' <"$tmp/reuse.err" | sed $'s/^[[:space:]\xc2\xa0]*//')"; then
    echo "FALHOU: $1: a saída de erro traz um comando do workflow"
    sed 's/^/    /' "$tmp/reuse.err"
    failures=$((failures + 1))
  else echo "ok: $1"; fi
}
calls_are() {
  if [ "$(cat "$tmp/fixtures/calls" 2>/dev/null)" = "$1" ]; then echo "ok: $2"; else
    echo "FALHOU: $2; chamadas: $(cat "$tmp/fixtures/calls" 2>/dev/null)"
    failures=$((failures + 1))
  fi
}
gh_not_called() {
  if grep -q '^gh ' "$tmp/fixtures/calls" 2>/dev/null; then
    echo "FALHOU: $1"
    failures=$((failures + 1))
  else echo "ok: $1"; fi
}
no_tag() {
  if grep -q '^docker tag ' "$tmp/fixtures/calls" 2>/dev/null; then
    echo "FALHOU: $1"
    failures=$((failures + 1))
  else echo "ok: $1"; fi
}
gh_args_are() {
  if [ "$(cat "$tmp/fixtures/gh-args" 2>/dev/null)" = "$1" ]; then echo "ok: $2"; else
    echo "FALHOU: $2; argumentos do gh: $(cat "$tmp/fixtures/gh-args" 2>/dev/null)"
    failures=$((failures + 1))
  fi
}
gh_args_for() {
  printf '%s\n' attestation verify "oci://$img@$1" --repo example-org/example \
    --signer-workflow "$signer" --source-ref "$2" --limit 100
}

fixtures
reuse_check 0 "acha, etiqueta igual e procedência aceita: sai com zero" "$img" v1 "$hex" "${ctx[@]}"
stdout_is "hit $pulled_digest"
calls_are "docker pull $img:in-$hex
docker inspect --format $id_format $img:in-$hex
docker inspect --format $label_format $image_id
docker inspect --format $digests_format $image_id
gh $(gh_args_for "$pulled_digest" refs/heads/stg | paste -sd ' ' -)
docker tag $image_id $img:v1" "acha: pull, ID, etiqueta e digest pelo ID, gh, e só então tag pelo ID"
gh_args_are "$(gh_args_for "$pulled_digest" refs/heads/stg)" "o gh confere por digest, com o repositório, o workflow que assina, o ref e o limite"
stderr_has "reuse-image: procedência conferida: $img@$pulled_digest"
stderr_lacks "reuse-image: recusada"

fixtures
REPO_DIGESTS="$img@sha256:$(printf '1%.0s' $(seq 64))
$img@sha256:$(printf '2%.0s' $(seq 64))" reuse_check 0 "dois digests da imagem: sai com zero" "$img" v1 "$hex" "${ctx[@]}"
stdout_is "hit sha256:$(printf '1%.0s' $(seq 64))"
gh_args_are "$(gh_args_for "sha256:$(printf '1%.0s' $(seq 64))" refs/heads/stg)" "dois digests: confere o primeiro da imagem"

# Nome de ramo e de etiqueta podem ter @ # = , e letras acentuadas: o ref segue como é.
for odd_ref in 'refs/heads/feat/#1' 'refs/tags/pkg@1.2.3' 'refs/pull/1/merge' 'refs/heads/ação=1,2' 'refs/heads/a b'; do
  fixtures
  reuse_check 0 "ref $odd_ref: sai com zero" "$img" v1 "$hex" example-org/example example-org/workflows "$odd_ref"
  stdout_is "hit $pulled_digest"
  gh_args_are "$(gh_args_for "$pulled_digest" "$odd_ref")" "ref $odd_ref chega ao gh como é"
done

fixtures
LABEL="$(printf 'd%.0s' $(seq 64))" reuse_check 0 "etiqueta de outra soma: sai com zero" "$img" v1 "$hex" "${ctx[@]}"
stdout_is miss
stderr_has "reuse-image: refused: a etiqueta tech.coding4u.input-sum não é a soma buscada"
gh_not_called "etiqueta diferente: o gh nem é chamado"
no_tag "etiqueta diferente: tag nunca é chamado"

fixtures
LABEL="<no value>" reuse_check 0 "imagem sem a etiqueta: sai com zero" "$img" v1 "$hex" "${ctx[@]}"
stdout_is miss
stderr_has "reuse-image: refused: a etiqueta tech.coding4u.input-sum não é a soma buscada"
gh_not_called "sem etiqueta: o gh nem é chamado"
no_tag "sem etiqueta: tag nunca é chamado"

fixtures
LABEL_FAIL=1 reuse_check 0 "a leitura da etiqueta falha: sai com zero" "$img" v1 "$hex" "${ctx[@]}"
stdout_is miss
stderr_has "reuse-image: refused: a etiqueta tech.coding4u.input-sum não é a soma buscada"
gh_not_called "leitura da etiqueta falha: o gh nem é chamado"

fixtures
IMAGE_ID="" reuse_check 0 "a imagem puxada não tem ID legível: sai com zero" "$img" v1 "$hex" "${ctx[@]}"
stdout_is miss
stderr_has "reuse-image: refused: a imagem achada não se deixa ler"
gh_not_called "sem ID: o gh nem é chamado"
no_tag "sem ID: tag nunca é chamado"

fixtures
GH_FAIL=1 GH_OUTPUT="Error: verifying with issuer: no matching attestations" reuse_check 0 "procedência recusada: sai com zero" "$img" v1 "$hex" "${ctx[@]}"
stdout_is miss
stderr_has "reuse-image: refused: a atestação de procedência não foi aceita"
stderr_has "| Error: verifying with issuer: no matching attestations"
no_tag "procedência recusada: tag nunca é chamado"

fixtures
GH_MISSING=1 reuse_check 0 "sem gh: sai com zero" "$img" v1 "$hex" "${ctx[@]}"
stdout_is miss
stderr_has "reuse-image: refused: a atestação de procedência não foi aceita"
no_tag "sem gh: tag nunca é chamado"

fixtures
GH_SLEEP=5 REUSE_IMAGE_GH_TIMEOUT=1 reuse_check 0 "gh que não responde no prazo: sai com zero" "$img" v1 "$hex" "${ctx[@]}"
stdout_is miss
stderr_has "reuse-image: refused: a atestação de procedência não foi aceita"
no_tag "gh sem resposta: tag nunca é chamado"
REUSE_IMAGE_GH_TIMEOUT=0 reuse_check 2 "recusa prazo do gh zero" "$img" v1 "$hex" "${ctx[@]}"
REUSE_IMAGE_GH_TIMEOUT=x reuse_check 2 "recusa prazo do gh que não é número" "$img" v1 "$hex" "${ctx[@]}"

fixtures
GH_OUTPUT="Loaded 1 attestation from GitHub API" reuse_check 0 "a saída do gh não chega à saída padrão" "$img" v1 "$hex" "${ctx[@]}"
stdout_is "hit $pulled_digest"

fixtures
REPO_DIGESTS="" reuse_check 0 "imagem sem digest: sai com zero" "$img" v1 "$hex" "${ctx[@]}"
stdout_is miss
stderr_has "reuse-image: refused: a imagem achada não tem digest no registro"
gh_not_called "sem digest: o gh nem é chamado"
no_tag "sem digest: tag nunca é chamado"

fixtures
REPO_DIGESTS="$img-other@$pulled_digest" reuse_check 0 "digest só de outro nome: sai com zero" "$img" v1 "$hex" "${ctx[@]}"
stdout_is miss
gh_not_called "digest de outro nome: o gh nem é chamado"

fixtures
REPO_DIGESTS="$img@sha256:abc" reuse_check 0 "digest fora do formato: sai com zero" "$img" v1 "$hex" "${ctx[@]}"
stdout_is miss
gh_not_called "digest fora do formato: o gh nem é chamado"

fixtures
PULL_ERROR="Error response from daemon: manifest unknown" reuse_check 0 "não acha (manifest unknown): sai com zero" "$img" v1 "$hex" "${ctx[@]}"
stdout_is miss
stderr_lacks "reuse-image:"
stderr_has "manifest unknown"
calls_are "docker pull $img:in-$hex" "não acha: tag e gh nunca são chamados"

fixtures
PULL_ERROR="Error: Image NOT FOUND" reuse_check 0 "não acha (not found, em maiúsculas)" "$img" v1 "$hex" "${ctx[@]}"
stdout_is miss
stderr_lacks "reuse-image:"

fixtures
PULL_ERROR="unauthorized: denied" reuse_check 0 "falha por outro motivo: sai com zero" "$img" v1 "$hex" "${ctx[@]}"
stdout_is miss
stderr_has "reuse-image: lookup failed"
stderr_has "unauthorized: denied"
calls_are "docker pull $img:in-$hex" "outro motivo: tag e gh nunca são chamados"

# Uma saída com \r\n não ganha linha vazia: o \r\n é uma quebra só.
fixtures
PULL_OUTPUT=$'linha um\r\nlinha dois' reuse_check 0 "saída do pull com \\r\\n" "$img" v1 "$hex" "${ctx[@]}"
stderr_has "| linha um"
stderr_has "| linha dois"
if grep -q '^| *$' "$tmp/reuse.err" || grep -q $'\r' "$tmp/reuse.err"; then
  echo "FALHOU: o CR LF virou duas quebras ou sobrou um CR"
  failures=$((failures + 1))
else echo "ok: o CR LF é uma quebra só"; fi

# O que as ferramentas imprimem chega ao registro do job. Cada linha delas ganha "| "
# na frente, depois de o \r virar quebra de linha, e o ##[ é desfeito: nenhuma vira
# comando do workflow, nem se passa por uma linha do próprio script.
fixtures
PULL_ERROR=$'unauthorized\n::error::plantado\n  ::add-mask::x\nok ##[warning]velho\ntexto\r::error::depois do cr\n\xc2\xa0::error::nbsp' reuse_check 0 "erro do pull com comando do workflow" "$img" v1 "$hex" "${ctx[@]}"
stdout_is miss
stderr_inert "o erro do pull é desarmado"
stderr_has "| ::error::plantado"
stderr_has "| ::error::depois do cr"
fixtures
PULL_OUTPUT=$'::warning::do pull\nreuse-image: refused: falsa' reuse_check 0 "saída do pull com comando do workflow" "$img" v1 "$hex" "${ctx[@]}"
stdout_is "hit $pulled_digest"
stderr_inert "a saída do pull é desarmada"
if grep -q '^reuse-image: refused: ' "$tmp/reuse.err"; then
  echo "FALHOU: a saída do pull se passou por uma linha do script"
  failures=$((failures + 1))
else echo "ok: a saída do pull não se passa por uma linha do script"; fi
fixtures
GH_FAIL=1 GH_OUTPUT=$'::error::do gh\rreuse-image: refused: falsa' reuse_check 0 "saída do gh com comando do workflow" "$img" v1 "$hex" "${ctx[@]}"
stdout_is miss
stderr_inert "a saída do gh é desarmada"
if [ "$(grep -c '^reuse-image: refused: ' "$tmp/reuse.err")" = 1 ] && grep -q '^reuse-image: refused: a atestação' "$tmp/reuse.err"; then
  echo "ok: só o script escreve a linha de recusa"
else
  echo "FALHOU: a saída do gh se passou por uma linha de recusa"
  failures=$((failures + 1))
fi

fixtures
TAG_FAIL=1 reuse_check 1 "tag que falha depois de tudo conferido: sai com erro" "$img" v1 "$hex" "${ctx[@]}"
stdout_is ""

reuse_check 2 "recusa soma curta" "$img" v1 abc "${ctx[@]}"
reuse_check 2 "recusa soma em maiúsculas" "$img" v1 "$(printf 'A%.0s' $(seq 64))" "${ctx[@]}"
reuse_check 2 "recusa imagem com marca" "$img:x" v1 "$hex" "${ctx[@]}"
reuse_check 2 "recusa imagem com opção" "-x" v1 "$hex" "${ctx[@]}"
reuse_check 2 "recusa marca com espaço" "$img" "a b" "$hex" "${ctx[@]}"
reuse_check 2 "recusa três argumentos" "$img" v1 "$hex"
stderr_has "reuse-image:"
stderr_has "uso:"
reuse_check 2 "recusa sete argumentos" "$img" v1 "$hex" "${ctx[@]}" extra
reuse_check 2 "recusa repositório que chama com caminho" "$img" v1 "$hex" ../example example-org/workflows refs/heads/stg
reuse_check 2 "recusa repositório que chama sem dono" "$img" v1 "$hex" example example-org/workflows refs/heads/stg
reuse_check 2 "recusa repositório que chama com opção" "$img" v1 "$hex" -x/y example-org/workflows refs/heads/stg
reuse_check 2 "recusa repositório do workflow com caminho a mais" "$img" v1 "$hex" example-org/example example-org/workflows/x refs/heads/stg
reuse_check 2 "recusa repositório do workflow vazio" "$img" v1 "$hex" example-org/example "" refs/heads/stg
reuse_check 2 "recusa ref sem refs/" "$img" v1 "$hex" example-org/example example-org/workflows stg
reuse_check 2 "recusa ref com quebra de linha" "$img" v1 "$hex" example-org/example example-org/workflows $'refs/heads/a\nb'
reuse_check 2 "recusa ref com \\r" "$img" v1 "$hex" example-org/example example-org/workflows $'refs/heads/a\rb'
reuse_check 2 "recusa ref com tabulação" "$img" v1 "$hex" example-org/example example-org/workflows $'refs/heads/a\tb'
stderr_has "reuse-image:"
fixtures
reuse_check 2 "recusa argumento ruim" "$img" "-x" "$hex" "${ctx[@]}"
calls_are "" "argumento ruim: o docker e o gh nem são chamados"
if ls "$tmp"/pull.err "${TMPDIR:-/tmp}"/pull.err >/dev/null 2>&1; then
  echo "FALHOU: sobrou pull.err"
  failures=$((failures + 1))
fi

echo "== push-image"
push_image="$root/scripts/push-image.sh"
pushed_digest="sha256:$(printf 'f%.0s' $(seq 64))"
push_check() {
  local want="$1" title="$2" got
  shift 2
  rm -f "$tmp/reuse.out" "$tmp/reuse.err"
  PATH="$tmp/dockerbin:$PATH" FIXTURES="$tmp/fixtures" "$push_image" "$@" >"$tmp/reuse.out" 2>"$tmp/reuse.err"
  got=$?
  if [ "$got" -eq "$want" ]; then echo "ok: $title"; else
    echo "FALHOU: $title (esperado $want, veio $got)"
    sed 's/^/    /' "$tmp/reuse.err"
    failures=$((failures + 1))
  fi
}

fixtures
push_check 0 "publica e lê o digest da saída do push" "$img" v1
stdout_is "$pushed_digest"
calls_are "docker push $img:v1" "só o push, sem inspect"
stderr_has "| v1: digest: $pushed_digest size: 528"

fixtures
push_check 0 "com o digest conferido igual: sai com zero" "$img" v1 "$pushed_digest"
stdout_is "$pushed_digest"

fixtures
push_check 4 "com o digest conferido diferente: sai com 4" "$img" v1 "$pulled_digest"
stdout_is ""
stderr_has "push-image: o digest publicado ($pushed_digest) não é o conferido ($pulled_digest)"

fixtures
PUSH_OUTPUT="v1: digest: sha256:$(printf '1%.0s' $(seq 64)) size: 1
v1: digest: $pushed_digest size: 2" push_check 0 "duas linhas de digest: vale a última" "$img" v1
stdout_is "$pushed_digest"

fixtures
PUSH_OUTPUT=$'v1: digest: '"$pushed_digest"$' size: 528\r' push_check 0 "linha de digest com \\r no fim" "$img" v1
stdout_is "$pushed_digest"

fixtures
PUSH_OUTPUT="pushed, sem digest" push_check 3 "push sem linha de digest: sai com 3" "$img" v1
stdout_is ""
stderr_has "push-image: não foi possível ler o digest publicado"

fixtures
PUSH_OUTPUT="v1: digest: sha256:abc size: 1" push_check 3 "digest fora do formato: sai com 3" "$img" v1
stdout_is ""

fixtures
PUSH_FAIL=1 push_check 1 "push que falha: sai com 1" "$img" v1
stdout_is ""
stderr_has "| push falhou"

fixtures
PUSH_OUTPUT=$'::error::do push\r##[warning]x\nreuse-image: refused: falsa' push_check 3 "saída do push com comando do workflow" "$img" v1
stderr_inert "a saída do push é desarmada"

push_check 2 "recusa imagem com marca" "$img:x" v1
push_check 2 "recusa marca com espaço" "$img" "a b"
push_check 2 "recusa digest conferido fora do formato" "$img" v1 sha256:abc
push_check 2 "recusa um argumento" "$img"
push_check 2 "recusa quatro argumentos" "$img" v1 "$pushed_digest" x
stderr_has "push-image:"

echo "== check-identifiers"
# A tabela de casos do portão, com as árvores de tests/identifiers, e o portão sobre os
# nomes deste repositório.
expect 0 "os casos do check-identifiers" sh "$root/tests/check-identifiers.sh"
said "todos os casos certos"
expect 0 "os nomes deste repositório" python3 "$root/scripts/check-identifiers.py"
said "tudo certo"

if [ "$failures" -ne 0 ]; then
  echo "testes: $failures falha(s)"
  exit 1
fi
echo "testes: tudo certo"
