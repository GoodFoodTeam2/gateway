# Intégration des repos à l'API Gateway (Kong)

Une fiche par repo, à copier sous `docs/API-GATEWAY.md` dans le repo correspondant. Chaque
fiche est autonome : ce qu'il faut changer dans le repo, la syntaxe des routes, le réseau
Docker, les ports, les en-têtes, la limite de débit.

| Fiche | Repo(s) | État |
| --- | --- | --- |
| [order.md](order.md) | `order` | réseau à ajouter ; panier sur une route dédiée (120 écritures par minute) |
| [catalogue.md](catalogue.md) | `catalogue` | réseau à ajouter |
| [delivery.md](delivery.md) | `delivery` | réseau fait (PR #7) ; logs et appel direct au Catalogue à faire |
| [auth.md](auth.md) | `auth` | repo vide : à intégrer dès le premier `docker-compose.yml` ; format du jeton à fixer |
| [reporting.md](reporting.md) | `reporting` | à intégrer dès le premier `docker-compose.yml` |
| [fronts.md](fronts.md) | `front-admin`, `front-web`, `front-mobile` | URL de base, préfixes, `429` |

Conventions communes, en bref :

- URL publique : `http://localhost:8000/<service>/v1/...` ; Kong retire `/<service>`.
- Réseau Docker `goodfood`, alias = nom du repo, Kong appelle le port interne du conteneur.
- Routes `/v1/...` ; administration sous `/v1/back-office/...` ; santé `GET /v1/health`.
- Pas de CORS dans les services ; `X-Kong-Request-Id` dans les logs.
- Appels entre services en direct (`http://catalogue:3000`), pas par Kong.

Ces fiches sont maintenues dans le repo `GoodFoodTeam2/gateway` (`docs/integration/`) et
mises à jour avec `kong.yml` : un changement de route, de port ou de limite modifie aussi
les fiches concernées.
