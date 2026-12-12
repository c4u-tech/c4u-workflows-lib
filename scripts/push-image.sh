#!/usr/bin/env bash
# Publica <imagem>:<marca> e imprime o digest que o próprio push informou.
# Uso: push-image.sh <imagem> <marca> [<digest conferido>]
# O digest vem da última linha "<marca>: digest: sha256:<hex> size: <n>" da saída do
# docker push, e não da lista RepoDigests da imagem local, que pode guardar o digest de
# um pull anterior. Com <digest conferido>, o digest publicado tem de ser ele.
# O que o docker imprime vai para a saída de erro, cada linha com "| " na frente: nenhuma
# vira comando do workflow nem se passa por uma linha deste script.
# Códigos: 0 publicou (o digest na saída padrão); 1 o push falhou; 2 argumento fora do
# formato; 3 a saída do push não traz o digest; 4 o digest publicado não é o conferido.
set -uo pipefail

fail() {
  echo "push-image: $*" >&2
  exit 2
}

# O mesmo desarme do reuse-image.sh: o \r\n é uma quebra só, um \r sozinho vira quebra,
# cada linha ganha "| " na frente e o ##[ é desfeito.
inert() {
  awk '{ sub(/\r$/, ""); gsub(/##\[/, "# #["); gsub(/\r/, "\n| "); print "| " $0 }'
}

[ "$#" -eq 2 ] || [ "$#" -eq 3 ] || fail "uso: push-image.sh <imagem> <marca> [<digest conferido>]"
image="$1" tag="$2" verified="${3:-}"
[[ "$image" =~ ^[a-z0-9][a-z0-9.-]*(:[0-9]+)?(/[a-z0-9][a-z0-9._-]*)+$ ]] || fail "imagem inválida"
[[ "$tag" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] || fail "marca inválida"
[ -z "$verified" ] || [[ "$verified" =~ ^sha256:[0-9a-f]{64}$ ]] || fail "digest conferido inválido"

out="$(mktemp)"
trap 'rm -f "$out"' EXIT

docker push "$image:$tag" >"$out" 2>&1
status=$?
inert <"$out" >&2
[ "$status" -eq 0 ] || exit 1

digest=""
while IFS= read -r line; do
  line="${line%$'\r'}"
  if [[ "$line" =~ (^|[[:space:]])digest:\ (sha256:[0-9a-f]{64})\ size:\ [0-9]+$ ]]; then
    digest="${BASH_REMATCH[2]}"
  fi
done <"$out"
if [ -z "$digest" ]; then
  echo "push-image: não foi possível ler o digest publicado" >&2
  exit 3
fi
if [ -n "$verified" ] && [ "$digest" != "$verified" ]; then
  echo "push-image: o digest publicado ($digest) não é o conferido ($verified)" >&2
  exit 4
fi
echo "$digest"
