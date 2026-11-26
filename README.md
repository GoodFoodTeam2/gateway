# GoodFood — API Gateway (Kong)

Point d'entrée unique des clients GoodFood (application web, administration web, application
mobile) vers les microservices. Les clients ne connaissent que l'adresse de Kong, jamais
celle des microservices (SCRUM-108, exigences ENF-04 et ENF-08).

> Conventions de branches, commits et PR : voir [CONTRIBUTING.md](CONTRIBUTING.md).

> **Intégrer un repo à Kong** : une fiche par repo dans [docs/integration/](docs/integration/README.md)
> (syntaxe des routes, réseau Docker, ports, en-têtes, limite de débit), à copier dans le repo
> concerné sous `docs/API-GATEWAY.md`.

> ⚠️ **Projet en cours.** Disponible : routage vers chaque microservice et CORS (SCRUM-108),
> limitation de débit et journalisation des requêtes (SCRUM-109, première partie).
> À venir (SCRUM-109, seconde partie, après le format des jetons fixé par l'Auth, SCRUM-93) :
> vérification des jetons et rôles sur les routes d'administration.

## Stack

| Élément        | Choix                                                       |
| -------------- | ----------------------------------------------------------- |
| API Gateway    | Kong Gateway 3.9 (open source), image `kong:3.9.1`          |
| Configuration  | Déclarative, sans base de données : [`kong.yml`](kong.yml)  |
| Environnement  | Docker Compose, réseau partagé `goodfood`                   |
| Tests          | Script de bout en bout [`tests/smoke.sh`](tests/smoke.sh) (curl) |
| CI             | GitHub Actions : validation de `kong.yml`, ShellCheck, tests |

## Routes

Chaque microservice est exposé sous un préfixe, **retiré** par Kong avant de transmettre la
requête : les microservices gardent leurs routes `/v1/...` sans rien changer.

| Préfixe       | Microservice           | Adresse sur le réseau `goodfood` | Exemple                                                     |
| ------------- | ---------------------- | -------------------------------- | ----------------------------------------------------------- |
| `/auth/`      | Authentification (C#)  | `auth:8080` (à confirmer)        | —                                                           |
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
  jeton eux-mêmes) et ajoute les en-têtes `X-Forwarded-*` (dont `X-Forwarded-Prefix`).
- Microservice arrêté ou injoignable : Kong répond `502` ou `503`.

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
dans `kong.yml` (`auth-writes`, `order-cart-writes`, `order-writes`). Elle est prioritaire sur la route générale du
service, car elle précise la méthode, et porte le plugin `rate-limiting`. Les lectures ne
sont pas limitées.

| Route          | Requêtes concernées                          | Limite (par adresse IP) | Raison |
| -------------- | -------------------------------------------- | ----------------------- | ------ |
| `auth-writes`  | écritures sous `/auth/` (connexion, inscription, mot de passe) | 10 par minute | essais de mots de passe en masse |
| `order-cart-writes` | écritures du panier (`/order/v1/cart`, `/order/v1/cart/...`) | 120 par minute | chaque écriture appelle le Catalogue |
| `order-writes` | autres écritures sous `/order/` (commande, paiement) | 30 par minute | création abusive de commandes |

**Panier.** Un client qui remplit son panier enchaîne les écritures, et plusieurs clients
peuvent partager une même adresse IP (réseau d'entreprise, opérateur mobile) : à 30 par
minute, ils seraient bloqués. Le panier n'est pas pour autant exclu de la limite, car chaque
écriture appelle le Catalogue (décision prise avec l'équipe Commande). Il a son propre service
Kong, `order-cart` : `strip_path` retire tout le chemin reconnu, l'URL du service
(`http://order:3000/v1/cart`) le remet. Chemins exacts : `/order/v1/cart` et ses
sous-chemins, pas `/order/v1/cartx`. Son compteur est séparé de celui de `order-writes`.
Étape suivante (SCRUM-109, seconde partie) : une limite par utilisateur (claim `sub` du
jeton) en plus de celle par IP.

**Exception : webhook de paiement.** `POST /order/v1/payments/webhook` (appelé par Stripe,
sans jeton) a son propre service Kong, `order-payment-webhook`, sans limite de débit : Stripe
envoie depuis quelques adresses seulement, et un `429` retarderait la confirmation des
paiements. Seul ce chemin exact est concerné (expression régulière) : un sous-chemin reste
limité. L'authenticité est garantie par la signature `Stripe-Signature`, vérifiée par la
Commande sur le corps brut, que Kong transmet sans le modifier. En production, la route
pourra être restreinte aux adresses IP publiées par Stripe (plugin `ip-restriction`).
Tout nouveau webhook suit le même modèle (service dédié, chemin exact, tests).

Au-delà, Kong répond `429` sans appeler le microservice, avec `Retry-After` (secondes avant
un nouvel essai) et le corps `{"message":"API rate limit exceeded","request_id":"..."}`.
Chaque réponse limitée porte aussi `RateLimit-Limit`, `RateLimit-Remaining` et `RateLimit-Reset`.

**Seuils provisoires**, à revoir avec les tests de charge (ENF-03). Points à régler avant la
production :

- **Adresse IP réelle** : derrière un répartiteur de charge, Kong voit l'adresse du répartiteur
  et tous les clients partageraient le même compteur. Déclarer le répartiteur avec
  `KONG_TRUSTED_IPS` et `KONG_REAL_IP_HEADER` (`X-Forwarded-For`). En local, toutes les
  requêtes viennent de la passerelle Docker : elles partagent un même compteur.
- **Plusieurs instances de Kong** : avec `policy: local`, chaque instance compte de son côté
  (limite réelle = limite × nombre d'instances). Passer à `policy: redis` dans ce cas.
- Des clients derrière une même adresse IP (réseau d'entreprise, opérateur mobile) partagent
  la limite : à surveiller dans les journaux (`429`).

## Journalisation

Une ligne JSON par requête sur la sortie standard du conteneur Kong (plugin `file-log`), y
compris pour les `404` hors routes et les `429` : `docker compose logs kong`. Le journal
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
  cookies en clair.) L'adresse IP du client reste journalisée (sécurité, limite de débit) :
  durée de conservation à fixer avec l'hébergement.
- `route` et `service` sont réduits à leur nom pour garder des lignes courtes.
- Les réponses n'indiquent plus la version de Kong (`Server`, `Via`) : seul
  `X-Kong-Request-Id` est ajouté (`KONG_HEADERS`).

## Prérequis

- [Docker Desktop](https://www.docker.com/products/docker-desktop/) avec Docker Compose v2.

## Démarrage

```bash
cp .env.example .env     # une seule fois
docker compose up -d
```

Kong répond sur <http://localhost:8000> (`KONG_PROXY_EXPOSED_PORT`). Les microservices se
lancent depuis leur propre dépôt, dans n'importe quel ordre :

```bash
curl http://localhost:8000/delivery/v1/health
curl http://localhost:8000/catalogue/v1/restaurants/<id>
```

Après une modification de `kong.yml` : `docker compose restart kong`.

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
- la limite de débit (écritures acceptées jusqu'à la limite, `429` au-delà, lectures libres) ;
- le panier (seuil propre, compteur séparé de la Commande, chemin transmis intact, chemin exact) ;
- le webhook de paiement (hors limite, en-têtes et corps transmis intacts, chemin exact) ;
- le journal (une ligne par requête, sans jeton, cookie ni clé d'API) ;
- la fermeture de l'API d'administration.

Les tests de limite de débit envoient environ 250 requêtes dans la même minute ; s'il
reste moins de 15 s dans la minute courante, le script attend la suivante.

Validation seule de la configuration :

```bash
docker run --rm -e KONG_DATABASE=off -v "$PWD/kong.yml:/kong.yml:ro" kong:3.9.1 kong config parse /kong.yml
```

La CI ([`.github/workflows/workflow.yml`](.github/workflows/workflow.yml)) lance la validation,
ShellCheck et les tests sur chaque push vers `develop` ou `main` et sur chaque PR vers ces
branches.
