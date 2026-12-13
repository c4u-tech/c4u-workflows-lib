#!/usr/bin/env bash
# Dá ao job uma pasta de configuração do cliente Docker só dele e a passa aos passos
# seguintes pelo GITHUB_ENV, como DOCKER_CONFIG.
# Uso: docker-config.sh [buildx|compose]...
#   buildx, compose  plugins do Docker de que o job precisa, conferidos já com a pasta
#                    nova: a falta de um derruba o job aqui, com o motivo.
# O docker login guarda o token no config.json da pasta de configuração do cliente, que
# por padrão é a ~/.docker do usuário do runner, e não do job: num runner próprio com dois
# jobs ao mesmo tempo no mesmo usuário, um leria o token do outro, e o docker logout de um
# derrubaria o login do outro. A pasta nova nasce no RUNNER_TEMP, com nome único e modo
# 700; quem chama a apaga no fim do job.
# Com ela, o Docker deixa de ler da ~/.docker os plugins (cli-plugins), os contextos e o
# estado do buildx. Os plugins instalados para todos os usuários, como em
# /usr/libexec/docker/cli-plugins, seguem achados. Com um contexto atual que não é o
# default, os comandos iriam, sem aviso, ao daemon padrão: o script recusa.
# Saída: 0, pasta criada e registrada; 1, plugin ou contexto que não serve, sem deixar
# pasta para trás; 2, uso errado.
set -euo pipefail

usage() {
  echo "uso: docker-config.sh [buildx|compose]..." >&2
  exit 2
}

for plugin in "$@"; do
  case "$plugin" in
    buildx | compose) ;;
    *) usage ;;
  esac
done
if [ -z "${RUNNER_TEMP:-}" ] || [ ! -d "$RUNNER_TEMP" ] || [ -z "${GITHUB_ENV:-}" ]; then
  echo "docker-config.sh: faltam RUNNER_TEMP e GITHUB_ENV, que o runner define" >&2
  exit 2
fi

# O contexto atual é lido da configuração que vale até aqui. O nome vem de um arquivo que
# outro job no mesmo usuário pode ter escrito: só entra no ::error:: o que tem a forma de
# um nome de contexto, e outro texto ali forjaria um comando do workflow.
context="$(docker context show 2>/dev/null || true)"
if [ -n "$context" ] && [ "$context" != default ]; then
  named="um contexto que não é o default"
  if [[ "$context" =~ ^[A-Za-z0-9][A-Za-z0-9_.+-]*$ ]]; then named="o contexto $context"; fi
  echo "::error::o cliente Docker do runner usa $named, guardado na configuração do usuário, que este job não lê; use o contexto default, com DOCKER_HOST no ambiente do runner se o daemon não é o padrão"
  exit 1
fi

dir="$(mktemp -d "$RUNNER_TEMP/docker-config.XXXXXX")"
trap 'rm -rf "$dir"' EXIT
chmod 700 "$dir"
for plugin in "$@"; do
  if ! DOCKER_CONFIG="$dir" docker "$plugin" version >/dev/null 2>&1; then
    echo "::error::o plugin $plugin do Docker não foi achado com a configuração própria do job: instale-o no runner para todos os usuários, como em /usr/libexec/docker/cli-plugins ou /usr/local/lib/docker/cli-plugins, e não em ~/.docker/cli-plugins"
    exit 1
  fi
done
echo "DOCKER_CONFIG=$dir" >>"$GITHUB_ENV"
trap - EXIT
