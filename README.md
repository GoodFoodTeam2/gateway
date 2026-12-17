# GoodFood — API Gateway (Kong)

Point d'entrée unique des clients GoodFood (application web, administration web, application
mobile) vers les microservices. Les clients ne connaissent que l'adresse de Kong, jamais
celle des microservices (SCRUM-108, exigences ENF-04 et ENF-08).

> Conventions de branches, commits et PR : voir [CONTRIBUTING.md](CONTRIBUTING.md).

> **Événements entre microservices** : RabbitMQ commun (service `event-bus`), conventions et
> catalogue des événements dans [docs/EVENTS.md](docs/EVENTS.md).

> **Intégrer un repo à Kong** : une fiche par repo dans [docs/integration/](docs/integration/README.md)
> (syntaxe des routes, réseau Docker, ports, en-têtes, limite de débit), à copier dans le repo
> concerné sous `docs/API-GATEWAY.md`.

Fait : routage vers chaque microservice et CORS (SCRUM-108) ; vérification des jetons, routes
d'administration réservées aux rôles autorisés, limitation de débit et journalisation des
requêtes (SCRUM-109) ; métriques et alertes (SCRUM-127) ; délais, nouvelle tentative et santé
des microservices (SCRUM-126) ; Event Bus commun et catalogue des événements (SCRUM-110) ;
fiabilité des échanges asynchrones et supervision du bus (SCRUM-111). Reste avant la production : domaines du CORS, adresse IP réelle derrière
un répartiteur de charge, seuils issus des tests de charge (voir [Limite de débit](#limite-de-débit)).

## Stack

| Élément        | Choix                                                       |
| -------------- | ----------------------------------------------------------- |
| API Gateway    | Kong Gateway 3.9 (open source), image `kong:3.9.1`          |
| Configuration  | Déclarative, sans base de données : [`kong.yml`](kong.yml)  |
| Jetons         | Plugin `jwt` de Kong + plugin maison [`goodfood-jwt-claims`](plugins/kong/plugins/goodfood-jwt-claims/handler.lua) (audience, rôle) |
| Démarrage      | [`scripts/start-kong.sh`](scripts/start-kong.sh) : ajoute la clé de vérification des jetons, lue dans `.env` |
| Event Bus      | RabbitMQ 4.2 (`rabbitmq:4.2.1-management-alpine`), exchange `goodfood.events` : [docs/EVENTS.md](docs/EVENTS.md) |
| Environnement  | Docker Compose, réseau partagé `goodfood`                   |
| Tests          | Script de bout en bout [`tests/smoke.sh`](tests/smoke.sh) (curl, openssl) |
| CI             | GitHub Actions : validation de `kong.yml`, ShellCheck, tests |

## Routes

Chaque microservice est exposé sous un préfixe, **retiré** par Kong avant de transmettre la
requête : les microservices gardent leurs routes (`/v1/...`, `/api/...` pour l'Auth) sans
rien changer.

| Préfixe       | Microservice           | Adresse sur le réseau `goodfood` | Exemple                                                     |
| ------------- | ---------------------- | -------------------------------- | ----------------------------------------------------------- |
| `/auth/`      | Authentification (C#)  | `auth:8080`                      | `/auth/api/auth/login` → `auth:8080/api/auth/login`         |
| `/catalogue/` | Catalogue (NestJS)     | `catalogue:3000`                 | `/catalogue/v1/restaurants/:id` → `catalogue:3000/v1/restaurants/:id` |
| `/order/`     | Commande (NestJS)      | `order:3000`                     | `/order/v1/...` → `order:3000/v1/...`                       |
| `/delivery/`  | Livraison (Rust)       | `delivery:3002`                  | `/delivery/v1/health` → `delivery:3002/v1/health`           |
| `/reporting/` | Reporting Data (C#)    | `reporting:8080` (à confirmer)   | —                                                           |

- Pourquoi un préfixe par service : tous les microservices exposent `/v1/...` et certains
  chemins se recoupent (`/v1/restaurants/...` dans le Catalogue et la Livraison,
  `/v1/orders/...` dans la Commande et la Livraison). Un préfixe évite des règles de routage
  fragiles, et un microservice peut ajouter une route sans toucher à Kong.
- Une requête sans préfixe connu reçoit un `404` de Kong (`no Route matched with those values`).
- Kong transmet tel quel l'en-tête `Authorization` (les microservices vérifient encore le
  jeton eux-mêmes) et ajoute les en-têtes `X-Forwarded-*`. `X-Forwarded-Prefix` vaut le chemin
  retiré par Kong, plus long que le préfixe sur les routes dédiées (`/order/v1/cart/`...) : les
  services utilisent leur préfixe public fixe (`/order/`) pour construire une URL absolue.
- Microservice arrêté ou injoignable : Kong répond `502` ou `503`.

## Jetons et rôles

Les routes protégées exigent un jeton du service Auth dans l'en-tête
`Authorization: Bearer <jeton>` : JWT signé en **HS256** avec la clé partagée de l'Auth
(`JWT_SIGNING_KEY`), émetteur `iss = GoodFood.Auth`, audience `aud = GoodFood.Services`,
claims `sub` (identifiant de l'utilisateur) et `role` (`Client`, `Franchise`, `Admin`,
`Courier`, `InternalService`). Contrat fixé par l'Auth (SCRUM-93, README du repo `auth`).

| Chemin                                            | Accès                                   |
| ------------------------------------------------- | --------------------------------------- |
| `/auth/api/admin/...`                             | `Admin`                                 |
| `/auth/...` (inscription, connexion, renouvellement, mot de passe) | public                 |
| `/catalogue/v1/back-office/...`                   | `Franchise`, `Admin`                    |
| `/catalogue/...` (restaurants, carte)             | public                                  |
| `/order/v1/back-office/...`                       | `Franchise`, `Admin`                    |
| `/order/...` (panier, commandes, paiement)        | utilisateur connecté (tout rôle)        |
| `/order/v1/health`, `POST /order/v1/payments/webhook` | public (webhook : signature Stripe) |
| `/delivery/v1/back-office/...`                    | `Franchise`, `Admin`                    |
| `/delivery/v1/deliveries/available`, `/delivery/v1/deliveries/mine` | `Courier` |
| `/delivery/v1/deliveries/...`, `/delivery/v1/orders/...` | utilisateur connecté (tout rôle) |
| `/delivery/...` (santé, créneaux de livraison)    | public                                  |
| `/reporting/...`                                  | `Franchise`, `Admin`                    |
| `/reporting/v1/health`                            | public                                  |

Sur une route protégée, trois plugins s'enchaînent :

1. `jwt` (Kong) : signature, émetteur et expiration (`exp`). Jeton absent, mal formé, signé
   avec une autre clé ou un autre algorithme, expiré : `401`. Le jeton n'est lu que dans
   `Authorization` (pas dans l'URL ni dans un cookie).
2. `goodfood-jwt-claims` (plugin maison, [`plugins/`](plugins/kong/plugins/goodfood-jwt-claims/handler.lua)) :
   audience et sujet (`401`), puis rôle (`403`). Le plugin `jwt` open source ne vérifie ni
   l'un ni l'autre. Il écrit aussi `sub` dans l'en-tête interne `X-GoodFood-User-Id`, pour la
   limite de débit par utilisateur.
3. `rate-limiting` sur les routes d'écriture limitées. L'en-tête `X-GoodFood-User-Id` est
   ensuite retiré (`request-transformer` global) : un microservice ne le reçoit jamais, même
   envoyé par un client.

Kong répond donc `401` avant `403`, et `403` avant `429` : un jeton refusé ne consomme pas la
limite de débit. Les corps d'erreur : `{"message":"Unauthorized"}`, `{"message":"Invalid
signature"}`, `{"exp":"token expired"}`... (plugin `jwt`), `{"message":"Invalid audience",
"request_id":"..."}` ou `{"message":"Forbidden","request_id":"..."}` (plugin maison).

- **Clé de vérification** : secret partagé avec l'Auth (HS256), dans `.env` (`JWT_SIGNING_KEY`,
  même valeur que dans le repo `auth`), jamais dans le dépôt. Le plugin `jwt` ne sait pas lire
  une variable d'environnement : [`scripts/start-kong.sh`](scripts/start-kong.sh) ajoute au
  démarrage le consommateur `goodfood-auth` qui porte la clé à une copie de `kong.yml`. Kong
  ne démarre pas sans clé (32 caractères au moins). Lancé sans le script, il refuse tous les
  jetons.
- **Partie protégée d'un service** (back-office...) : service Kong dédié, car `strip_path`
  retire tout le chemin reconnu et l'URL du service le remet (`catalogue-back-office` →
  `http://catalogue:3000/v1/back-office/`). Si le service parent a une route d'écriture, la
  partie protégée a aussi la sienne : une route qui précise les méthodes passe avant une route
  qui n'en précise pas, quelle que soit la longueur du chemin (sinon `PUT /auth/api/admin/...`
  partirait sur `auth-writes`, publique).
- **Casse** : ASP.NET Core et NestJS ignorent la casse des chemins. Les chemins protégés de
  l'Auth, du Catalogue et de la Commande sont donc des expressions régulières insensibles à la
  casse (`~/catalogue/(?i:v1/back-office)(/|$)`) : `/v1/Back-Office` ne passe pas par la route
  publique. Les chemins détournés (`//`, `./`, `../`, `%2D`) sont normalisés par Kong avant le
  routage (vérifié dans les tests).
- **Rôle livreur** : `Courier` (Auth, PR GoodFoodTeam2/auth#1). Les livraisons proposées
  (`/delivery/v1/deliveries/available`) et réservées (`/delivery/v1/deliveries/mine`) sont
  réservées par Kong au rôle `Courier` (chemins exacts : Axum respecte la casse et la barre
  finale). La réservation (`/delivery/v1/deliveries/{id}/claim`), le statut et la position
  restent ouverts à tout utilisateur connecté : l'identifiant au milieu du chemin empêche un
  service Kong dédié, et la Livraison refuse les autres rôles.
- Kong ne remplace pas les contrôles des microservices : un client ne voit que ses données, un
  franchisé que son restaurant (`restaurant_id`), vérifiés par chaque service.
- `nbf` n'est pas vérifié : sans marge de tolérance dans Kong, un léger décalage d'horloge avec
  l'Auth refuserait des jetons neufs.

## CORS

Géré **uniquement par Kong** (plugin `cors` global) : les microservices ne doivent pas
l'activer eux-mêmes, sinon les en-têtes sont envoyés deux fois et le navigateur rejette la
réponse.

| Origine autorisée          | Client                       |
| -------------------------- | ---------------------------- |
| `http://localhost:5173`    | front-admin (Vite)           |
| `http://localhost:5174`    | front-web (port à confirmer) |

Méthodes `GET`, `HEAD`, `POST`, `PUT`, `PATCH`, `DELETE`, `OPTIONS` ; en-têtes `Accept`,
`Authorization`, `Content-Type` ; pas de cookies (`credentials: false`, jeton `Bearer`).
En-têtes de réponse lisibles par le front : `X-Kong-Request-Id`, `Retry-After`,
`RateLimit-Limit`, `RateLimit-Remaining`, `RateLimit-Reset`.
L'application mobile n'est pas concernée par le CORS. Les origines de production seront
ajoutées dans `kong.yml` une fois les domaines connus.

## Limite de débit

Les écritures (`POST`, `PUT`, `PATCH`, `DELETE`) des routes sensibles ont leur propre route
dans `kong.yml` (`auth-writes`, `order-cart-writes`, `order-writes`). Elle est prioritaire sur
la route générale du service, car elle précise la méthode, et porte le plugin `rate-limiting`.
Les lectures ne sont pas limitées.

| Route          | Requêtes concernées                          | Limite | Compteur | Raison |
| -------------- | -------------------------------------------- | ------ | -------- | ------ |
| `auth-writes`  | écritures sous `/auth/` (inscription, connexion, renouvellement, mot de passe) | 10 par minute | adresse IP (pas encore de jeton) | essais de mots de passe en masse |
| `order-cart-writes` | écritures du panier (`/order/v1/cart`, `/order/v1/cart/...`) | 120 par minute | utilisateur (`sub`) | chaque écriture appelle le Catalogue |
| `order-writes` | autres écritures sous `/order/` (commande, paiement) | 30 par minute | utilisateur (`sub`) | création abusive de commandes |

**Par utilisateur** pour la Commande : le compteur suit le claim `sub` du jeton (en-tête
interne `X-GoodFood-User-Id`, voir [Jetons et rôles](#jetons-et-rôles)), pas l'adresse IP. Des
clients derrière une même adresse IP (réseau d'entreprise, opérateur mobile) ne se bloquent
plus entre eux. Une écriture sans jeton reçoit un `401` avant toute limite.

Non limités : les écritures du back-office (réservées aux franchisés et administrateurs ; un
restaurant met à jour le statut de nombreuses commandes pendant le service), celles de la
Livraison et l'administration de l'Auth (administrateurs).

**Panier.** Un client qui remplit son panier enchaîne les écritures, et plusieurs clients
peuvent partager une même adresse IP (réseau d'entreprise, opérateur mobile) : à 30 par
minute, ils seraient bloqués. Le panier n'est pas pour autant exclu de la limite, car chaque
écriture appelle le Catalogue (décision prise avec l'équipe Commande). Il a son propre service
Kong, `order-cart` : `strip_path` retire tout le chemin reconnu, l'URL du service
(`http://order:3000/v1/cart`) le remet. Chemins exacts : `/order/v1/cart` et ses
sous-chemins, pas `/order/v1/cartx`. Son compteur est séparé de celui de `order-writes`.

**Exception : webhook de paiement.** `POST /order/v1/payments/webhook` (appelé par Stripe,
sans jeton) a son propre service Kong, `order-payment-webhook`, sans jeton ni limite de débit : Stripe
envoie depuis quelques adresses seulement, et un `429` retarderait la confirmation des
paiements. Seul ce chemin exact est concerné (expression régulière) : un sous-chemin exige
un jeton et reste limité. L'authenticité est garantie par la signature `Stripe-Signature`, vérifiée par la
Commande sur le corps brut, que Kong transmet sans le modifier. En production, la route
pourra être restreinte aux adresses IP publiées par Stripe (plugin `ip-restriction`).
Tout nouveau webhook suit le même modèle (service dédié, chemin exact, tests).

Au-delà, Kong répond `429` sans appeler le microservice, avec `Retry-After` (secondes avant
un nouvel essai) et le corps `{"message":"API rate limit exceeded","request_id":"..."}`.
Chaque réponse limitée porte aussi `RateLimit-Limit`, `RateLimit-Remaining` et `RateLimit-Reset`.

**Seuils provisoires**, à revoir avec les tests de charge (ENF-03). Points à régler avant la
production :

- **Adresse IP réelle** : derrière un répartiteur de charge, Kong voit l'adresse du répartiteur
  et tous les clients partageraient le même compteur de l'Auth. Déclarer le répartiteur avec
  `KONG_TRUSTED_IPS` et `KONG_REAL_IP_HEADER` (`X-Forwarded-For`). En local, toutes les
  requêtes viennent de la passerelle Docker : elles partagent un même compteur.
- **Plusieurs instances de Kong** : avec `policy: local`, chaque instance compte de son côté
  (limite réelle = limite × nombre d'instances). Passer à `policy: redis` dans ce cas.
- Des clients derrière une même adresse IP partagent la limite de l'Auth (10 écritures par
  minute, renouvellement du jeton compris) : à surveiller dans les journaux (`429`).

## Journalisation

Une ligne JSON par requête sur la sortie standard du conteneur Kong (plugin `file-log`), y
compris pour les `404` hors routes, les `401`, `403` et `429` : `docker compose logs kong`. Le journal
d'accès nginx est désactivé pour ne pas écrire chaque requête deux fois.

```json
{"route":"delivery","service":"delivery","client_ip":"192.168.65.1",
 "request":{"id":"2a76...ca53","method":"GET","uri":"/delivery/v1/health","url":"...","querystring":{},
            "headers":{"host":"...","user-agent":"...","accept":"*/*"},"size":197},
 "upstream_uri":"/v1/health","upstream_status":"200","source":"upstream",
 "response":{"status":200,"size":916,"headers":{...}},
 "latencies":{"request":3,"kong":2,"proxy":1,"receive":0},"started_at":1795170332769}
```

- **Traçabilité (ENF-11)** : `request.id` est aussi envoyé au microservice et au client dans
  l'en-tête `X-Kong-Request-Id`. Les microservices peuvent l'écrire dans leurs propres logs
  pour relier les deux journaux ; un utilisateur peut le citer en cas de problème.
- **Données sensibles (ENF-05)** : `Authorization`, `Cookie`, `X-Api-Key` et `Set-Cookie`
  sont retirés du journal. (Kong masque déjà `Authorization` par défaut, mais écrit les
  cookies en clair.) L'identifiant de l'utilisateur (`sub`) n'est jamais écrit, ni le
  consommateur Kong (toujours `goodfood-auth`). Un jeton placé par erreur dans l'URL (refusé)
  y figurerait : ne jamais le mettre dans l'URL. L'adresse IP du client reste journalisée (sécurité, limite de débit) :
  durée de conservation à fixer avec l'hébergement.
- `route` et `service` sont réduits à leur nom pour garder des lignes courtes.
- Les réponses n'indiquent plus la version de Kong (`Server`, `Via`) : seul
  `X-Kong-Request-Id` est ajouté (`KONG_HEADERS`).

## Supervision (métriques et alertes)

Le plugin open source `prometheus` (global, `kong.yml`) compte les requêtes par service,
route et statut, et mesure les temps de réponse. Les métriques sont servies sur le port
d'état `8100` (`KONG_STATUS_LISTEN`), joignable seulement sur le réseau Docker `goodfood` :
jamais par le proxy (`localhost:8000/metrics` répond 404) ni publié sur l'hôte.

Prometheus et les règles d'alerte sont dans [`monitoring/`](monitoring), lancés à part,
après Kong :

```bash
docker compose -f monitoring/docker-compose.yml up -d
```

Interface sur http://localhost:9090 (127.0.0.1 seulement), alertes sur `/alerts` :

| Alerte | Condition |
| ------ | --------- |
| `KongIndisponible` | Kong injoignable pendant 1 min |
| `TauxErreurs5xxEleve` | plus de 5 % de réponses 5xx sur un service pendant 5 min (trafic > 0,1 requête/s) |
| `TempsDeReponseEleve` | 95e centile au-dessus de 2 s sur un service pendant 10 min |
| `MicroserviceEcarte` | Kong a écarté un microservice (santé en échec, voir [Résilience](#résilience)) pendant 1 min |
| `EventBusIndisponible` | Event Bus (RabbitMQ) injoignable pendant 1 min |
| `MessagesEnFileDErreurs` | au moins un message refusé dans une file d'erreurs pendant 1 min |
| `ConsommateurAbsent` | file d'un service sans consommateur pendant 5 min |
| `FileEnRetard` | plus de 100 messages en attente dans une file de service pendant 10 min |

Les alertes de l'Event Bus (SCRUM-111) viennent du plugin `rabbitmq_prometheus` du bus
(`event-bus:15692`, réseau `goodfood` seulement, jamais publié). Que faire pour chacune, et
comment traiter un message en file d'erreurs : [docs/EVENTS.md](docs/EVENTS.md#fiabilité--pannes-preuves-et-supervision).
Les règles sont testées par `promtool test rules monitoring/alerts.test.yml` (CI).

Les alertes s'affichent dans Prometheus ; leur envoi (e-mail, Slack...) demandera un
Alertmanager et un canal choisi par l'équipe.

## Résilience

Chaque microservice est joint par un upstream Kong (`auth-upstream`, `order-upstream`...) qui
surveille sa santé (SCRUM-126). Réglages dans `kong.yml` (commentaire d'en-tête) :

| Réglage | Valeur | Effet |
| ------- | ------ | ----- |
| Santé active | `GET /v1/health` toutes les 5 s (TCP pour l'Auth et le Catalogue) | 3 échecs : microservice écarté, Kong répond aussitôt `503` ; 2 succès : il revient |
| Santé passive | 3 erreurs de connexion ou délais dépassés sur le vrai trafic | microservice écarté aussi (les réponses 5xx ne comptent pas) |
| Délais | connexion 2 s, envoi et réponse 10 s (15 s pour la Commande) | `504` au-delà, au lieu de 60 s par défaut |
| Nouvelle tentative | 1, après erreur de connexion ou délai dépassé | jamais pour `POST`, `PUT`, `PATCH`, `DELETE` (pas de commande en double) |
| Cache des lectures | `GET` publics du Catalogue, réponses `200` JSON, 30 s en mémoire (`proxy-cache`) | en-tête `X-Cache-Status` ; back-office et santé jamais en cache |

Le microservice reçoit toujours son nom et son port en `Host` (`delivery:3002`), comme avant
les upstreams (`host_header`). L'état de chaque
upstream est dans les métriques (`kong_upstream_target_health`) et déclenche l'alerte
`MicroserviceEcarte`.

## Prérequis

- [Docker Desktop](https://www.docker.com/products/docker-desktop/) avec Docker Compose v2.
- Pour les tests : `curl` et `openssl`.

## Démarrage

```bash
cp .env.example .env     # une seule fois, puis renseigner JWT_SIGNING_KEY
docker compose up -d
```

`JWT_SIGNING_KEY` : copier la valeur de `JWT_SIGNING_KEY` du `.env` du repo `auth` (clé de
signature des jetons). Kong ne démarre pas sans elle ; avec une autre valeur, il refuse tous les
jetons (`401`).

Kong répond sur <http://localhost:8000> (`KONG_PROXY_EXPOSED_PORT`). Les microservices se
lancent depuis leur propre dépôt, dans n'importe quel ordre :

```bash
curl http://localhost:8000/delivery/v1/health
curl http://localhost:8000/catalogue/v1/restaurants/<id>
```

Après une modification de `kong.yml`, du plugin ou de la clé : `docker compose up -d --force-recreate kong`.

Le même `docker compose up -d` démarre l'**Event Bus** commun (RabbitMQ, service `event-bus`) :
`event-bus:5672` sur le réseau `goodfood`, `localhost:5670` depuis l'hôte, console sur
<http://localhost:15670> (`goodfood` / `goodfood` par défaut, `EVENT_BUS_*` dans `.env`). Pour y
brancher la Commande, la Livraison et le Reporting : [docs/EVENTS.md](docs/EVENTS.md#brancher-un-service-sur-le-bus-commun).

L'API d'administration de Kong est désactivée (`KONG_ADMIN_LISTEN=off`) : la configuration ne
change que par `kong.yml`, versionné dans ce dépôt.

## Réseau `goodfood` : brancher un microservice

> Version détaillée, propre à chaque repo : [docs/integration/](docs/integration/README.md).

Kong joint les microservices par leur nom sur le réseau Docker **`goodfood`**, partagé par
tous les dépôts. Chaque dépôt le déclare sous le même nom : le premier projet démarré le
crée, les suivants s'y rattachent (aucun `docker network create` à faire).

Dans le `docker-compose.yml` du microservice, rattacher l'API au réseau avec l'alias attendu
par Kong (colonne « Adresse » ci-dessus), sans retirer le réseau par défaut du projet (base
de données, RabbitMQ...) :

```yaml
services:
  api:
    # ...
    networks:
      default:
      goodfood:
        aliases:
          - delivery   # catalogue, order, auth, reporting selon le service

networks:
  goodfood:
    name: goodfood
```

Kong appelle alors le **port interne du conteneur** (`PORT`), pas le port exposé sur la
machine : la Commande et le Catalogue écoutent tous deux sur 3000 dans leur conteneur, sans
conflit.

## Tests

```bash
./tests/smoke.sh          # environnement de test, vérifications, puis arrêt
KEEP=1 ./tests/smoke.sh   # laisse l'environnement démarré pour déboguer
```

Le script démarre Kong avec de faux microservices ([`tests/docker-compose.test.yml`](tests/docker-compose.test.yml),
serveurs d'écho `traefik/whoami`) sur un réseau dédié (`goodfood-test`) et le port 18000
(`KONG_TEST_PORT`) :
il ne gêne pas un environnement de développement déjà lancé. Il vérifie :

- le routage de chaque préfixe, la conservation du chemin et des paramètres, les `404` ;
- la transmission des en-têtes et le CORS ;
- les en-têtes des réponses (identifiant de requête, version de Kong non divulguée) ;
- les jetons : routes protégées sans jeton (`401`, non transmises), routes publiques, jetons
  refusés avec leur motif (autre clé, autre algorithme, `none`, expiré, sans `exp`, émetteur ou
  audience incorrects, sans `sub`, rôle modifié, jeton dans l'URL), jetons acceptés ;
- les rôles sur chaque route d'administration (`403` non transmis, rôles autorisés acceptés) et
  les chemins détournés (casse, `//`, `./`, `../`, encodage) ;
- la limite de débit (écritures acceptées jusqu'à la limite, `429` au-delà, lectures libres,
  compteur par utilisateur pour la Commande, en-tête interne non falsifiable) ;
- le panier (seuil propre, compteur séparé de la Commande, chemin transmis intact, chemin exact) ;
- le webhook de paiement (sans jeton, hors limite, en-têtes et corps transmis intacts, chemin exact) ;
- le journal (une ligne par requête, sans jeton, identifiant d'utilisateur, cookie, clé d'API ni
  clé de signature) ;
- la fermeture de l'API d'administration ;
- le refus de démarrer sans clé de signature valide.

Les jetons de test sont signés par le script (openssl) avec une clé propre aux tests. Le bus
démarre aussi, sans port publié sur l'hôte.

Les tests de limite de débit envoient environ 260 requêtes dans la même minute ; s'il
reste moins de 15 s dans la minute courante, le script attend la suivante.

Event Bus :

```bash
./tests/event-bus.sh          # bus de test, vérifications, puis arrêt
```

Le script démarre le RabbitMQ du `docker-compose.yml` sur un réseau dédié
(`goodfood-event-bus-test`) et le port 15690 (`EVENT_BUS_TEST_MANAGEMENT_PORT`), applique la
topologie de [docs/EVENTS.md](docs/EVENTS.md) comme un service, et vérifie : identifiants
(compte `guest` supprimé), exchange `goodfood.events` (déclaration identique acceptée,
différente refusée), routage par type, message persistant conservé après redémarrage du
broker, message refusé envoyé dans la file d'erreurs, métriques lues par les alertes.

Validation seule de la configuration :

```bash
docker run --rm -e KONG_DATABASE=off -e KONG_PLUGINS=bundled,goodfood-jwt-claims \
  -e 'KONG_LUA_PACKAGE_PATH=/kong/plugins/?.lua;;' -v "$PWD/plugins:/kong/plugins:ro" \
  -v "$PWD/kong.yml:/kong.yml:ro" kong:3.9.1 kong config parse /kong.yml
```

La CI ([`.github/workflows/workflow.yml`](.github/workflows/workflow.yml)) lance la validation,
ShellCheck et les tests sur chaque push vers `develop` ou `main` et sur chaque PR vers ces
branches.
