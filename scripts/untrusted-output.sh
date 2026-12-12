#!/usr/bin/env bash
# Roda um comando cuja saída traz texto do produto conferido, e a mostra no log do job
# sem que esse texto vire comando do workflow (::error::, ::add-mask::, ##[...]).
# Uso: untrusted-output.sh <comando> [argumento ...]
#
# Antes da saída vem ::stop-commands::<marca>, e depois ::<marca>::, que é o jeito do
# GitHub de parar e retomar os comandos. A marca é aleatória, gerada aqui a cada
# chamada, e só sai na linha que para os comandos, que o runner mascara no log. A
# retomada vem também quando o comando falha, e o script sai com o código do comando.
#
# A saída de erro do comando é juntada à padrão, e as duas passam por um filtro: o \r
# vira o texto \r (o runner quebra a linha também nele), e o ##[ vira #\u0023[ (o log do
# job formata ##[group], ##[error] e outros mesmo com os comandos parados). Toda linha
# sai terminada, e a retomada nunca fica grudada no fim da última.
set -uo pipefail

if [ "$#" -eq 0 ]; then
  echo "uso: untrusted-output.sh <comando> [argumento ...]" >&2
  exit 2
fi

token="$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')"
if ! [[ "$token" =~ ^[0-9a-f]{32}$ ]]; then
  echo "untrusted-output.sh: não deu para gerar a marca" >&2
  exit 2
fi

printf '::stop-commands::%s\n' "$token"
# Em bytes (LC_ALL=C), com index e substr em vez de gsub: o mesmo resultado no awk do
# macOS, no mawk e no gawk, sem depender de como cada um trata a barra na substituição.
"$@" 2>&1 | LC_ALL=C awk '
  function swap(text, from, to,    out, at) {
    out = ""
    while ((at = index(text, from)) > 0) {
      out = out substr(text, 1, at - 1) to
      text = substr(text, at + length(from))
    }
    return out text
  }
  {
    sub(/\r$/, "")
    print swap(swap($0, "\r", "\\r"), "##[", "#\\u0023[")
  }
'
status="${PIPESTATUS[0]}"
printf '::%s::\n' "$token"
exit "$status"
