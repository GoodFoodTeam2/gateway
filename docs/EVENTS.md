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

## Catalogue

| Type | Version | Producteur | Consommateurs | Publié quand |
| --- | --- | --- | --- | --- |
| [`order.created`](#ordercreated) | 1 | Commande | Livraison, Reporting | le client valide sa commande (avant paiement) |
| [`order.status_changed`](#orderstatus_changed) | 1 | Commande | Livraison, Reporting | à chaque changement de statut d'une commande |
| [`payment.accepted`](#payment) | 1 | Commande | Reporting | le prestataire accepte un paiement |
| [`payment.refused`](#payment) | 1 | Commande | Reporting | le prestataire refuse un paiement (le client peut réessayer) |
| [`payment.refunded`](#payment) | 1 | Commande | Reporting | un paiement est remboursé |
| [`delivery.status_changed`](#deliverystatus_changed) | 1 | Livraison | Reporting | à chaque changement de statut d'une livraison, sauf la création |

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
| `delivery.address` | objet | `line1`, `line2`, `postalCode`, `city`, `countryIsoCode`, `instructions` — **donnée personnelle** |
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

Proposé, pas encore codé : la Commande consommerait `delivery.status_changed` (file
`order.delivery-events`) pour le suivi et les réclamations (voir `delivery/docs/EVENTS.md`,
SCRUM-104).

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
