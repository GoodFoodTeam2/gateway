# CLAUDE.md

Contexte pour les assistants de code travaillant sur ce dépôt.

## Projet

**API Gateway** de GoodFood : Kong Gateway 3.9 open source (`kong:3.9.1`), en mode sans base
de données. Toute la configuration est dans [`kong.yml`](kong.yml) ; lancement, routes et
réseau : [README.md](README.md). Fait : SCRUM-108 (routage, CORS), SCRUM-109 (jetons, rôles,
limitation de débit, journalisation), SCRUM-127 (métriques, alertes), SCRUM-126 (résilience), SCRUM-110 (Event Bus commun et
catalogue des événements, [`docs/EVENTS.md`](docs/EVENTS.md)), SCRUM-111 (fiabilité, supervision du bus). Format des jetons fixé par l'Auth (SCRUM-93) : JWT HS256,
`iss` `GoodFood.Auth`, `aud` `GoodFood.Services`, `sub`, `role` (`Client`, `Franchise`, `Admin`,
`Courier`, `InternalService`), `restaurant_id` pour un franchisé.

- Un préfixe par microservice, retiré avant de transmettre (`strip_path: true`) :
  `/delivery/v1/health` → `delivery:3002/v1/health`. Les microservices ne changent pas leurs routes.
- Microservices joints par leur alias sur le réseau Docker partagé `goodfood`, sur le port
  interne du conteneur.
- CORS géré uniquement ici, jamais dans les microservices.
- Routes sensibles : une route d'écriture dédiée (`methods`), prioritaire sur la route
  générale du service, qui porte ses plugins (`rate-limiting` par IP pour l'Auth, par
  utilisateur avec `limit_by: header` / `X-GoodFood-User-Id` pour la Commande). Les lectures
  restent sur la route générale.
- Priorité des routes (routeur `traditional_compatible`) : une route avec `methods` passe
  avant une route sans `methods`, quelle que soit la longueur du chemin ; à nombre de critères
  égal, une expression régulière passe avant un préfixe, puis le préfixe le plus long. Une
  partie protégée d'un service dont le parent a une route d'écriture a donc aussi sa route
  d'écriture (`auth-admin-writes`, `order-back-office-writes`).
- Jetons : plugins `jwt` (signature, `iss`, `exp`) puis `goodfood-jwt-claims` (plugin maison,
  `plugins/kong/plugins/`, priorité 1100 : audience, `sub`, rôle, en-tête interne
  `X-GoodFood-User-Id`), à la portée du service Kong (ancres YAML `*jwt`, `*any_role`,
  `*franchise_or_admin`). `X-GoodFood-User-Id` est retiré par le `request-transformer` global
  (priorité 801, après `rate-limiting` 910) : ne jamais s'en servir ailleurs que pour la limite.
- Partie protégée d'un service (back-office, administration) : service Kong dédié dont l'URL
  remet le chemin retiré par `strip_path`. Chemins en expression régulière insensible à la
  casse après le préfixe (`~/catalogue/(?i:v1/back-office)(/|$)`) pour les services ASP.NET
  Core et NestJS, qui ignorent la casse. Tester chaque méthode, la casse et les chemins
  détournés dans `tests/smoke.sh`.
- Clé de vérification des jetons (HS256, secret partagé avec l'Auth) : jamais dans `kong.yml`.
  `scripts/start-kong.sh` ajoute le consommateur `goodfood-auth` à une copie de `kong.yml` au
  démarrage, depuis `JWT_SIGNING_KEY` (`.env`). `kong.yml` ne doit pas déclarer de `consumers`.
- Sous-ensemble d'un service avec un autre seuil : service Kong dédié dont l'URL remet le
  chemin retiré par `strip_path` (`http://order:3000/v1/cart`), chemins `~/order/v1/cart$` et
  `/order/v1/cart/` (pas `/order/v1/cartx`). Modèle : `order-cart` (120 écritures par minute,
  compteur séparé de `order-writes`). Il reprend les plugins de jetons du service `order` :
  tout plugin ajouté à l'un doit l'être à l'autre.
- Webhooks (appelés par un prestataire, sans jeton) et santé des services protégés : service
  Kong dédié avec un chemin exact (`~/order/v1/payments/webhook$`, `~/order/v1/health$`), sans
  plugin de jeton ni limite de débit. Modèles : `order-payment-webhook`, `order-health`.
- Journal JSON (`file-log`, sortie standard) : tout en-tête sensible ajouté (jeton, cookie,
  clé) doit être retiré dans `custom_fields_by_lua` et vérifié dans `tests/smoke.sh`.
- Dans `tests/smoke.sh`, pas de `printf ... | grep -q` ni de `| head` : avec `pipefail`, un
  SIGPIPE fait échouer le pipeline même si la ligne est trouvée. Utiliser `grep ... <<<"$texte"`.
- Dans `tests/smoke.sh`, jamais d'accolade JSON écrite dans un `"$(...)"` : bash 3.2 (macOS) y
  fait une expansion d'accolades et tronque le jeton. Passer par `sign_claims` / `json_base64url`,
  qui ajoutent les accolades. Chaque jeton refusé est vérifié avec son motif (`expect_rejected`).
- Métriques : plugin `prometheus` global, port d'état `8100` interne (jamais publié ni
  routé par le proxy), sans `per_consumer`. Prometheus et alertes dans `monitoring/`
  (`prom/prometheus:v3.5.0`), vérifiés par `promtool` en CI.
- Résilience (SCRUM-126) : chaque microservice est un `upstream` (`<nom>-upstream`, avec
  `host_header` = nom du microservice) avec santé active (`/v1/health`, TCP pour l'Auth et le
  Catalogue) et passive (connexion et délais seulement, jamais les 5xx). Jamais de santé
  passive sans santé active : sans API d'administration, une cible écartée ne reviendrait
  pas. Tout service Kong pointe vers l'upstream (`http://order-upstream/v1/cart`) et reprend
  les délais par fusion YAML (`<<: *resilience`, `*resilience_order` pour la Commande). Kong
  ne renvoie jamais un POST/PUT/PATCH/DELETE après un délai dépassé (vérifié sur 3.9.1).
- Cache (SCRUM-126) : `proxy-cache` (mémoire, 30 s) sur le seul service `catalogue` (GET
  publics, identiques pour tous). Jamais sur une route dont la réponse dépend du jeton
  (back-office, Commande...) : la clé n'inclut pas l'utilisateur. Santé du Catalogue sur un
  service sans cache (`catalogue-health`).
- API d'administration désactivée : la configuration ne change que par `kong.yml`.
- Event Bus (SCRUM-110) : service `event-bus` (`rabbitmq:4.2.1-management-alpine`), alias
  `event-bus` sur `goodfood` (jamais `rabbitmq` : chaque service garde son RabbitMQ `rabbitmq`
  pour travailler seul), ports hôte 5670 / 15670. Pas de fichier de définitions : il
  supprimerait l'utilisateur par défaut ; chaque service déclare lui-même `goodfood.events`
  et ses files. `docs/EVENTS.md` est le contrat commun : tout nouvel événement, champ ou
  consommateur y est décrit avant d'être codé dans les services. Vérifié par
  `tests/event-bus.sh` (API HTTP de gestion, curl).
- Supervision du bus (SCRUM-111) : job Prometheus `event-bus` sur `/metrics/detailed`
  (familles `queue_coarse_metrics`, `queue_consumer_count`), port 15692 jamais publié. Alertes
  du groupe `goodfood-event-bus` testées par `promtool test rules monitoring/alerts.test.yml`
  (annotations comprises) ; toute alerte ajoutée a son test. Noms des métriques vérifiés sur
  un vrai RabbitMQ par `tests/event-bus.sh`.
- Les microservices vérifient encore eux-mêmes les jetons et les droits fins (un client ne
  voit que ses données, un franchisé que son restaurant) : Kong ne remplace pas ces contrôles.

## Règles de travail

- Gitflow strict (voir [CONTRIBUTING.md](CONTRIBUTING.md)) : partir de `develop`, créer
  `feature/<ticket>-<sujet>`, ouvrir une PR vers `develop`. Ne jamais commiter sur `main` ou `develop`.
- Commits au format Conventional Commits, en français, avec la référence Jira.
- Documentation et messages en français.
- Avant de proposer une PR, lancer les vérifications de la CI (`.github/workflows/workflow.yml`) :
  validation de `kong.yml` (`kong config parse`), ShellCheck sur `tests/smoke.sh` et
  `tests/event-bus.sh`, puis `./tests/smoke.sh` et `./tests/event-bus.sh`. Ne jamais présenter un changement comme terminé sans les avoir lancées
  et en avoir lu le résultat.
- Toute route ou tout plugin ajouté s'accompagne de vérifications dans `tests/smoke.sh`
  (cas nominal et cas refusé). Ne jamais supprimer ni affaiblir une vérification pour faire
  passer la CI.
- Uniquement les plugins de Kong open source (pas `openid-connect`, `jwt-signer`... réservés
  à Kong Enterprise), plus le plugin maison `goodfood-jwt-claims`. Préférer un plugin open
  source existant à du code maison.
- Versions d'images figées (`kong:3.9.1`, `traefik/whoami:v1.11.0`,
  `rabbitmq:4.2.1-management-alpine`), jamais `latest`.
- Aucun secret dans le dépôt ; logs sans données personnelles ni jetons (ENF-05).
- Un changement de préfixe ou de route casse les fronts : le signaler.
- Fiches d'intégration des repos (`docs/integration/`) : les mettre à jour dans la même PR
  que tout changement de `kong.yml` ou de port qui les concerne (route, limite, webhook, CORS).
