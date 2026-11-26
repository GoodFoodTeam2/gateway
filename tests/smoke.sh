#!/usr/bin/env bash
# Tests de bout en bout de la configuration Kong (kong.yml).
#
# Démarre Kong avec de faux microservices (tests/docker-compose.test.yml), vérifie le routage
# et le CORS par de vraies requêtes HTTP, puis arrête tout.
#
#   ./tests/smoke.sh          lance l'environnement, les tests, puis l'arrête
#   KEEP=1 ./tests/smoke.sh   laisse l'environnement démarré (débogage)
#
# Prérequis : Docker (avec Compose) et curl. Port utilisé : 18000 (KONG_TEST_PORT).

set -euo pipefail

cd "$(dirname "$0")/.."

PORT="${KONG_TEST_PORT:-18000}"
BASE="http://localhost:${PORT}"
COMPOSE=(docker compose -p goodfood-gateway-test -f docker-compose.yml -f tests/docker-compose.test.yml)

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
done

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
request "${BASE}/order/v1/orders" -H 'Authorization: Bearer jeton.de.test'
expect_line "Authorization transmis tel quel" "^Authorization: Bearer jeton\.de\.test$"
expect_line "préfixe d'origine fourni (X-Forwarded-Prefix)" "^X-Forwarded-Prefix: /order/$"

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

statuses="$(send_many 10 -X POST "${BASE}/auth/v1/login")"
expect_all "Auth : 10 écritures par minute acceptées" "$statuses" 200
request -X POST "${BASE}/auth/v1/login" -H 'Origin: http://localhost:5173'
expect_status "Auth : 11e écriture de la minute refusée (429)" 429
expect_line "429 : délai avant un nouvel essai (Retry-After)" "^Retry-After: [0-9]+$"
expect_line "429 : limite indiquée (RateLimit-Limit)" "^RateLimit-Limit: 10$"
expect_line "429 : en-têtes CORS présents (lisible par le front)" "^Access-Control-Allow-Origin: http://localhost:5173$"
expect_no_line "429 : requête non transmise au microservice" "^Name: "
request "${BASE}/auth/v1/me"
expect_status "Auth : lectures non limitées pendant ce temps" 200

statuses="$(send_many 30 -X POST "${BASE}/order/v1/orders")"
expect_all "Commande : 30 écritures par minute acceptées" "$statuses" 200
request -X POST "${BASE}/order/v1/orders"
expect_status "Commande : 31e écriture de la minute refusée (429)" 429
request -X PATCH "${BASE}/order/v1/orders/abc"
expect_status "Commande : limite commune à toutes les écritures (PATCH)" 429
request "${BASE}/order/v1/orders"
expect_status "Commande : lectures non limitées" 200

echo "Panier : route dédiée, seuil relevé"
# La limite des écritures de la Commande est épuisée à ce stade : le panier a son propre
# compteur et passe quand même.
request -X POST "${BASE}/order/v1/cart/items?source=test" -H 'Authorization: Bearer jeton.de.test'
expect_status "panier : écriture acceptée malgré la limite de la Commande épuisée" 200
expect_line "panier : reçu par la Commande" "^Name: order$"
expect_line "panier : transmis en /v1/cart/items (paramètres conservés)" "^POST /v1/cart/items\?source=test HTTP"
expect_line "panier : Authorization transmis tel quel" "^Authorization: Bearer jeton\.de\.test$"
expect_line "panier : limite propre indiquée (RateLimit-Limit: 120)" "^RateLimit-Limit: 120$"
request -X PATCH "${BASE}/order/v1/cart/items/abc"
expect_line "panier : PATCH transmis en /v1/cart/items/abc" "^PATCH /v1/cart/items/abc HTTP"
request -X DELETE "${BASE}/order/v1/cart"
expect_line "panier : DELETE /order/v1/cart transmis en /v1/cart" "^DELETE /v1/cart HTTP"
# 3 écritures du panier faites ci-dessus : 117 de plus atteignent la limite de 120.
statuses="$(send_many 117 -X POST "${BASE}/order/v1/cart/items")"
expect_all "panier : 120 écritures par minute acceptées" "$statuses" 200
request -X POST "${BASE}/order/v1/cart/items"
expect_status "panier : 121e écriture de la minute refusée (429)" 429
expect_line "panier 429 : délai avant un nouvel essai (Retry-After)" "^Retry-After: [0-9]+$"
expect_no_line "panier 429 : requête non transmise au microservice" "^Name: "
request -X DELETE "${BASE}/order/v1/cart/items/abc"
expect_status "panier : limite commune à toutes les écritures du panier (DELETE)" 429
request "${BASE}/order/v1/cart"
expect_status "panier : lectures non limitées" 200
expect_line "panier : lecture transmise en /v1/cart" "^GET /v1/cart HTTP"
request -X POST "${BASE}/order/v1/cartx"
expect_status "/order/v1/cartx : hors panier, limite de la Commande (429)" 429
expect_line "/order/v1/cartx : limite de la Commande (RateLimit-Limit: 30)" "^RateLimit-Limit: 30$"

statuses="$(send_many 15 -X POST "${BASE}/delivery/v1/deliveries/abc/status")"
expect_all "Livraison : écritures non limitées" "$statuses" 200

echo "Webhook de paiement (Stripe) : hors limite de débit"
# La limite des écritures de la Commande est épuisée à ce stade (tests ci-dessus) : le webhook
# doit pourtant passer, et lui seul (chemin exact).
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
expect_status "sous-chemin du webhook : limité comme les autres écritures" 429
request -X POST "${BASE}/order/v1/payments/webhook/"
expect_status "webhook avec / final : limité comme les autres écritures" 429
request -X POST "${BASE}/order/v1/orders/abc/payments"
expect_status "autre écriture de paiement (front) : toujours limitée" 429
request "${BASE}/order/v1/payments/webhook"
expect_status "GET sur le chemin du webhook : route générale de la Commande" 200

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

request -D - -o /dev/null "${BASE}/delivery/v1/deliveries/abc?page=2" \
  -H 'Authorization: Bearer jeton-secret-du-test' \
  -H 'Cookie: session=cookie-secret-du-test' \
  -H 'X-Api-Key: cle-secrete-du-test'
request_id="$(printf '%s' "$response" | tr -d '\r' | sed -n 's/^X-Kong-Request-Id: //Ip')"
response="$(log_line "$request_id")"
expect_line "une ligne JSON par requête, avec son identifiant" "^\{.*\"id\":\"${request_id}\""
expect_line "route journalisée par son nom" "\"route\":\"delivery\""
expect_line "service journalisé par son nom" "\"service\":\"delivery\""
expect_line "statut journalisé" "\"status\":200"
expect_line "chemin transmis journalisé" "\"upstream_uri\":\"\\\\?/v1\\\\?/deliveries\\\\?/abc\?page=2\""
expect_line "adresse IP du client journalisée" "\"client_ip\":\"[0-9a-f.:]+\""
expect_no_line "en-tête Authorization retiré du journal (pas seulement masqué)" "\"authorization\":"
expect_no_line "en-tête Cookie retiré du journal" "\"cookie\":"

response="$("${COMPOSE[@]}" logs --no-log-prefix kong 2>/dev/null)"
expect_no_line "jeton jamais journalisé (Authorization)" "jeton-secret-du-test"
expect_no_line "cookies jamais journalisés" "cookie-secret-du-test"
expect_no_line "clé d'API jamais journalisée" "cle-secrete-du-test"
expect_line "429 journalisés avec leur route" "\"route\":\"auth-writes\".*\"status\":429|\"status\":429.*\"route\":\"auth-writes\""
expect_line "requêtes sans route journalisées (404)" "\"uri\":\"\\\\?/inconnu\""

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

echo
echo "${passed} vérification(s) réussie(s), ${failures} échec(s)."
if [[ "$failures" -gt 0 ]]; then
  "${COMPOSE[@]}" logs kong | tail -n 50
  exit 1
fi
