#!/bin/sh
# Casos de scripts/check-identifiers.py, o portão do idioma dos nomes de contrato.
# Cada caso é uma árvore mínima em tests/identifiers/<caso>/, com o próprio words.txt
# (e markers.txt, quando o caso é de marcador). Um caso com o arquivo .base parte da
# árvore do caso que ele nomeia e sobrepõe a sua. O teste copia a árvore para um
# diretório temporário e a põe sob o git, porque o script só lê arquivos rastreados.
# Um trecho com ! na frente é o que a saída NÃO pode conter.
set -u
cd "$(dirname "$0")/.." || exit 1
root="$(pwd)"
script="$root/scripts/check-identifiers.py"
cases="$root/tests/identifiers"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
failures=0

# Monta a árvore do caso em $tmp/<caso> e roda o script nela. Deixa a saída em
# $out e o código de saída em $code. $extra vai como argumento a mais; $prep roda na
# árvore antes do git e $post depois dele (um nome com espaço ou um byte fora do UTF-8
# não ficam versionados); com $relative, --words e --markers vão relativos ao
# diretório corrente, que não é a raiz.
run_case() {
  dir="$tmp/$1"
  mkdir -p "$dir"
  if [ -f "$cases/$1/.base" ]; then
    cp -R "$cases/$(cat "$cases/$1/.base")/." "$dir/"
  fi
  cp -R "$cases/$1/." "$dir/"
  if [ -n "$prep" ]; then
    (cd "$dir" && sh -c "$prep")
  fi
  (cd "$dir" && git init -q && git add -A && sh -c "${post:-:}") || {
    echo "FALHA: $1: não consegui pôr a árvore sob o git"
    failures=$((failures + 1))
    return 1
  }
  markers="$dir/markers.txt"
  if [ ! -f "$markers" ]; then
    markers="$tmp/$1.markers"
    : >"$markers"
  fi
  if [ -n "$relative" ]; then
    # shellcheck disable=SC2086 # $extra é um argumento só, ou nenhum.
    out="$(cd "$tmp" && python3 "$script" --root "$dir" --words "$1/words.txt" --markers "${markers#"$tmp"/}" $extra 2>&1)"
  else
    # shellcheck disable=SC2086 # $extra é um argumento só, ou nenhum.
    out="$(python3 "$script" --root "$dir" --words "$dir/words.txt" --markers "$markers" $extra 2>&1)"
  fi
  code=$?
}

# expect <caso> <código esperado> <trecho>...: a saída contém cada trecho, como
# texto fixo.
expect() {
  name="$1"
  want="$2"
  shift 2
  run_case "$name"
  ok=$?
  extra=""
  prep=""
  post=""
  relative=""
  [ "$ok" -eq 0 ] || return
  if [ "$code" != "$want" ]; then
    echo "FALHA: $name: esperada a saída $want, veio $code"
    printf '%s\n' "$out" | sed 's/^/  /'
    failures=$((failures + 1))
    return
  fi
  for part in "$@"; do
    case "$part" in
      !*)
        if printf '%s\n' "$out" | grep -qF -- "${part#!}"; then
          echo "FALHA: $name: a saída contém: ${part#!}"
          printf '%s\n' "$out" | sed 's/^/  /'
          failures=$((failures + 1))
        fi
        ;;
      *)
        if ! printf '%s\n' "$out" | grep -qF -- "$part"; then
          echo "FALHA: $name: a saída não contém: $part"
          printf '%s\n' "$out" | sed 's/^/  /'
          failures=$((failures + 1))
        fi
        ;;
    esac
  done
}

extra=""
prep=""
post=""
relative=""
tab="$(printf '\t')"

expect clean 0 "tudo certo"
expect job-portuguese 1 \
  "FALHA workflow .github/workflows/ci.yml: arquivos: palavra fora do vocabulário: arquivos" \
  "FALHA workflow .github/workflows/ci.yml: protecoes: palavra fora do vocabulário: protecoes" \
  "Como resolver: renomeie o nome; se a palavra é inglês, acrescente-a a scripts/identifier-words.txt, em # english, no mesmo PR; nome de produto, marca ou ferramenta vai em # proper-names; palavra em português não entra na lista."
expect step-id 1 "FALHA workflow .github/workflows/ci.yml: soma: palavra fora do vocabulário: soma"
expect workflow-input 1 "FALHA workflow .github/workflows/ci.yml: caminho_base: palavra fora do vocabulário: caminho"
expect ci-variable 1 \
  "FALHA ci-variable .github/workflows/ci.yml: CHAVE_PROJETO: palavra fora do vocabulário: chave" \
  "FALHA ci-variable .github/workflows/ci.yml: CHAVE_PROJETO: palavra fora do vocabulário: projeto"
expect script-name 1 \
  "FALHA script scripts/conferir-nomes.sh: conferir-nomes: palavra fora do vocabulário: conferir" \
  "FALHA script scripts/conferir-nomes.sh: conferir-nomes: palavra fora do vocabulário: nomes"
expect marker 1 "FALHA marker markers.txt: reuse-image: recusada:: palavra fora do vocabulário: recusada"
expect proper-name 0 "tudo certo"
expect unused-word 1 "FALHA vocabulário: palavra sem uso: orphan" "!Como resolver"
# Uma palavra pendente passa com aviso; uma pendente sem uso é achado como outra qualquer.
expect pending 0 "AVISO pendente: conferir" "tudo certo"
expect pending-unused 1 "FALHA vocabulário: palavra sem uso: sobra"
expect camel-and-caps 0 "tudo certo"
expect words-malformed 2 "identifier-words"
# Os caminhos que escapavam de uma classe: .yaml, todo .sh, .py e .mjs em qualquer
# lugar, tudo sob scripts/, e o arquivo que o script não lê, que é achado.
expect paths-escape 1 \
  "FALHA workflow .github/workflows/ci.yaml: arquivos: palavra fora do vocabulário: arquivos" \
  "FALHA workflow .github/workflows/notes.txt: arquivo que o script não lê" \
  "FALHA workflow .github/workflows/sub/nested.yml: arquivo que o script não lê" \
  "FALHA ci-variable .github/workflows/ci.yaml: CHAVE_NOVA: palavra fora do vocabulário: chave" \
  "FALHA ci-variable .github/workflows/ci.yaml: VALOR_NOVO: palavra fora do vocabulário: valor" \
  "FALHA script tools/conferir.py: conferir: palavra fora do vocabulário: conferir" \
  "FALHA script tools/sub/verificar.mjs: verificar: palavra fora do vocabulário: verificar" \
  "FALHA script apagar.sh: apagar: palavra fora do vocabulário: apagar" \
  "FALHA script scripts/dados.txt: dados: palavra fora do vocabulário: dados"
# As árvores de exemplo desta tabela não são nomes do repositório.
expect fixtures-excluded 0 "tudo certo" "!conferir"
expect step-flow 1 "FALHA workflow .github/workflows/ci.yml: steps: item em estilo de fluxo"
# Itens de uma lista de passos com espaçamentos diferentes depois do traço.
expect step-spacing 1 "FALHA workflow .github/workflows/ci.yml: segundo: palavra fora do vocabulário: segundo"
# Uma falha do git sai numa linha, com o erro do próprio git.
post='rm -rf .git'
expect git-failure 2 "não é um repositório git legível" "!Command '" "!Traceback"
expect empty-class 1 "FALHA workflow .github/workflows/ci.yml: nenhum nome extraído em jobs:"
# on: a 4 espaços e jobs: a 2: a indentação dos filhos vem do primeiro filho.
expect mixed-indent 1 \
  "FALHA workflow .github/workflows/ci.yml: caminho: palavra fora do vocabulário: caminho" \
  "FALHA workflow .github/workflows/ci.yml: chave: palavra fora do vocabulário: chave" \
  "FALHA workflow .github/workflows/ci.yml: resultado: palavra fora do vocabulário: resultado"
expect flow-style 1 "FALHA workflow .github/workflows/ci.yml: inputs: estilo de fluxo"
# Fluxo no on: ou num gatilho esconderia as entradas; lista, escalar e vazio são legítimos.
expect flow-on 1 "FALHA workflow .github/workflows/ci.yml: on: estilo de fluxo"
expect flow-trigger 1 "FALHA workflow .github/workflows/ci.yml: workflow_call: estilo de fluxo"
expect on-forms 0 "tudo certo"
extra="--list"
expect on-forms 0 "workflow${tab}.github/workflows/mapping.yml${tab}mapping" "!FALHA"
extra="--list"
expect list-problems 1 "FALHA workflow .github/workflows/ci.yml: inputs: estilo de fluxo"
expect ci-variable-bare 1 \
  "FALHA ci-variable .github/workflows/ci.yml: SEM_CHAVES: palavra fora do vocabulário: sem" \
  "FALHA ci-variable .github/workflows/ci.yml: MULTI_LINHA: palavra fora do vocabulário: linha" \
  "!COMENTADO"
# O id: do with: de um passo não é id de passo.
expect false-positives 0 "tudo certo"
expect words-no-sections 2 "identifier-words" "proper-names"
# Só `# english` e `# pending`: a seção `# proper-names` continua obrigatória.
expect words-no-proper-names 2 "identifier-words" "falta a seção obrigatória: # proper-names"
prep='printf "# english\\nfiles\\n\\377\\n# proper-names\\n" >words.txt'
expect words-not-utf8 2 "identifier-words" "words.txt" "!Traceback"
post='rm scripts/gate.sh'
expect deleted-tracked 2 "scripts/gate.sh" "!Traceback"
relative=1
expect relative-paths 1 "FALHA marker markers.txt: reuse-image: recusada:: palavra fora do vocabulário: recusada"
prep=': >"scripts/x 2.sh"'
expect path-with-space 1 "FALHA script scripts/x 2.sh: x 2: palavra fora do vocabulário: x"
extra="--list"
expect list 0 "workflow${tab}.github/workflows/ci.yml${tab}files"

if [ "$failures" -gt 0 ]; then
  echo "check-identifiers: $failures caso(s) com falha"
  exit 1
fi
echo "check-identifiers: todos os casos certos"
