# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repo is

Dépôt d'orchestration Docker Swarm de l'organisation Les Chauffagistes. Il ne contient pas de code applicatif — uniquement des stack files Docker Compose et des workflows CI/CD.

## Architecture Swarm

### Nœuds

| Label | Machine | Rôle |
|---|---|---|
| `node.labels.ingress == true` | VPS | Point d'entrée Traefik (ports 80/443) |
| `node.labels.chauffagistes.host == hugo` | iMac (172.16.0.3), 4 CPU / 8 Go RAM | Workloads, registry privé, héberge le staging (faible activité) — cible par défaut pour tout nouveau déploiement |
| `node.labels.chauffagistes.host == vps` | VPS | Workloads VPS |
| `node.labels.chauffagistes.host == itrider` | itrider, 4 CPU / 8 Go RAM | Workloads — capacité supplémentaire si besoin d'étaler |

### Réseaux

- **`traefik-public-v2`** (externe) — réseau sur lequel Traefik route le trafic. Tout service exposé via Traefik **doit** y être attaché.
- **`chauffagistes-net-v2`** (externe) — communication inter-services (DNS Swarm entre stacks).
- **`<service>-<env>-internal`** (overlay interne) — réseau isolé pour la communication app ↔ db au sein d'un même stack. La db n'est jamais sur `chauffagistes-net-v2`, sauf les nœuds Patroni du cluster HA partagé, qui doivent y être pour joindre etcd et Garage — voir [Haute disponibilité Postgres](#haute-disponibilité-postgres-patroni--etcd).
- **`pg-<env>`** (overlay interne, créé par le stack `pg-ha-<env>`) — accès des applis au cluster Postgres HA via `pg-ha-<env>_haproxy`.

## Organisation des stacks

```
stacks/
  core/       # Traefik, registry Docker privé, YouTrack — déployés en stack unique "core"
  staging/    # Un fichier par service, déployé depuis la branche develop
  prod/       # Un fichier par service, déployé depuis la branche main
  common/     # Fichiers de config identiques entre staging et prod (jamais un stack),
              # référencés en ../common/<fichier> — ex: entrypoint et config Patroni,
              # config HAProxy de pg-ha. Y toucher redéploie les deux environnements.
  debug/      # Outils ponctuels, jamais déployés par la CI
```

## Configs Swarm : toujours bumper la version

Les configs Docker sont **immuables**. Toute modification du contenu d'un fichier référencé dans
`configs:` d'un stack (règles Prometheus/Loki, config Promtail/Alertmanager, dashboards Grafana,
entrypoints/HAProxy/Patroni de `stacks/common/`, scripts...) **exige d'incrémenter le suffixe `_vN`
du nom de la config** dans le fichier de stack, sinon `docker stack deploy` échoue
(« config changed, cannot update »).

- Le nom est dans le bloc `configs:` en bas du stack (`name: prometheus_rules_v16` ou clé
  `loki_rules_v7:`). La clé du service (`source:`) doit suivre si elle porte le nom versionné.
- Repérer toutes les configs concernées : `grep -rnE "_v[0-9]+" stacks/`.
- Un fichier de `stacks/common/` est partagé : bumper la config dans **staging et prod**.
- **Checklist** : après avoir édité un fichier de config (`*.rules.yaml`, `*.config.yaml`, `*.cfg`,
  `*.sh`, JSON de dashboard...), ouvrir le stack qui le référence et bumper la version avant de
  committer.

## Conventions de nommage

### Stacks Swarm

La pipeline dérive le nom du stack depuis le nom du fichier suffixé de l'environnement :

```
stacks/staging/pool-site.yml  →  stack "pool-site-staging"
stacks/prod/pool-site.yml     →  stack "pool-site-prod"
stacks/core/*.yml             →  stack "core" (tous les fichiers core sont mergés)
```

### DNS inter-services (Swarm)

Deux cas distincts selon que les services sont dans le même stack ou non :

**Intra-stack** (ex: app → db dans le même fichier yml) → nom court du service :
```
# DB dans le même stack
DB_HOST: db
```

**Inter-stack** (via `chauffagistes-net-v2`, vers un service d'un autre stack) → format `<stack>_<service>` :
```
# App de auth-service-back depuis un autre stack
AUTH_SERVICE_URL: auth-service-back-staging_app:8080/auth
```

### Secrets

Format : `<service_snake_case>_<env>_<type>` — ex : `pool_site_staging_db_password`, `coins_staging_api_key`.

Les secrets sont créés manuellement sur le manager Swarm et ne transitent jamais par Git :

```bash
printf "valeur" | docker secret create pool_site_staging_db_password -
```

### Images

- Staging : tag `sha-<7chars>` (ex: `sha-52acb7a`)
- Prod : tag semver obligatoire (ex: `1.2.3`) — la CI bloque les SHA en prod
- Registry privé : `172.16.0.3:5000/<service>:<tag>` (toujours ce registre, pas ghcr.io)

## CI/CD

### `build.yml` — workflow réutilisable

Appelé depuis les repos des services applicatifs. Construit et pousse l'image sur `172.16.0.3:5000`. Tourne sur le runner `[self-hosted, worker]`.

```yaml
uses: chauffagistes/chauffagistes-orchestration/.github/workflows/build.yml@main
with:
  service-name: mon-service
  build-target: runner   # optionnel, pour multi-stage
secrets:
  REGISTRY_USER: ${{ secrets.REGISTRY_USER }}
  REGISTRY_PASSWORD: ${{ secrets.REGISTRY_PASSWORD }}
```

### `deploy.yml` — déploiement automatique

Déclenché sur push `develop` (staging) et `main` (prod). Un seul run à la fois par environnement
(`concurrency`). Étapes :

1. **Détection** — diff depuis le dernier déploiement réussi de l'environnement (tag git
   `deployed-staging` / `deployed-prod`, déplacé en fin de run réussi). Un run en échec ne bouge
   pas le tag : ses changements sont repris au suivant. Tag absent → tout est redéployé.
2. **Guard** (prod uniquement) — vérifie qu'aucune image dans `stacks/prod/` ne porte un tag `sha-` ou `branch-`
3. **Sélection** (`.github/scripts/select-stacks.sh`) — seuls les stacks modifiés sont déployés : un
   stack file modifié, ou un stack qui référence un fichier de config modifié (`file: ./x`,
   `file: ../common/x`). `workflow_dispatch` avec `force_deploy` redéploie tout l'environnement.
4. **Deploy core** — si `stacks/core/` a changé : `docker stack deploy` de tous les fichiers `stacks/core/*.yml` sous le nom `core`
5. **Pre-pull** (prod uniquement) — `.github/scripts/prepull-images.sh` fait télécharger les images des stacks sélectionnés sur tous les nœuds `workload == true` (un service Swarm `global` par image, pas `global-job` : Swarm recrée en boucle les tâches d'un job terminé), pour qu'un nœud puisse reprendre les services d'un autre même si le registry est injoignable. Non bloquant
6. **Deploy services** — nom du stack = `<fichier>-<env>`. Un stack en échec n'empêche pas de déployer les suivants
7. **Verify convergence** (`.github/scripts/verify-stacks.sh`) — attend les replicas cibles et la fin
   des rollouts (timeout 120s, 180s pour core). Un `UpdateStatus` démarré avant ce run (rollback
   d'un déploiement précédent, que Swarm garde tant qu'aucune mise à jour ne le remplace) n'est
   qu'un avertissement. En cas d'échec, affiche `docker service ps` (colonne ERROR) et les logs
   du service depuis le déploiement.
8. **Prune** des anciennes images, après la vérification (l'image N-1 doit rester dispo pendant le rollout)

## Ajouter un nouveau service

1. Choisir le template dans `_templates/` selon le besoin (avec/sans DB, exposé ou non)
2. Copier en `stacks/staging/<service>.yml` et `stacks/prod/<service>.yml`
3. Remplacer `MY-SERVICE` (kebab-case) et `MY_SERVICE` (snake_case) partout
4. Créer les secrets sur le manager Swarm
5. Ajouter le workflow `build.yml` dans le repo du service
6. Committer — la CI déploie automatiquement

## Haute disponibilité Postgres (Patroni + etcd)

Un cluster Postgres HA **partagé par environnement** (`stacks/<env>/pg-ha.yml` → stack
`pg-ha-<env>`), qui héberge une base + un rôle par microservice. Remplace à terme les db pinnées
du template `with-db` (migration en cours, staging d'abord).

- `db1` (hugo) / `db2` (itrider) : Patroni + `timescaledb-ha:pg17`, un par domicile. Si un nœud
  tombe, l'autre prend le primaire.
- DCS : cluster etcd partagé `etcd-dcs-<env>` (3 membres : hugo, vps, itrider ; le VPS départage).
  `failsafe_mode` garde le primaire en écriture si etcd perd son quorum.
- `haproxy` (2 réplicas, un par nœud workload) route vers le primaire (`GET /primary` sur l'API
  Patroni). Les applis rejoignent le réseau externe `pg-<env>` avec `DB_HOST: pg-ha-<env>_haproxy`.
- DataGrip : port publié par HAProxy sur hugo et itrider (5451 en staging), utilisateur `postgres`.
- API REST Patroni : les endpoints qui modifient l'état (switchover, restart...) exigent
  l'utilisateur `patroni` + le secret `pg_ha_<env>_restapi_password`.

Mesuré en staging : bascule planifiée ~8 s de coupure d'écriture, arrêt propre d'un nœud ~10 s,
crash brutal du primaire ~40 s (expiration du verrou etcd, `ttl: 30`), perte du quorum etcd 0 s.

### Sauvegardes

barman-cloud vers Garage (bucket `pg-<env>`, endpoint `http://garage:3900`) : archivage WAL en
continu + sauvegarde complète quotidienne lancée par le primaire du moment (`stacks/common/pg-ha-entrypoint.sh`),
avec rétention. Restauration à un instant donné validée en staging (avant sa suppression). **Prod
uniquement** : le staging n'a plus de sauvegardes (économie de ~39 Go sur le VPS backup) ; elles ne sont
actives que si `BARMAN_DEST` est défini dans l'env du stack (ni boucle de sauvegarde, ni `restore_command`,
et l'`archive_command` de `pg-ha-patroni.yaml` ne fait rien). Alertes Loki `PgBackupFailed`,
`PgWalArchiveFailed`.

pgBackRest (aussi présent dans l'image) n'est pas utilisé : il n'accepte que du S3 en HTTPS, Garage
est en HTTP sur le réseau interne.

### Pièges

- **Healthcheck et DNS** : Swarm ne publie une tâche dans son DNS (et son VIP) qu'une fois son
  healthcheck `healthy`. Un service qui découvre ses pairs par DNS ne doit pas avoir un healthcheck
  qui dépend de ces pairs (deadlock au bootstrap : c'est pour ça qu'etcd n'en a pas), ni un
  healthcheck qui échoue pendant une phase longue normale. Patroni utilise donc `/liveness`, pas
  `/health` (qui échoue pendant la copie initiale d'un replica).
- **HAProxy** : résout `db1`/`db2` en continu via le DNS Swarm (`resolvers`), et démarre ses
  serveurs `init-state down` (HAProxy ≥ 3.1) pour ne jamais router vers un replica avant le premier
  check.
- **Mise à jour simultanée** : un `docker stack deploy` qui modifie `db1` **et** `db2` (ex. un fichier de
  `stacks/common/`) les redémarre en même temps → coupure complète le
  temps du redémarrage. En prod, passer ces changements hors des heures actives.
- **Retour de l'ancien primaire** : la réplication est asynchrone, donc après une bascule l'ancien
  primaire a divergé et doit faire un `pg_rewind`. Il lui faut joindre le nouveau primaire et
  relire son WAL jusqu'au dernier checkpoint commun : d'où `wal_keep_size` (patroni.yaml) et le
  `restore_command` barman-cloud posé dans `postgresql.base.conf` par l'entrypoint (Patroni n'écrit
  `restore_command` que sur un replica). Sinon : `pg_rewind: could not find previous WAL record`,
  puis `requested timeline N is not a child of this server's history` en boucle ; réparer par un
  reinit (`POST /reinitialize` sur l'API REST du nœud, copie complète).
- **Adresses Patroni** : `db1-pg` / `db2-pg`, des alias qui n'existent que sur le réseau `pg-<env>`.
  Le nom `pg-ha-<env>_dbN` résout aussi vers le VIP de `chauffagistes-net-v2` (overlay chiffré IPsec),
  dont le lien entre les deux nœuds workload a déjà cassé pendant 38 h.
- **`bootstrap.dcs`** n'est lu qu'à la création du cluster : un paramètre Postgres ajouté là n'atteint
  pas un cluster existant. Le mettre dans `postgresql.parameters` (local).
- **Fichiers annexes** : la CI déploie chaque `stacks/<env>/*.yml` comme un stack. Les fichiers de
  config d'un stack doivent donc être en `.yaml`, `.cfg`, `.sh`...
- **botocore** (barman-cloud) rejette les hôtes contenant `_` : d'où l'alias réseau `garage` pour
  `core_garage`.
- **Volumes** : les données etcd/Patroni survivent à `docker stack rm`. Un membre qui a bootstrappé
  avec une mauvaise config réutilise cet état : après un fix de config qui ne converge pas, vider
  les volumes.

## Monitoring

Stack d'observabilité dans `stacks/core/` : Prometheus (métriques, service discovery Swarm natif
via `dockerswarm_sd_configs`) + Loki/Promtail (logs) + Alertmanager (routage Discord, avec le sidecar
`alertmanager-discord` qui reformate le webhook générique "slack" au format Discord) + Grafana
(dashboards + Explore). `node-exporter` et `cadvisor` tournent en `mode: global` sur tous les nœuds.

### Secrets requis

```bash
# Sur le manager, une seule fois
printf "<mot de passe fort>" | docker secret create core_grafana_admin_password -
```

`alertmanager-discord` tourne sur une image `FROM scratch` (pas de shell dedans) : impossible d'y
injecter un secret Docker via le wrapper `sh -c export $(cat ...)` utilisé ailleurs. Le webhook
Discord est donc passé en flag CLI (`-webhook.url=${DISCORD_WEBHOOK_URL}`) interpolé par Compose au
moment du `docker stack deploy`, exactement comme `TRAEFIK_DASHBOARD_AUTH` pour Traefik — c'est un
**secret d'environnement GitHub Actions** (`DISCORD_WEBHOOK_URL`, environnements `Staging` et
`Production`), pas un secret Docker Swarm :

```bash
gh secret set DISCORD_WEBHOOK_URL -R Les-Chauffagistes/deploy --env staging
gh secret set DISCORD_WEBHOOK_URL -R Les-Chauffagistes/deploy --env production
```

### Faire remonter les métriques d'un microservice

Ajouter ces labels Swarm dans `deploy.labels` du service (comme pour Traefik) :

```yaml
labels:
  - "prometheus.scrape=true"
  - "prometheus.port=8086"
  # - "prometheus.path=/metrics"  # optionnel, défaut /metrics
```

Prometheus le détecte automatiquement au prochain cycle de service discovery, pas besoin de toucher
`stacks/core/prometheus.config.yml`.

### Alertes déjà en place

- `ContainerRestartLoop` / `ServiceReplicasDown` (Prometheus, cAdvisor + `up`)
- `ContainerMemoryNearLimit` / `NodeDiskSpaceLow` (Prometheus, node-exporter/cAdvisor)
- `PgBackupFailed` / `PgWalArchiveFailed` (Loki ruler, logs des clusters pg-ha)

Pas d'alerte sur le volume de logs WARN/ERROR/CRIT : elle ne remontait que du bruit de bots
(404 de scan) et les conteneurs unhealthy sont déjà couverts par `ServiceReplicasDown`.

Toutes routées vers Discord via Alertmanager. Ajouter une règle : éditer
`stacks/core/prometheus.rules.yaml` (métriques) ou `stacks/core/loki.rules.yaml` (logs).

### Logs JSON

Les 5 services Python (loguru, `src/modules/logger/logger.py`) émettent leur sortie stdout en JSON
(`serialize=True`) plutôt qu'en texte colorisé : une exception = une ligne = un événement, stack
trace incluse dans le champ `record.exception`.

Promtail (`stacks/core/promtail.config.yaml`) parse cette sortie JSON pour en extraire le niveau et
le poser en label Loki `level`, utile pour filtrer dans Grafana/Loki (plus aucune alerte ne s'appuie
dessus). Les apps Next.js (`console.*` brut) n'ont pas ce label.

Migration en cours vers le wrapper commun `chauff-cmn` (`chauff_cmn.logging`), qui remplace le
module maison dupliqué dans les 5 services. Le module maison produit un JSON imbriqué
(`record.level.name`), `chauff-cmn` produit un JSON plat (`level` à la racine). Promtail extrait les
deux formats en parallèle le temps que tous les services migrent (voir commentaire dans
`promtail.config.yaml`).

## Traefik

- Tourne exclusivement sur le nœud `ingress` (VPS)
- Route uniquement vers les services sur `traefik-public-v2` (`--providers.swarm.network=traefik-public-v2`)
- Les labels Traefik se mettent dans `deploy.labels` (pas dans `labels` racine) pour être lus par Swarm
- TLS via Let's Encrypt (resolver `letsencrypt`, challenge HTTP)
- Toutes les requêtes HTTP sont redirigées vers HTTPS automatiquement
