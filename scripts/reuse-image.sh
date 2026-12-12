#!/usr/bin/env bash
# Busca a imagem publicada de entradas iguais e, achando-a e aceitando-a, dá a ela a
# marca pedida.
# Uso: reuse-image.sh <imagem> <marca> <soma> <repositório> <repositório do workflow> <ref>
#   <repositório>             quem chama, como <dono>/<nome> (o GITHUB_REPOSITORY)
#   <repositório do workflow> o repositório deste workflow, como <dono>/<nome>
#   <ref>                     o ref da execução, como refs/heads/<ramo> (o GITHUB_REF)
# A imagem achada sob <imagem>:in-<soma> só é aceita se as duas coisas valem, nesta
# ordem: a etiqueta tech.coding4u.input-sum dela é a <soma>; e o digest dela tem uma
# atestação de procedência assinada pelo build-image.yml do <repositório do workflow>,
# feita no <repositório> e no mesmo <ref>, conferida pelo gh. Recusada, uma linha diz
# por quê, e o veredito é miss.
# Imprime "hit" (aceitou, e a marca local <imagem>:<marca> já aponta para ela) ou "miss"
# (vai construir), os dois com código 0. O que o docker e o gh imprimem vai para a saída
# de erro, com as linhas que seriam comando do workflow desarmadas. Se o erro do pull
# não é de ausência ("manifest unknown", "not found"), uma linha avisa. Argumento fora
# do formato: código 2. Tag que falha depois de tudo conferido: código não zero.
set -uo pipefail

fail() {
  echo "reuse-image: $*" >&2
  exit 2
}

# Uma linha que começa com :: (depois de espaços), ou que traz ##[, o runner lê como
# comando do workflow quando o job a imprime. Ganha um espaço e vira só texto.
inert() {
  sed -e 's/^\([[:space:]]*\)::/\1: :/' -e 's/##\[/# #[/g'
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
[[ "$ref" =~ ^refs/[A-Za-z0-9_][A-Za-z0-9._/+-]*$ && "$ref" != *..* ]] || fail "ref inválido"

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

# A soma está na imagem: uma imagem atestada de outras entradas, posta sob esta marca,
# não passa.
label="$(docker inspect --format '{{index .Config.Labels "tech.coding4u.input-sum"}}' "$image:in-$sum" 2>"$errors")"
inert <"$errors" >&2
[ "$label" = "$sum" ] || refuse "a etiqueta tech.coding4u.input-sum não é a soma buscada"

# A conferência é do digest, nunca da marca, que pode mudar entre uma leitura e outra.
digests="$(docker inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$image:in-$sum" 2>"$errors")"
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

if ! gh attestation verify "oci://$image@$digest" \
  --repo "$repository" \
  --signer-workflow "$signer/.github/workflows/build-image.yml" \
  --source-ref "$ref" >"$out" 2>&1; then
  inert <"$out" >&2
  refuse "a atestação de procedência não foi aceita"
fi
echo "reuse-image: procedência conferida: $image@$digest" >&2

docker tag "$image:in-$sum" "$image:$tag" 2>&1 | inert >&2
[ "${PIPESTATUS[0]}" -eq 0 ] || exit 1
echo hit
