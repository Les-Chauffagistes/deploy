#!/usr/bin/env bash
# Attend que les images de notre registry référencées par les stack files passés en argument
# existent, avant de déployer. Évite une course où le merge vers main (ou le push sur develop) arrive
# avant la fin de la CI du tag qui construit l'image : Swarm répond alors « No such image » sur chaque
# nœud, la tâche n'a jamais de conteneur et la mise à jour part en rollback (voir le post-mortem du
# 2026-12-17, déploiement pool-api 1.1.3).
#
# Échoue (avant tout déploiement) si une image manque encore après WAIT_TIMEOUT secondes.
#
# Usage : wait-for-images.sh stacks/prod/pool-api.yml ...
# Env requis : REGISTRY_USER, REGISTRY_PASSWORD
# Env optionnel : WAIT_TIMEOUT (600 s), WAIT_INTERVAL (10 s), REGISTRY (172.16.0.3:5000)
set -uo pipefail

REGISTRY="${REGISTRY:-172.16.0.3:5000}"
TIMEOUT="${WAIT_TIMEOUT:-600}"
INTERVAL="${WAIT_INTERVAL:-10}"
AUTH="Authorization: Basic $(printf '%s:%s' "${REGISTRY_USER:-}" "${REGISTRY_PASSWORD:-}" | base64 -w0)"
ACCEPT="Accept: application/vnd.docker.distribution.manifest.v2+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.oci.image.index.v1+json"

mapfile -t images < <(grep -hoE "^\s*image:\s*${REGISTRY//./\\.}/[^[:space:]\"'#]+" "$@" \
  | sed -E 's/^\s*image:\s*//' | sort -u)
[ ${#images[@]} -eq 0 ] && { echo "Aucune image $REGISTRY à attendre"; exit 0; }

# 0 : l'image existe ; 1 : absente (404) ; 2 : registre injoignable ou refusé (ne pas confondre avec « absente »).
image_status() {
  local image=$1 path repo ref code
  path="${image#"$REGISTRY"/}"
  if [[ "$path" == *@* ]]; then
    repo="${path%%@*}"
    ref="${path#*@}"                 # référence par digest : nom@sha256:...
    repo="${repo%%:*}"
  elif [[ "$path" == *:* ]]; then
    repo="${path%%:*}"
    ref="${path#*:}"
  else
    repo="$path"
    ref="latest"
  fi
  code=$(curl -s -o /dev/null -w '%{http_code}' -I -H "$AUTH" -H "$ACCEPT" \
    "http://$REGISTRY/v2/$repo/manifests/$ref" 2>/dev/null)
  case "$code" in
    200) return 0 ;;
    404) return 1 ;;
    *) echo "  registre : HTTP ${code:-000} pour $image" >&2; return 2 ;;
  esac
}

elapsed=0
while :; do
  missing=()
  unreachable=()
  for image in "${images[@]}"; do
    image_status "$image"
    case $? in
      0) ;;
      1) missing+=("$image") ;;
      *) unreachable+=("$image") ;;
    esac
  done

  if [ ${#missing[@]} -eq 0 ] && [ ${#unreachable[@]} -eq 0 ]; then
    echo "✅ ${#images[@]} image(s) présente(s) dans le registre"
    exit 0
  fi

  if [ "$elapsed" -ge "$TIMEOUT" ]; then
    for image in "${missing[@]}"; do
      echo "::error title=Image absente du registre::$image — la CI du tag est-elle terminée ? (attendu ${TIMEOUT}s)"
    done
    for image in "${unreachable[@]}"; do
      echo "::error title=Registre injoignable::impossible de vérifier $image (voir le code HTTP ci-dessus)"
    done
    exit 1
  fi

  [ ${#missing[@]} -gt 0 ] && echo "  En attente de l'image :${missing[*]/#/ } (${elapsed}/${TIMEOUT}s)"
  [ ${#unreachable[@]} -gt 0 ] && echo "  Registre injoignable pour :${unreachable[*]/#/ } (${elapsed}/${TIMEOUT}s)"
  sleep "$INTERVAL"
  elapsed=$((elapsed + INTERVAL))
done
