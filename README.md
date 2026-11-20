# GoodFood — API Gateway (Kong)

Point d'entrée unique des clients GoodFood (application web, administration web, application
mobile) vers les microservices. Les clients ne connaissent que l'adresse de Kong, jamais
celle des microservices (SCRUM-108, exigences ENF-04 et ENF-08).

> Conventions de branches, commits et PR : voir [CONTRIBUTING.md](CONTRIBUTING.md).

> ⚠️ **Projet en cours.** Disponible (SCRUM-108) : routage vers chaque microservice et CORS.
> À venir (SCRUM-109) : vérification des jetons, rôles sur les routes d'administration,
> limitation de débit et journalisation.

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
L'application mobile n'est pas concernée par le CORS. Les origines de production seront
ajoutées dans `kong.yml` une fois les domaines connus.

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
il ne gêne pas un environnement de développement déjà lancé. Il vérifie le routage de chaque
préfixe, la conservation du chemin et des paramètres, les `404`, la transmission des en-têtes,
le CORS et la fermeture de l'API d'administration.

Validation seule de la configuration :

```bash
docker run --rm -e KONG_DATABASE=off -v "$PWD/kong.yml:/kong.yml:ro" kong:3.9.1 kong config parse /kong.yml
```

La CI ([`.github/workflows/workflow.yml`](.github/workflows/workflow.yml)) lance la validation,
ShellCheck et les tests sur chaque push vers `develop` ou `main` et sur chaque PR vers ces
branches.
