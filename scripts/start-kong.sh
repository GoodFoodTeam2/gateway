#!/usr/bin/env bash
# Démarrage de Kong (point d'entrée du conteneur, docker-compose.yml).
#
# Les jetons du service Auth sont signés en HS256 avec une clé secrète partagée
# (JWT_SIGNING_KEY dans le repo auth). Kong a besoin de cette clé pour vérifier les jetons,
# mais elle ne doit pas être dans le dépôt, et le plugin jwt de Kong ne sait pas la lire dans
# une variable d'environnement. Ce script copie kong.yml et y ajoute le consommateur
# goodfood-auth avec la clé lue dans GOODFOOD_JWT_SIGNING_KEY, puis lance Kong sur la copie.
#
# Sans ce script (kong.yml seul), aucun jeton n'est accepté : les routes protégées répondent
# 401. La configuration échoue fermée.

set -euo pipefail

SOURCE=/kong/kong.yml
TARGET=/tmp/kong.yml

# Émetteur (claim iss) des jetons du service Auth : le plugin jwt choisit la clé d'après lui.
ISSUER=GoodFood.Auth

key="${GOODFOOD_JWT_SIGNING_KEY:-}"
if ((${#key} < 32)); then
  echo >&2 "GOODFOOD_JWT_SIGNING_KEY doit contenir au moins 32 caractères (même valeur que JWT_SIGNING_KEY dans le repo auth)."
  exit 1
fi
if [[ "$key" =~ [[:cntrl:]] ]]; then
  echo >&2 "GOODFOOD_JWT_SIGNING_KEY ne doit pas contenir de caractère de contrôle (retour à la ligne...)."
  exit 1
fi

if grep -q -E '^consumers:' "$SOURCE"; then
  echo >&2 "$SOURCE ne doit pas déclarer de consommateurs : ils sont ajoutés par ce script."
  exit 1
fi

# Chaîne YAML entre apostrophes : seule l'apostrophe est à doubler.
quoted="'${key//\'/\'\'}'"

{
  cat "$SOURCE"
  printf '\n# Ajouté au démarrage par scripts/start-kong.sh (clé hors du dépôt).\n'
  printf 'consumers:\n'
  printf '  - username: goodfood-auth\n'
  printf '    jwt_secrets:\n'
  printf '      - key: %s\n' "$ISSUER"
  printf '        algorithm: HS256\n'
  printf '        secret: %s\n' "$quoted"
} >"$TARGET"
chmod 600 "$TARGET"

export KONG_DECLARATIVE_CONFIG="$TARGET"
unset GOODFOOD_JWT_SIGNING_KEY
exec /docker-entrypoint.sh kong docker-start
