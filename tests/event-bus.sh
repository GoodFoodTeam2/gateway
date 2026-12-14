#!/usr/bin/env bash
# Tests de bout en bout de l'Event Bus commun (service event-bus, docs/EVENTS.md).
#
# Démarre le RabbitMQ du docker-compose.yml sur un réseau et un port dédiés, applique la
# topologie décrite dans docs/EVENTS.md comme le ferait un service (exchange goodfood.events,
# file quorum avec file d'erreurs) par l'API HTTP de gestion, puis vérifie : identifiants,
# routage par type, persistance après redémarrage du broker, file d'erreurs, et métriques
# lues par les alertes de monitoring/alerts.yml.
#
#   ./tests/event-bus.sh          lance le bus, les tests, puis l'arrête
#   KEEP=1 ./tests/event-bus.sh   laisse le bus démarré (débogage)
#
# Prérequis : Docker (avec Compose) et curl. Port utilisé : 15690 (EVENT_BUS_TEST_MANAGEMENT_PORT).

set -euo pipefail

cd "$(dirname "$0")/.."

PORT="${EVENT_BUS_TEST_MANAGEMENT_PORT:-15690}"
export EVENT_BUS_TEST_MANAGEMENT_PORT="$PORT"
API="http://localhost:${PORT}/api"
COMPOSE=(docker compose -p goodfood-event-bus-test -f docker-compose.yml -f tests/docker-compose.event-bus-test.yml)

# Identifiants par défaut du docker-compose.yml (développement local, pas un secret)
export EVENT_BUS_USER=goodfood
export EVENT_BUS_PASSWORD=goodfood
# Lu par docker compose pour le service kong (non démarré ici)
export JWT_SIGNING_KEY='cle-de-test-du-depot-gateway-non-secrete-0123456789'

EXCHANGE=goodfood.events
QUEUE=test.order-events
DEAD_LETTER="${QUEUE}.dead-letter"

failures=0
passed=0

cleanup() {
  if [[ "${KEEP:-0}" != "1" ]]; then
    "${COMPOSE[@]}" down --volumes --remove-orphans >/dev/null 2>&1 || true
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

# api <méthode> <chemin> [corps JSON] : code HTTP dans $status, corps dans $body
api() {
  local output
  output="$(curl -s --max-time 10 -u "${EVENT_BUS_USER}:${EVENT_BUS_PASSWORD}" \
    -H 'content-type: application/json' -X "$1" -w $'\n%{http_code}' \
    ${3:+--data-binary "$3"} "${API}$2" || true)"
  status="${output##*$'\n'}"
  body="${output%$'\n'*}"
}

# expect_status <description> <code attendu>
expect_status() {
  if [[ "$status" == "$2" ]]; then pass "$1"; else fail "$1" "statut attendu $2, reçu '${status}' : ${body}"; fi
}

# expect_body <description> <texte attendu dans $body>
expect_body() {
  if grep -qF -- "$2" <<<"$body"; then pass "$1"; else fail "$1" "« $2 » absent de : ${body}"; fi
}

# wait_for_api : attend que l'API de gestion réponde (après démarrage ou redémarrage)
wait_for_api() {
  for _ in $(seq 1 60); do
    api GET /overview
    if [[ "$status" == "200" ]]; then return 0; fi
    sleep 2
  done
  echo "L'API de gestion de RabbitMQ ne répond pas sur ${API}" >&2
  exit 1
}

# wait_for_messages <file> <nombre> : attend que la file compte ce nombre de messages (les
# compteurs de l'API de gestion sont mis à jour toutes les quelques secondes, et absents juste
# après un redémarrage). Corps de la dernière lecture dans $body.
wait_for_messages() {
  for _ in $(seq 1 20); do
    api GET "/queues/%2F/$1"
    if grep -qF "\"messages\":$2," <<<"$body"; then return 0; fi
    sleep 1
  done
}

echo "Démarrage du bus (projet goodfood-event-bus-test)…"
"${COMPOSE[@]}" up -d --wait event-bus >/dev/null
wait_for_api

echo "Identifiants"
api GET /whoami
expect_status "identifiants du .env acceptés" 200
expect_body "utilisateur goodfood administrateur" '"administrator"'
status="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -u guest:guest "${API}/whoami" || true)"
if [[ "$status" == "401" ]]; then pass "compte guest supprimé"; else fail "compte guest supprimé" "statut ${status}"; fi
status="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -u goodfood:mauvais "${API}/whoami" || true)"
if [[ "$status" == "401" ]]; then pass "mauvais mot de passe refusé"; else fail "mauvais mot de passe refusé" "statut ${status}"; fi

echo "Topologie (docs/EVENTS.md)"
api PUT "/exchanges/%2F/${EXCHANGE}" '{"type":"topic","durable":true,"auto_delete":false,"internal":false,"arguments":{}}'
expect_status "exchange goodfood.events déclaré (topic, durable)" 201
api PUT "/exchanges/%2F/${EXCHANGE}" '{"type":"topic","durable":true,"auto_delete":false,"internal":false,"arguments":{}}'
expect_status "déclaration identique d'un autre service sans effet" 204
api PUT "/exchanges/%2F/${EXCHANGE}" '{"type":"fanout","durable":true}'
expect_status "déclaration différente refusée (PRECONDITION_FAILED)" 400

api PUT "/exchanges/%2F/${DEAD_LETTER}" '{"type":"fanout","durable":true}'
expect_status "exchange de la file d'erreurs déclaré" 201
api PUT "/queues/%2F/${DEAD_LETTER}" '{"durable":true,"arguments":{"x-queue-type":"quorum"}}'
expect_status "file d'erreurs déclarée (quorum)" 201
api POST "/bindings/%2F/e/${DEAD_LETTER}/q/${DEAD_LETTER}" '{"routing_key":""}'
expect_status "file d'erreurs liée" 201
api PUT "/queues/%2F/${QUEUE}" "{\"durable\":true,\"arguments\":{\"x-queue-type\":\"quorum\",\"x-dead-letter-exchange\":\"${DEAD_LETTER}\"}}"
expect_status "file du consommateur déclarée (quorum, file d'erreurs)" 201
api POST "/bindings/%2F/e/${EXCHANGE}/q/${QUEUE}" '{"routing_key":"order.created"}'
expect_status "file liée au type order.created" 201

echo "Publication et routage par type"
EVENT='{\"id\":\"0193a5b0-7c1e-7000-8000-000000000001\",\"type\":\"order.created\",\"version\":1,\"occurredAt\":\"2026-11-18T10:00:00.000Z\",\"source\":\"order-service\",\"data\":{\"orderId\":\"o-1\"}}'
PROPERTIES='{"delivery_mode":2,"content_type":"application/json","message_id":"0193a5b0-7c1e-7000-8000-000000000001","type":"order.created","app_id":"order-service"}'
api POST "/exchanges/%2F/${EXCHANGE}/publish" "{\"properties\":${PROPERTIES},\"routing_key\":\"order.created\",\"payload\":\"${EVENT}\",\"payload_encoding\":\"string\"}"
expect_body "order.created routé vers la file abonnée" '"routed":true'
api POST "/exchanges/%2F/${EXCHANGE}/publish" '{"properties":{"delivery_mode":2},"routing_key":"payment.accepted","payload":"{}","payload_encoding":"string"}'
expect_body "type non abonné non routé vers la file" '"routed":false'

echo "Persistance après redémarrage du broker"
"${COMPOSE[@]}" restart event-bus >/dev/null
wait_for_api
wait_for_messages "$QUEUE" 1
expect_body "message persistant conservé" '"messages":1,'

echo "File d'erreurs"
# Le consommateur refuse le message sans remise en file (message invalide)
api POST "/queues/%2F/${QUEUE}/get" '{"count":1,"ackmode":"reject_requeue_false","encoding":"auto"}'
expect_body "message reçu intact par le consommateur" '0193a5b0-7c1e-7000-8000-000000000001'
expect_body "propriétés AMQP conservées" '"message_id":"0193a5b0-7c1e-7000-8000-000000000001"'
wait_for_messages "$DEAD_LETTER" 1
expect_body "message refusé dans la file d'erreurs" '"messages":1,'

echo "Métriques pour la supervision (monitoring/alerts.yml)"
# Lues depuis le conteneur : le port 15692 n'est publié ni sur l'hôte ni par Kong
metrics="$("${COMPOSE[@]}" exec -T event-bus wget -qO- \
  'http://127.0.0.1:15692/metrics/detailed?family=queue_coarse_metrics&family=queue_consumer_count' || true)"
expect_metric() {
  if grep -qF -- "$2" <<<"$metrics"; then pass "$1"; else fail "$1" "« $2 » absent des métriques"; fi
}
expect_metric "messages de la file d'erreurs (MessagesEnFileDErreurs)" \
  "rabbitmq_detailed_queue_messages{vhost=\"/\",queue=\"${DEAD_LETTER}\"} 1"
expect_metric "consommateurs d'une file (ConsommateurAbsent)" \
  "rabbitmq_detailed_queue_consumers{vhost=\"/\",queue=\"${QUEUE}\"} 0"
expect_metric "messages en attente d'une file (FileEnRetard)" \
  "rabbitmq_detailed_queue_messages_ready{vhost=\"/\",queue=\"${QUEUE}\"} 0"

echo
echo "${passed} vérification(s) réussie(s), ${failures} échec(s)"
[[ "$failures" -eq 0 ]]
