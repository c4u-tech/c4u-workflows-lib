#!/usr/bin/env bash
# Pede a promoção de um serviço ao repositório de estado, e acompanha a execução.
# Uso: request-promotion.sh <repositório de estado> <serviço> <revisão de origem>
# Dispara o workflow promote.yml no ramo main do repositório de estado, com o serviço e
# a revisão de origem (<dono>/<repositório>@<commit>) de quem pede. O pedido nunca leva
# uma imagem: qual imagem é promovida, e se o pedido é aceito, decide o repositório de
# estado. Acompanha a execução disparada e sai com 0 se ela termina em success, com 1
# se termina de outro jeito (uma recusa do repositório de estado é isso), e com 3 se
# não termina no prazo. Sai com 2 se um argumento é recusado, antes de qualquer pedido.
#
# Precisa de GH_TOKEN, com permissão de disparar workflow no repositório de estado. O
# token nunca é impresso e vai ao curl por descritor de arquivo, e não por argumento:
# argumento aparece na lista de processos do runner.
set -euo pipefail

[ "$#" -eq 3 ] || { echo "uso: request-promotion.sh <repositório> <serviço> <revisão>" >&2; exit 2; }
repo="$1" service="$2" revision="$3"

refuse() {
  echo "request-promotion.sh: $1" >&2
  exit 2
}
# Os valores entram num corpo JSON: só passam os que não têm como quebrá-lo.
[[ "$repo" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*/[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] || refuse "repositório de estado inválido"
[[ "$service" =~ ^[a-z][a-z0-9-]{0,30}$ ]] || refuse "nome de serviço inválido"
[[ "$revision" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+@[0-9a-f]{40}$ ]] || refuse "revisão de origem inválida: <dono>/<repositório>@<commit>"

api="${GITHUB_API_URL:-https://api.github.com}"
deadline="${REQUEST_PROMOTION_DEADLINE_SECONDS:-1800}"
poll="${REQUEST_PROMOTION_POLL_SECONDS:-10}"

call() {
  curl -fsS --max-time 30 \
    -H @<(printf 'Authorization: Bearer %s' "${GH_TOKEN:?request-promotion.sh: falta GH_TOKEN}") \
    -H 'Accept: application/vnd.github+json' \
    -H 'X-GitHub-Api-Version: 2022-11-28' \
    "$@"
}

# Lê um campo de primeiro nível de um JSON na entrada; vazio se não existe ou é nulo.
field() {
  node -e '
    let data = {};
    try { data = JSON.parse(require("fs").readFileSync(0, "utf8")); } catch (error) {}
    const value = data[process.argv[1]];
    if (value !== undefined && value !== null) console.log(String(value));
  ' "$1"
}

note() {
  echo "$1"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then echo "$1" >>"$GITHUB_STEP_SUMMARY"; fi
}

body="$(printf '{"ref":"main","return_run_details":true,"inputs":{"service":"%s","source_revision":"%s"}}' \
  "$service" "$revision")"
if ! response="$(call -X POST -d "$body" "$api/repos/$repo/actions/workflows/promote.yml/dispatches")"; then
  echo "request-promotion.sh: a API recusou o pedido de promoção" >&2
  exit 1
fi
run_id="$(field workflow_run_id <<<"$response")"
if ! [[ "$run_id" =~ ^[0-9]+$ ]]; then
  echo "request-promotion.sh: o pedido foi aceito, mas a resposta não trouxe a execução" >&2
  exit 1
fi
url="${GITHUB_SERVER_URL:-https://github.com}/$repo/actions/runs/$run_id"
note "Promoção pedida: $url"

# O prazo é de relógio: o tempo das consultas conta, e não só o das pausas. SECONDS
# é o relógio do próprio bash, contado desde aqui.
SECONDS=0
while :; do
  run="$(call "$api/repos/$repo/actions/runs/$run_id" 2>/dev/null || true)"
  if [ "$(field status <<<"$run")" = completed ]; then
    conclusion="$(field conclusion <<<"$run")"
    if [ "$conclusion" = success ]; then
      note "O repositório de estado aceitou o pedido de promoção de $service: $url"
      exit 0
    fi
    note "O pedido de promoção de $service terminou em ${conclusion:-(sem resultado)}; o motivo está em $url"
    exit 1
  fi
  remaining=$((deadline - SECONDS))
  [ "$remaining" -gt 0 ] || break
  sleep "$((poll < remaining ? poll : remaining))"
done
note "O pedido de promoção de $service não terminou em $deadline segundos: $url"
exit 3
