# NextStop

Application iOS personnelle de suivi de trains (anciennement OllivRail).
Cibles : iPhone (iOS 18+), Mac (Mac Catalyst), Apple Watch (watchOS 10+).

## Compiler

1. Ouvrir `OllivRail.xcodeproj` avec Xcode 27 (nécessaire pour l’écran de l’iPhone Duo).
2. Choisir le schéma **OllivRail** et un iPhone ou un simulateur.
3. Équipe de signature : `686XMNF4GN`. Identifiants :
   - app : `app.maxrail.reconstruction`
   - Live Activity et widgets : `app.maxrail.reconstruction.LiveActivity`
   - montre : `app.maxrail.reconstruction.watchkitapp`
   - groupe d’apps partagé : `group.app.maxrail.reconstruction`

Tests : schéma **NextStopTests** (`Cmd+U`). Ils couvrent la synchronisation des billets
(échanges, annulations, réponses incomplètes, plusieurs voyageurs sur un même train,
doublons entre comptes, persistance).

### Publication

Chaque envoi sur `main` lance `.github/workflows/testflight.yml` :
tests de non-régression, puis archive, puis envoi sur TestFlight.
Le numéro de build vaut 1000 + numéro d’exécution du workflow.
Si un test échoue, rien n’est publié.

## Organisation du code

| Dossier / fichier | Rôle |
|---|---|
| `OllivRail/Models.swift` | Billet, gares, API horaires, cache hors ligne |
| `OllivRail/TicketAccountSync.swift` | Connexion aux comptes SNCF Connect et MAX JEUNE (WebKit) |
| `OllivRail/TicketSyncStore.swift` | Rapprochement des billets synchronisés |
| `OllivRail/TicketLibrary.swift` | Billets importés, export et import |
| `OllivRail/TrainLiveActivityManager.swift` | Boucle de suivi, Live Activity, alertes, montre |
| `OllivRail/RailServices*.swift` | Temps réel, Wi-Fi à bord, trafic |
| `OllivRail/NextStop*.swift` | Fonctions ajoutées (à bord, MAX PLANNER, hors ligne, correspondances, diagnostic, G30…) |
| `OllivRailLive/` | Live Activity, Dynamic Island, widgets, commandes |
| `OllivRailWatch/` | App Apple Watch |
| `OllivRailTests/` | Tests unitaires |

## Synchronisation des comptes

- La connexion se fait dans une vue web, par l’utilisateur lui-même. L’app ne voit ni ne stocke aucun mot de passe.
- Chaque compte a son propre stockage de session WebKit.
- Les réponses du site (liste et détail des voyages) sont transformées en `SyncedTicket`.
  Un billet est identifié par le trio *compte / réservation / élément*.
- Règles de `TicketSyncStore` :
  - une réponse incomplète ou une liste vide non confirmée ne supprime rien ;
  - une réponse plus ancienne n’écrase jamais une plus récente ;
  - un billet absent ou échangé passe à l’état `removed` mais reste conservé ;
  - un code-barres connu n’est pas effacé par une réponse qui ne le contient pas ;
  - MAX JEUNE fait foi pour ses propres réservations.
- Le serveur NextStop peut recevoir la session pour vérifier les billets et envoyer des notifications.

## Où sont les données

Tout est sur l’appareil, dans le conteneur de l’app :

| Donnée | Emplacement |
|---|---|
| Billets synchronisés | `Application Support/OllivRailAccountSync/sync.json` |
| Billets importés | `Application Support/` (bibliothèque, voir `TicketLibrary.swift`) |
| Journal des trajets | `Application Support/nextstop-journal.json` |
| Packs hors ligne | `Application Support/NextStopOffline/` |
| Cache réseau | `Caches/OllivRailOffline/` |
| Réglages, alertes, historique des retards | `UserDefaults` |
| Données des widgets | groupe d’apps partagé |

La sauvegarde complète se fait depuis **Mon espace › Sauvegarde et restauration**.
