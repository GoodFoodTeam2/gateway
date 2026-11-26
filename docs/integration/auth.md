# Intégration à l'API Gateway (Kong) — Auth / Utilisateurs

> À copier dans le repo `auth` sous `docs/API-GATEWAY.md`. Fiche maintenue dans le repo
> `GoodFoodTeam2/gateway` (`docs/integration/`), avec `kong.yml`. Dernière mise à jour : 26/11/2026.

Le microservice Auth est exposé par Kong sous **`/auth/`** : `http://localhost:8000/auth/v1/...` → `http://auth:8080/v1/...` (port à confirmer).

## Ce qu'il faut faire dans ce repo

- [ ] Dans le `docker-compose.yml` du service : réseau `goodfood` (alias `auth`), port interne 8080, port sur la machine 3003.
- [ ] Confirmer le port interne à l'équipe gateway s'il diffère de 8080.
- [ ] `GET /v1/health` sans authentification.
- [ ] Pas de CORS dans ASP.NET Core (`UseCors`) ; `UseForwardedHeaders` limité à Kong.
- [ ] Écrire `X-Kong-Request-Id` dans les logs de chaque requête.
- [ ] Donner la liste des routes d'écriture et le format du jeton (section suivante).

## Points propres à l'Auth

**Port.** ASP.NET Core écoute sur 8080 par défaut dans les images officielles .NET 8+
(`ASPNETCORE_HTTP_PORTS=8080`). Port sur la machine proposé : 3003.

**Limite de débit.** Toutes les écritures sous `/auth/` sont limitées à **10 par minute et
par IP** (contre les essais de mots de passe en masse). Le rafraîchissement du jeton, s'il
est un `POST` sous `/auth/`, compterait aussi : donner à l'équipe gateway la liste des routes
d'écriture, pour séparer celles qui doivent rester libres.

**Format du jeton (bloque la seconde partie de SCRUM-109, SCRUM-93).** Pour que Kong
vérifie les jetons à l'entrée : JWT **RS256** avec `sub` (UUID), `role`, `exp` et **`iss`**
(valeur fixe, par exemple `goodfood-auth`, obligatoire pour le plugin JWT de Kong), plus la
clé publique au format PEM. Questions ouvertes : rôle livreur (`courier`), et restaurant du
franchisé dans le jeton.

**Routes d'administration** (gestion des comptes, des rôles) : sous `/v1/back-office/...`.

## Comment Kong route les requêtes

```
Client ──► http://localhost:8000/<préfixe>/v1/...  ──►  Kong  ──►  http://<alias>:<port interne>/v1/...
```

| Microservice | Repo | Préfixe public | Alias réseau | Port interne |
| --- | --- | --- | --- | --- |
| Auth | `auth` | `/auth/` | `auth` | 8080 *(proposé)* |
| Catalogue | `catalogue` | `/catalogue/` | `catalogue` | 3000 |
| Commande | `order` | `/order/` | `order` | 3000 |
| Livraison | `delivery` | `/delivery/` | `delivery` | 3002 |
| Reporting | `reporting` | `/reporting/` | `reporting` | 8080 *(proposé)* |

Kong **retire le préfixe** avant de transmettre : `GET /catalogue/v1/restaurants/42` arrive
au Catalogue en `GET /v1/restaurants/42`. Le service ne connaît jamais son préfixe, et une
nouvelle route ajoutée dans le service est accessible par Kong sans rien changer dans
`kong.yml`.

## Rattacher l'API au réseau `goodfood`

Dans `docker-compose.yml`, ajouter le réseau au service `api` (en gardant `default`, sinon
l'API ne joint plus sa base) et le déclarer en bas du fichier :

```yaml
services:
  api:
    # ... (inchangé)
    environment:
      ASPNETCORE_HTTP_PORTS: 8080
    ports:
      - '${APP_EXPOSED_PORT:-3003}:8080'
    networks:
      default:
      # Réseau partagé avec l'API Gateway (repo gateway) : Kong joint l'API sous ce nom,
      # sur le port interne du conteneur.
      goodfood:
        aliases:
          - auth

# Réseau partagé par les microservices et Kong, déclaré sous le même nom dans chaque repo :
# créé par le premier projet démarré, quel qu'il soit (pas de « docker network create »).
networks:
  goodfood:
    name: goodfood
```

Vérifier :

```bash
docker compose up -d                      # dans ce repo
docker compose up -d                      # dans le repo gateway
curl http://localhost:8000/auth/v1/health
```

## Règles pour écrire les routes

1. **Routes versionnées** : `/v1/<ressource>`, en minuscules et en kebab-case
   (`/v1/delivery-slots`, `/v1/cart/items`). Jamais de route hors `/v1/...`, sauf la doc (`/docs`).
2. **Santé** : `GET /v1/health`, sans authentification, `200` si le service et sa base
   répondent, `503` sinon. Kong et l'orchestrateur s'en servent.
3. **Administration** (franchisé, administrateur) : toutes ces routes sous
   **`/v1/back-office/...`** (déjà le cas dans le Catalogue et la Commande). Kong s'appuiera
   sur ce chemin pour réserver ces routes aux rôles autorisés (SCRUM-109, seconde partie) :
   une route d'administration ailleurs ne serait pas protégée par Kong.
4. **Webhooks** (appelés par un prestataire externe, sans jeton) : `/v1/<sujet>/webhook`, et
   **prévenir l'équipe gateway**. Kong leur donne une route dédiée sur le chemin exact, sans
   limite de débit ni vérification des jetons (modèle : webhook Stripe de la Commande).
5. **Pas de CORS dans le service** (`enableCors`, `UseCors`...) : Kong le gère. Le faire
   deux fois envoie les en-têtes en double et le navigateur rejette la réponse.
6. **URL absolues** (en-tête `Location`, liens) : elles doivent inclure le préfixe public.
   Le lire dans l'en-tête `X-Forwarded-Prefix` (ex. `/order/`) plutôt que de l'écrire en dur.
7. **Format d'erreur** des services : `{"statusCode", "message", "error"}`. Les erreurs
   produites par Kong lui-même ont un autre format : `{"message", "request_id"}`
   (`404` route inconnue, `429` limite de débit, `502` / `503` service injoignable).

## En-têtes reçus de Kong

| En-tête | Contenu | À faire dans le service |
| --- | --- | --- |
| `Authorization` | transmis tel quel | continuer à vérifier le jeton (Kong ne remplace pas ce contrôle) |
| `X-Kong-Request-Id` | identifiant unique de la requête, aussi dans le journal de Kong et renvoyé au client | **l'écrire dans les logs** de la requête (traçabilité, ENF-11) |
| `X-Forwarded-For`, `X-Real-IP` | adresse IP du client | faire confiance à ces en-têtes uniquement derrière Kong (trust proxy) |
| `X-Forwarded-Proto`, `X-Forwarded-Host`, `X-Forwarded-Port` | URL d'origine | construction d'URL absolues |
| `X-Forwarded-Prefix` | préfixe retiré (ex. `/catalogue/`) | construction d'URL absolues |
| `X-Forwarded-Path` | chemin d'origine complet | — |

Kong retire du journal `Authorization`, `Cookie`, `X-Api-Key` et `Set-Cookie`. Un nouvel
en-tête sensible (clé, jeton) doit être signalé à l'équipe gateway pour être retiré aussi.

## Limite de débit (SCRUM-109)

| Requêtes | Limite | Au-delà |
| --- | --- | --- |
| écritures (`POST`, `PUT`, `PATCH`, `DELETE`) sous `/auth/` | 10 / minute / adresse IP | `429` de Kong, sans appel au service |
| écritures du panier (`/order/v1/cart`, `/order/v1/cart/...`) | 120 / minute / adresse IP | idem |
| autres écritures sous `/order/` | 30 / minute / adresse IP | idem |
| `POST /order/v1/payments/webhook` (Stripe) | non limité (route dédiée) | |
| tout le reste | non limité | |

Le `429` porte `Retry-After` (secondes à attendre). Seuils provisoires : une route d'écriture
appelée souvent par un même utilisateur doit être signalée à l'équipe gateway.

## Appels entre services

Un service qui appelle un autre service le fait **directement sur le réseau `goodfood`**,
pas par Kong : `http://catalogue:3000/v1/...`, `http://order:3000/v1/...`. Passer par Kong
appliquerait la limite de débit et, plus tard, la vérification des jetons utilisateur.

## Ports (développement)

| Brique | Port interne (conteneur) | Port sur la machine | Autres ports sur la machine |
| --- | --- | --- | --- |
| Kong (proxy) | 8000 | **8000** | 18000 (tests du repo `gateway`) |
| Catalogue | 3000 | 3000 | PostgreSQL 5433, Adminer 8081 |
| Commande | 3000 | 3001 | MongoDB 27018, Mongo Express 8082, RabbitMQ 5672 / 15672 |
| Livraison | 3002 | 3002 | MongoDB 27019, Mongo Express 8083, RabbitMQ 5673 / 15673 |
| Auth | 8080 *(proposé)* | 3003 *(proposé)* | à choisir hors des ports ci-dessus |
| Reporting | 8080 *(proposé)* | 3004 *(proposé)* | à choisir hors des ports ci-dessus |
| front-admin (Vite) | — | 5173 | |
| front-web | — | 5174 *(proposé)* | |

- **Kong appelle le port interne** du conteneur, via le réseau `goodfood`. Le port sur la
  machine ne sert qu'aux accès directs en développement (Swagger, tests, débogage).
- Deux services peuvent avoir le même port interne (Catalogue et Commande : 3000) ; seuls les
  ports sur la machine doivent être uniques.
- Tout nouveau port sur la machine : vérifier ce tableau et le mettre à jour (repo `gateway`).

## Quand faut-il modifier Kong ?

Rien à faire dans `kong.yml` pour une nouvelle route classique : le préfixe la couvre déjà.
Ouvrir une issue ou une PR dans le repo `gateway` (avec les tests de `tests/smoke.sh`) pour :

- un nouveau microservice, un changement d'alias ou de port interne ;
- un webhook ou une route d'écriture appelée souvent (exclusion de la limite de débit) ;
- une route sensible à protéger davantage ;
- un nouvel en-tête sensible à retirer du journal ;
- une nouvelle origine pour le CORS (fronts).
