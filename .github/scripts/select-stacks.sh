#!/usr/bin/env bash
# Liste les stack files de stacks/<env>/ à déployer, un par ligne, triés.
#
# Usage: select-stacks.sh <env> [fichiers modifiés...]
#   FORCE=true  -> tous les stacks de l'environnement
#
# Un fichier modifié sélectionne :
#   - lui-même s'il s'agit d'un stack file (stacks/<env>/*.yml) ;
#   - sinon (config .yaml/.cfg/.sh/.json de stacks/<env>/ ou stacks/common/),
#     les stacks de l'environnement qui le référencent ("file: ./x" ou
#     "file: ../common/x").
# Les fichiers supprimés sont ignorés (la CI ne retire pas de stack).
set -euo pipefail

env=$1
shift
all=(stacks/"$env"/*.yml)

if [ "${FORCE:-false}" = "true" ]; then
  printf '%s\n' "${all[@]}"
  exit 0
fi

for f in "$@"; do
  [ -e "$f" ] || continue
  if [[ "$f" == "stacks/$env/"*.yml && "$(dirname "$f")" == "stacks/$env" ]]; then
    echo "$f"
  elif [[ "$f" == "stacks/$env/"* || "$f" == stacks/common/* ]]; then
    grep -lF -- "/$(basename "$f")" "${all[@]}" || true
  fi
done | sort -u
