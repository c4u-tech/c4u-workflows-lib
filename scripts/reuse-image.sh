#!/usr/bin/env bash
# Busca a imagem publicada de entradas iguais e, achando-a e aceitando-a, dá a ela a
# marca pedida.
# Uso: reuse-image.sh <imagem> <marca> <soma> <repositório> <repositório do workflow> <ref>
#   <repositório>             quem chama, como <dono>/<nome> (o GITHUB_REPOSITORY)
#   <repositório do workflow> o repositório deste workflow, como <dono>/<nome>
#   <ref>                     o ref da execução, como refs/heads/<ramo> (o GITHUB_REF)
# A imagem achada sob <imagem>:in-<soma> é lida pelo ID, uma vez, e só é aceita se as
# duas coisas valem, nesta ordem: a etiqueta tech.coding4u.input-sum dela é a <soma>; e
# o digest dela tem uma atestação de procedência assinada pelo build-image.yml do
# <repositório do workflow>, feita no <repositório> e no mesmo <ref>, conferida pelo gh
# em até REUSE_IMAGE_GH_TIMEOUT segundos (120, se vazia). Recusada, uma linha diz por
# quê, e o veredito é miss.
# Imprime "hit <digest>" (aceitou o digest, e a marca local <imagem>:<marca> já aponta
# para essa imagem) ou "miss" (vai construir), os dois com código 0. O que o docker e o
# gh imprimem vai para a saída de erro, cada linha com "| " na frente: nenhuma vira
# comando do workflow nem se passa por uma linha deste script. Se o erro do pull não é
# de ausência ("manifest unknown", "not found"), uma linha avisa. Argumento fora do
# formato: código 2. Tag que falha depois de tudo conferido: código não zero.
set -uo pipefail

fail() {
  echo "reuse-image: $*" >&2
  exit 2
}

# O runner lê como comando do workflow a linha que começa com :: depois de qualquer
# espaço, inclusive o não separável, e a que traz ##[; e corta linhas também num \r
# sozinho. O \r\n é uma quebra só, o \r sozinho vira quebra de linha, cada linha ganha
# "| " na frente e o ##[ é desfeito. O awk termina a última linha, mesmo sem quebra no fim.
inert() {
  awk '{ sub(/\r$/, ""); gsub(/##\[/, "# #["); gsub(/\r/, "\n| "); print "| " $0 }'
}

refuse() {
  echo "reuse-image: recusada: $*" >&2
  echo miss
  exit 0
}

[ "$#" -eq 6 ] || fail "uso: reuse-image.sh <imagem> <marca> <soma> <repositório> <repositório do workflow> <ref>"
image="$1" tag="$2" sum="$3" repository="$4" signer="$5" ref="$6"
repo_format='^[A-Za-z0-9_][A-Za-z0-9._-]*/[A-Za-z0-9_][A-Za-z0-9._-]*$'
[[ "$image" =~ ^[a-z0-9][a-z0-9.-]*(:[0-9]+)?(/[a-z0-9][a-z0-9._-]*)+$ ]] || fail "imagem inválida"
[[ "$tag" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] || fail "marca inválida"
[[ "$sum" =~ ^[0-9a-f]{64}$ ]] || fail "soma inválida"
[[ "$repository" =~ $repo_format ]] || fail "repositório inválido"
[[ "$signer" =~ $repo_format ]] || fail "repositório do workflow inválido"
# Nome de ramo e de etiqueta pode ter @ # = , e letras acentuadas: o ref segue como é,
# num argumento só. Só se recusa o que não começa com refs/ ou traz caractere de
# controle, como a quebra de linha.
[[ "$ref" == refs/* && "$ref" != *[[:cntrl:]]* ]] || fail "ref inválido"
gh_timeout="${REUSE_IMAGE_GH_TIMEOUT:-120}"
[[ "$gh_timeout" =~ ^[1-9][0-9]{0,3}$ ]] || fail "REUSE_IMAGE_GH_TIMEOUT inválido"

out="$(mktemp)"
errors="$(mktemp)"
trap 'rm -f "$out" "$errors"' EXIT

# O que o pull imprime vai para a saída de erro: a saída padrão é só o veredito.
if ! docker pull "$image:in-$sum" >"$out" 2>"$errors"; then
  inert <"$out" >&2
  inert <"$errors" >&2
  shopt -s nocasematch
  error="$(cat "$errors")"
  if [[ "$error" != *"manifest unknown"* && "$error" != *"not found"* ]]; then
    echo "reuse-image: a busca falhou por outro motivo" >&2
  fi
  echo miss
  exit 0
fi
inert <"$out" >&2
inert <"$errors" >&2

# Daqui em diante, a imagem é lida pelo ID: outro job no mesmo daemon pode mudar para
# onde a marca aponta, mas não o que o ID é.
id="$(docker inspect --format '{{.Id}}' "$image:in-$sum" 2>"$errors")"
inert <"$errors" >&2
[[ "$id" =~ ^sha256:[0-9a-f]{64}$ ]] || refuse "a imagem achada não se deixa ler"

# A soma está na imagem: uma imagem atestada de outras entradas, posta sob esta marca,
# não passa.
label="$(docker inspect --format '{{index .Config.Labels "tech.coding4u.input-sum"}}' "$id" 2>"$errors")"
inert <"$errors" >&2
[ "$label" = "$sum" ] || refuse "a etiqueta tech.coding4u.input-sum não é a soma buscada"

# A conferência é do digest, nunca da marca. Com mais de um digest da imagem, vale o
# primeiro da lista.
digests="$(docker inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$id" 2>"$errors")"
inert <"$errors" >&2
digest=""
while IFS= read -r line; do
  case "$line" in
    "$image@"*)
      digest="${line#"$image@"}"
      break
      ;;
  esac
done <<<"$digests"
[[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || refuse "a imagem achada não tem digest no registro"

# Um gh que não responde no prazo, ou que nem existe, é recusa como outra qualquer. O
# limite de 100 atestações por digest evita que atestações de sobra escondam a boa.
if ! timeout -k 10 "$gh_timeout" gh attestation verify "oci://$image@$digest" \
  --repo "$repository" \
  --signer-workflow "$signer/.github/workflows/build-image.yml" \
  --source-ref "$ref" \
  --limit 100 >"$out" 2>&1; then
  inert <"$out" >&2
  refuse "a atestação de procedência não foi aceita"
fi
echo "reuse-image: procedência conferida: $image@$digest" >&2

docker tag "$id" "$image:$tag" 2>&1 | inert >&2
[ "${PIPESTATUS[0]}" -eq 0 ] || exit 1
echo "hit $digest"
