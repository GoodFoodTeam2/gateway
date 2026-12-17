# Intégration des repos à l'API Gateway (Kong)

Une fiche par repo, à copier sous `docs/API-GATEWAY.md` dans le repo correspondant. Chaque
fiche est autonome : ce qu'il faut changer dans le repo, la syntaxe des routes, le réseau
Docker, les ports, les en-têtes, la limite de débit.

| Fiche | Repo(s) | État |
| --- | --- | --- |
| [order.md](order.md) | `order` | réseau à ajouter ; jetons à aligner sur l'Auth ; panier et commandes limités par utilisateur |
| [catalogue.md](catalogue.md) | `catalogue` | réseau à ajouter ; jetons à aligner sur l'Auth |
| [delivery.md](delivery.md) | `delivery` | réseau fait (PR #7) ; jetons à aligner sur l'Auth ; logs et appel direct au Catalogue à faire |
| [auth.md](auth.md) | `auth` | jetons vérifiés par Kong ; réseau, route de santé et clé à fournir ; écarts de contrat à arbitrer |
| [reporting.md](reporting.md) | `reporting` | à intégrer dès le premier `docker-compose.yml` ; réservé aux franchisés et administrateurs |
| [fronts.md](fronts.md) | `front-admin`, `front-web`, `front-mobile` | URL de base, préfixes, jeton, `401` / `403` / `429` |

Conventions communes, en bref :

- URL publique : `http://localhost:8000/<service>/v1/...` ; Kong retire `/<service>`.
- Réseau Docker `goodfood`, alias = nom du repo, Kong appelle le port interne du conteneur.
- Routes `/v1/...` ; administration sous `/v1/back-office/...` ; santé `GET /v1/health`.
- Pas de CORS dans les services ; `X-Kong-Request-Id` dans les logs.
- Jetons de l'Auth (HS256, `iss` `GoodFood.Auth`, `aud` `GoodFood.Services`) vérifiés par Kong sur
  les routes protégées ; back-offices réservés à `Franchise` et `Admin`. Les services vérifient
  toujours le jeton et les droits fins.
- Appels entre services en direct (`http://catalogue:3000`), pas par Kong.
- Échanges asynchrones par l'Event Bus commun (`amqp://…@event-bus:5672`), selon les
  conventions et le catalogue de [../EVENTS.md](../EVENTS.md).
- Santé surveillée par Kong (SCRUM-126) : `GET /v1/health` toutes les 5 s (simple connexion TCP
  tant que l'Auth et le Catalogue n'ont pas de route de santé). Elle doit répondre `200` vite
  (moins de 2 s) et `503` seulement si le service est vraiment inutilisable (base injoignable) :
  après 3 échecs, Kong répond `503` à la place du service jusqu'à 2 succès. Réponse attendue en
  moins de 10 s (15 s pour la Commande), sinon `504`.

Ces fiches sont maintenues dans le repo `GoodFoodTeam2/gateway` (`docs/integration/`) et
mises à jour avec `kong.yml` : un changement de route, de port ou de limite modifie aussi
les fiches concernées.
