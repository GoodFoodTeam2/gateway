# Intégration à l'API Gateway (Kong) — Commande

> À copier dans le repo `order` sous `docs/API-GATEWAY.md`. Fiche maintenue dans le repo
> `GoodFoodTeam2/gateway` (`docs/integration/`), avec `kong.yml`. Dernière mise à jour : 26/11/2026.

Le microservice Commande est exposé par Kong sous **`/order/`** : `http://localhost:8000/order/v1/...` → `http://order:3000/v1/...`.

## Ce qu'il faut faire dans ce repo

- [ ] Ajouter le réseau `goodfood` (alias `order`) dans `docker-compose.yml` (bloc ci-dessous).
- [ ] Vérifier que `enableCors` n'est pas activé (aujourd'hui : non activé, à garder ainsi).
- [ ] Écrire `X-Kong-Request-Id` dans les logs de chaque requête.
- [x] Répondre à l'équipe gateway sur la limite de débit du panier (fait : route dédiée, section suivante).
- [ ] Prévenir l'équipe gateway si une route du panier change de chemin (la route Kong porte le chemin `/v1/cart`).
- [ ] README : section « Accès par Kong » (URL `http://localhost:8000/order/v1/...`).
- [x] Aligner la vérification des jetons sur le contrat de l'Auth (section « Jetons et rôles ») :
  HS256 avec `JWT_SIGNING_KEY`, rôles `Admin` / `Franchise` / `Client` et claim
  `restaurant_id` (GoodFoodTeam2/order#10). Au déploiement : `JWT_SIGNING_KEY` dans le `.env`
  de la Commande.

## Points propres à la Commande

**Webhook Stripe — `POST /v1/payments/webhook`**

- URL publique à déclarer chez Stripe : `https://<domaine de Kong>/order/v1/payments/webhook`.
  En local avec la CLI Stripe : `stripe listen --forward-to localhost:8000/order/v1/payments/webhook`
  (ou directement `localhost:3001/v1/payments/webhook`).
- Kong ne modifie pas le corps de la requête : la vérification de `Stripe-Signature` sur le
  corps brut continue de fonctionner.
- Kong l'expose sur une **route dédiée, sans limite de débit** (service `order-payment-webhook`,
  chemin exact) : Stripe envoie depuis quelques adresses seulement, un `429` retarderait la
  confirmation des paiements. Elle n'exige pas non plus de jeton.
- Seul ce chemin exact est concerné : un sous-chemin, ou une autre route de paiement (comme
  `POST /v1/orders/:orderId/payments`, appelée par le front), exige un jeton et reste dans la
  limite des écritures.
- Changement du chemin du webhook : prévenir l'équipe gateway (la route Kong porte le chemin exact).

**Panier — `POST /v1/cart/items`, `PATCH` / `DELETE /v1/cart/items/:itemId`, `DELETE /v1/cart`**

Décision prise avec l'équipe Commande : le panier n'est pas exclu de la limite, parce que
chaque écriture appelle le Catalogue, mais il a sa **propre route Kong** (service
`order-cart`, route `order-cart-writes`) avec un seuil relevé :

- écritures sur `/order/v1/cart` et `/order/v1/cart/...` : **120 par minute et par utilisateur** ;
- compteur séparé de celui des autres écritures (30 par minute) : remplir le panier ne
  consomme pas la limite des commandes et paiements, et inversement ;
- lectures du panier (`GET /order/v1/cart`) : non limitées ;
- Kong transmet le chemin sans changement : `POST /order/v1/cart/items` arrive en
  `POST /v1/cart/items`. Une nouvelle route sous `/v1/cart/...` est couverte sans rien
  changer dans Kong ; un changement du chemin `/v1/cart` lui-même doit être signalé.

Ces compteurs sont par utilisateur (claim `sub` du jeton), voir plus bas.

**Jetons.** Toute la Commande exige un jeton via Kong (tout rôle), sauf `GET /v1/health` et
le webhook Stripe. Le back-office (`/v1/back-office/...`) est réservé aux rôles `Franchise` et
`Admin` ; le remboursement, réservé aux administrateurs, reste vérifié par la Commande.

**Limite par utilisateur.** Les limites du panier (120 par minute) et des autres écritures (30
par minute) comptent par utilisateur (claim `sub`), et non plus par adresse IP : des clients derrière
une même IP ne se bloquent plus entre eux (seconde partie de la proposition de l'équipe
Commande). Les écritures du back-office ne sont pas limitées.

## Comment Kong route les requêtes

```
Client ──► http://localhost:8000/<préfixe>/v1/...  ──►  Kong  ──►  http://<alias>:<port interne>/v1/...
```

| Microservice | Repo | Préfixe public | Alias réseau | Port interne |
| --- | --- | --- | --- | --- |
| Auth | `auth` | `/auth/` | `auth` | 8080 |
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
    networks:
      default:
      # Réseau partagé avec l'API Gateway (repo gateway) : Kong joint l'API sous ce nom,
      # sur le port interne du conteneur.
      goodfood:
        aliases:
          - order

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
curl http://localhost:8000/order/v1/health
```

## Règles pour écrire les routes

1. **Routes versionnées** : `/v1/<ressource>`, en minuscules et en kebab-case
   (`/v1/delivery-slots`, `/v1/cart/items`). Jamais de route hors `/v1/...`, sauf la doc (`/docs`).
2. **Santé** : `GET /v1/health`, sans authentification, `200` si le service et sa base
   répondent, `503` sinon. Kong et l'orchestrateur s'en servent.
3. **Administration** (franchisé, administrateur) : toutes ces routes sous
   **`/v1/back-office/...`** (déjà le cas dans le Catalogue, la Commande et la Livraison).
   Kong réserve ce chemin aux rôles `Franchise` et `Admin` (`403` sinon) : une nouvelle route
   sous `/v1/back-office/...` est protégée sans rien changer dans Kong, une route
   d'administration ailleurs ne le serait pas.
4. **Webhooks** (appelés par un prestataire externe, sans jeton) : `/v1/<sujet>/webhook`, et
   **prévenir l'équipe gateway**. Kong leur donne une route dédiée sur le chemin exact, sans
   jeton ni limite de débit (modèle : webhook Stripe de la Commande).
5. **Pas de CORS dans le service** (`enableCors`, `UseCors`...) : Kong le gère. Le faire
   deux fois envoie les en-têtes en double et le navigateur rejette la réponse.
6. **URL absolues** (en-tête `Location`, liens) : elles doivent inclure le préfixe public du
   service (`/order/`...), à mettre en configuration. Ne pas le lire dans `X-Forwarded-Prefix` :
   sur les routes dédiées (panier, back-office...), Kong y met tout le chemin retiré
   (`/order/v1/cart/`).
7. **Format d'erreur** des services : `{"statusCode", "message", "error"}`. Les erreurs
   produites par Kong lui-même ont un autre format : `{"message", "request_id"}`
   (`401` jeton refusé, `403` rôle non autorisé, `404` route inconnue, `429` limite de débit,
   `502` / `503` service injoignable).

## En-têtes reçus de Kong

| En-tête | Contenu | À faire dans le service |
| --- | --- | --- |
| `Authorization` | transmis tel quel ; sur une route protégée, déjà vérifié par Kong (signature, émetteur, expiration, audience, rôle) | continuer à vérifier le jeton et les droits fins (Kong ne remplace pas ce contrôle) |
| `X-Consumer-Id`, `X-Consumer-Username`, `X-Credential-Identifier` | ajoutés par Kong sur les routes protégées (toujours `goodfood-auth`) | ne pas s'en servir : ils ne désignent pas l'utilisateur (lire `sub` dans le jeton) |
| `X-Kong-Request-Id` | identifiant unique de la requête, aussi dans le journal de Kong et renvoyé au client | **l'écrire dans les logs** de la requête (traçabilité, ENF-11) |
| `X-Forwarded-For`, `X-Real-IP` | adresse IP du client | faire confiance à ces en-têtes uniquement derrière Kong (trust proxy) |
| `X-Forwarded-Proto`, `X-Forwarded-Host`, `X-Forwarded-Port` | URL d'origine | construction d'URL absolues |
| `X-Forwarded-Prefix` | chemin retiré par Kong (`/catalogue/`, plus long sur une route dédiée) | ne pas s'en servir pour les URL absolues (règle 6) |
| `X-Forwarded-Path` | chemin d'origine complet | — |

`X-GoodFood-User-Id` (en-tête interne de Kong pour la limite par utilisateur) n'arrive jamais au
service. Kong retire du journal `Authorization`, `Cookie`, `X-Api-Key` et `Set-Cookie`. Un nouvel
en-tête sensible (clé, jeton) doit être signalé à l'équipe gateway pour être retiré aussi.

## Jetons et rôles (SCRUM-109)

Kong vérifie les jetons du service Auth à l'entrée des routes protégées : JWT **HS256** signé
avec la clé partagée de l'Auth, `iss` = `GoodFood.Auth`, `aud` = `GoodFood.Services`, `exp`,
`sub` et `role` (`Client`, `Franchise`, `Admin`, `Courier`, `InternalService`), plus `restaurant_id` pour
un franchisé. Jeton absent ou refusé : `401` ; rôle non autorisé : `403`. Dans les deux cas,
la requête n'arrive pas au service.

| Chemin public (via Kong) | Accès |
| --- | --- |
| `/auth/api/admin/...` | `Admin` |
| `/auth/...` (inscription, connexion, renouvellement, mot de passe) | public |
| `/catalogue/v1/back-office/...` | `Franchise`, `Admin` |
| `/catalogue/...` (restaurants, carte) | public |
| `/order/v1/back-office/...` | `Franchise`, `Admin` |
| `/order/...` (panier, commandes, paiement) | utilisateur connecté (tout rôle) |
| `/order/v1/health`, `POST /order/v1/payments/webhook` | public |
| `/delivery/v1/back-office/...` | `Franchise`, `Admin` |
| `/delivery/v1/deliveries/available`, `/delivery/v1/deliveries/mine` | `Courier` |
| `/delivery/v1/deliveries/...`, `/delivery/v1/orders/...` | utilisateur connecté (tout rôle) |
| `/delivery/...` (santé, créneaux de livraison) | public |
| `/reporting/...` (sauf `/reporting/v1/health`, public) | `Franchise`, `Admin` |

- Kong vérifie la signature, l'émetteur, l'expiration, l'audience et le rôle. Le service
  **continue de vérifier le jeton** et les droits fins (un client ne voit que ses données, un
  franchisé que son restaurant, `restaurant_id`) : Kong ne les connaît pas.
- Noms des rôles et des claims : ceux de l'Auth, à l'identique (`Franchise`, pas
  `franchisee` ; `restaurant_id`, pas `restaurantIds`).
- Rôle livreur : `Courier` (Auth, PR GoodFoodTeam2/auth#1). `/delivery/v1/deliveries/available`
  et `/delivery/v1/deliveries/mine` sont réservées par Kong au rôle `Courier` ; les autres
  routes du livreur (réservation, statut, position) sont ouvertes à tout utilisateur connecté,
  la Livraison vérifie le rôle.
- Une route d'administration hors du chemin protégé, ou une partie publique dans un service
  protégé (autre que la santé), demande une modification de Kong : prévenir l'équipe gateway.

## Limite de débit (SCRUM-109)

| Requêtes | Limite | Au-delà |
| --- | --- | --- |
| écritures (`POST`, `PUT`, `PATCH`, `DELETE`) sous `/auth/` | 10 / minute / adresse IP | `429` de Kong, sans appel au service |
| écritures du panier (`/order/v1/cart`, `/order/v1/cart/...`) | 120 / minute / utilisateur (`sub`) | idem |
| autres écritures sous `/order/` | 30 / minute / utilisateur (`sub`) | idem |
| écritures des back-offices (franchisés, administrateurs) | non limité | |
| `POST /order/v1/payments/webhook` (Stripe) | non limité (route dédiée) | |
| tout le reste | non limité | |

Le `429` porte `Retry-After` (secondes à attendre). Une écriture sans jeton valide reçoit
`401` avant toute limite. Seuils provisoires : une route d'écriture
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
| Auth | 8080 | 5001 | SQL Server 1433, Mailpit 1025 / 8025 |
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
- une route sensible à protéger davantage, une route d'administration hors de
  `/v1/back-office/...`, une route publique dans un service protégé ;
- un nouvel en-tête sensible à retirer du journal ;
- une nouvelle origine pour le CORS (fronts).
