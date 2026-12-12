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
    # Com o arquivo dispatch-fail, o pedido é recusado, como num 401 ou num 404.
    [ -f "$FIXTURES/dispatch-fail" ] && exit 22
    cat "$FIXTURES/dispatch"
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
  PATH="$tmp/bin:$PATH" FIXTURES="$tmp/fixtures" GH_TOKEN=fake "$@" >"$tmp/log" 2>&1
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
body="$(cat "$tmp/fixtures/dispatch-args" 2>/dev/null)"
for piece in '"ref":"main"' '"return_run_details":true' '"service":"example"' '"env":"stg"' "\"digest\":\"$digest\"" "\"source_revision\":\"$revision\"" 'repos/example-org/state/actions/workflows/deploy.yml/dispatches'; do
  if ! grep -qF -- "$piece" <<<"$body"; then
    echo "FALHOU: o pedido não leva $piece"
    failures=$((failures + 1))
  fi
done
if ! grep -q '^@/' <<<"$body"; then
  echo "FALHOU: o pedido não leva o cabeçalho de autorização por descritor de arquivo"
  failures=$((failures + 1))
fi
if grep -q fake "$tmp/log" || grep -q fake <<<"$body"; then
  echo "FALHOU: o token apareceu na saída ou nos argumentos do curl"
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

if [ "$failures" -ne 0 ]; then
  echo "testes: $failures falha(s)"
  exit 1
fi
echo "testes: tudo certo"
