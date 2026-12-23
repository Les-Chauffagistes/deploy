#!/usr/bin/env bash
# Vérifie que les stacks déployés convergent, en parallèle.
#
# Usage: verify-stacks.sh <since_epoch> <stack>[:timeout] ...
#   since_epoch : heure (epoch) juste avant les `docker stack deploy` de ce run.
#
# Un service est OK quand il a ses replicas ET qu'aucun rollout lancé par ce
# run n'est parti en rollback/pause. Le nombre de replicas atteint sa cible
# bien avant la fin de la fenêtre update_config.monitor : on attend donc aussi
# que UpdateStatus sorte de "updating".
#
# UpdateStatus n'est remis à jour que par une nouvelle mise à jour : un
# `stack deploy` qui ne change pas la spec laisse en place le statut d'un
# rollout précédent, parfois vieux de plusieurs jours. Un statut démarré avant
# since_epoch n'est donc pas imputé à ce déploiement (simple avertissement).
#
# Le timeout passé en argument n'est qu'un plancher : il est relevé à
# monitor (max des services du stack) + STARTUP_MARGIN, car un rollout dure au
# moins le démarrage de la tâche (pull d'image, nœuds distants) puis la fenêtre
# monitor, et ce pour chaque nœud d'un service `global`.
#
# Un service dont les tâches de CE déploiement échouent 1 + restart_policy.max_attempts fois (FAIL_THRESHOLD si
# max_attempts est absent ou 0) est abandonné sans attendre le
# timeout : sans UpdateStatus (premier déploiement : Swarm n'en pose qu'à une mise à jour) ou avec un rollout
# encore en "updating", rien d'autre ne signalerait l'échec avant la fin du timeout.
#
# En cas d'échec, affiche les tâches récentes (colonne ERROR), les erreurs de tâches observées pendant la
# vérification et les logs du service depuis le déploiement. Swarm ne garde que 2 tâches par slot
# (task-history-limit) : la tâche qui a réellement échoué est purgée dès que le rollback démarre et ne figure
# plus dans `docker service ps`, d'où l'enregistrement des erreurs à chaque tour de boucle.
set -uo pipefail

SINCE=$1
shift
INTERVAL=5
STARTUP_MARGIN=120
FAIL_THRESHOLD=${FAIL_THRESHOLD:-3}

# Erreurs de tâches vues pendant la vérification, par "<service>|<id de tâche>" (propre à chaque sous-shell).
declare -A TASK_ERRORS=()
# Tâches en échec antérieures à ce run (historique d'un déploiement précédent) : ignorées.
declare -A OLD_TASKS=()

capture_task_errors() {
  local svc=$1 id name image node state err created
  while IFS='|' read -r id name image node state err; do
    [ -z "$id" ] && continue
    if [ -n "$err" ] || [[ "$state" == Rejected* || "$state" == Failed* ]]; then
      [ -n "${TASK_ERRORS["$svc|$id"]:-}" ] && continue
      [ -n "${OLD_TASKS["$svc|$id"]:-}" ] && continue
      # .Unix et pas `date -d` : GNU date rejette le format Go "... +0000 UTC".
      created=$(docker inspect "$id" --format '{{.CreatedAt.Unix}}' 2>/dev/null)
      [[ "$created" =~ ^[0-9]+$ ]] || created=$SINCE
      if [ "$created" -lt "$SINCE" ]; then
        OLD_TASKS["$svc|$id"]=1
        continue
      fi
      TASK_ERRORS["$svc|$id"]="$name ($image) sur $node : $state${err:+ — $err}"
    fi
  done < <(docker service ps "$svc" --no-trunc \
    --format '{{.ID}}|{{.Name}}|{{.Image}}|{{.Node}}|{{.CurrentState}}|{{.Error}}' 2>/dev/null)
}

diagnose() {
  local svc=$1 key shown=0
  capture_task_errors "$svc"
  echo "   ── Tâches récentes de $svc :"
  docker service ps "$svc" --no-trunc \
    --format 'table {{.Name}}\t{{.Image}}\t{{.Node}}\t{{.DesiredState}}\t{{.CurrentState}}\t{{.Error}}' 2>&1 \
    | head -8 | sed 's/^/   /'
  for key in "${!TASK_ERRORS[@]}"; do
    [[ "$key" == "$svc|"* ]] || continue
    if [ "$shown" -eq 0 ]; then
      echo "   ── Erreurs de tâches observées pendant la vérification (absentes de l'historique Swarm) :"
      shown=1
    fi
    echo "   ${TASK_ERRORS[$key]}"
  done
  echo "   ── Logs de $svc depuis le déploiement (50 dernières lignes) :"
  timeout 20 docker service logs --timestamps --no-trunc --since "$SINCE" --tail 50 "$svc" 2>&1 \
    | tail -50 | sed 's/^/   /'
}

verify_stack() {
  local ns=$1 timeout=$2 elapsed=0
  local -A warned=() failures_by=()

  echo "── Vérification stack: $ns (timeout ${timeout}s)"
  # Laisse à l'orchestrateur le temps d'enregistrer les mises à jour.
  sleep "$INTERVAL"

  local svc monitor_ns max_monitor=0 needed
  while read -r svc; do
    [ -z "$svc" ] && continue
    monitor_ns=$(docker service inspect "$svc" --format \
      '{{with .Spec.UpdateConfig}}{{json .Monitor}}{{end}}' 2>/dev/null)
    [[ "$monitor_ns" =~ ^[0-9]+$ ]] || continue
    [ $((monitor_ns / 1000000000)) -gt "$max_monitor" ] && max_monitor=$((monitor_ns / 1000000000))
  done < <(docker service ls --filter "label=com.docker.stack.namespace=$ns" --format '{{.Name}}')
  needed=$((max_monitor + STARTUP_MARGIN))
  if [ "$needed" -gt "$timeout" ]; then
    echo "  Timeout relevé à ${needed}s (monitor ${max_monitor}s + marge ${STARTUP_MARGIN}s)"
    timeout=$needed
  fi

  while :; do
    local key failures max_attempts threshold
    local bad="" crashing="" not_ready="" name replicas status state started

    # `_` absorbe le suffixe "(max N per node)" de max_replicas_per_node.
    while read -r name replicas _; do
      [ -z "$name" ] && continue
      [[ "$name" == *_migrator ]] && continue
      capture_task_errors "$name"

      # Tâches de ce déploiement en échec : inutile d'attendre le timeout.
      failures=0
      for key in "${!TASK_ERRORS[@]}"; do
        [[ "$key" == "$name|"* ]] && failures=$((failures + 1))
      done
      # Seuil = 1 tâche initiale + max_attempts redémarrages : Swarm a alors renoncé. max_attempts absent ou 0
      # (redémarrages illimités) : FAIL_THRESHOLD.
      max_attempts=$(docker service inspect "$name" --format \
        '{{with .Spec.TaskTemplate.RestartPolicy}}{{.MaxAttempts}}{{end}}' 2>/dev/null)
      if [[ "$max_attempts" =~ ^[0-9]+$ ]] && [ "$max_attempts" -gt 0 ]; then
        threshold=$((max_attempts + 1))
      else
        threshold=$FAIL_THRESHOLD
      fi
      failures_by[$name]=$failures
      [ "$failures" -ge "$threshold" ] && crashing="$crashing $name"

      # Pas "!=" : en start-first, l'ancienne tâche tourne encore pendant que
      # la nouvelle démarre (ex: 2/1), ce n'est pas un échec.
      [ "${replicas%%/*}" -lt "${replicas##*/}" ] && not_ready="$not_ready $name"

      status=$(docker service inspect "$name" --format \
        '{{if .UpdateStatus}}{{.UpdateStatus.State}}|{{with .UpdateStatus.StartedAt}}{{.Unix}}{{end}}{{end}}' 2>/dev/null)
      state=${status%%|*}
      started=${status#*|}

      if [ -n "$state" ] && [ "${started:-0}" -lt "$SINCE" ]; then
        if [[ "$state" =~ ^(rollback_started|rollback_completed|paused)$ ]] && [ -z "${warned[$name]:-}" ]; then
          warned[$name]="⚠️ $name : dernier rollout en état '$state' depuis le $(date -u -d "@$started" '+%F %T UTC'), antérieur à ce déploiement — ignoré"
        fi
        state=""
      fi

      case "$state" in
        rollback_started|rollback_completed|paused) bad="$bad $name" ;;
        updating) not_ready="$not_ready $name" ;;
      esac
    done < <(docker service ls \
      --filter "label=com.docker.stack.namespace=$ns" \
      --format '{{.Name}} {{.Replicas}}')

    # Un service déjà dans $bad est traité ci-dessous avec son UpdateStatus.
    local aborted=0
    for name in $crashing; do
      [[ " $bad " == *" $name "* ]] && continue
      echo "❌ $name : ${failures_by[$name]} tâches de ce déploiement ont échoué, abandon sans attendre le timeout"
      diagnose "$name"
      aborted=1
    done
    [ "$aborted" -eq 1 ] && [ -z "$bad" ] && return 1

    if [ -n "$bad" ]; then
      for name in $bad; do
        echo "❌ $name : rollout lancé par ce déploiement en échec — $(docker service inspect "$name" --format '{{.UpdateStatus.State}} : {{.UpdateStatus.Message}}' 2>/dev/null)"
        diagnose "$name"
      done
      return 1
    fi

    if [ -z "$not_ready" ]; then
      for w in "${warned[@]}"; do echo "$w"; done
      echo "✅ $ns convergé"
      return 0
    fi

    if [ "$elapsed" -ge "$timeout" ]; then
      echo "❌ Timeout — services non convergés dans $ns :$not_ready"
      for name in $not_ready; do diagnose "$name"; done
      return 1
    fi

    echo "  En attente :$not_ready (${elapsed}/${timeout}s)"
    sleep "$INTERVAL"
    elapsed=$((elapsed + INTERVAL))
  done
}

# Chaque stack avec update_config paye sa propre fenêtre "monitor" : on vérifie
# tous les stacks en parallèle, le temps total est le max, pas la somme.
LOGDIR=$(mktemp -d)
trap 'rm -rf "$LOGDIR"' EXIT
names=()
for arg in "$@"; do
  ns=${arg%%:*}
  to=${arg#*:}
  [ "$to" = "$arg" ] && to=120
  names+=("$ns")
  ( verify_stack "$ns" "$to" > "$LOGDIR/$ns.log" 2>&1; echo $? > "$LOGDIR/$ns.exit" ) &
done
wait

failed=()
for ns in "${names[@]}"; do
  if [ "$(cat "$LOGDIR/$ns.exit")" = "0" ]; then
    echo "::group::$ns"
    cat "$LOGDIR/$ns.log"
    echo "::endgroup::"
  else
    failed+=("$ns")
  fi
done

# Les échecs à la fin, hors groupe replié : c'est ce qu'on vient lire.
if [ ${#failed[@]} -gt 0 ]; then
  for ns in "${failed[@]}"; do
    echo ""
    echo "::error title=Stack non convergé::$ns"
    cat "$LOGDIR/$ns.log"
  done
  exit 1
fi

echo ""
echo "✅ Tous les stacks sont convergés"
