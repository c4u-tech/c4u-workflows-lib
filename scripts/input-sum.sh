#!/usr/bin/env bash
# Soma do conteúdo de que uma imagem é feita: o SHA-256 da lista de arquivos rastreados
# (modo, hash do blob e caminho) do Dockerfile e dos caminhos dados. Duas somas iguais
# querem dizer entradas iguais, e a imagem não precisa ser construída de novo.
# Uso: input-sum.sh <dockerfile> <caminho>...
# Roda na raiz de uma árvore de trabalho git. Imprime 64 dígitos hexadecimais.
# Recusa (código 2) argumento absoluto, com ".." ou começando por "-"; argumento sem
# nenhum arquivo rastreado; e arquivo rastreado com mudança não commitada, porque a
# soma é do que está no índice e não descreveria o que vai ser construído.
set -euo pipefail

fail() {
  echo "input-sum: $*" >&2
  exit 2
}

if [ "$#" -lt 2 ]; then
  fail "uso: input-sum.sh <dockerfile> <caminho>..."
fi

for arg in "$@"; do
  case "$arg" in
    -* | /*) fail "o argumento '${arg}' não pode ser absoluto nem começar por hífen" ;;
  esac
  case "/${arg}/" in
    */../*) fail "o argumento '${arg}' não pode sair da raiz (..)" ;;
  esac
done

if [ "$(git rev-parse --is-inside-work-tree 2>/dev/null || true)" != "true" ]; then
  fail "não está dentro de uma árvore de trabalho git"
fi

for arg in "$@"; do
  if [ -z "$(git ls-files -- "$arg")" ]; then
    fail "o argumento '${arg}' não tem nenhum arquivo rastreado"
  fi
done

if ! git diff --quiet HEAD -- "$@"; then
  fail "há mudança não commitada em arquivo rastreado de: $*; commite antes de somar"
fi

if command -v sha256sum >/dev/null 2>&1; then
  git ls-files -s -- "$@" | sha256sum | cut -d ' ' -f 1
else
  git ls-files -s -- "$@" | shasum -a 256 | cut -d ' ' -f 1
fi
