# 🏠 Fredy – Proxmox-Installer

Ein-Klick-Installer für [Fredy](https://github.com/orangecoding/fredy) auf Proxmox VE –
im Stil der [Proxmox VE Community Scripts](https://community-scripts.org/).

**Fredy** ist ein selbstgehosteter Immobilien-Finder für Deutschland und Europa: Er
überwacht Such-URLs von 37 Portalen (ImmoScout24, Immowelt, Kleinanzeigen, WG-Gesucht,
idealista, Funda, willhaben, Subito, leboncoin …), dedupliziert Listings über Portale
hinweg, prüft auf Betrugsmuster, rechnet Finanzierung und echte Fahrzeiten und schickt
neue Treffer per Telegram, Slack, E-Mail, ntfy, Discord, Gotify, Pushover, Web Push,
RSS oder Webhook. Dazu gibt es eine React-Web-UI (6 Sprachen), Kartenansicht,
MCP-Server für LLMs und wahlweise SQLite oder PostgreSQL.

> Upstream-Lizenz: Apache-2.0 mit Commons Clause (siehe
> [orangecoding/fredy](https://github.com/orangecoding/fredy)). Dieses Repo enthält
> nur den Installer (MIT).

## Voraussetzungen

1. **Proxmox VE** (getestet auf PVE 9.1, Debian-13-Template vorhanden oder wird
   automatisch geladen; Debian-12-Fallback funktioniert ebenfalls).
2. **Internetverbindung** des Proxmox-Hosts und des Containers (Template, Node.js,
   yarn/npm, GitHub, Clearcote-Chromium).
3. **Port 9998** im LAN erreichbar. Keine Portfreigabe ins Internet – für HTTPS
   (Passkeys!) einen Reverse Proxy davor setzen, siehe
   [Reverse proxy sign-in](https://github.com/orangecoding/fredy/blob/master/doc/reverse-proxy-auth.md).
4. Keine externen Dienste nötig: Benachrichtigungskanäle und Such-Jobs werden nach
   der Installation in der Web-UI eingerichtet.

## Installation (Einzeiler, auf dem Proxmox-Host als root)

```bash
bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/FindRealEstateServer/main/install/fredy.sh)"
```

Das Script:

- erstellt einen **unprivilegierten LXC** (Default: 2 vCPU, 2048 MB RAM, 10 GB Disk,
  1024 MB Swap, Debian 13 bevorzugt, Debian 12 als Fallback, arch-bewusst amd64/arm64,
  `nesting=1,keyctl=1`, `onboot=1`, Hostname `fredy`, nächste freie CT-ID ab 200).
  Der Container-Start wird aktiv verifiziert (`pct create --start` meldet Spawn-Fehler
  nicht über den Exit-Code).
- **Storage-Auto-Wahl:** Thin-Pools (`lvmthin`, `zfspool`, `btrfs`) zuerst – aber nur,
  wenn `pvesm status` genug freien Platz meldet (Faustregel: ~60 % der Disk + 2 GB
  Puffer, für die 10-GB-Default-Disk also **8 GB frei**). Ist ein Thin-Pool fast voll
  (z. B. `local-lvm` mit < 8 GB frei), weicht der Installer mit deutlicher Warnung auf
  einen Storage mit genug Platz aus (z. B. `local`). Mit `--storage NAME` überschreibbar.
  So wird verhindert, dass ein fast voller Thin-Pool beim Schreiben die VMs des Hosts
  mitreißt. Hintergrund: Die 10-GB-Disk ist ein dünn belegtes ext4-Image – Peak beim
  Build inkl. Yarn-Cache ~6 GB, danach (Cache geleert) ~3,3 GB belegt.
- installiert **Node.js 24** (≥ 24.5.0, Upstream-Anforderung) aus dem offiziellen
  nodejs.org-Tarball (`latest-v24.x`, SHA-256-geprüft), **Yarn 1.22** (passend zu
  `yarn.lock`) sowie Build-Werkzeuge und **Chromium-Laufzeitbibliotheken + Fonts**
  (gleiche Liste wie im Upstream-Dockerfile; t64-Paketnamen für Debian 13, klassische
  für Debian 12).
- klont **Fredy** aus dem offiziellen Repo (Standard: neuestes GitHub-Release,
  Fallback gepinnt `32.2.0`; `--version REF` pinnt), baut das React/Vite-Frontend nach
  `ui/public`, prüft `better-sqlite3` und `sharp` und **lädt Clearcote-Chromium**
  (~400 MB Stealth-Browser für die Scraper) nach `/var/lib/fredy/.cache` vor.
- richtet **systemd** ein (`fredy.service`, eigener Systemuser `fredy`,
  `NODE_ENV=production`, `WorkingDirectory=/opt/fredy`, `Restart=always`,
  `LimitNOFILE=65536`) – **kein Docker**, kein Dev-Server.
- verifiziert: Service aktiv + enabled, Web-UI antwortet im CT (HTTP 2xx) und vom
  Proxmox-Host, SQLite-Datei vorhanden, `conf/config.json` hat Modus `0600`,
  `onboot=1`, **Chromium-Funktionstest** (echter Browser-Start in der LXC).

Am Ende bekommst du die URL:

- **Web-UI:** `http://<LXC-IP>:9998`
- **Login initial:** `admin / admin` → **sofort ändern** (Settings → Users)
- **App-Verzeichnis:** `/opt/fredy` (Git-Checkout)
- **Daten:** `/opt/fredy/db/listings.db` (SQLite, WAL)
- **Config:** `/opt/fredy/conf/config.json` (0600, `{"sqlitepath":"/db"}` wird relativ
  zu `/opt/fredy` aufgelöst → `/opt/fredy/db`)
- **Cache:** `/var/lib/fredy/.cache` (Clearcote-Chromium + Yarn)

### Optionen (hinter dem schließenden Anführungszeichen anhängen)

```bash
... " --id 250 --storage local --cores 2 --memory 2048 --rootfs 10
... " --ip 192.168.1.50/24 --gateway 192.168.1.1                    # statische IP
... " --password MeinRootPW --sshkey /root/.ssh/id_ed25519.pub
... " --tz Europe/Berlin --version 32.2.0
... " --non-interactive                                              # keine Prompts/Defaults
... " --force                                                        # bestehenden CT neu aufsetzen
```

| Option | Bedeutung | Default |
|---|---|---|
| `--id ID` | Container-ID | nächste freie ab 200 |
| `--hostname NAME` | Container-Hostname | `fredy` |
| `--storage NAME` | Storage für rootfs | automatisch (Thin-Pool zuerst, mit Platzprüfung) |
| `--rootfs GB` | Disk-Größe (min. 8) | `10` |
| `--cores N` | vCPUs | `2` |
| `--memory MB` | RAM | `2048` |
| `--swap MB` | Swap | `1024` |
| `--bridge BR` | Netzwerk-Bridge | `vmbr0` |
| `--ip CIDR` / `--gateway GW` | statische IP statt DHCP | `dhcp` |
| `--password PW` | Root-Passwort des CT | automatisch generiert (wird einmal angezeigt) |
| `--sshkey PFAD/URL` | Public-Key für SSH-Login als root | – |
| `--tz ZONE` | Zeitzone (App + CT) | Host-Zeitzone, sonst `Europe/Berlin` |
| `--version REF` | Upstream-Release-Tag/Branch/Commit | neuestes GitHub-Release, Fallback `32.2.0` |
| `--privileged` | Privileged Container (**nicht empfohlen**) | unprivileged |
| `--force` | bestehenden CT mit gleichem Hostname löschen und neu anlegen | – |
| `--yes` / `-y`, `--non-interactive` | Prompts/Rückfragen überspringen | interaktiv bei TTY |
| `--update` | Fredy auf neuestes Release aktualisieren (Config + DB + Cache bleiben) | – |
| `--uninstall` | Container stoppen + löschen (alle Daten weg) | – |
| `--status` | Status, Service, Version, DB-Größe, URL | – |
| `--debug` | voller `bash -x`-Trace | – |

## Schritt für Schritt nach dem Paste

1. **Abfragen** (nur bei TTY und ohne `--non-interactive`): CT-ID, CPU, RAM, Disk,
   unprivileged (Default ja), optionale statische IP + Gateway, optionales Root-Passwort.
2. **Template:** Debian 13 (oder 12) passend zur Host-Architektur wird gewählt; fehlt
   es, lädt `pveam update` + `pveam download local` es nach.
3. **Container:** `pct create … --start 1`, Start wird verifiziert, auf DHCP-IP und
   DNS (3×) gewartet; bei defektem DHCP-DNS werden Fallback-Nameserver + dauerhafter
   dhclient-Hook gesetzt.
4. **In-Container-Setup** (idempotent, Log `/var/log/fredy-setup.log`):
   apt-Pakete → Node 24 → Yarn → Systemuser `fredy` → Git-Checkout (bestehende
   `conf/config.json` wird gesichert und zurückgelegt) → `yarn --frozen-lockfile`
   (3 Versuche) → `yarn build:frontend` → Native-Checks → Clearcote-Chromium
   vorladen → Yarn-Cache leeren → systemd-Unit → Start. `python3` und
   `make`/`g++` bleiben installiert: `python3` ist Abhängigkeit des
   Debian-Templates (`ifupdown2`, `apt-listchanges`), die Build-Werkzeuge
   sparen bei `--update` eine erneute 300-MB-Installation.
5. **Verifikation:** Service `is-active`/`is-enabled`, HTTP 200 auf `/` im CT und vom
   Host, `listings.db`, Config-Modus 600, `onboot=1`, Chromium-Launch-Test.
6. **URL + Zugangsdaten** erscheinen in der Zusammenfassung. Danach:
   - Login `admin / admin` → Passwort ändern (Settings → Users).
   - Settings → Base URL auf `http://<CT-IP>:9998` setzen (für „In Fredy öffnen“-Links
     in Benachrichtigungen).
   - Benachrichtigungskanäle anlegen; Job mit einer beim Portal **nach Datum
     sortierten** Such-URL anlegen.

## Ressourcen

| Lastprofil | vCPU | RAM | Disk |
|---|---|---|---|
| leicht (UI, wenige Jobs, wenig Scrapes) | 1–2 | 1024–2048 MB | 8–10 GB |
| mittel (mehrere Portale/Jobs, Chromium-Scrapes) – Default | 2 | 2048 MB | 10 GB |
| viel (viele Jobs, parallele Scrapes, PostgreSQL, viele Dokumente) | 2–4 | 4096 MB+ | 16 GB+ |

Hintergrund: `node_modules` ~800 MB, Clearcote-Chromium ~400 MB, Node 24 ~200 MB,
dazu SQLite inkl. Uploads (Exposés/Pläne). Das Upstream-Docker-Compose begrenzt den
Container auf 1 GB RAM; die Scraper starten mehrere Chromium-Prozesse, deshalb sind
2048 MB als Default gesetzt (`--memory` anpassbar). Swap 1024 MB fängt Build-Spitzen ab.

## Update, Status, Deinstall

```bash
# Update auf das neueste GitHub-Release (Config, SQLite-DB und Chromium-Cache bleiben erhalten)
bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/FindRealEstateServer/main/install/fredy.sh)" --update

# Auf eine bestimmte Version pinnen
... --update --version 32.2.0

# Status
... --status

# Deinstallieren (CT stoppen + löschen – ALLE Daten weg; ohne --yes mit Rückfrage)
... --uninstall
```

Ablauf von `--update`: neuestes Release-Tag von GitHub holen (Fallback `32.2.0`),
Container ggf. starten, `conf/config.json` sichern, `git fetch/checkout/reset/clean`
(`git clean -fd` lässt ignorierte `node_modules`, `ui/public` und `db/*.db*` stehen),
Config zurücklegen (000600), `yarn --frozen-lockfile`, `yarn build:frontend`,
systemd-Restart, Verifikation. Die Datenbank bleibt unangetastet; Migrationen laufen
beim Start wie bei Upstream vorgesehen.

**Backup:** Snapshot/Backup des CT mit `vzdump 200 --mode snapshot --compress zstd`
oder dem eingebauten Backup unter Administration → Backup. Hinweis aus der
Upstream-Doku: **Secrets** (Notification-Tokens, Passwörter, MCP-Tokens) liegen im
Klartext in der DB – Backups entsprechend schützen.

**PostgreSQL (optional):** In der UI unter Administration → Database auf eine
vorhandene PostgreSQL-14+-Instanz umstellen (binär in beide Richtungen). Der Installer
zeugt keine PostgreSQL-Instanz; die umgestellte `conf/config.json` überlebt ein
`--update`.

## Bekannte Stolpersteine auf LXC

| Thema | Verhalten / Lösung |
|---|---|
| Node.js ≥ 24.5 | Upstream nutzt modernes ESM + `proxyEnv`; Debian-13/12-Repos liefern kein Node 24 → Installer lädt offiziellen nodejs.org-Tarball (sha256-geprüft) nach `/usr/local`. |
| `better-sqlite3`/glibc | Upstream verlangt Debian 13 (glibc ≥ 2.38) für die arm64-Prebuilts; Debian 13 wird bevorzugt. Auf Debian 12 werden Build-Tools installiert und nativ gebaut. |
| `apt purge python3` | Würde im Debian-Template `ifupdown2`, `apt-listchanges`, `reportbug` mitentfernen (alle hängen an python3) und beim nächsten Boot das Netzwerk kappen. Der Installer purgt daher bewusst nichts – `python3`/`make`/`g++` bleiben. |
| Chromium in LXC | Fredy startet Clearcote-Chromium mit `--no-sandbox --no-zygote --disable-dev-shm-usage` (Upstream) – läuft auch unprivilegiert. Laufzeitbibliotheken + Fonts installiert der Installer. |
| Bot-Schutz der Portale | Manche Portale blockieren Rechenzentrums-IPs/verlangen Proxys; Fredy unterstützt Residential-Proxys (UI). Linux-Persona + Fonts sind nötig (Upstream-Kommentar zu DataDome), die Fonts sind installiert. |
| RAM | Chromium-Scrapes brauchen Luft; Compose-Limit bei Upstream 1 GB. Bei OOM/Exit 137: `--memory 3072` und CT neu aufsetzen. |
| Storage | Fast voller Thin-Pool (`data%` > ~95 %) wird erkannt und übersprungen; explizit `--storage local` möglich. `local` belegt den Host-Root-FS (physisch nur ~1,5–2 GB, nicht die ganze deklarierte Disk). |
| Passkeys | Brauchen HTTPS mit Hostname (nicht `http://IP:9998`). Für Passkeys Reverse Proxy + Hostname nutzen; Base URL in den Einstellungen passend setzen. |
| Passwort vergessen | Fredy schreibt einen Einmal-Code in die Logs: `pct exec <CTID> -- journalctl -u fredy -f` (Zugriff auf Logs = Zugriff auf Accounts). |
| Port ändern | Port ist eine DB-Einstellung (UI: Einstellungen → Port, Default 9998); greift nach `systemctl restart fredy`. Kein Host-Port-Mapping nötig. |
| Firewall | Port 9998 nur im LAN; keine pauschale Freigabe ins Internet. Im CT ist keine Firewall aktiv; PVE-Firewall-Regeln bei Bedarf am Host/CT setzen. |
| Logs | Setup: `/var/log/fredy-setup.log`; Laufzeit: `journalctl -u fredy -f`; Fehlerkette des Installers zeigt Exit-Code, Zeile, Befehl, Phase und Logauszüge. |

## Sicherheitshinweis

- Vor dem Anlegen/Ändern von CTs **Backup oder Snapshot** der bestehenden VMs/CTs
  bzw. der PVE-Konfiguration (`vzdump`, PVE-Backup).
- Das Script nutzt unprivilegierte Container (Default) – `--privileged` nur mit klarer
  Begründung und auf eigenes Risiko.
- Generierte Root-Passwörter werden einmal angezeigt; im Log/History nicht weitergeben.
- **Admin-Login `admin / admin` sofort ändern**; Fredy warnt im Log bis dahin bei jedem
  Start. Dashboard nicht ins Internet exponieren.
- Keine Secrets in der Shell-History: `--password`/Keys mit Bedacht einsetzen.

## Fehlersuche

```bash
# Installer mit vollem Trace (erneut ausführen, idempotent)
... --debug

# Service + Logs im CT
pct exec 200 -- systemctl status fredy
pct exec 200 -- journalctl -u fredy -n 100
pct exec 200 -- cat /var/log/fredy-setup.log

# Chromium-Launch-Test manuell (als Dienstuser)
pct exec 200 -- runuser -u fredy -- env HOME=/var/lib/fredy bash -c \
  'cd /opt/fredy && node --input-type=module -e "import { launchBrowser, closeBrowser } from \"./lib/services/extractor/puppeteerExtractor.js\"; const b = await launchBrowser(\"https://www.kleinanzeigen.de/\", {}); console.log(await b.version()); await closeBrowser(b);"'

# Update / Status / Deinstall
... --update
... --status
... --uninstall
```

## Live-Test

Getestet am 2026-12-18 auf **ProxSmartHome** (PVE 9.1.1) über den **öffentlichen
Einzeiler aus diesem README** (`HatchetMan111/FindRealEstateServer`, Branch `main`),
interaktiv mit Enter für alle Defaults – also genau der Endnutzer-Durchlauf:

- **CT 200 `fredy`** auf **`http://10.120.1.217:9998`**, Debian 13
  (`debian-13-standard_13.6-1_amd64.tar.zst`), unprivilegiert, 2 vCPU / 2048 MB RAM /
  10 GB Disk, `onboot=1`, `nesting=1,keyctl=1`. Storage-Auto-Wahl griff: `local-lvm`
  (Thin) hatte nur 5 GB frei (< 8 GB nötig) → Warnung + Ausweichen auf `local` (14 GB
  frei). Root-Passwort wurde automatisch generiert und einmal angezeigt.
- **Erstinstallation** (Exit 0, ~15 min bei Host-Load ~25): Service `active` +
  `enabled`, Web-UI HTTP 200 im CT und vom Host, `listings.db` angelegt,
  `conf/config.json` = `0600 fredy:fredy`, Chromium-Funktionstest
  `chromium-ok Chrome/151.0.7922.108`. `ifupdown2`, `python3`, `make`, `g++`
  bleiben installiert (kein `apt purge` mehr).
- **Funktionstest:** `POST /api/login` mit `admin/admin` → HTTP 200,
  `/api/jobs/provider` → HTTP 200 mit **37 Providern**, UI `/` → HTTP 200.
- **`--status`** über den öffentlichen Einzeiler: Service läuft, enabled,
  Version `32.2.0` (Commit `20b5032`), SQLite, DB 2,1 MB, Cache 472 MB,
  URL HTTP 200.
- **`--update`** über den öffentlichen Einzeiler: Exit 0, Release `32.2.0` geholt,
  Frontend neu gebaut, Chromium-Check ok, Config + SQLite-DB + Chromium-Cache
  erhalten, Login danach HTTP 200, Yarn-Cache auf 8 KB geleert.
- **Reboot:** `pct reboot 200` → 2 s später wieder `running`, `uptime` 0 min,
  Service `active`, gleiche IP, HTTP 200, Login HTTP 200, `onboot=1`.
- **Belegung nach Update:** im CT 3,1 GB von 9,8 GB belegt (6,2 GB frei);
  `node_modules` 801 MB, Chromium-Cache 472 MB, DB 2,2 MB, Yarn-Cache 8 KB.
- **Mock-Harness:** **204/204** Assertions grün (`bash harness/run.sh`),
  `bash -n` + `shellcheck -S warning` für Host- und In-Container-Script sauber.

Frühere Läufe (vor dem finalen Push) deckten drei echte Bugs auf, die gefixt sind:
`apt purge python3` riss `ifupdown2`/`apt-listchanges` mit (→ Installer purgt
nichts mehr), root-`git` im fredy-eigenen `/opt/fredy` scheiterte mit „dubious
ownership“ (→ `git -c safe.directory=…` pro Aufruf) und `yarn cache clean` brauchte
`cd /opt/fredy` (sonst EACCES auf `/root/.yarnrc`).

## Mitwirken / Struktur

```
install/fredy.sh     Host- + In-Container-Installer (Einzeiler-Ziel)
harness/run.sh       Mock-Harness (pct/qm/pvesm/pveam/curl gemockt, unshare -rm)
README.md            diese Datei
LICENSE              MIT (Installer)
```

Harness ausführen (kein Proxmox nötig):

```bash
bash harness/run.sh
```
