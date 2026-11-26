# CLAUDE.md

Contexte pour les assistants de code travaillant sur ce dépôt.

## Projet

**API Gateway** de GoodFood : Kong Gateway 3.9 open source (`kong:3.9.1`), en mode sans base
de données. Toute la configuration est dans [`kong.yml`](kong.yml) ; lancement, routes et
réseau : [README.md](README.md). Fait : SCRUM-108 (routage, CORS), SCRUM-109 première
partie (limitation de débit, journalisation). À faire : SCRUM-109 seconde partie (jetons,
rôles), qui dépend du format des jetons fixé par le service Auth (SCRUM-93).

- Un préfixe par microservice, retiré avant de transmettre (`strip_path: true`) :
  `/delivery/v1/health` → `delivery:3002/v1/health`. Les microservices ne changent pas leurs routes.
- Microservices joints par leur alias sur le réseau Docker partagé `goodfood`, sur le port
  interne du conteneur.
- CORS géré uniquement ici, jamais dans les microservices.
- Routes sensibles : une route d'écriture dédiée (`methods`), prioritaire sur la route
  générale du service, qui porte ses plugins (`rate-limiting` par IP). Les lectures restent
  sur la route générale.
- Sous-ensemble d'un service avec un autre seuil : service Kong dédié dont l'URL remet le
  chemin retiré par `strip_path` (`http://order:3000/v1/cart`), chemins `~/order/v1/cart$` et
  `/order/v1/cart/` (pas `/order/v1/cartx`). Modèle : `order-cart` (120 écritures par minute,
  compteur séparé de `order-writes`). Tout plugin ajouté plus tard au service `order`
  (vérification des jetons) doit aussi l'être sur `order-cart`.
- Webhooks (appelés par un prestataire, sans jeton) : service Kong dédié avec un chemin exact
  (`~/order/v1/payments/webhook$`), sans les plugins des routes d'écriture (limite de débit,
  plus tard jetons). Modèle : `order-payment-webhook`.
- Journal JSON (`file-log`, sortie standard) : tout en-tête sensible ajouté (jeton, cookie,
  clé) doit être retiré dans `custom_fields_by_lua` et vérifié dans `tests/smoke.sh`.
- Dans `tests/smoke.sh`, pas de `printf ... | grep -q` ni de `| head` : avec `pipefail`, un
  SIGPIPE fait échouer le pipeline même si la ligne est trouvée. Utiliser `grep ... <<<"$texte"`.
- API d'administration désactivée : la configuration ne change que par `kong.yml`.
- Les microservices vérifient encore eux-mêmes les jetons et les droits fins (un client ne
  voit que ses données, un franchisé que son restaurant) : Kong ne remplace pas ces contrôles.

## Règles de travail

- Gitflow strict (voir [CONTRIBUTING.md](CONTRIBUTING.md)) : partir de `develop`, créer
  `feature/<ticket>-<sujet>`, ouvrir une PR vers `develop`. Ne jamais commiter sur `main` ou `develop`.
- Commits au format Conventional Commits, en français, avec la référence Jira.
- Documentation et messages en français.
- Avant de proposer une PR, lancer les vérifications de la CI (`.github/workflows/workflow.yml`) :
  validation de `kong.yml` (`kong config parse`), ShellCheck sur `tests/smoke.sh`, puis
  `./tests/smoke.sh`. Ne jamais présenter un changement comme terminé sans les avoir lancées
  et en avoir lu le résultat.
- Toute route ou tout plugin ajouté s'accompagne de vérifications dans `tests/smoke.sh`
  (cas nominal et cas refusé). Ne jamais supprimer ni affaiblir une vérification pour faire
  passer la CI.
- Uniquement les plugins de Kong open source (pas `openid-connect`, `jwt-signer`... réservés
  à Kong Enterprise).
- Versions d'images figées (`kong:3.9.1`, `traefik/whoami:v1.11.0`), jamais `latest`.
- Aucun secret dans le dépôt ; logs sans données personnelles ni jetons (ENF-05).
- Un changement de préfixe ou de route casse les fronts : le signaler.
- Fiches d'intégration des repos (`docs/integration/`) : les mettre à jour dans la même PR
  que tout changement de `kong.yml` ou de port qui les concerne (route, limite, webhook, CORS).
