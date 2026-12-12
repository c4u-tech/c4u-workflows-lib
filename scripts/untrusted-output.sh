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
# sai terminada, e a retomada nunca fica grudada no fim da última. Cada linha sai assim
# que chega, sem esperar o fim do comando. Um byte NUL só faz perder texto: o bash 5 o
# descarta, e o 3.2 do macOS corta a linha nele; nenhum junta nem parte linhas.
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

# O filtro é do próprio bash: o read lê do pipe sem guardar, e cada linha sai assim que
# chega (o mawk, awk padrão do Ubuntu, guarda a entrada mesmo com fflush). A troca é
# feita em bytes (LC_ALL=C) e por corte, com ${%%} e ${#}, sem ${//}: a substituição do
# bash 5.2 trata & e barra de um jeito que o 3.2 do macOS não trata. Numa função, a
# mensagem do bash quando o comando morre por sinal fica curta.
swap() {
  local text="$1" from="$2" to="$3" out=""
  while [[ "$text" == *"$from"* ]]; do
    out+="${text%%"$from"*}$to"
    text="${text#*"$from"}"
  done
  swapped="$out$text"
}

neutralize() {
  local LC_ALL=C line swapped cr=$'\r'
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%"$cr"}"
    swap "$line" "$cr" '\r'
    swap "$swapped" '##[' '#\u0023['
    printf '%s\n' "$swapped"
  done
}

printf '::stop-commands::%s\n' "$token"
"$@" 2>&1 | neutralize
status="${PIPESTATUS[0]}"
printf '::%s::\n' "$token"
exit "$status"
