# Intégration à l'API Gateway (Kong) — Fronts

> À copier dans les repos `front-admin`, `front-web` et `front-mobile` sous
> `docs/API-GATEWAY.md`. Fiche maintenue dans le repo `GoodFoodTeam2/gateway`
> (`docs/integration/`), avec `kong.yml`. Dernière mise à jour : 26/11/2026.

Les fronts n'appellent **que Kong**, jamais un microservice directement :
`http://localhost:8000` en développement.

## Ce qu'il faut faire dans chaque repo

- [ ] Une seule variable d'URL de base pointant sur Kong (exemples plus bas).
- [ ] Préfixer chaque appel par le service visé (`/catalogue/v1/...`, `/order/v1/...`...).
- [ ] Authentification par en-tête `Authorization: Bearer <jeton>` uniquement (pas de cookie, jamais dans l'URL).
- [ ] Gérer le `401` (renouveler le jeton, sinon reconnexion) et le `403` (accès refusé).
- [ ] Gérer le `429` (limite de débit) avec `Retry-After`.
- [ ] Afficher `X-Kong-Request-Id` comme référence dans les messages d'erreur.
- [ ] front-web : confirmer le port de développement (5174 proposé) à l'équipe gateway.
- [ ] Donner les domaines de production à l'équipe gateway (CORS).

## Syntaxe des URL

`<URL de Kong>/<service>/v1/<route du service>`

| Service | Préfixe | Exemple |
| --- | --- | --- |
| Auth | `/auth/` | `POST /auth/api/auth/login`, `POST /auth/api/auth/refresh`, `POST /auth/api/auth/register` |
| Catalogue | `/catalogue/` | `GET /catalogue/v1/restaurants/42`, `GET /catalogue/v1/back-office/restaurants` |
| Commande | `/order/` | `POST /order/v1/cart/items`, `POST /order/v1/orders` |
| Livraison | `/delivery/` | `GET /delivery/v1/restaurants/42/delivery-slots`, `GET /delivery/v1/orders/{id}/delivery` |
| Reporting | `/reporting/` | routes à venir |

Le Swagger de chaque service (`/docs`, `/swagger` pour l'Auth) donne ses routes : il suffit d'y
ajouter le préfixe. L'Auth utilise `/api/...` au lieu de `/v1/...`.

## Jetons

Le jeton d'accès (`accessToken` de `POST /auth/api/auth/login`, valable 15 minutes) va dans
l'en-tête `Authorization: Bearer <jeton>` de chaque appel qui l'exige :

| Appels | Jeton |
| --- | --- |
| connexion, inscription, renouvellement, mot de passe (`/auth/api/auth/...`) | non |
| restaurants et carte (`/catalogue/...`), créneaux de livraison | non |
| panier, commandes, paiement (`/order/...`), suivi de livraison (`/delivery/v1/deliveries/...`, `/delivery/v1/orders/...`) | oui, tout rôle |
| back-offices (`/catalogue/v1/back-office/...`, `/order/v1/back-office/...`, `/delivery/v1/back-office/...`), statistiques (`/reporting/...`) | oui, `Franchise` ou `Admin` |
| administration des comptes (`/auth/api/admin/...`) | oui, `Admin` |

- Sur un `401` : renouveler le jeton une fois (`POST /auth/api/auth/refresh`), rejouer
  l'appel, et en cas de nouvel échec renvoyer vers la connexion. Ne pas boucler.
- Sur un `403` : l'utilisateur n'a pas le rôle requis. Message « Accès refusé », pas de
  nouvel essai. Masquer dans l'interface ce que son rôle ne permet pas.
- Le renouvellement est une écriture sous `/auth/` : il compte dans la limite de 10 par minute
  et par adresse IP. Renouveler à l'expiration (ou sur `401`), pas à chaque appel.
Une URL sans préfixe connu reçoit un `404` de Kong (`no Route matched with those values`).

## Configuration par front

**front-admin (Vite, port 5173)** — aujourd'hui le proxy Vite envoie `/v1` au Catalogue
(`localhost:3000`). Avec Kong : proxy des préfixes vers Kong, et appels en `/catalogue/v1/...`.

```ts
// vite.config.ts
proxy: {
  '/catalogue': { target: env.VITE_API_PROXY_TARGET || 'http://localhost:8000', changeOrigin: true },
  '/order': { target: env.VITE_API_PROXY_TARGET || 'http://localhost:8000', changeOrigin: true },
  '/reporting': { target: env.VITE_API_PROXY_TARGET || 'http://localhost:8000', changeOrigin: true },
  '/auth': { target: env.VITE_API_PROXY_TARGET || 'http://localhost:8000', changeOrigin: true },
},
```

```bash
# .env.example
VITE_API_PROXY_TARGET=http://localhost:8000
```

Avec le proxy Vite, les appels restent relatifs (`/catalogue/v1/...`) et le CORS n'entre pas
en jeu en développement. Sans proxy, appeler `http://localhost:8000/...` directement :
l'origine `http://localhost:5173` est autorisée par Kong.

**front-web (port 5174 proposé)** — même principe : une variable `VITE_API_URL=http://localhost:8000`
(ou un proxy comme ci-dessus). L'origine `http://localhost:5174` est autorisée par Kong.

**front-mobile (React Native)** — pas de CORS. Attention à l'adresse de Kong :

- émulateur Android : `http://10.0.2.2:8000` (`localhost` désigne l'émulateur lui-même) ;
- simulateur iOS : `http://localhost:8000` ;
- téléphone physique : l'adresse IP de la machine sur le réseau local (`http://192.168.x.x:8000`).
- Metro (Expo) utilise le port 8081 par défaut, déjà pris par l'Adminer du Catalogue : lancer
  avec `npx expo start --port 8084` (ou changer `ADMINER_EXPOSED_PORT`).

## Erreurs renvoyées par Kong

| Statut | Cas | Corps | Conduite à tenir |
| --- | --- | --- | --- |
| `401` | jeton absent, expiré, invalide | `{"message":"Unauthorized"}`, `{"exp":"token expired"}`, `{"message":"Invalid signature"}`... | renouveler le jeton une fois, sinon reconnexion |
| `403` | rôle non autorisé | `{"message":"Forbidden","request_id":"..."}` | message « Accès refusé », pas de nouvel essai |
| `404` | préfixe inconnu | `{"message":"no Route matched with those values","request_id":"..."}` | erreur de développement : vérifier le préfixe |
| `429` | limite de débit | `{"message":"API rate limit exceeded","request_id":"..."}` | message « Trop de tentatives, réessayez dans N s » (N = `Retry-After`), pas de nouvel essai automatique en boucle |
| `502` / `503` | service arrêté, injoignable ou écarté par Kong (santé en échec, SCRUM-126) | `{"message":"...","request_id":"..."}` | message « Service momentanément indisponible » |
| `504` | service trop lent (plus de 10 s, 15 s pour la Commande) | `{"message":"The upstream server is timing out","request_id":"..."}` | même message ; une écriture (commande, paiement) a pu aboutir : recharger l'état avant de réessayer |

Les erreurs métier des services gardent leur format : `{"statusCode","message","error"}`.

**Limites actuelles** (provisoires) : écritures sous `/auth/` 10 par minute et par IP
(connexion, inscription, renouvellement...), écritures du panier (`/order/v1/cart/...`) 120
par minute et par utilisateur, autres écritures sous `/order/` (commande, paiement) 30 par
minute et par utilisateur. Les deux compteurs de la Commande sont séparés : remplir le panier
n'empêche pas de commander.

## En-têtes utiles

| En-tête | Sens | Usage |
| --- | --- | --- |
| `X-Kong-Request-Id` | identifiant de la requête, présent dans les journaux | l'afficher dans les messages d'erreur (« Référence : ... ») |
| `X-Cache-Status` | lecture du Catalogue servie par le cache de Kong (`Hit`) ou non (`Miss`), 30 s au plus | débogage : une modification du back-office apparaît côté client 30 s plus tard au plus |
| `Retry-After` | secondes à attendre après un `429` | message à l'utilisateur, réactivation du bouton |
| `RateLimit-Limit`, `RateLimit-Remaining`, `RateLimit-Reset` | état de la limite (routes limitées) | facultatif |

Ces en-têtes sont lisibles en JavaScript (exposés par le CORS de Kong). Le CORS autorise les
en-têtes de requête `Accept`, `Authorization` et `Content-Type` ; un autre en-tête
personnalisé doit être demandé à l'équipe gateway.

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
