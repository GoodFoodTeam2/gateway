# Contribuer à l'API Gateway

## Gitflow

Le dépôt suit le modèle **Gitflow**.

| Branche       | Créée depuis | Fusionnée dans      | Rôle                                         |
| ------------- | ------------ | ------------------- | -------------------------------------------- |
| `main`        | —            | —                   | Configuration en production. Chaque merge = une version taguée |
| `develop`     | `main`       | —                   | Intégration continue du développement        |
| `feature/*`   | `develop`    | `develop`           | Nouvelle fonctionnalité ou chantier technique |
| `release/*`   | `develop`    | `main` et `develop` | Préparation d'une version (stabilisation)    |
| `hotfix/*`    | `main`       | `main` et `develop` | Correctif urgent en production               |

Règles :

- On ne pousse **jamais** directement sur `main` ni sur `develop` : tout passe par une Pull Request.
- Une branche `feature/*` traite un seul sujet et reste courte.
- Nommage : `feature/<ticket>-<sujet-court>`, `release/<x.y.z>`, `hotfix/<sujet-court>`
  (ex. `feature/SCRUM-109-securisation`, `release/0.1.0`).
- Les versions suivent [SemVer](https://semver.org/lang/fr/) et sont taguées sur `main` (`v0.1.0`).

## Messages de commit

Format [Conventional Commits](https://www.conventionalcommits.org/fr/), en français, avec la
référence Jira :

```
<type>(<portée optionnelle>): <description courte à l'impératif> (SCRUM-xxx)
```

Types : `feat`, `fix`, `docs`, `chore`, `refactor`, `test`, `ci`, `build`, `perf`.

Exemple : `feat(routage): exposer le microservice Livraison sous /delivery (SCRUM-108)`.

## Tests

- Toute modification de `kong.yml` arrive avec ses vérifications dans
  [`tests/smoke.sh`](tests/smoke.sh), dans la même PR (nouvelle route, nouveau plugin...).
- Une PR n'est pas prête tant que les tests ne passent pas. On ne supprime pas et on
  n'affaiblit pas une vérification pour faire passer la CI.

## Pull Requests

Avant d'ouvrir une PR :

```bash
docker run --rm -e KONG_DATABASE=off -e KONG_PLUGINS=bundled,goodfood-jwt-claims \
  -e 'KONG_LUA_PACKAGE_PATH=/kong/plugins/?.lua;;' -v "$PWD/plugins:/kong/plugins:ro" \
  -v "$PWD/kong.yml:/kong.yml:ro" kong:3.9.1 kong config parse /kong.yml
docker run --rm -v "$PWD:/mnt:ro" koalaman/shellcheck:v0.10.0 tests/smoke.sh scripts/start-kong.sh
./tests/smoke.sh
```

Une PR doit décrire **quoi** et **pourquoi**, et indiquer comment la tester. Un changement
de route ou de préfixe concerne les fronts : le signaler à leurs équipes.
