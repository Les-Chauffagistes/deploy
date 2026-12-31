#!/usr/bin/env bash
# Écart entre staging et prod, service par service. Lecture seule.
#
#   scripts/release-status.sh                 tableau de tous les services
#   scripts/release-status.sh -v              + titres des commits à livrer
#   scripts/release-status.sh pool-site ...   seulement ces services, avec les commits
#
# Versions déployées : stacks de origin/develop (staging) et origin/main (prod).
# Historique : API GitHub via `gh` (les tags locaux ne sont pas utilisés).
#
# Colonne ÉCART : staging comparé à la version en prod (merges compris).
#   +N  commits en staging absents de la prod
#   -N  commits en prod absents du staging
# Colonne MAIN : le commit en staging est-il dans main ?

set -uo pipefail

ORG=Les-Chauffagistes
REGISTRY='172\.16\.0\.3:5000'

VERBOSE=0
ONLY=" "
for arg in "$@"; do
  case "$arg" in
    -v|--verbose) VERBOSE=1 ;;
    -h|--help) sed -n '2,/^$/s/^# \{0,1\}//p' "$0"; exit 0 ;;
    -*) echo "Option inconnue : $arg" >&2; exit 2 ;;
    *) ONLY="$ONLY$arg "; VERBOSE=1 ;;
  esac
done

command -v gh >/dev/null || { echo "gh est requis (brew install gh)" >&2; exit 1; }
gh auth status >/dev/null 2>&1 || { echo "gh n'est pas connecté : gh auth login" >&2; exit 1; }
cd "$(dirname "$0")/.." || exit 1

git fetch -q origin develop main ||
  echo "⚠️  git fetch impossible : les versions affichées peuvent être périmées" >&2
git diff --quiet origin/main -- stacks/prod ||
  echo "⚠️  stacks/prod local diffère de origin/main : le tableau montre origin/main" >&2

# Nom du repo GitHub quand il diffère du nom de l'image
repo_of() {
  case "$1" in
    miner-shop) echo Shop ;;
    *) echo "$1" ;;
  esac
}

# Première image du registre privé d'un stack : "nom:tag"
image_of() {
  git show "$1" 2>/dev/null | grep -m1 -E "image: *$REGISTRY/" | sed -E "s|.*$REGISTRY/||; s|[\"' ]*$||"
}

# gh écrit le corps d'une erreur sur stdout : ne rien afficher en cas d'échec
api() { local out; out=$(gh api "$@" 2>/dev/null) && printf '%s\n' "$out"; }

# compare <repo> <base> <head> → "statut ahead behind"
compare() {
  api "repos/$ORG/$1/compare/$2...$3?per_page=1" \
    --jq '"\(.status) \(.ahead_by) \(.behind_by)"'
}

# Nombre de fichiers hors CI apportés par <head> depuis <base>
app_files() {
  api "repos/$ORG/$1/compare/$2...$3" \
    --jq '[.files[].filename | select(startswith(".github/") | not)] | length'
}

# Titres des commits de <base>..<head>, sans les merges
titles() {
  api "repos/$ORG/$1/compare/$2...$3" \
    --jq '.commits[] | select(.parents | length < 2) | "\(.sha[0:7]) \(.commit.message | split("\n")[0])"'
}

row() { printf '%-26s %-16s %-10s %-22s %s\n' "$@"; }

row SERVICE PROD STAGING "ÉCART" MAIN

for file in $(git ls-tree --name-only origin/develop stacks/staging/ | grep '\.yml$'); do
  service=$(basename "$file" .yml)
  [[ "$ONLY" != " " && "$ONLY" != *" $service "* ]] && continue

  image=$(image_of "origin/develop:$file")
  [[ -z "$image" ]] && continue
  name=${image%%:*}
  staging=${image#*:}
  repo=$(repo_of "$name")
  prod=$(image_of "origin/main:stacks/prod/$service.yml")
  prod=${prod#*:}

  if [[ "$staging" != sha-* ]]; then
    row "$service" "${prod:--}" "${staging:0:10}" "non comparable" "?"
    continue
  fi
  sha=${staging#sha-}

  # Dans main si le commit est main lui-même ou l'un de ses ancêtres
  main="?"
  if read -r status ahead _ <<<"$(compare "$repo" main "$sha")" && [[ -n "$status" ]]; then
    case "$status" in
      identical|behind) main="oui" ;;
      *) main="NON (+$ahead)" ;;
    esac
  elif ! api "repos/$ORG/$repo/branches/main" --jq .name >/dev/null; then
    main="pas de main"
  fi

  gap="jamais en prod"
  base=""
  if [[ -n "$prod" ]]; then
    status="" ahead="" behind=""
    read -r status ahead behind <<<"$(compare "$repo" "v$prod" "$sha")"
    case "$status" in
      identical) gap="identique" ;;
      ahead)     gap="+$ahead"; base="v$prod" ;;
      behind)    gap="EN RETARD -$behind" ;;
      diverged)  gap="DIVERGÉ +$ahead -$behind"; base="v$prod" ;;
      *)         gap="erreur API" ;;
    esac
    if [[ "$status" == behind && "$(app_files "$repo" "$sha" "v$prod")" == 0 ]]; then
      gap="-$behind (CI seule)"
    fi
  fi

  row "$service" "${prod:--}" "$sha" "$gap" "$main"

  if [[ "$VERBOSE" == 1 && -n "$base" ]]; then
    titles "$repo" "$base" "$sha" | sed 's/^/      /'
  fi
done
