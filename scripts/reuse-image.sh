#!/usr/bin/env bash
# Busca a imagem publicada de entradas iguais e, achando-a, dá a ela a marca pedida.
# Uso: reuse-image.sh <imagem> <marca> <soma>
# Imprime "hit" (achou, e a marca local <imagem>:<marca> já aponta para ela) ou "miss"
# (vai construir), os dois com código 0. O erro do pull vai para a saída de erro. Se
# ele não é de ausência ("manifest unknown", "not found"), uma linha avisa. Argumento
# fora do formato: código 2. Tag que falha depois de um pull que achou: código não zero.
set -uo pipefail

fail() {
  echo "reuse-image: $*" >&2
  exit 2
}

[ "$#" -eq 3 ] || fail "uso: reuse-image.sh <imagem> <marca> <soma>"
image="$1" tag="$2" sum="$3"
[[ "$image" =~ ^[a-z0-9][a-z0-9.-]*(:[0-9]+)?(/[a-z0-9][a-z0-9._-]*)+$ ]] || fail "imagem inválida"
[[ "$tag" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] || fail "marca inválida"
[[ "$sum" =~ ^[0-9a-f]{64}$ ]] || fail "soma inválida"

errors="$(mktemp)"
trap 'rm -f "$errors"' EXIT

# O que o pull imprime vai para a saída de erro: a saída padrão é só o veredito.
if docker pull "$image:in-$sum" >&2 2>"$errors"; then
  docker tag "$image:in-$sum" "$image:$tag" >&2 || exit 1
  echo hit
  exit 0
fi

error="$(cat "$errors")"
printf '%s\n' "$error" >&2
shopt -s nocasematch
if [[ "$error" != *"manifest unknown"* && "$error" != *"not found"* ]]; then
  echo "reuse-image: a busca falhou por outro motivo" >&2
fi
echo miss
