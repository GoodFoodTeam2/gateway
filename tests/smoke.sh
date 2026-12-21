#!/usr/bin/env bash
# Tests de bout en bout de la configuration Kong (kong.yml).
#
# Démarre Kong avec de faux microservices (tests/docker-compose.test.yml), vérifie le routage,
# le CORS, les jetons, la limite de débit et le journal par de vraies requêtes HTTP, puis
# arrête tout.
#
#   ./tests/smoke.sh          lance l'environnement, les tests, puis l'arrête
#   KEEP=1 ./tests/smoke.sh   laisse l'environnement démarré (débogage)
#
# Prérequis : Docker (avec Compose), curl et openssl. Port utilisé : 18000 (KONG_TEST_PORT).

set -euo pipefail

cd "$(dirname "$0")/.."

PORT="${KONG_TEST_PORT:-18000}"
BASE="http://localhost:${PORT}"
COMPOSE=(docker compose -p goodfood-gateway-test -f docker-compose.yml -f tests/docker-compose.test.yml)

# Clé de signature des jetons de test : propre aux tests, sans valeur ailleurs (pas un secret).
export JWT_SIGNING_KEY='cle-de-test-du-depot-gateway-non-secrete-0123456789'

failures=0
passed=0

cleanup() {
  if [[ "${KEEP:-0}" != "1" ]]; then
    "${COMPOSE[@]}" down --remove-orphans >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

pass() {
  passed=$((passed + 1))
  echo "  ok   $1"
}

fail() {
  failures=$((failures + 1))
  echo "  ÉCHEC $1"
  echo "       $2"
}

# request <description> <curl args...> : réponse complète (en-têtes + corps) dans $response
request() {
  response="$(curl -s -i --max-time 5 "$@" || true)"
}

# Pas de « printf ... | grep -q » ni de « | head » dans les vérifications : avec pipefail, la
# commande qui écrit reçoit SIGPIPE quand grep ou head s'arrête avant la fin d'un long texte
# (journal), et le pipeline échoue même si la ligne a été trouvée. Le texte est passé à grep
# par une redirection (<<<), sans pipeline.

# expect_status <description> <code attendu>
expect_status() {
  local first_line status
  first_line="${response%%$'\n'*}"
  status="$(awk '{print $2}' <<<"$first_line")"
  if [[ "$status" == "$2" ]]; then pass "$1"; else fail "$1" "statut attendu $2, reçu '${status}'"; fi
}

# expect_line <description> <regex> : une ligne de la réponse correspond (insensible à la casse)
expect_line() {
  if grep -q -i -E "$2" <<<"${response//$'\r'/}"; then
    pass "$1"
  else
    fail "$1" "aucune ligne ne correspond à : $2"
  fi
}

# expect_no_line <description> <regex>
expect_no_line() {
  if grep -q -i -E "$2" <<<"${response//$'\r'/}"; then
    fail "$1" "ligne inattendue : $2"
  else
    pass "$1"
  fi
}

# Jetons au format du service Auth : JWT HS256, iss GoodFood.Auth, aud GoodFood.Services,
# claims sub, role (Client, Franchise, Admin) et restaurant_id pour un franchisé.
base64url() {
  openssl base64 -A | tr '+/' '-_' | tr -d '='
}

# sign <en-tête JSON> <charge utile JSON> [clé] [condensat] : jeton signé en HMAC
# (SHA-256 par défaut)
sign() {
  local header payload signature
  header="$(printf '%s' "$1" | base64url)"
  payload="$(printf '%s' "$2" | base64url)"
  signature="$(printf '%s' "${header}.${payload}" |
    openssl dgst "-${4:-sha256}" -hmac "${3:-$JWT_SIGNING_KEY}" -binary | base64url)"
  printf '%s.%s.%s' "$header" "$payload" "$signature"
}

HS256='{"alg":"HS256","typ":"JWT"}'
EXP="$(($(date +%s) + 3600))"

# Les accolades des objets JSON sont ajoutées dans les fonctions ci-dessous, jamais écrites
# dans un "$(...)" : bash 3.2 (macOS) y fait à tort une expansion d'accolades ({a,b} -> a b)
# et le jeton serait tronqué.

# sign_claims <claims JSON, sans accolades> [clé] : jeton HS256 portant ces claims
sign_claims() {
  sign "$HS256" "{$1}" "${2:-$JWT_SIGNING_KEY}"
}

# json_base64url <membres JSON, sans accolades> : objet JSON encodé en base64url
json_base64url() {
  printf '{%s}' "$1" | base64url
}

# token <sub> <role> [claims JSON supplémentaires, avec virgule initiale]
token() {
  sign_claims "\"sub\":\"$1\",\"role\":\"$2\",\"iss\":\"GoodFood.Auth\",\"aud\":\"GoodFood.Services\",\"exp\":${EXP}${3:-}"
}

CLIENT_ID='11111111-1111-4111-8111-111111111111'
CLIENT="$(token "$CLIENT_ID" Client)"
OTHER_CLIENT="$(token 33333333-3333-4333-8333-333333333333 Client)"
FRANCHISE="$(token 22222222-2222-4222-8222-222222222222 Franchise ',"restaurant_id":"44444444-4444-4444-8444-444444444444"')"
ADMIN="$(token 55555555-5555-4555-8555-555555555555 Admin)"
COURIER="$(token 88888888-8888-4888-8888-888888888888 Courier)"

echo "Démarrage de Kong et des faux microservices..."
if ! startup="$("${COMPOSE[@]}" up -d --wait --quiet-pull 2>&1)"; then
  echo "$startup"
  "${COMPOSE[@]}" logs kong | tail -n 50
  exit 1
fi

echo "Routage vers chaque microservice (préfixe retiré)"
for svc in auth catalogue order delivery reporting; do
  request "${BASE}/${svc}/v1/health"
  expect_status "/${svc}/v1/health : 200" 200
  expect_line "/${svc}/v1/health : reçu par ${svc}" "^Name: ${svc}$"
  expect_line "/${svc}/v1/health : transmis en /v1/health" "^GET /v1/health HTTP"
  expect_line "/${svc}/v1/health : Host ${svc}:<port>, comme sans upstream" "^Host: ${svc}:[0-9]+$"
done

echo "Limite du corps HTTP"
response="$(head -c 2097153 /dev/zero | curl -s -i --max-time 5 \
  -H 'Expect:' -X POST "${BASE}/order/v1/payments/webhook" --data-binary @-)"
expect_status "requête supérieure à 2 Mio refusée par Kong" 413

echo "Chemin et paramètres conservés"
request "${BASE}/catalogue/v1/restaurants/abc/products?page=2&limit=10"
expect_line "chemin complet et query string transmis" "^GET /v1/restaurants/abc/products\?page=2&limit=10 HTTP"

echo "Requêtes sans route"
request "${BASE}/v1/health"
expect_status "/v1/health sans préfixe : 404" 404
request "${BASE}/deliveryx/v1/health"
expect_status "/deliveryx/... (préfixe inconnu) : 404" 404
request "${BASE}/delivery"
expect_status "/delivery sans barre finale : 404" 404

echo "En-têtes transmis aux microservices"
request "${BASE}/order/v1/orders" -H "Authorization: Bearer ${CLIENT}" -H 'X-GoodFood-User-Id: usurpation'
expect_line "Authorization transmis tel quel" "^Authorization: Bearer ${CLIENT}$"
expect_line "préfixe d'origine fourni (X-Forwarded-Prefix)" "^X-Forwarded-Prefix: /order/$"
expect_no_line "en-tête interne X-GoodFood-User-Id jamais transmis (même envoyé par le client)" "^X-GoodFood-User-Id:"
request "${BASE}/catalogue/v1/restaurants" -H 'X-GoodFood-User-Id: usurpation'
expect_no_line "X-GoodFood-User-Id retiré aussi sur une route publique" "^X-GoodFood-User-Id:"

echo "CORS"
# Origine inconnue acceptée si Kong renvoie « * » ou cette origine. (Avec une seule origine
# configurée, Kong la renvoie toujours : le navigateur bloque quand même la réponse.)
UNKNOWN_ORIGIN_ALLOWED='^Access-Control-Allow-Origin: (\*|https://site-inconnu\.example)$'
request -X OPTIONS "${BASE}/order/v1/orders" \
  -H 'Origin: http://localhost:5173' \
  -H 'Access-Control-Request-Method: POST' \
  -H 'Access-Control-Request-Headers: authorization,content-type'
expect_status "preflight d'une origine autorisée : 200" 200
expect_line "preflight : origine autorisée renvoyée" "^Access-Control-Allow-Origin: http://localhost:5173$"
expect_line "preflight : en-tête Authorization autorisé" "^Access-Control-Allow-Headers: .*Authorization"
expect_no_line "preflight : pas transmis au microservice" "^Name: "

request -X OPTIONS "${BASE}/order/v1/orders" \
  -H 'Origin: https://site-inconnu.example' \
  -H 'Access-Control-Request-Method: POST'
expect_no_line "preflight d'une origine inconnue : refusée" "${UNKNOWN_ORIGIN_ALLOWED}"

request "${BASE}/catalogue/v1/restaurants" -H 'Origin: http://localhost:5173'
expect_line "GET d'une origine autorisée : Access-Control-Allow-Origin" "^Access-Control-Allow-Origin: http://localhost:5173$"
expect_no_line "pas de cookies autorisés (Bearer uniquement)" "^Access-Control-Allow-Credentials: true"

request "${BASE}/catalogue/v1/restaurants" -H 'Origin: https://site-inconnu.example'
expect_no_line "GET d'une origine inconnue : refusée" "${UNKNOWN_ORIGIN_ALLOWED}"

echo "En-têtes des réponses"
# En-têtes seuls : le corps des faux microservices recopie les en-têtes reçus (dont « Via »).
request -D - -o /dev/null "${BASE}/delivery/v1/health"
expect_line "identifiant de requête renvoyé (X-Kong-Request-Id)" "^X-Kong-Request-Id: [0-9a-f]{32}$"
expect_no_line "version de Kong non divulguée (Server)" "^Server: .*kong"
expect_no_line "version de Kong non divulguée (Via)" "^Via: "
request -D - -o /dev/null "${BASE}/inconnu"
expect_no_line "version de Kong non divulguée sur un 404 de Kong" "^(Server: .*kong|Via: )"

echo "Jetons : routes protégées sans jeton (401, non transmises)"
# Lectures seulement : une écriture consommerait les compteurs de la limite de débit.
for path in \
  /order/v1/orders \
  /order/v1/cart \
  /order/v1/back-office/orders \
  /catalogue/v1/back-office/restaurants \
  /delivery/v1/deliveries/abc \
  /delivery/v1/orders/abc/delivery \
  /delivery/v1/back-office/restaurants/abc/deliveries \
  /reporting/v1/statistics \
  /auth/api/admin/users; do
  request "${BASE}${path}"
  expect_status "${path} sans jeton : 401" 401
  expect_no_line "${path} sans jeton : non transmis" "^Name: "
done
# Écritures sur une partie protégée d'un service qui a aussi une route d'écriture publique
# (auth-writes) : la route protégée doit l'emporter.
request -X PUT "${BASE}/auth/api/admin/users/abc/role"
expect_status "PUT /auth/api/admin/... sans jeton : 401 (pas la route publique auth-writes)" 401
request -X PATCH "${BASE}/order/v1/back-office/orders/abc/status"
expect_status "PATCH /order/v1/back-office/... sans jeton : 401" 401
request -X POST "${BASE}/delivery/v1/deliveries/abc/status"
expect_status "POST /delivery/v1/deliveries/.../status sans jeton : 401" 401
request "${BASE}/order/v1/orders" -H 'Origin: http://localhost:5173'
expect_line "401 : en-têtes CORS présents (lisible par le front)" "^Access-Control-Allow-Origin: http://localhost:5173$"
expect_line "401 : schéma attendu indiqué (WWW-Authenticate)" "^WWW-Authenticate: Bearer"

echo "Jetons : routes publiques"
request "${BASE}/catalogue/v1/restaurants/abc/products"
expect_status "carte d'un restaurant sans jeton : 200" 200
request "${BASE}/delivery/v1/restaurants/abc/delivery-slots"
expect_status "créneaux de livraison sans jeton : 200" 200
request "${BASE}/auth/api/auth/me"
expect_status "Auth hors administration sans jeton : 200" 200
request -X POST "${BASE}/order/v1/payments/webhook"
expect_status "webhook Stripe sans jeton : 200" 200

echo "Jetons : jetons refusés (401)"
SUB_ROLE="\"sub\":\"${CLIENT_ID}\",\"role\":\"Client\""
ISS='"iss":"GoodFood.Auth"'
AUD='"aud":"GoodFood.Services"'
# expect_rejected <description> <jeton> <motif attendu dans la réponse (regex)>
# Le motif garantit que le jeton est refusé pour la raison testée (et pas, par exemple, parce
# qu'il serait mal formé).
expect_rejected() {
  request "${BASE}/order/v1/orders" -H "Authorization: Bearer $2"
  expect_status "$1 : 401" 401
  expect_line "$1 : motif « $3 »" "$3"
  expect_no_line "$1 : non transmis" "^Name: "
}
expect_rejected "signé avec une autre clé" \
  "$(sign_claims "${SUB_ROLE},${ISS},${AUD},\"exp\":${EXP}" 'une-autre-cle-de-signature-de-32-caracteres-au-moins')" \
  'Invalid signature'
expect_rejected "expiré" \
  "$(sign_claims "${SUB_ROLE},${ISS},${AUD},\"exp\":$(($(date +%s) - 60))")" \
  '"exp": ?"token expired"'
expect_rejected "sans expiration (exp)" \
  "$(sign_claims "${SUB_ROLE},${ISS},${AUD}")" \
  '"exp": ?"must be a number"'
expect_rejected "émetteur inconnu (iss)" \
  "$(sign_claims "${SUB_ROLE},\"iss\":\"Autre.Auth\",${AUD},\"exp\":${EXP}")" \
  "No credentials found for given 'iss'"
expect_rejected "sans émetteur (iss)" \
  "$(sign_claims "${SUB_ROLE},${AUD},\"exp\":${EXP}")" \
  "No mandatory 'iss' in claims"
expect_rejected "audience incorrecte (aud)" \
  "$(sign_claims "${SUB_ROLE},${ISS},\"aud\":\"Autre.Service\",\"exp\":${EXP}")" \
  'Invalid audience'
expect_rejected "sans audience (aud)" \
  "$(sign_claims "${SUB_ROLE},${ISS},\"exp\":${EXP}")" \
  'Invalid audience'
expect_rejected "sans sujet (sub)" \
  "$(sign_claims "\"role\":\"Client\",${ISS},${AUD},\"exp\":${EXP}")" \
  'Invalid subject'
expect_rejected "algorithme none (sans signature)" \
  "$(json_base64url '"alg":"none","typ":"JWT"').$(json_base64url "${SUB_ROLE},${ISS},${AUD},\"exp\":${EXP}")." \
  'Bad token; invalid alg'
expect_rejected "autre algorithme que celui de la clé (HS512)" \
  "$(sign "$(printf '{%s}' '"alg":"HS512","typ":"JWT"')" "$(printf '{%s}' "${SUB_ROLE},${ISS},${AUD},\"exp\":${EXP}")" "$JWT_SIGNING_KEY" sha512)" \
  'Invalid algorithm'
# Charge utile modifiée (rôle Admin) en gardant la signature d'un jeton Client.
forged="${CLIENT%%.*}.$(json_base64url "\"sub\":\"${CLIENT_ID}\",\"role\":\"Admin\",${ISS},${AUD},\"exp\":${EXP}").${CLIENT##*.}"
request "${BASE}/catalogue/v1/back-office/restaurants" -H "Authorization: Bearer ${forged}"
expect_status "rôle modifié sans nouvelle signature : 401" 401
expect_line "rôle modifié sans nouvelle signature : motif" 'Invalid signature'
request "${BASE}/order/v1/orders?jwt=${OTHER_CLIENT}"
expect_status "jeton dans l'URL (?jwt=) ignoré : 401" 401
request "${BASE}/order/v1/orders" -H "Authorization: Basic ${CLIENT}"
expect_status "schéma autre que Bearer : 401" 401

echo "Jetons : jetons acceptés"
request "${BASE}/order/v1/orders" -H "Authorization: Bearer ${CLIENT}"
expect_status "Commande : client connecté, 200" 200
expect_line "Commande : transmis en /v1/orders" "^GET /v1/orders HTTP"
request "${BASE}/order/v1/orders" -H "Authorization: Bearer $(token "$CLIENT_ID" Client ',"aud":["Autre.Service","GoodFood.Services"]')"
expect_status "audience en liste contenant GoodFood.Services : 200" 200
request "${BASE}/delivery/v1/deliveries/abc" -H "Authorization: Bearer ${CLIENT}"
expect_line "Livraison : transmis en /v1/deliveries/abc" "^GET /v1/deliveries/abc HTTP"
request "${BASE}/delivery/v1/orders/abc/delivery" -H "Authorization: Bearer ${CLIENT}"
expect_line "Livraison : transmis en /v1/orders/abc/delivery" "^GET /v1/orders/abc/delivery HTTP"

echo "Rôles : routes d'administration"
# expect_role <description> <statut attendu> <jeton> <curl args...>
expect_role() {
  local description="$1" status="$2" jwt="$3"
  shift 3
  request "$@" -H "Authorization: Bearer ${jwt}"
  expect_status "$description : $status" "$status"
  if [[ "$status" == 403 ]]; then
    expect_no_line "$description : non transmis" "^Name: "
    expect_line "$description : motif « Forbidden »" "Forbidden"
  fi
}
expect_role "back-office Catalogue, client" 403 "$CLIENT" "${BASE}/catalogue/v1/back-office/restaurants"
expect_role "back-office Catalogue, franchisé" 200 "$FRANCHISE" "${BASE}/catalogue/v1/back-office/restaurants?page=2"
expect_line "back-office Catalogue : transmis en /v1/back-office/restaurants (paramètres conservés)" "^GET /v1/back-office/restaurants\?page=2 HTTP"
expect_line "back-office Catalogue : reçu par le Catalogue" "^Name: catalogue$"
expect_role "back-office Catalogue, administrateur" 200 "$ADMIN" "${BASE}/catalogue/v1/back-office/restaurants"
expect_role "back-office Commande, client" 403 "$CLIENT" -X PATCH "${BASE}/order/v1/back-office/orders/abc/status"
expect_role "back-office Commande, franchisé (écriture)" 200 "$FRANCHISE" -X PATCH "${BASE}/order/v1/back-office/restaurants/abc/orders/def/status"
expect_line "back-office Commande : transmis tel quel" "^PATCH /v1/back-office/restaurants/abc/orders/def/status HTTP"
expect_no_line "back-office Commande : écritures non limitées" "^RateLimit-"
expect_role "back-office Livraison, client" 403 "$CLIENT" "${BASE}/delivery/v1/back-office/restaurants/abc/deliveries"
expect_role "back-office Livraison, franchisé" 200 "$FRANCHISE" -X PUT "${BASE}/delivery/v1/back-office/restaurants/abc/deliveries/def/courier"
expect_line "back-office Livraison : transmis tel quel" "^PUT /v1/back-office/restaurants/abc/deliveries/def/courier HTTP"
echo "Rôles : routes du livreur"
for path in /delivery/v1/deliveries/available /delivery/v1/deliveries/mine; do
  request "${BASE}${path}"
  expect_status "${path} sans jeton : 401" 401
  expect_no_line "${path} sans jeton : non transmis" "^Name: "
  expect_role "${path}, client" 403 "$CLIENT" "${BASE}${path}"
  expect_role "${path}, franchisé" 403 "$FRANCHISE" "${BASE}${path}"
  expect_role "${path}, administrateur" 403 "$ADMIN" "${BASE}${path}"
done
expect_role "livraisons disponibles, livreur" 200 "$COURIER" "${BASE}/delivery/v1/deliveries/available?restaurantId=abc&page=2"
expect_line "livraisons disponibles : transmis en /v1/deliveries/available (paramètres conservés)" "^GET /v1/deliveries/available\?restaurantId=abc&page=2 HTTP"
expect_line "livraisons disponibles : reçu par la Livraison" "^Name: delivery$"
expect_role "mes livraisons, livreur" 200 "$COURIER" "${BASE}/delivery/v1/deliveries/mine"
expect_line "mes livraisons : transmis en /v1/deliveries/mine" "^GET /v1/deliveries/mine HTTP"
# Variantes (barre finale, casse, suffixe) : route générale, la Livraison répond 404.
expect_role "livraisons disponibles avec barre finale : route générale" 200 "$CLIENT" "${BASE}/delivery/v1/deliveries/available/"
expect_line "barre finale : transmis tel quel" "^GET /v1/deliveries/available/ HTTP"
expect_role "livraisons disponibles, casse différente : route générale" 200 "$CLIENT" "${BASE}/delivery/v1/deliveries/Available"
expect_role "suffixe après mine : route générale" 200 "$CLIENT" "${BASE}/delivery/v1/deliveries/minex"
expect_line "suffixe après mine : transmis tel quel" "^GET /v1/deliveries/minex HTTP"
# Chemins détournés, normalisés par Kong avant le routage : réservés au livreur.
expect_role "chemin détourné (//) vers mes livraisons, client" 403 "$CLIENT" --path-as-is "${BASE}/delivery/v1//deliveries/mine"
expect_role "chemin détourné (../) vers mes livraisons, client" 403 "$CLIENT" --path-as-is "${BASE}/delivery/v1/deliveries/x/../mine"
expect_role "chemin encodé (%6D) vers mes livraisons, client" 403 "$CLIENT" "${BASE}/delivery/v1/deliveries/%6Dine"
# Réservation : route générale, rôle vérifié par la Livraison.
expect_role "réservation, livreur" 200 "$COURIER" -X POST "${BASE}/delivery/v1/deliveries/abc/claim"
expect_line "réservation : transmis tel quel" "^POST /v1/deliveries/abc/claim HTTP"
expect_role "désistement, livreur" 200 "$COURIER" -X DELETE "${BASE}/delivery/v1/deliveries/abc/claim"
expect_line "désistement : transmis tel quel" "^DELETE /v1/deliveries/abc/claim HTTP"

expect_role "Reporting, client" 403 "$CLIENT" "${BASE}/reporting/v1/statistics"
expect_role "Reporting, franchisé" 200 "$FRANCHISE" "${BASE}/reporting/v1/statistics"
expect_line "Reporting : transmis en /v1/statistics" "^GET /v1/statistics HTTP"
expect_role "Reporting, administrateur" 200 "$ADMIN" "${BASE}/reporting/v1/statistics"
expect_role "administration Auth, franchisé" 403 "$FRANCHISE" -X PUT "${BASE}/auth/api/admin/users/abc/role"
expect_role "administration Auth, client (lecture)" 403 "$CLIENT" "${BASE}/auth/api/admin/users"
expect_role "administration Auth, administrateur" 200 "$ADMIN" -X PUT "${BASE}/auth/api/admin/users/abc/role"
expect_line "administration Auth : transmis en /api/admin/users/abc/role" "^PUT /api/admin/users/abc/role HTTP"
expect_no_line "administration Auth : hors limite des écritures de l'Auth" "^RateLimit-"
expect_role "rôle absent" 403 \
  "$(sign_claims "\"sub\":\"${CLIENT_ID}\",${ISS},${AUD},\"exp\":${EXP}")" \
  "${BASE}/reporting/v1/statistics"
expect_role "rôle en minuscules (noms exacts de l'Auth)" 403 "$(token "$CLIENT_ID" admin)" "${BASE}/reporting/v1/statistics"

echo "Rôles : chemins détournés vers une route publique"
expect_role "casse modifiée (/v1/Back-Office), client" 403 "$CLIENT" "${BASE}/catalogue/v1/Back-Office/restaurants"
expect_role "casse modifiée (/v1/Back-Office), franchisé" 200 "$FRANCHISE" "${BASE}/catalogue/v1/Back-Office/restaurants"
expect_line "casse modifiée : transmis en /v1/back-office/restaurants" "^GET /v1/back-office/restaurants HTTP"
expect_role "casse modifiée (/api/Admin), franchisé" 403 "$FRANCHISE" -X PUT "${BASE}/auth/API/Admin/users/abc/role"
expect_role "casse modifiée (/v1/BACK-OFFICE Commande), client" 403 "$CLIENT" "${BASE}/order/v1/BACK-OFFICE/orders"
for path in \
  /catalogue//v1/back-office/restaurants \
  /catalogue/v1//back-office/restaurants \
  /catalogue/v1/./back-office/restaurants \
  /catalogue/v1/x/../back-office/restaurants \
  /catalogue/v1/back%2Doffice/restaurants; do
  request --path-as-is "${BASE}${path}"
  expect_status "${path} sans jeton : 401" 401
done
# %2F reste encodé : le Catalogue reçoit /v1%2Fback-office/..., qui n'est pas une de ses routes.
request "${BASE}/catalogue/v1%2Fback-office/restaurants"
expect_no_line "/v1%2Fback-office : jamais transmis décodé en /v1/back-office" "^GET /v1/back-office/"

echo "Limite de débit"
# Fenêtres d'une minute calées sur l'horloge : on évite de commencer en fin de minute, où les
# requêtes se répartiraient sur deux fenêtres (compteurs remis à zéro entre les deux).
seconds="$(date +%S)"
if ((10#$seconds > 45)); then
  echo "  (attente de la minute suivante : $((60 - 10#$seconds)) s)"
  sleep $((60 - 10#$seconds))
fi

# send_many <nombre> <curl args...> : statuts HTTP des requêtes, séparés par des espaces
send_many() {
  local count="$1" statuses=""
  shift
  for _ in $(seq 1 "$count"); do
    statuses+="$(curl -s -o /dev/null --max-time 5 -w '%{http_code}' "$@" || true) "
  done
  printf '%s' "$statuses"
}

# expect_all <description> <statuts> <code attendu> : tous les statuts valent le code attendu
expect_all() {
  local status
  for status in $2; do
    if [[ "$status" != "$3" ]]; then
      fail "$1" "statuts reçus : $2"
      return
    fi
  done
  pass "$1"
}

statuses="$(send_many 10 -X POST "${BASE}/auth/api/auth/login")"
expect_all "Auth : 10 écritures par minute acceptées" "$statuses" 200
request -X POST "${BASE}/auth/api/auth/login" -H 'Origin: http://localhost:5173'
expect_status "Auth : 11e écriture de la minute refusée (429)" 429
expect_line "429 : délai avant un nouvel essai (Retry-After)" "^Retry-After: [0-9]+$"
expect_line "429 : limite indiquée (RateLimit-Limit)" "^RateLimit-Limit: 10$"
expect_line "429 : en-têtes CORS présents (lisible par le front)" "^Access-Control-Allow-Origin: http://localhost:5173$"
expect_no_line "429 : requête non transmise au microservice" "^Name: "
request "${BASE}/auth/api/auth/me"
expect_status "Auth : lectures non limitées pendant ce temps" 200

# Commande : limite par utilisateur (claim sub). Clients propres à ces tests, pour partir de
# compteurs vides.
BUYER="Authorization: Bearer $(token 66666666-6666-4666-8666-666666666666 Client)"
SECOND_BUYER="Authorization: Bearer $(token 77777777-7777-4777-8777-777777777777 Client)"
statuses="$(send_many 30 -X POST "${BASE}/order/v1/orders" -H "$BUYER")"
expect_all "Commande : 30 écritures par minute acceptées" "$statuses" 200
request -X POST "${BASE}/order/v1/orders" -H "$BUYER"
expect_status "Commande : 31e écriture de la minute refusée (429)" 429
expect_line "Commande 429 : limite indiquée (RateLimit-Limit: 30)" "^RateLimit-Limit: 30$"
request -X PATCH "${BASE}/order/v1/orders/abc" -H "$BUYER"
expect_status "Commande : limite commune à toutes les écritures (PATCH)" 429
request "${BASE}/order/v1/orders" -H "$BUYER"
expect_status "Commande : lectures non limitées" 200
request -X POST "${BASE}/order/v1/orders" -H "$SECOND_BUYER"
expect_status "Commande : limite par utilisateur (autre client, même adresse IP : accepté)" 200
request -X POST "${BASE}/order/v1/orders" -H "$BUYER" -H 'X-GoodFood-User-Id: 77777777-7777-4777-8777-777777777777'
expect_status "Commande : X-GoodFood-User-Id envoyé par le client sans effet sur la limite" 429
request -X POST "${BASE}/order/v1/orders"
expect_status "Commande : écriture sans jeton refusée avant la limite (401)" 401

echo "Panier : route dédiée, seuil relevé"
# La limite des écritures de la Commande est épuisée à ce stade pour ce client : le panier a
# son propre compteur et passe quand même.
request -X POST "${BASE}/order/v1/cart/items?source=test" -H "$BUYER"
expect_status "panier : écriture acceptée malgré la limite de la Commande épuisée" 200
expect_line "panier : reçu par la Commande" "^Name: order$"
expect_line "panier : transmis en /v1/cart/items (paramètres conservés)" "^POST /v1/cart/items\?source=test HTTP"
expect_line "panier : Authorization transmis tel quel" "^${BUYER}$"
expect_line "panier : limite propre indiquée (RateLimit-Limit: 120)" "^RateLimit-Limit: 120$"
request -X PATCH "${BASE}/order/v1/cart/items/abc" -H "$BUYER"
expect_line "panier : PATCH transmis en /v1/cart/items/abc" "^PATCH /v1/cart/items/abc HTTP"
request -X DELETE "${BASE}/order/v1/cart" -H "$BUYER"
expect_line "panier : DELETE /order/v1/cart transmis en /v1/cart" "^DELETE /v1/cart HTTP"
# 3 écritures du panier faites ci-dessus : 117 de plus atteignent la limite de 120.
statuses="$(send_many 117 -X POST "${BASE}/order/v1/cart/items" -H "$BUYER")"
expect_all "panier : 120 écritures par minute acceptées" "$statuses" 200
request -X POST "${BASE}/order/v1/cart/items" -H "$BUYER"
expect_status "panier : 121e écriture de la minute refusée (429)" 429
expect_line "panier 429 : délai avant un nouvel essai (Retry-After)" "^Retry-After: [0-9]+$"
expect_no_line "panier 429 : requête non transmise au microservice" "^Name: "
request -X DELETE "${BASE}/order/v1/cart/items/abc" -H "$BUYER"
expect_status "panier : limite commune à toutes les écritures du panier (DELETE)" 429
request -X POST "${BASE}/order/v1/cart/items" -H "$SECOND_BUYER"
expect_status "panier : limite par utilisateur (autre client, même adresse IP : accepté)" 200
request "${BASE}/order/v1/cart" -H "$BUYER"
expect_status "panier : lectures non limitées" 200
expect_line "panier : lecture transmise en /v1/cart" "^GET /v1/cart HTTP"
request -X POST "${BASE}/order/v1/cart/items"
expect_status "panier : écriture sans jeton (401)" 401
request -X POST "${BASE}/order/v1/cartx" -H "$BUYER"
expect_status "/order/v1/cartx : hors panier, limite de la Commande (429)" 429
expect_line "/order/v1/cartx : limite de la Commande (RateLimit-Limit: 30)" "^RateLimit-Limit: 30$"

statuses="$(send_many 15 -X POST "${BASE}/delivery/v1/deliveries/abc/status" -H "Authorization: Bearer ${CLIENT}")"
expect_all "Livraison : écritures non limitées" "$statuses" 200

echo "Webhook de paiement (Stripe) : sans jeton, hors limite de débit"
# La limite des écritures de la Commande est épuisée à ce stade pour BUYER (tests ci-dessus) :
# le webhook, appelé sans jeton, doit pourtant passer, et lui seul (chemin exact).
body='{"id":"evt_test","type":"payment_intent.succeeded"}'
request -X POST "${BASE}/order/v1/payments/webhook?source=test" \
  -H 'Stripe-Signature: t=1700000000,v1=signature-de-test' \
  -H 'Content-Type: application/json' \
  --data-raw "$body"
expect_status "webhook accepté malgré la limite des écritures épuisée" 200
expect_line "webhook reçu par la Commande" "^Name: order$"
expect_line "webhook transmis en /v1/payments/webhook (paramètres conservés)" "^POST /v1/payments/webhook\?source=test HTTP"
expect_line "Stripe-Signature transmis tel quel" "^Stripe-Signature: t=1700000000,v1=signature-de-test$"
expect_line "corps transmis sans modification (même taille)" "^Content-Length: ${#body}$"
expect_no_line "pas d'en-têtes de limite de débit sur le webhook" "^RateLimit-"

statuses="$(send_many 40 -X POST "${BASE}/order/v1/payments/webhook")"
expect_all "webhook : 40 appels dans la minute acceptés" "$statuses" 200

request -X POST "${BASE}/order/v1/payments/webhook/autre"
expect_status "sous-chemin du webhook sans jeton : 401 comme les autres écritures" 401
request -X POST "${BASE}/order/v1/payments/webhook/autre" -H "$BUYER"
expect_status "sous-chemin du webhook : limité comme les autres écritures" 429
request -X POST "${BASE}/order/v1/payments/webhook/" -H "$BUYER"
expect_status "webhook avec / final : limité comme les autres écritures" 429
request -X POST "${BASE}/order/v1/orders/abc/payments" -H "$BUYER"
expect_status "autre écriture de paiement (front) : toujours limitée" 429
request "${BASE}/order/v1/payments/webhook"
expect_status "GET sur le chemin du webhook sans jeton : route générale de la Commande (401)" 401
request "${BASE}/order/v1/payments/webhook" -H "$BUYER"
expect_status "GET sur le chemin du webhook avec jeton : route générale de la Commande" 200

echo "Journal des requêtes"
# log_line <identifiant> : ligne du journal JSON de la requête (écrite de façon asynchrone)
log_line() {
  local line=""
  for _ in $(seq 1 20); do
    line="$("${COMPOSE[@]}" logs --no-log-prefix kong 2>/dev/null | grep -F "\"id\":\"$1\"" || true)"
    [[ -n "$line" ]] && break
    sleep 0.25
  done
  printf '%s' "$line"
}

request -D - -o /dev/null "${BASE}/delivery/v1/deliveries/abc?page=2&private=parametre-secret-du-test" \
  -H "Authorization: Bearer ${CLIENT}" \
  -H 'Cookie: session=cookie-secret-du-test' \
  -H 'X-Api-Key: cle-secrete-du-test' \
  -H 'Stripe-Signature: signature-secrete-du-test'
request_id="$(printf '%s' "$response" | tr -d '\r' | sed -n 's/^X-Kong-Request-Id: //Ip')"
response="$(log_line "$request_id")"
expect_line "une ligne JSON par requête, avec son identifiant" "^\{.*\"id\":\"${request_id}\""
expect_line "route journalisée par son nom" "\"route\":\"delivery-deliveries\""
expect_line "service journalisé par son nom" "\"service\":\"delivery-deliveries\""
expect_line "statut journalisé" "\"status\":200"
expect_line "chemin sans paramètres journalisé" '"uri":"\\?/delivery\\?/v1\\?/deliveries\\?/abc"'
expect_line "adresse IP du client journalisée" "\"client_ip\":\"[0-9a-f.:]+\""
expect_no_line "en-tête Authorization retiré du journal (pas seulement masqué)" "\"authorization\":"
expect_no_line "en-tête Cookie retiré du journal" "\"cookie\":"
expect_no_line "consommateur Kong retiré du journal" "\"consumer\":"

response="$("${COMPOSE[@]}" logs --no-log-prefix kong 2>/dev/null)"
expect_no_line "jeton jamais journalisé (Authorization)" "${CLIENT##*.}"
expect_no_line "identifiant de l'utilisateur (sub) jamais journalisé" "${CLIENT_ID}"
expect_no_line "cookies jamais journalisés" "cookie-secret-du-test"
expect_no_line "clé d'API jamais journalisée" "cle-secrete-du-test"
expect_no_line "signature Stripe jamais journalisée" "signature-secrete-du-test"
expect_no_line "paramètre sensible jamais journalisé" "parametre-secret-du-test"
expect_no_line "clé de signature des jetons jamais journalisée" "${JWT_SIGNING_KEY}"
expect_line "429 journalisés avec leur route" "\"route\":\"auth-writes\".*\"status\":429|\"status\":429.*\"route\":\"auth-writes\""
expect_line "401 journalisés avec leur route" "\"route\":\"order\".*\"status\":401|\"status\":401.*\"route\":\"order\""
expect_line "requêtes sans route journalisées (404)" "\"uri\":\"\\\\?/inconnu\""

echo "Cache des lectures du Catalogue"
# whoami renvoie du JSON sur /api : réponse mise en cache par Kong (30 s)
request "${BASE}/catalogue/api?cache=1"
expect_status "lecture publique du Catalogue : 200" 200
expect_line "première lecture : servie par le Catalogue (Miss)" "^X-Cache-Status: Miss$"
request "${BASE}/catalogue/api?cache=1"
expect_line "deuxième lecture : servie par le cache (Hit)" "^X-Cache-Status: Hit$"
request "${BASE}/catalogue/api?cache=2"
expect_line "autres paramètres : autre entrée du cache (Miss)" "^X-Cache-Status: Miss$"
request "${BASE}/catalogue/api?cache=1" -X POST
expect_no_line "écriture jamais servie par le cache" "^X-Cache-Status: Hit$"
request "${BASE}/catalogue/v1/back-office/api" -H "Authorization: Bearer ${FRANCHISE}"
request "${BASE}/catalogue/v1/back-office/api" -H "Authorization: Bearer ${FRANCHISE}"
expect_no_line "back-office jamais mis en cache" "^X-Cache-Status:"
request "${BASE}/catalogue/v1/health"
request "${BASE}/catalogue/v1/health"
expect_status "santé du Catalogue : 200" 200
expect_line "santé du Catalogue : transmise en /v1/health" "^GET /v1/health HTTP"
expect_no_line "santé du Catalogue jamais mise en cache" "^X-Cache-Status:"
request "${BASE}/order/v1/health"
expect_no_line "pas de cache sur les autres microservices" "^X-Cache-Status:"

echo "Santé des microservices (upstreams)"
# Un microservice figé (docker compose pause) accepte encore les connexions mais ne répond
# plus : sans santé active, chaque requête attendrait le délai de réponse (10 s). Avec, Kong
# l'écarte après 3 échecs de GET /v1/health (toutes les 5 s) et répond aussitôt 503 ; il le
# reprend après 2 succès une fois relancé.
# wait_status <url> <code attendu> <secondes max> : interroge jusqu'au code attendu
wait_status() {
  local deadline=$((SECONDS + $3)) code=""
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$1" || true)"
    [[ "$code" == "$2" ]] && return 0
    sleep 1
  done
  return 1
}
"${COMPOSE[@]}" pause reporting >/dev/null 2>&1
if wait_status "${BASE}/reporting/v1/health" 503 45; then
  pass "microservice figé écarté : 503"
else
  fail "microservice figé écarté : 503" "toujours pas de 503 après 45 s"
fi
response="$(curl -s -o /dev/null -w '%{time_total}' --max-time 5 "${BASE}/reporting/v1/health" || true)"
if awk -v t="$response" 'BEGIN { exit !(t != "" && t < 1) }'; then
  pass "microservice écarté : réponse immédiate (${response} s), sans attendre le délai"
else
  fail "microservice écarté : réponse immédiate" "temps de réponse ${response} s"
fi
request "${BASE}/delivery/v1/health"
expect_status "les autres microservices restent joignables" 200
"${COMPOSE[@]}" unpause reporting >/dev/null 2>&1
if wait_status "${BASE}/reporting/v1/health" 200 30; then
  pass "microservice relancé : de nouveau joignable"
else
  fail "microservice relancé : de nouveau joignable" "toujours pas de 200 après 30 s"
fi

echo "Métriques Prometheus (port d'état interne)"
# metrics : corps de GET /metrics sur le port d'état 8100, lu depuis le conteneur Kong
metrics() {
  "${COMPOSE[@]}" exec -T kong resty -e "
    local socket = ngx.socket.tcp()
    socket:settimeout(3000)
    assert(socket:connect('127.0.0.1', 8100))
    socket:send('GET /metrics HTTP/1.0\\r\\nHost: kong\\r\\n\\r\\n')
    print(socket:receive('*a'))" 2>/dev/null || echo "erreur"
}
response="$(metrics)"
expect_line "métriques exposées sur le port d'état" "^kong_http_requests_total\\{"
expect_line "requêtes comptées par service et statut" 'kong_http_requests_total\{service="auth",route="[^"]+",code="429"'
expect_line "temps de réponse mesurés" "^kong_request_latency_ms_bucket\\{"
for svc in auth catalogue order delivery reporting; do
  expect_line "santé de ${svc}-upstream mesurée" "^kong_upstream_target_health\\{upstream=\"${svc}-upstream\".*state=\"healthy\"[^}]*\\} 1"
done
expect_no_line "aucun consommateur dans les métriques" "consumer=\"goodfood-auth\""
request "/metrics par le proxy" "${BASE}/metrics"
expect_status "métriques jamais servies par le proxy" 404
response="$("${COMPOSE[@]}" port kong 8100 2>&1 || true)"
expect_no_line "port d'état non publié sur l'hôte" "[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+:[0-9]+"

echo "API d'administration de Kong désactivée"
# Test de connexion TCP depuis le conteneur Kong (l'image n'a pas curl) : le port du proxy
# (8000) sert de témoin, les ports d'administration (8001 en http, 8444 en https) doivent
# être fermés.
port_state() {
  "${COMPOSE[@]}" exec -T kong resty -e "
    local socket = ngx.socket.tcp()
    socket:settimeout(2000)
    print(socket:connect('127.0.0.1', $1) and 'ouvert' or 'fermé')" 2>/dev/null || echo "erreur"
}
response="$(port_state 8000)"
expect_line "témoin : port du proxy 8000 ouvert" "^ouvert$"
for port in 8001 8444; do
  response="$(port_state "$port")"
  expect_line "port d'administration ${port} fermé" "^fermé$"
done

echo "Démarrage sans clé de signature valide refusé"
# start_without_key <valeur> : sortie et code de retour du script de démarrage
start_with_key() {
  local output code=0
  output="$("${COMPOSE[@]}" run --rm --no-deps -T -e "GOODFOOD_JWT_SIGNING_KEY=$1" kong 2>&1)" || code=$?
  printf 'code=%s\n%s' "$code" "$output"
}
response="$(start_with_key '')"
expect_no_line "clé absente : Kong ne démarre pas" "^code=0$"
expect_line "clé absente : motif indiqué" "au moins 32 caractères"
response="$(start_with_key 'trop-courte')"
expect_no_line "clé de moins de 32 caractères : Kong ne démarre pas" "^code=0$"

echo
echo "${passed} vérification(s) réussie(s), ${failures} échec(s)."
if [[ "$failures" -gt 0 ]]; then
  "${COMPOSE[@]}" logs kong | tail -n 50
  exit 1
fi
