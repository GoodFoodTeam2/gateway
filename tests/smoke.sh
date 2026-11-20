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

# expect_status <description> <code attendu>
expect_status() {
  local status
  status="$(printf '%s' "$response" | head -n 1 | awk '{print $2}')"
  if [[ "$status" == "$2" ]]; then pass "$1"; else fail "$1" "statut attendu $2, reçu '${status}'"; fi
}

# expect_line <description> <regex> : une ligne de la réponse correspond (insensible à la casse)
expect_line() {
  if printf '%s' "$response" | tr -d '\r' | grep -q -i -E "$2"; then
    pass "$1"
  else
    fail "$1" "aucune ligne ne correspond à : $2"
  fi
}

# expect_no_line <description> <regex>
expect_no_line() {
  if printf '%s' "$response" | tr -d '\r' | grep -q -i -E "$2"; then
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
