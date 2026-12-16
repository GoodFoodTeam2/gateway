# Event Bus — catalogue des événements et conventions

Référence commune des échanges asynchrones entre microservices GoodFood (SCRUM-110,
exigences ENF-04 et ENF-08). Tout nouvel événement, champ ou consommateur est d'abord
proposé ici (PR sur ce dépôt), puis codé dans les services concernés.

## Sommaire

- [Le bus](#le-bus)
- [Topologie](#topologie)
- [Enveloppe](#enveloppe)
- [Versions et compatibilité](#versions-et-compatibilité)
- [Publier](#publier)
- [Consommer](#consommer)
- [Fiabilité : pannes, preuves et supervision](#fiabilité--pannes-preuves-et-supervision)
- [Catalogue](#catalogue)
- [Modules de référence par langage](#modules-de-référence-par-langage)
- [Brancher un service sur le bus commun](#brancher-un-service-sur-le-bus-commun)
- [Ajouter un événement ou un consommateur](#ajouter-un-événement-ou-un-consommateur)

## Le bus

RabbitMQ 4.2 (`rabbitmq:4.2.1-management-alpine`), service `event-bus` du
[`docker-compose.yml`](../docker-compose.yml) de ce dépôt, lancé avec Kong.

| Depuis | Adresse |
| --- | --- |
| un conteneur du réseau `goodfood` | `amqp://goodfood:goodfood@event-bus:5672/%2f` |
| la machine hôte | `amqp://goodfood:goodfood@localhost:5670/%2f` |
| console de gestion | <http://localhost:15670> (`goodfood` / `goodfood`) |

Identifiants et ports réglables dans `.env` (`EVENT_BUS_USER`, `EVENT_BUS_PASSWORD`,
`EVENT_BUS_EXPOSED_PORT`, `EVENT_BUS_MANAGEMENT_EXPOSED_PORT`). Les valeurs par défaut ne
servent qu'en local.

L'alias réseau est `event-bus` et non `rabbitmq` : chaque dépôt de service garde son propre
RabbitMQ (service `rabbitmq`) pour le développement isolé et ses tests d'intégration. Avec
deux hôtes `rabbitmq` sur deux réseaux, le nom serait ambigu pour l'API, qui est rattachée
aux deux.

## Topologie

```
                         goodfood.events (exchange topic, durable)
                                       │  clé de routage = type de l'événement
     ┌─────────────────────────────────┼──────────────────────────────────┐
     │ order.created                   │ order.created                    │
     │ order.status_changed            │ order.status_changed             │
     ▼                                 │ payment.accepted|refused|refunded│
delivery.order-events (quorum)         │ delivery.status_changed          │
     │ refus ou 10 essais              ▼                                  │
     ▼                          reporting.activity-events (quorum)        │
delivery.order-events.dead-letter      │ refus                            │
                                       ▼                                  │
                          reporting.activity-events.dead-letter           │
```

- **Un seul exchange**, `goodfood.events` : type `topic`, durable, sans suppression
  automatique, sans argument. Chaque service le déclare au démarrage avec exactement ces
  propriétés (déclaration idempotente). Un service qui le déclare autrement fait échouer la
  connexion (`PRECONDITION_FAILED`).
- **Clé de routage = `type`** de l'événement (`order.created`). Un consommateur s'abonne à
  des types précis, jamais à `#`.
- **Une file par service consommateur** (et par sujet si besoin), nommée
  `<service>.<sujet>` : `delivery.order-events`, `reporting.activity-events`. Elle est déclarée
  par le consommateur, jamais par le producteur. Elle est de type **quorum** et durable, avec
  `x-dead-letter-exchange` = `<file>.dead-letter`.
- **File d'erreurs** par file : exchange `fanout` `<file>.dead-letter` et file de même nom
  (quorum, durable). Les messages refusés y attendent un examen à la main (console, onglet
  *Queues*).

| File | Service | Types reçus |
| --- | --- | --- |
| `order.delivery-events` | Commande | `delivery.status_changed` |
| `delivery.order-events` | Livraison | `order.created`, `order.status_changed` |
| `reporting.activity-events` | Reporting | `order.created`, `order.status_changed`, `payment.accepted`, `payment.refused`, `payment.refunded`, `delivery.status_changed` |

## Enveloppe

Tout message est un objet JSON UTF-8 :

```json
{
  "id": "0193a5b0-7c1e-7000-8000-000000000001",
  "type": "order.created",
  "version": 1,
  "occurredAt": "2026-11-18T10:00:00.000Z",
  "source": "order-service",
  "data": { }
}
```

| Champ | Règle |
| --- | --- |
| `id` | UUID v7, unique par événement. Les consommateurs dédoublonnent avec cet identifiant |
| `type` | `<domaine>.<fait>` en minuscules, `snake_case`, au passé : `order.created`, `delivery.status_changed`. Égal à la clé de routage |
| `version` | entier ≥ 1 : version du contenu de `data` **pour ce type** (voir ci-dessous) |
| `occurredAt` | instant du fait métier, ISO 8601 en UTC (`Z`), millisecondes facultatives |
| `source` | service émetteur : `order-service`, `delivery-service`… |
| `data` | contenu propre au type, objet JSON |

Conventions de `data`, communes à tous les services :

- champs en `camelCase` ;
- identifiants en UUID (chaîne) : `orderId`, `restaurantId`, `customerId`… ;
- montants en **centimes** (entiers, jamais négatifs), toujours accompagnés de `currency`
  (ISO 4217, `EUR` aujourd'hui) ;
- dates en ISO 8601 UTC ;
- statuts en minuscules `snake_case` (`in_delivery`) ;
- un champ facultatif absent et un champ à `null` ont le même sens.

Propriétés AMQP de chaque message : `delivery_mode` = 2 (persistant),
`content_type` = `application/json`, `message_id` = `id`, `type` = `type`, `app_id` =
`source`. `timestamp` est facultatif. Le corps fait foi : un consommateur ne lit que le JSON.

## Versions et compatibilité

| Changement | Compatible ? | Démarche |
| --- | --- | --- |
| Ajout d'un champ facultatif | oui | même `version` ; les consommateurs ignorent les champs inconnus |
| Nouvelle valeur d'un statut ou d'une énumération | **non** pour un consommateur qui valide les valeurs (le Reporting refuse un statut inconnu) | l'annoncer ici, la faire accepter par les consommateurs **avant** de la publier |
| Champ supprimé, renommé, changé de type ou de sens, nouveau champ obligatoire | non | nouvelle `version`. Le producteur publie les deux versions (deux messages, mêmes faits) jusqu'à ce que tous les consommateurs lisent la nouvelle, puis arrête l'ancienne |
| Nouveau type d'événement | oui | aucun effet sur les files existantes, liées à des types précis |

Un consommateur refuse (file d'erreurs) une version qu'il ne connaît pas : il ne devine
jamais un contenu.

## Publier

1. **Outbox transactionnel** : l'événement est écrit en base dans la **même transaction** que
   le changement métier (collection `order_events` pour la Commande, `delivery_events` pour la
   Livraison). Jamais de publication directe depuis une route ou un traitement : une panne
   entre l'écriture et la publication perdrait l'événement.
2. Un **relais** en tâche de fond publie les événements en attente, dans l'ordre, avec
   **confirmation du broker** (*publisher confirms*). Un événement n'est marqué publié
   qu'après la confirmation.
3. RabbitMQ indisponible ou confirmation négative : nouvel essai plus tard (attente
   croissante), **sans limite**. Les événements attendent dans l'outbox.
4. Plusieurs instances du service : chaque événement est réservé avant publication, une seule
   instance le publie.

Conséquence : livraison **au moins une fois**. Un même événement (même `id`) peut arriver
deux fois.

## Consommer

| Situation | Décision |
| --- | --- |
| Traité, ou déjà traité (même `id`, ou état déjà atteint) | `ack` |
| Message illisible, champ obligatoire manquant, version ou statut inconnu, donnée incohérente | `reject` sans remise en file → file d'erreurs, log `ERROR` avec la raison (sans donnée personnelle) |
| Dépendance indisponible (base, autre service) | nouvel essai **sur place** (attente croissante jusqu'à 30 s), message non acquitté, jamais refusé |
| Prérequis pas encore arrivé (ex. statut d'une commande dont la création n'est pas traitée) | remise en file, **limitée** (10 essais à la Livraison), puis file d'erreurs |
| Erreur inattendue (bogue) | file d'erreurs, log `ERROR` avec l'exception |

Règles :

- **Acquitter après traitement**, jamais avant : un arrêt pendant le traitement ne perd rien,
  RabbitMQ relivre le message.
- **Idempotence** : dédoublonner par `id` (le Reporting garde les `id` traités 30 jours), ou
  rendre le traitement sans effet la seconde fois (index unique, mise à jour conditionnelle
  sur l'état courant, comme à la Livraison).
- **Ordre non garanti** entre deux types (un `payment.accepted` peut arriver avant
  `order.created`) : chaque traitement le tolère.
- **Limite de remises en file** comptée par le consommateur (en-tête maison, ex.
  `x-acquired-count` à la Livraison) : depuis RabbitMQ 4, `x-delivery-limit` ne compte pas les
  `nack` avec remise en file.
- Ne lire que les champs utiles et **ne copier aucune donnée personnelle** inutile.
  `order.created` porte l'adresse et le contact du client parce que la Livraison en a
  besoin ; le Reporting ne les copie pas.
- Reconnexion automatique au broker ; déclaration de la topologie (exchange, file, file
  d'erreurs, liaisons) à chaque connexion.

## Fiabilité : pannes, preuves et supervision

Objectif (SCRUM-111, ENF-01, ENF-03) : les échanges asynchrones résistent aux pannes
partielles, **aucun événement n'est perdu**. Les règles des sections [Publier](#publier) et
[Consommer](#consommer) y suffisent ; cette section relie chaque garantie à son code et à ses
tests, puis décrit la supervision.

### Garanties et tests

| Garantie | Commande (NestJS) | Livraison (Rust) | Reporting (C#) | Bus (`gateway`) |
| --- | --- | --- | --- | --- |
| Message persistant, confirmé par le broker | `event-bus.publisher.spec.ts` : « publie un message persistant… » | `relay.rs` (*publisher confirms*, `delivery_mode` 2) ; `tests/api/publication.rs` | — (ne publie pas) | `tests/event-bus.sh` : message conservé après redémarrage du broker |
| Événement jamais perdu si RabbitMQ tombe (outbox) | `order-events.relay.spec.ts` : « garde l'événement en attente si RabbitMQ est indisponible, puis le republie » | `outbox.rs` (`retry_delay`) ; `publication.rs` : `an_event_is_claimed_by_one_relay_at_a_time` | — | — |
| Accusé de réception après traitement | — (ne consomme pas) | `consumer.rs` (ack manuel) | `ActivityEventsConsumer` (`autoAck: false`) | — |
| Nouvel essai si une dépendance est indisponible | — | `handler.rs` : `backoff_doubles_up_to_max` | `RetriesUntilMongoDbIsBackWithoutLosingTheMessage` (MongoDB coupé puis rétabli : message gardé, puis traité sans perte) | — |
| File d'erreurs pour les messages invalides | — | `tests/api/events.rs` : `unreadable_message_is_sent_to_dead_letter`, `incoherent_slot_is_refused_and_sent_to_dead_letter` | `SendsAnInvalidMessageToTheDeadLetterQueue` | `tests/event-bus.sh` : message refusé routé vers la file d'erreurs |
| Remises en file limitées | — | `status_change_without_delivery_ends_in_dead_letter_after_retries` | — (pas de remise en file : nouvel essai sur place) | — |
| Traitement idempotent | — | `replayed_events_do_not_duplicate_delivery` | `IgnoresAnEventReceivedTwice` | — |
| Ordre d'arrivée indifférent | — | remise en file si la livraison n'existe pas encore | `CompletesTheViewWhenEventsArriveOutOfOrder` | — |

### Scénarios de panne

| Panne | Effet | Retour à la normale |
| --- | --- | --- |
| RabbitMQ arrêté | les producteurs gardent les événements dans leur outbox ; les consommateurs se reconnectent en boucle ; alerte `EventBusIndisponible` | au retour du broker, les relais publient l'outbox dans l'ordre ; les messages persistants des files sont toujours là |
| Service consommateur arrêté (ou planté pendant un traitement) | les messages s'accumulent dans sa file ; un message en cours, non acquitté, est rendu à la file ; alerte `ConsommateurAbsent` | au redémarrage, le service traite la file ; un message déjà traité mais pas encore acquitté est reconnu (idempotence) |
| Base d'un consommateur indisponible | le message en cours est réessayé sur place (attente croissante jusqu'à 30 s), les suivants attendent ; alerte `FileEnRetard` si cela dure | traitement repris au retour de la base, sans perte |
| Base d'un producteur indisponible | le changement métier échoue (transaction) : pas d'événement sans changement, ni l'inverse | — |
| Message invalide ou contrat non respecté | refusé vers la file d'erreurs, log `ERROR` avec la raison ; alerte `MessagesEnFileDErreurs` | examen à la main (ci-dessous) |
| Message reçu deux fois | sans effet la seconde fois | — |

### Supervision

Prometheus (`monitoring/`, voir le [README](../README.md#supervision-métriques-et-alertes)) lit les métriques de
RabbitMQ (plugin `rabbitmq_prometheus`, `event-bus:15692`, réseau interne uniquement) :

| Alerte | Condition | Que faire |
| --- | --- | --- |
| `EventBusIndisponible` | bus injoignable pendant 1 min | relancer `event-bus` (`docker compose up -d event-bus`) ; rien n'est perdu |
| `MessagesEnFileDErreurs` | au moins un message dans une file `*.dead-letter` pendant 1 min | examiner le message (ci-dessous) |
| `ConsommateurAbsent` | file d'un service sans consommateur pendant 5 min | vérifier que le service tourne et joint le bus (logs, `GET /v1/health`) |
| `FileEnRetard` | plus de 100 messages en attente dans une file de service pendant 10 min | chercher la dépendance indisponible dans les logs `WARN` du service |

Règles testées par `promtool test rules monitoring/alerts.test.yml` (CI). Les noms des
métriques sont vérifiés sur un vrai RabbitMQ par `tests/event-bus.sh`.

### Traiter un message en file d'erreurs

1. Console RabbitMQ (<http://localhost:15670>), onglet *Queues*, file `<file>.dead-letter`,
   *Get messages* avec *Ack mode* « Nack message requeue true » : lire le message sans le
   retirer. L'en-tête `x-death` donne la file d'origine et la raison du refus. La raison
   détaillée est dans le log `ERROR` du service (même `id` d'événement).
2. Corriger la cause : bogue du consommateur (correctif déployé), contrat non respecté par le
   producteur (à corriger chez lui), donnée incohérente.
3. Rejouer : *Publish message* sur l'exchange `goodfood.events` avec la même clé de routage
   (le `type`), les mêmes propriétés et le même corps. Rejouer est sans risque : le
   traitement est idempotent.
4. Retirer le message de la file d'erreurs (*Get messages*, *Ack mode* « Ack message
   requeue false »). L'alerte s'éteint.

Un message qui n'a pas à être traité (événement de test, doublon d'un message déjà rejoué)
est simplement retiré (étape 4).

## Catalogue

| Type | Version | Producteur | Consommateurs | Publié quand |
| --- | --- | --- | --- | --- |
| [`order.created`](#ordercreated) | 1 | Commande | Livraison, Reporting | le client valide sa commande (avant paiement) |
| [`order.status_changed`](#orderstatus_changed) | 1 | Commande | Livraison, Reporting | à chaque changement de statut d'une commande |
| [`payment.accepted`](#payment) | 1 | Commande | Reporting | le prestataire accepte un paiement |
| [`payment.refused`](#payment) | 1 | Commande | Reporting | le prestataire refuse un paiement (le client peut réessayer) |
| [`payment.refunded`](#payment) | 1 | Commande | Reporting | un paiement est remboursé |
| [`delivery.status_changed`](#deliverystatus_changed) | 1 | Livraison | Commande, Reporting | à chaque changement de statut d'une livraison, sauf la création |

Le Catalogue et l'Auth ne publient ni ne consomment d'événement aujourd'hui.

### `order.created`

Source `order-service`. Code : `orderCreatedPayload` (`order/src/orders/order-events.ts`).

| Champ | Type | Description |
| --- | --- | --- |
| `orderId`, `orderNumber` | UUID, chaîne | commande (`GF-AAAAMMJJ-NNNN`) |
| `status` | chaîne | `created` |
| `customerId`, `restaurantId` | UUID | client, restaurant |
| `restaurantName` | chaîne | nom du restaurant à la validation |
| `submittedAt` | date | validation de la commande |
| `currency` | chaîne | `EUR` |
| `totals.itemsTotalCents`, `shippingTotalCents`, `discountTotalCents`, `taxTotalCents`, `grandTotalCents` | entiers | montants de la commande |
| `items[]` | liste | `productId`, `name`, `quantity` (> 0), `unitPriceCents`, `lineTotalCents`, `choices[]` (`optionLabel`, `label` : choix du client pour les options du produit) |
| `promotions[]` | liste | `promotionId`, `code`, `type`, `discountCents` |
| `delivery.requestedAt` | date ou `null` | début du créneau choisi ; `null` : dès que possible |
| `delivery.address` | objet | `line1`, `line2`, `postalCode`, `city`, `countryIsoCode`, `instructions`, `latitude` et `longitude` (paire facultative, degrés décimaux) — **donnée personnelle** |
| `delivery.contact` | objet | `firstName`, `lastName`, `phone` — **donnée personnelle** |

### `order.status_changed`

Source `order-service`. Code : `orderStatusChangedPayload` (`order/src/orders/order-events.ts`).

| Champ | Type | Description |
| --- | --- | --- |
| `orderId`, `orderNumber`, `customerId`, `restaurantId` | | références de la commande |
| `from`, `to` | chaîne | `created`, `paid`, `preparing`, `completed` (préparation terminée, déclarée par le franchisé) ou `cancelled` |
| `changedAt` | date | changement de statut |
| `currency`, `grandTotalCents` | chaîne, entier | total de la commande |

### `payment.*`

`payment.accepted`, `payment.refused`, `payment.refunded`. Source `order-service`. Code :
`PaymentsService.recordEvent` (`order/src/payments/payments.service.ts`). Le statut est donné
par le type.

| Champ | Type | Description |
| --- | --- | --- |
| `paymentId` | UUID | paiement (plusieurs paiements possibles pour une commande : nouvel essai après un refus) |
| `orderId` | UUID | commande payée (le restaurant n'est pas répété : il se retrouve par la commande) |
| `provider` | chaîne | `stripe`, ou `none` pour une commande à 0 € |
| `status` | chaîne | `accepted`, `refused` ou `refunded` (redondant avec le type) |
| `amountCents`, `currency` | entier, chaîne | montant du paiement |
| `failureReason` | chaîne ou `null` | raison d'un refus, donnée par le prestataire |
| `occurredAt` | date | instant du paiement (identique à celui de l'enveloppe) |

### `delivery.status_changed`

Source `delivery-service`. Code : `delivery/src/deliveries/service.rs` (`change_status`). La
création (`pending_payment`) n'est pas publiée : elle découle de `order.created`.

| Champ | Type | Description |
| --- | --- | --- |
| `deliveryId`, `orderId`, `orderNumber`, `restaurantId`, `customerId` | | références de la livraison |
| `from`, `to` | chaîne | `pending_payment`, `scheduled`, `preparing`, `ready` (prête, en attente du livreur), `in_delivery`, `delivered`, `failed` ou `cancelled` |
| `changedAt` | date | changement de statut |
| `reason` | chaîne | raison d'un échec, obligatoire pour `failed`, absente sinon (texte libre : ne pas le copier) |

La Commande consomme `delivery.status_changed` sur `order.delivery-events`. Pour
`to = delivered`, elle fait passer la commande correspondante de `completed` à
`delivered`, avec la date `changedAt`. Ce changement est une projection de la livraison
et n’émet pas de nouvel `order.status_changed`. Le Reporting continue de traiter
l’événement publié par la Livraison.

## Modules de référence par langage

Chaque service a son module de publication et de consommation, conforme à ce document. Ces
modules servent de modèle pour un nouveau service dans le même langage.

| Langage | Service | Publication | Consommation |
| --- | --- | --- | --- |
| NestJS (TypeScript) | `order` | `src/messaging/event-bus.publisher.ts` (confirmations, reconnexion), `event-envelope.ts`, outbox `src/orders/order-events.relay.ts` | — (modèle : celui de la Livraison ou du Reporting) |
| Rust | `delivery` | outbox `src/events/outbox.rs`, relais `src/events/relay.rs` | `src/events/consumer.rs` (ack, remises en file limitées), `topology.rs`, `handler.rs` |
| C# (.NET) | `reporting` | — | `Events/ActivityEventsConsumer.cs`, `ActivityEventsTopology.cs`, `ActivityEventParser.cs`, `ProcessedEventStore.cs` (dédoublonnage) |

Pas de librairie partagée publiée (npm, crate, NuGet) : chaque langage n'est utilisé que par
un ou deux services, et une librairie à maintenir dans trois langages coûterait plus qu'elle
ne rapporte à cette taille de projet. Les conventions ci-dessus sont le contrat commun ; un
écart dans un module est un bogue à corriger.

## Brancher un service sur le bus commun

Pour faire tourner ensemble plusieurs services sur la même machine :

1. lancer ce dépôt (`docker compose up -d`) : Kong et le bus démarrent ;
2. dans le `.env` de chaque service, faire pointer son API vers le bus commun :

   | Service | Variable (`.env` du dépôt) | Valeur |
   | --- | --- | --- |
   | Commande | `EVENT_BUS_URL_FROM_DOCKER` | `amqp://goodfood:goodfood@event-bus:5672/%2f` |
   | Livraison | `EVENT_BUS_URL_FROM_DOCKER` | idem |
   | Reporting | `EVENT_BUS_URL_FROM_DOCKER` | idem |

   Pour une API lancée hors Docker (`npm run start:dev`, `cargo run`, `dotnet run`) :
   `amqp://goodfood:goodfood@localhost:5670/%2f`, dans `EVENT_BUS_URL` (Commande, Livraison)
   ou `EventBus__Url` (Reporting).
3. relancer l'API du service (`docker compose up -d api`).

Sans cette variable, chaque service utilise son propre RabbitMQ : pratique pour travailler
seul, mais les événements ne passent pas d'un service à l'autre.

## Ajouter un événement ou un consommateur

- [ ] Décrire le type, la version, le producteur, les consommateurs et chaque champ de `data`
      dans ce document (PR sur `gateway`), et vérifier les règles de compatibilité.
- [ ] Producteur : écrire l'événement dans l'outbox, dans la transaction du changement
      métier ; ajouter un test du contenu publié.
- [ ] Consommateur : lier sa file au nouveau type, traiter de façon idempotente, refuser les
      messages invalides ; tests unitaires de la lecture et test de bout en bout.
- [ ] Mettre à jour la table des files et le catalogue ci-dessus, et le `docs/EVENTS.md` du
      service s'il en a un.
