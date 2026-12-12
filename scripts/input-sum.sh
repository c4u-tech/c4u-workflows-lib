#!/usr/bin/env bash
# Soma do conteúdo de que uma imagem é feita: o SHA-256 do caminho do Dockerfile e da
# lista de arquivos rastreados (modo, hash do blob e caminho) do Dockerfile e dos
# caminhos dados. Duas somas iguais querem dizer entradas iguais, e a imagem não precisa
# ser construída de novo. A ordem dos caminhos não conta; qual argumento é o Dockerfile
# conta. Arquivo não rastreado dentro de um caminho não entra na soma: ela descreve um
# checkout limpo.
# Uso: input-sum.sh [--extra <texto>]... <dockerfile> <caminho>...
# Cada --extra, só antes dos argumentos posicionais, põe na soma um registro de texto
# (depois do Dockerfile e antes dos arquivos), na ordem dada: serve a entradas que não
# são arquivos, como o contexto e os argumentos de construção. O texto vale como bytes;
# nunca é caminho nem é executado. Um ./ na frente de um argumento posicional é tirado.
# Roda na raiz de um repositório git. Imprime 64 dígitos hexadecimais.
# Recusa (código 2) argumento absoluto, com ".." ou começando por "-"; argumento sem
# nenhum arquivo rastreado; e arquivo rastreado com mudança não commitada, porque a
# soma é do que está no índice e não descreveria o que vai ser construído.
set -euo pipefail
# Os argumentos são caminhos literais, nunca pathspec (":(exclude)", "*", "?").
export GIT_LITERAL_PATHSPECS=1

fail() {
  echo "input-sum: $*" >&2
  exit 2
}

extras=()
while [ "$#" -gt 0 ] && [ "$1" = "--extra" ]; do
  [ "$#" -ge 2 ] || fail "--extra pede um valor"
  extras+=("$2")
  shift 2
done

# Um ./ na frente (repetido) não muda o caminho; "." sozinho continua sendo ".".
args=()
for arg in "$@"; do
  while [[ "$arg" == ./* ]]; do
    arg="${arg#./}"
    while [[ "$arg" == /* ]]; do arg="${arg#/}"; done
  done
  [ -n "$arg" ] || arg="."
  args+=("$arg")
done
set -- ${args[@]+"${args[@]}"}

if [ "$#" -lt 2 ]; then
  fail "uso: input-sum.sh <dockerfile> <caminho>..."
fi

for arg in "$@"; do
  case "$arg" in
    -* | /* | :*) fail "o argumento '${arg}' não pode ser absoluto nem começar por hífen ou dois-pontos" ;;
  esac
  case "/${arg}/" in
    */../*) fail "o argumento '${arg}' não pode sair da raiz (..)" ;;
  esac
done

if [ "$(git rev-parse --is-inside-work-tree 2>/dev/null || true)" != "true" ]; then
  fail "não está dentro de uma árvore de trabalho git"
fi

if [ -n "$(git rev-parse --show-prefix)" ]; then
  fail "rode da raiz do repositório"
fi

for arg in "$@"; do
  if [ -z "$(git ls-files -- "$arg")" ]; then
    fail "o argumento '${arg}' não tem nenhum arquivo rastreado"
  fi
done

if ! git diff --quiet HEAD -- "$@"; then
  fail "há mudança não commitada em arquivo rastreado de: $*; commite antes de somar"
fi

# A lista é capturada antes de somar: se o git falhar, nada vai para a saída.
list="$(mktemp)"
trap 'rm -f "$list"' EXIT
{
  printf 'dockerfile\0%s\0' "$1"
  for extra in ${extras[@]+"${extras[@]}"}; do
    printf 'extra\0%s\0' "$extra"
  done
  git -c core.quotePath=false ls-files -s -z -- "$@"
} >"$list"

if command -v sha256sum >/dev/null 2>&1; then
  sha256sum <"$list" | cut -d ' ' -f 1
else
  shasum -a 256 <"$list" | cut -d ' ' -f 1
fi
