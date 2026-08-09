# RALF

RALF wird bewusst neu entwickelt. Die bisherige Infrastrukturarbeit bleibt in der Git-Historie als wertvoller Prototyp erhalten, bildet aber nicht mehr die Grundlage des Hauptprojekts.

RALF entsteht von innen nach außen. Der erste Baustein ist ein eigenständiger Dienst:

## Dienst 001: Database Service

Der Database Service ist eine gemeinsam nutzbare Datenbankplattform. Er kann isolierte Database Allocations für RALF-eigene Komponenten und externe Anwendungen verwalten. PostgreSQL ist die erste Referenzimplementierung des Providers, aber keine dauerhafte Produktbindung des öffentlichen Vertrags.

Die erste fachliche Spezifikation trennt den fähigkeitsorientierten RALF-Vertrag ausdrücklich vom konkreten PostgreSQL-Provider:

- [Architektur des Database Service](docs/architecture/database-service.md)
- [RALF Database Contract 0.1](docs/contracts/database-service-v0.1.md)
- [Database Allocation Contract 0.1](docs/contracts/database-allocation-v0.1.md)
- [Provider 001: PostgreSQL](docs/providers/postgresql.md)
- [Database-Allocation-Lebenszyklus](docs/lifecycle/database-allocation.md)
- [ADR-0001: providerneutrale Datenbankfähigkeit](docs/decisions/ADR-0001-database-service.md)
- [ADR-0003: gemeinsam nutzbare Datenbankplattform](docs/decisions/ADR-0003-shared-database-platform.md)
- [ADR-0004: PostgreSQL als erster Referenzprovider](docs/decisions/ADR-0004-postgresql-reference-provider.md)
- [ADR-0005: erstes PostgreSQL-Deploymentprofil](docs/decisions/ADR-0005-first-postgresql-deployment-profile.md)
- [ADR-0006: Laufzeitprofil für `postgresql-main`](docs/decisions/ADR-0006-postgresql-runtime-profile.md)
- [ADR-0007: Apply- und Recovery-Grenzen](docs/decisions/ADR-0007-postgresql-apply-and-recovery-boundaries.md)
- [ADR-0008: Provisionierungsimplementierung](docs/decisions/ADR-0008-postgresql-provisioning-implementation.md)
- [Read-only Deploymentplan für `postgresql-main`](docs/operations/postgresql-main-deployment-plan.md)
- [Apply-Vertrag für `postgresql-main`](docs/operations/postgresql-main-apply-contract.md)
- [Recovery-Vertrag für die Provisionierung](docs/recovery/postgresql-main-provisioning-recovery.md)
- [Lokale Apply-/Resume-Implementierung](docs/operations/postgresql-main-apply-implementation.md)

Der erste spezifizierte RALF-native Database Consumer ist **RALF Core**. Seine erste persistente Domäne **Conversation** speichert ausschließlich Unterhaltungen und geordnete Nachrichten. Conversation bleibt zunächst eine Core-Domäne und verwendet nur in der RALF-Core-Allocation einen fachlichen Repository-Vertrag:

- [Architekturrahmen von RALF Core](docs/architecture/ralf-core.md)
- [Conversation-Domäne 0.1](docs/domains/conversation.md)
- [ConversationRepository Contract 0.1](docs/contracts/conversation-repository-v0.1.md)
- [ADR-0002: erster RALF-nativer Consumer](docs/decisions/ADR-0002-first-database-customer.md)

Externe Anwendungen wie Gitea oder optional OpenBao können eigene Allocations mit nativen Datenbankzugriffen erhalten; sie verwenden ConversationRepository nicht. Referenzstandard ist eine logische Datenbank mit eigenen Identitäten pro Consumer. Die verbindliche externe Secrets-Wurzel ist `/secrets`; im Repository stehen ausschließlich nicht geheime Referenzen, und `secrets/` bleibt ausgeschlossen.

Der read-only Deploymentplaner wird durch einen getrennten, hashgebundenen Host-/Gast-Provisionierungspfad ergänzt. Dieser allgemeinere Pfad bleibt ausschließlich mit lokalen Fakes und temporären Dateisystemen geprüft.

Provider 001 beschreibt PostgreSQL als konkrete Referenz hinter dem providerneutralen Vertrag. Das erste deployment-spezifische Profil wählt PostgreSQL Major 18 und die gemeinsame Providerinstanz `postgresql-main`. Ihr initial dokumentierter Minor-Stand ist 18.4; installiert wird später die dann neueste stabile 18.x-Minor-Version. Ein automatischer Wechsel auf PostgreSQL 19 ist ausgeschlossen.

Für die erste Referenzinstallation waren zunächst vier isolierte Allocations ausgewählt: Gitea, OpenBao, Semaphore UI und Node-RED. Der nun reale RALF-Core-Meilenstein ergänzt die fünfte Allocation `ralf`. OpenBao verwendet in diesem Deployment bewusst PostgreSQL; Node-RED nutzt seine Allocation nur für relationale Flow-Anwendungsdaten, nicht automatisch als internen Speicher.

Der Planer liest die reale, nicht im Repository liegende Konfiguration ausschließlich aus `/secrets/database-service/providers/postgresql-main/deployment.toml`:

```bash
sudo python3 scripts/postgresql-main-plan.py \
  plan \
  --config /secrets/database-service/providers/postgresql-main/deployment.toml
```

Die Ausgabe ist standardmäßig Text. Mit `--format json` liefert derselbe read-only Lauf eine kanonische maschinenlesbare Planrepräsentation. Text und JSON zeigen denselben deterministischen Plan-SHA-256; der Erzeugungszeitpunkt selbst beeinflusst den Hash nicht.

Das Referenzprofil ist ein eigener unprivilegierter Ubuntu-26.04-LTS-LXC auf Proxmox, ohne Docker oder Podman. PostgreSQL 18 stammt später aus den offiziellen Ubuntu-Quellen; TLS, SCRAM-SHA-256, allocation-spezifische Netze, ein explizites externes Backupziel und Secrets ausschließlich unter `/secrets` sind verbindliche Grenzen. Der eigenständige Planer besitzt weiterhin keinen Applymodus und verändert weder `/secrets` noch Infrastruktur.

Der getrennte Deploypfad verlangt `PLAN_READY`, eine ausdrückliche Nutzerfreigabe für den exakten Plan-Hash, erneute read-only Prüfung unmittelbar vor der ersten Mutation und phasenweise Verifikation. Ein Teilerfolg wird nicht automatisch zurückgerollt und darf nur über einen gesondert hashgebundenen Resume fortgesetzt werden. Seine produktiven Befehle sind real verwendbar, wurden in diesem Meilenstein aber nicht ausgeführt.

Die Erstprovisionierung bestätigt nur `provider_status = ready` und `allocation_configuration = verified`. Bis ein realer Consumer aus seinem freigegebenen Netz TLS/SCRAM erfolgreich nachweist, bleibt `allocation_readiness = consumer_validation_pending`.

## Realer PostgreSQL-Grundzustand

Ein bewusst einfacher, einmaliger Bootstrap hat auf dem Referenzhost VMID 101 als unprivilegierten Ubuntu-26.04-LXC `postgresql-main` angelegt. Der LXC verwendet statisch `10.10.20.10/16` mit Gateway und DNS `10.10.0.1`. PostgreSQL 18.4 aus den offiziellen Ubuntu-Quellen läuft ausschließlich auf Loopback. Die vier lokalen Datenbanken `gitea`, `openbao`, `semaphore` und `nodered` besitzen jeweils eine eigene LOGIN-Anwendungsrolle, eine getrennte NOLOGIN-Eigentümerrolle und ein ausschließlich unter `/secrets` gespeichertes Kennwort. Lokale SCRAM-Anmeldung, Schreiben in der eigenen Datenbank und die Ablehnung fremder Allocations wurden geprüft.

Der konkrete One-shot-Pfad ist in [`scripts/bootstrap-postgresql-main-simple.sh`](scripts/bootstrap-postgresql-main-simple.sh) festgehalten. Er ist kein Reparaturwerkzeug und keine allgemeine Installerplattform; ein erneuter Lauf gegen den vorhandenen Zustand bricht im Preflight ab.

RALF ordnet Systeme im bestehenden Netz `10.10.0.0/16` nach ihrer Hauptfunktion im dritten Oktett ein; das vierte Oktett bezeichnet die konkrete Instanz:

| Drittes Oktett | Funktion |
| ---: | --- |
| 10 | Netzwerkdienste |
| 20 | Datenbanken |
| 30 | Backup und Sicherheit |
| 40 | Web- und Verwaltungsoberflächen |
| 50 | Verzeichnisdienste und Authentifizierung |
| 60 | Medienserver und Verwaltung |
| 70 | Dokumenten- und Wissensmanagement |
| 80 | Monitoring und Logging |
| 90 | Künstliche Intelligenz und Datenverarbeitung |
| 100 | Automatisierung |
| 110 | Kommunikation und Steuerung |
| 120 | Spiele |
| 200 | Funktionale VMs |

Die zwischenzeitlich erwogenen Adressen `10.10.210.x` sind verworfen. Die vier Datenbanken besitzen keine eigenen IP-Adressen. OpenBao läuft auf `10.10.30.10/16`, Gitea auf `10.10.40.10/16`, Semaphore auf `10.10.100.10/16` und Node-RED auf `10.10.100.20/16`.

Noch zurückgestellt sind DNS-Einträge, allgemeine oder weitere Consumer-Anbindungen und Backups. PostgreSQL ist trotz der statischen LXC-Adresse nicht allgemein aus dem Netz erreichbar; ausschließlich OpenBao, Gitea, Semaphore und Node-RED erhalten jeweils ihre nachfolgend beschriebenen, eng begrenzten TLS-/SCRAM-Freigaben.

## Realer OpenBao-Grundzustand

VMID 102 läuft als unprivilegierter Ubuntu-26.04-LXC `openbao` auf `10.10.30.10/16`. OpenBao 2.6.1 verwendet die isolierte PostgreSQL-Allocation `openbao` auf `postgresql-main`; nur diese Allocation ist per TLS und SCRAM-SHA-256 für den OpenBao-LXC freigegeben. API und Weboberfläche binden weiterhin ausschließlich an `127.0.0.1:8200`.

OpenBao wurde einmalig mit fünf Unseal-Schlüsseln und einem Schwellwert von drei initialisiert, nach einem kontrollierten Dienstneustart erneut unsealed und gegen den persistenten PostgreSQL-Stand geprüft. Die fünf Unseal-Schlüssel und das initiale Root-Token liegen ausschließlich unter `/secrets/openbao/bootstrap` und werden nicht im Repository geführt. Der konkrete One-shot-Pfad ist in [`scripts/bootstrap-openbao-simple.sh`](scripts/bootstrap-openbao-simple.sh) dokumentiert und darf nicht als Reparatur- oder Upgradewerkzeug gegen den vorhandenen Zustand ausgeführt werden.

Externe Erreichbarkeit, Listener-TLS, DNS, Caddy oder OPNsense, Auto-Unseal, Authentifizierung, Policies, Audit, Backups und Hochverfügbarkeit bleiben ausdrücklich zurückgestellt.

## Realer Gitea-Grundzustand

VMID 103 läuft als unprivilegierter Ubuntu-26.04-LXC `gitea` auf `10.10.40.10/16`. Gitea 1.27.1 verwendet ausschließlich seine PostgreSQL-Allocation `gitea` per TLS und SCRAM-SHA-256. Das Schema ist vollständig migriert; der initiale Administrator `gitea-admin` ist vorhanden und muss sein zufälliges Bootstrapkennwort bei der ersten Anmeldung ändern.

Der Dienst ist aktiviert und gesund, einschließlich erfolgreichem Datenbankcheck unter `/api/healthz`. HTTP bindet ausschließlich an `127.0.0.1:3000`. Datenbankkennwort, Laufzeit-Secrets, OAuth2-JWT-Secret und initiales Administratorpasswort liegen unter `/secrets`; das Repository enthält keine Secretwerte. Der vollständige Fresh-Install-One-shot-Pfad steht in [`scripts/bootstrap-gitea-simple.sh`](scripts/bootstrap-gitea-simple.sh) und ist kein Recovery-, Upgrade- oder allgemeines Installationswerkzeug.

LAN-Zugriff, DNS, Caddy oder OPNsense, Listener-TLS, PostgreSQL `verify-full`, Gitea-SSH, Git LFS, Actions, E-Mail, SSO und Backups bleiben zurückgestellt.

## Realer Semaphore-Grundzustand

VMID 104 läuft als unprivilegierter Ubuntu-26.04-LXC `semaphore` auf `10.10.100.10/16`. Semaphore UI 2.19.7 verwendet ausschließlich seine PostgreSQL-Allocation `semaphore` per TLS und SCRAM-SHA-256. Das Schema ist vollständig migriert; der initiale Administrator `semaphore-admin` ist vorhanden. Ansible Core und Git sind im LXC installiert.

Der Dienst ist aktiviert und HTTP bindet ausschließlich an `127.0.0.1:3000`. Datenbankkennwort, Laufzeitschlüssel und initiales Administratorpasswort liegen unter `/secrets`; das Repository enthält keine Secretwerte. Der vollständige Fresh-Install-One-shot-Pfad steht in [`scripts/bootstrap-semaphore-simple.sh`](scripts/bootstrap-semaphore-simple.sh) und ist kein Recovery-, Upgrade- oder allgemeines Installationswerkzeug.

LAN-Zugriff, DNS, Caddy oder OPNsense, Listener-TLS, PostgreSQL `verify-full`, OIDC oder LDAP, OpenBao-Integration, Remote Runner, Projekte, Inventare, Playbooks und Backups bleiben zurückgestellt.

## Realer Node-RED-Grundzustand

VMID 105 läuft als unprivilegierter Ubuntu-26.04-LXC `nodered` auf `10.10.100.20/16`. Node.js 22 stammt aus den offiziellen Ubuntu-Quellen; Node-RED 5.0.1 und `node-red-contrib-postgresql` 0.15.4 sind lokal und exakt versioniert unter `/opt/node-red` installiert. Die vorbereitete PostgreSQL-Allocation `nodered` ist ausschließlich für diesen LXC per TLS und SCRAM-SHA-256 freigegeben, wird aber noch von keinem Flow verwendet.

Der Dienst ist aktiviert und der authentifizierte Editor bindet ausschließlich an `127.0.0.1:1880`. Der initiale Administrator `nodered-admin` ist vorhanden, die PostgreSQL-Palette mit den Typen `postgreSQLConfig` und `postgresql` ist geladen, und `flows.json` enthält weiterhin eine leere Liste. Credential-Secret und initiales Administratorpasswort liegen unter `/secrets`; das Repository enthält keine Secretwerte. Der vollständige Fresh-Install-One-shot-Pfad steht in [`scripts/bootstrap-nodered-simple.sh`](scripts/bootstrap-nodered-simple.sh) und ist kein Recovery-, Upgrade- oder allgemeines Installationswerkzeug.

LAN-Zugriff, DNS, Caddy oder OPNsense, Listener-TLS, PostgreSQL `verify-full`, vorkonfigurierte Datenbank-Flows, MQTT, Home Assistant, OpenBao-Integration, weitere Palette-Pakete und Backups bleiben zurückgestellt.

## RALF Core 0.2

VMID 100 läuft als unprivilegierter Ubuntu-26.04-LXC `ralf-standalone` auf `10.10.200.11/16`. Der bestehende Bootstrap-Statusdienst bleibt unverändert auf `127.0.0.1:8080`. RALF Core 0.2.0 und die kleine serverseitig gerenderte Weboberfläche bleiben ausschließlich auf `127.0.0.1:8090` erreichbar.

Das Hauptmodell läuft in der dedizierten Ubuntu-26.04-GPU-VM 106 `ralf-model-gpu` auf `10.10.90.10/16`. Die vollständig durchgereichte RTX A5000 betreibt `Qwen/Qwen3-30B-A3B-GPTQ-Int4` mit vLLM 0.25.1 als `ralf-main`; die API auf Port 8000 ist per Gast-Firewall ausschließlich für VMID 100 freigegeben. Der FlashInfer-Sampler ist deaktiviert, sodass vLLM die native PyTorch-Sampling-Implementierung verwendet. Profil und reproduzierbare Bindungen stehen unter [`deploy/ralf-model/`](deploy/ralf-model/).

Der bisherige llama.cpp-Dienst mit `Qwen3-4B-Q4_K_M.gguf` bleibt unverändert als manueller CPU-Fallback auf `127.0.0.1:8081` aktiv. Es gibt keine automatische Fallbackumschaltung.

Conversation- und Message-Daten liegen in der eigenen PostgreSQL-Allocation `ralf`. Der Core greift ausschließlich per TLS und SCRAM-SHA-256 aus VMID 100 darauf zu. Ein realer, in der README inhaltlich nicht wiedergegebener Testdialog wurde gespeichert, nach genau einem Core-Dienstneustart wiedergefunden und erfolgreich fortgesetzt. CLI, Weboberfläche und Health-Endpunkt melden Datenbank und Modell als bereit.

Der GPU-Fresh-Install- und Umschaltpfad ist in [`scripts/bootstrap-ralf-model-gpu-vm-simple.sh`](scripts/bootstrap-ralf-model-gpu-vm-simple.sh) festgehalten. Das Skript ist weder Recovery- noch Upgradewerkzeug und darf nicht gegen den vorhandenen Zustand ausgeführt werden. RALF Core kann weiterhin ausschließlich sprechen sowie Conversation-Historie lesen und speichern. Die ausgewählten Embedding- und Reranker-Modelle sind noch nicht installiert; Qwen3.6-27B-Q4 bleibt ein ungeprüfter Upgrade-Kandidat. Vision, Sprache, LoRA, Unsloth, Tools, Skills, MCP, Langzeitgedächtnis, Vektorsuche, LAN-Zugriff, DNS, TLS am Core und Backups bleiben zurückgestellt.

RALF entsteht transparent durch Vibe Coding: Menschen bestimmen Ziele, Entscheidungen und Grenzen; Coding-Agenten unterstützen die Umsetzung in kleinen, überprüfbaren Schritten.
