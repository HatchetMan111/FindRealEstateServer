#!/usr/bin/env bash
# =============================================================================
#  🏠 Fredy – One-Click-Installer (Proxmox VE)
#  https://github.com/HatchetMan111/FindRealEstateServer
#
#  Erstellt einen unprivilegierten LXC-Container und installiert darin
#  Fredy (https://github.com/orangecoding/fredy): den selbstgehosteten
#  Immobilien-Finder für Deutschland/Europa (37 Portale: ImmoScout24,
#  Immowelt, Kleinanzeigen, WG-Gesucht, idealista, Funda …), mit Web-UI,
#  Duplikat-Erkennung, Scam-Prüfung, Fahrzeit-/Finanzrechner, MCP-Server
#  und Benachrichtigungen (Telegram, Slack, E-Mail, ntfy, Discord …).
#
#  Architektur im Container: natives Node.js 24 (offizieller nodejs.org-
#  Tarball, SHA-256-geprüft) + React/Vite-Frontend (gebaut nach ui/public)
#  + systemd-Service, KEIN Docker. SQLite-Daten liegen in /opt/fredy/db
#  (listings.db), Konfiguration in /opt/fredy/conf/config.json (0600).
#  Web-UI auf Port 9998; Login initial admin / admin (sofort ändern!).
#  Vor dem ersten Start wird Clearcote-Chromium (Scraper-Browser, ~400 MB)
#  nach /var/lib/fredy/.cache vorgeladen und per Launch-Test geprüft.
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/FindRealEstateServer/main/install/fredy.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --id 250 --ip 192.168.1.50/24 --gateway 192.168.1.1 \
#          --storage local-lvm --cores 2 --memory 2048 --rootfs 10
#
#  Update / Deinstall / Status / Debug:
#    ... " --update | ... " --uninstall | ... " --status | ... " --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) sind Absicht
set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.0"   # wird in --status/-Logs ausgegeben – hilft bei Fehlersuche
APP_NAME="Fredy"
APP_SLUG="fredy"
APP_USER="fredy"
APP_DIR="/opt/fredy"          # Git-Checkout + Daten (db/ + conf/) im Container
STATE_DIR="/var/lib/fredy"    # HOME des Dienstusers (Clearcote-/Yarn-Cache, außerhalb des Repos)
APP_PORT=9998                 # Upstream-Default (in der UI unter Administration änderbar)
UPSTREAM_OWNER="orangecoding"
UPSTREAM_REPO="fredy"
UPSTREAM_REPO_URL="https://github.com/orangecoding/fredy.git"
UPSTREAM_PIN="32.2.0"         # Fallback, wenn die GitHub-Release-Abfrage scheitert
UPSTREAM_REF="$UPSTREAM_PIN"  # wird zur Laufzeit auf das neueste Release gesetzt
REF_SET=false                 # true, wenn --version explizit gesetzt wurde
NODE_MAJOR=24                 # Upstream verlangt Node.js >= 24.5.0 (ESM, proxyEnv)
NODE_MIN="24.5.0"
CT_ID=""                      # leer = automatisch nächste freie ID ab ID_SCAN_START
ID_SCAN_START=200
CT_HOSTNAME="fredy"
CT_STORAGE=""                 # leer = automatisch (Thin-Pool zuerst, mit Platzprüfung)
CT_ROOTFS=10                  # GB – Node 24 + ~800 MB node_modules + ~400 MB Chromium-Cache + Daten
CT_CORES=2                    # vCPUs – Node/Fastify + Vite-Build + Chromium
CT_MEMORY=2048                # MB – Chromium-Scrapes brauchen Luft (Compose-Limit upstream: 1 GB)
CT_SWAP=1024                  # MB Puffer für Build-/Scrape-Spitzen
CT_BRIDGE="vmbr0"
CT_IP="dhcp"
CT_GATEWAY=""                 # nur bei statischer IP nötig, z. B. 192.168.1.1
CT_PASSWORD=""                # leer = automatisch generieren
CT_SSHKEY=""                  # Pfad ODER URL zu einer Public-Key-Datei (optional)
SSH_KEY_FILE=""               # aufgelöste Key-Datei für pct create
UNPRIV=1                      # 0 nur mit --privileged (nicht empfohlen)
TZ_NAME=""                    # leer = Zeitzone des Proxmox-Hosts übernehmen
UNINSTALL=false
UPDATE=false
STATUS_CHECK=false
FORCE_RECREATE=false
ASSUME_YES=false
NON_INTERACTIVE=false
INTERACTIVE=false
TMP_DIR=""
LOG_FILE="/tmp/${APP_SLUG}-installer-$(date +%Y%m%d-%H%M%S).log"
# Der fertige Einzeiler für Hinweise/Fehlerausgaben – exakt kopierbar (Optionen
# hinter dem schließenden Anführungszeichen; der Installer erkennt sie via $0-Fallback)
# shellcheck disable=SC2016  # Absicht: Literal, das zum Ausgeben gedacht ist
ONE_LINER='bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/FindRealEstateServer/main/install/fredy.sh)"'

# ── Farben & Logging ───────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'

info()  { echo -e "${BLUE}ℹ${NC}  $1"; }
ok()    { echo -e "${GREEN}✔${NC}  $1"; }
warn()  { echo -e "${YELLOW}⚠${NC}  $1"; }
err()   { echo -e "${RED}✘${NC}  $1" >&2; }
die()   { err "$1"; exit 1; }
header(){ echo -e "\n${CYAN}${BOLD}━━━ $1 ━━━${NC}"; }

# ── Vollständiges Log mitschneiden (Debugging-Anforderung) ─────────────────
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
exec > >(tee "$LOG_FILE") 2>&1

# ── Cleanup & Fehlerkette ──────────────────────────────────────────────────
cleanup() {
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT

on_error() {
    local ec=$1 line=$2 cmd=$3
    err "Installationsfehler – Exit-Code ${ec} in Zeile ${line}"
    err "Fehlgeschlagener Befehl: ${cmd}"
    if [[ -f "$LOG_FILE" ]]; then
        info "Letzte Logzeilen (${LOG_FILE}):"
        tail -n 20 "$LOG_FILE" | sed 's/^/    /' || true
    fi
    if [[ -n "${CT_ID:-}" ]] && command -v pct >/dev/null 2>&1 && pct status "$CT_ID" &>/dev/null; then
        info "Container-Logs (Setup + Fredy-Service):"
        pct exec "$CT_ID" -- sh -c '
            tail -n 40 /var/log/fredy-setup.log 2>/dev/null
            echo "--- systemctl status fredy ---"
            systemctl status fredy --no-pager 2>/dev/null | tail -n 20 || true
            echo "--- journalctl -u fredy (letzte 40 Zeilen) ---"
            journalctl -u fredy --no-pager 2>/dev/null | tail -n 40 || true
        ' 2>/dev/null | sed 's/^/    /' || true
        info "Container $CT_ID wurde NICHT gelöscht – Inspektion: pct enter $CT_ID"
        info "Aufräumen: pct stop $CT_ID && pct destroy $CT_ID --purge"
    fi
    info "Vollständiges Log: $LOG_FILE"
    info "Neu ausführen mit vollem bash -x-Trace (exakter Befehl):"
    echo "    ${ONE_LINER} --debug"
    exit "$ec"
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

# ── Debug-Modus (voller bash -x-Trace) ─────────────────────────────────────
# (Vor parse_args, damit --debug selbst noch mitgetraced wird.)
if [[ "${1:-}" == "--debug" || "$0" == "--debug" ]]; then
    set -x
fi

# ── Hilfsfunktionen ────────────────────────────────────────────────────────
find_free_id() {
    local id="$ID_SCAN_START" used
    while true; do
        used=false
        if pct list 2>/dev/null | awk '{print $1}' | grep -qx "$id"; then
            used=true
        fi
        if command -v qm >/dev/null 2>&1 \
            && qm list 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$id"; then
            used=true
        fi
        if [[ "$used" == "false" ]]; then
            echo "$id"
            return 0
        fi
        id=$((id + 1))
    done
}

find_ct_id_by_hostname() {
    pct list 2>/dev/null | awk -v h="$CT_HOSTNAME" '$NF==h {print $1; exit}'
}

get_ct_ip() {
    local ct_id="$1"
    if [[ "$CT_IP" != "dhcp" ]]; then
        echo "${CT_IP%%/*}"
        return 0
    fi
    pct exec "$ct_id" -- hostname -I 2>/dev/null | awk '{print $1}' || true
    return 0
}

wait_for_ct_network() {
    local id="$1" tries=0 ip=""
    info "Warte auf Netzwerk im Container (DHCP) ..."
    while true; do
        ip=$(pct exec "$id" -- hostname -I 2>/dev/null | awk '{print $1}' || true)
        if [[ -n "$ip" ]]; then
            ok "Container-IP: $ip"
            return 0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 60 ]]; then
            err "Container hat nach 60 s keine IP bekommen."
            info "Prüfe: pct exec $id -- ip a   und DHCP am Bridge-Interface ($CT_BRIDGE)"
            return 1
        fi
        sleep 1
    done
}

verify_ct_dns() {
    # IP allein reicht nicht – nodejs.org/GitHub/yarn brauchen Namensauflösung.
    # DHCP-DNS war live flaky: 3 Erfolge in Folge verlangen; eine Störung →
    # Fallback + dauerhafter dhclient-Hook.
    local id="$1" ok_count=0 tries=0
    info "Prüfe DNS im Container (3x hintereinander) ..."
    while true; do
        if pct exec "$id" -- getent hosts nodejs.org >/dev/null 2>&1; then
            ok_count=$((ok_count + 1))
            if [[ $ok_count -ge 3 ]]; then
                ok "DNS im Container funktioniert (3x bestätigt)"
                return 0
            fi
        else
            ok_count=0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 10 ]]; then
            break
        fi
        sleep 2
    done
    local host_ns ns_list
    host_ns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    ns_list="1.1.1.1 8.8.8.8 9.9.9.9"
    if [[ -n "$host_ns" ]]; then
        ns_list="$host_ns $ns_list"
    fi
    warn "DNS im Container defekt – schreibe Fallback-Nameserver ($ns_list) nach /etc/resolv.conf"
    # shellcheck disable=SC2086  # ns_list ist eine bewusst whitespace-getrennte Liste
    pct exec "$id" -- sh -c "printf 'nameserver %s\n' $ns_list > /etc/resolv.conf"
    pct exec "$id" -- bash -c 'mkdir -p /etc/dhcp/dhclient-enter-hooks.d && printf "make_resolv_conf() { :; }\n" > /etc/dhcp/dhclient-enter-hooks.d/no-dns'
    if pct exec "$id" -- getent hosts nodejs.org >/dev/null 2>&1; then
        ok "DNS-Fallback aktiv und gegen DHCP-Überschreiben geschützt – Auflösung funktioniert"
        return 0
    fi
    die "DNS im Container weiterhin ohne Funktion (auch mit Fallback).\n  Prüfe: pct exec $id -- cat /etc/resolv.conf && pct exec $id -- ping -c2 1.1.1.1\n  Firewall/Router: ausgehende DNS-Anfragen (Port 53) am Bridge-Netz erlauben."
}

ensure_ct_running() {
    local ct_id="$1"
    local state
    state=$(pct status "$ct_id" 2>/dev/null || echo "unknown")
    state="${state#status: }"
    if [[ "$state" == *"running"* ]]; then
        return 0
    fi
    warn "Container $ct_id läuft nicht (Status: ${state}) – starte ihn ..."
    if ! pct start "$ct_id" 2>&1 | tail -2; then
        die "Container $ct_id konnte nicht gestartet werden.\n  Manuell prüfen: pct start $ct_id && pct status $ct_id"
    fi
    info "Warte auf Netzwerk des Containers ..."
    local i ip=""
    for i in $(seq 1 60); do
        ip=$(pct exec "$ct_id" -- hostname -I 2>/dev/null | tr -d ' \n' || true)
        if [[ -n "$ip" ]]; then
            ok "Container läuft (IP: ${ip%% *})"
            return 0
        fi
        sleep 1
    done
    die "Container $ct_id hat nach 60 s keine IP (Bridge/Netz prüfen: pct exec $ct_id -- ip a)"
}

host_arch() {
    # Host-Architektur auf die Template-Suffixe mappen (auf einem x86-Host darf
    # NIE ein arm64-Template gewählt werden, auch wenn es neuer wäre).
    case "$(uname -m 2>/dev/null || echo "unbekannt")" in
        x86_64)        echo "amd64" ;;
        aarch64|arm64) echo "arm64" ;;
        *)             echo "" ;;
    esac
}

verify_ct_started() {
    # `pct create --start 1` kann Exit 0 liefern, obwohl der Start intern
    # scheitert ("Failed to spawn container" – u. a. bei Architektur-Mismatch).
    local id="$1" state out=""
    state=$(pct status "$id" 2>/dev/null | awk '{print $2}' || true)
    if [[ "$state" == "running" ]]; then
        ok "Container $id läuft (Status: running)"
        return 0
    fi
    warn "Container $id läuft NICHT (Status: ${state:-unbekannt}) – 'pct create --start 1' hat es nicht gestartet."
    info "Start-Versuch mit vollständiger Fehlerausgabe:"
    out=$(pct start "$id" 2>&1 || true)
    while IFS= read -r line; do
        echo "    $line"
    done <<< "$out"
    if pct status "$id" 2>/dev/null | grep -q 'status: running'; then
        warn "Container $id läuft nach manuellem pct start – fahre fort."
        return 0
    fi
    die "Container $id startet nicht (pct create --start lief trotzdem Exit 0).\n  pct start sagte: ${out:-<keine Ausgabe>}\n  Häufigste Ursache: Template-Architektur passt nicht zum Host ($(uname -m) → $(host_arch || echo unbekannt)).\n  Aufräumen: pct destroy $id --purge\n  Neu aufsetzen: ${ONE_LINER} --force\n  Manuell prüfen: pct start $id && pct status $id && journalctl -u pveproxy -n 50"
}

select_storage() {
    # Storage-Wahl: Thin-Pools (lvmthin/zfspool/btrfs) zuerst, aber nur wenn
    # sie laut pvesm genug Platz für die deklarierte Disk melden. Ein zu 97 %
    # gefüllter Thin-Pool würde beim Schreiben die VMs des Hosts mitreißen.
    if [[ -n "$CT_STORAGE" ]]; then
        if command -v pvesm >/dev/null 2>&1; then
            if ! pvesm status --content rootdir 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$CT_STORAGE"; then
                die "Storage '$CT_STORAGE' existiert nicht oder unterstützt kein rootdir.\n  Verfügbar: pvesm status --content rootdir"
            fi
        fi
        return 0
    fi

    local name type status avail
    local -a names=() types=() avails=()
    if command -v pvesm >/dev/null 2>&1; then
        while read -r name type status _ _ avail _; do
            [[ "$status" == "active" ]] || continue
            [[ "$avail" =~ ^[0-9]+$ ]] || avail=0
            names+=("$name"); types+=("$type"); avails+=("$avail")
        done < <(pvesm status --content rootdir 2>/dev/null | awk 'NR>1 {print $1, $2, $3, $4, $5, $6, $7}')
    fi
    if ((${#names[@]} == 0)); then
        CT_STORAGE="local-lvm"
        warn "Storage nicht ermittelbar (pvesm) – Fallback 'local-lvm'."
        return 0
    fi

    # Platzbedarf: ~60 % der deklarierten Disk + 2 GB Puffer. Die Disk ist ein
    # dünn belegtes ext4-Image; der 10-GB-Default belegt real ~6,4 GB (Peak beim
    # Build inkl. Yarn-Cache ~6 GB, danach ~3,3 GB). 10 GB → 8 GB frei nötig.
    local need_gb=$(( (CT_ROOTFS * 6 + 9) / 10 + 2 ))
    local need_kib=$(( need_gb * 1024 * 1024 ))
    local i n t a gb
    local thin_fit="" thin_fit_info="" other_fit="" other_fit_info=""
    local thin_any="" thin_any_info=""
    for i in "${!names[@]}"; do
        n="${names[$i]}"; t="${types[$i]}"; a="${avails[$i]}"
        gb=$(( a / 1024 / 1024 ))
        case "$t" in
            lvmthin|zfspool|btrfs)
                if [[ -z "$thin_any" ]]; then
                    thin_any="$n"; thin_any_info="${n} (${gb} GB frei)"
                fi
                if (( a >= need_kib )) && [[ -z "$thin_fit" ]]; then
                    thin_fit="$n"; thin_fit_info="${n} (${gb} GB frei)"
                fi
                ;;
            dir|lvm)
                if (( a >= need_kib )) && [[ -z "$other_fit" ]]; then
                    other_fit="$n"; other_fit_info="${n} (${gb} GB frei)"
                fi
                ;;
        esac
    done

    if [[ -n "$thin_fit" ]]; then
        CT_STORAGE="$thin_fit"
        info "Storage automatisch gewählt: ${thin_fit_info} – Thin-Pool"
    elif [[ -n "$other_fit" ]]; then
        CT_STORAGE="$other_fit"
        if [[ -n "$thin_any" ]]; then
            warn "Kein Thin-Pool mit ${need_gb} GB freiem Platz (${thin_any_info}) – nutze stattdessen '${other_fit_info}'. Mit --storage NAME überschreibbar."
        else
            warn "Kein Thin-Pool verfügbar – nutze '${other_fit_info}'. Prüfe den freien Platz!"
        fi
    elif [[ -n "$thin_any" ]]; then
        CT_STORAGE="$thin_any"
        warn "Kein Storage meldet ${need_gb} GB frei – nutze Thin-Pool '${thin_any_info}' trotzdem. Bitte freien Platz prüfen (pvesm status)!"
    else
        CT_STORAGE="${names[0]}"
        warn "Kein passender Storage erkannt – Fallback '${CT_STORAGE}'. Bitte freien Platz prüfen!"
    fi
}

fetch_latest_release() {
    # Neuestes Upstream-Release-Tag von GitHub; leer bei Fehler (Rate-Limit/Netz).
    local tag=""
    tag=$(curl -fsSL --max-time 15 -H 'Accept: application/vnd.github+json' \
        "https://api.github.com/repos/${UPSTREAM_OWNER}/${UPSTREAM_REPO}/releases/latest" 2>/dev/null \
        | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1 || true)
    if [[ -n "$tag" && "$tag" =~ ^[A-Za-z0-9._v-]+$ ]]; then
        printf '%s' "$tag"
        return 0
    fi
    return 1
}

resolve_upstream_ref() {
    if $REF_SET; then
        info "Upstream-Version (--version): ${UPSTREAM_REF}"
        return 0
    fi
    local latest=""
    if latest=$(fetch_latest_release); then
        UPSTREAM_REF="$latest"
        ok "Upstream-Release: ${UPSTREAM_REF} (GitHub latest)"
    else
        UPSTREAM_REF="$UPSTREAM_PIN"
        warn "GitHub-Release-Abfrage fehlgeschlagen – nutze gepinnte Version ${UPSTREAM_REF}"
    fi
}

# ── Argumente parsen ───────────────────────────────────────────────────────
parse_args() {
    # Grube (bash -c): `bash -c "$(wget -qLO - URL)" --id 5` belegt das ERSTE
    # Argument nach dem Script-String mit $0, nicht $1 – die Option würde
    # still geschluckt. Fallback: startet $0 mit "-", ist es eine Option.
    local args=("$@")
    if [[ "$0" == -* ]]; then
        args=("$0" "$@")
    fi
    local i=0 arg
    while [[ $i -lt ${#args[@]} ]]; do
        arg="${args[$i]}"
        case "$arg" in
            --id)             CT_ID="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --hostname)       CT_HOSTNAME="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --storage)        CT_STORAGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --rootfs)         CT_ROOTFS="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --cores)          CT_CORES="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --memory)         CT_MEMORY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --swap)           CT_SWAP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --bridge)         CT_BRIDGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --ip)             CT_IP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --gateway)        CT_GATEWAY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --password)       CT_PASSWORD="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --sshkey)         CT_SSHKEY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --tz)             TZ_NAME="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --version)        UPSTREAM_REF="${args[$((i+1))]:-}"; REF_SET=true; i=$((i+2)) ;;
            --privileged)     UNPRIV=0; i=$((i+1)) ;;
            --force)          FORCE_RECREATE=true; i=$((i+1)) ;;
            --yes|-y)         ASSUME_YES=true; i=$((i+1)) ;;
            --non-interactive) NON_INTERACTIVE=true; ASSUME_YES=true; i=$((i+1)) ;;
            --update)         UPDATE=true; i=$((i+1)) ;;
            --uninstall)      UNINSTALL=true; i=$((i+1)) ;;
            --status)         STATUS_CHECK=true; i=$((i+1)) ;;
            --debug)          set -x; i=$((i+1)) ;;
            --help|-h)        print_help; exit 0 ;;
            *) die "Unbekannte Option: ${arg}  (--help zeigt alle Optionen)" ;;
        esac
    done

    # Validierung der Zahlen/Ports/Ref (landen direkt in pct/URLs)
    if ! [[ "$CT_ROOTFS" =~ ^[0-9]+$ ]] || [[ "$CT_ROOTFS" -lt 8 ]]; then
        die "Ungültige Disk-Größe: '$CT_ROOTFS' GB (>= 8 erwartet; empfohlen 10)"
    fi
    if ! [[ "$CT_CORES" =~ ^[0-9]+$ ]] || [[ "$CT_CORES" -lt 1 ]]; then
        die "Ungültige CPU-Anzahl: '$CT_CORES' (>= 1 erwartet)"
    fi
    if ! [[ "$CT_MEMORY" =~ ^[0-9]+$ ]] || [[ "$CT_MEMORY" -lt 512 ]]; then
        die "Ungültige RAM-Größe: '$CT_MEMORY' MB (>= 512 erwartet)"
    fi
    if ! [[ "$CT_SWAP" =~ ^[0-9]+$ ]]; then
        die "Ungültige Swap-Größe: '$CT_SWAP' MB"
    fi
    if [[ -n "$CT_ID" ]] && ! [[ "$CT_ID" =~ ^[0-9]+$ ]]; then
        die "Ungültige Container-ID: '$CT_ID' (numerisch erwartet)"
    fi
    if [[ -n "$CT_ID" ]] && { [[ "$CT_ID" -lt 100 ]] || [[ "$CT_ID" -gt 999999999 ]]; }; then
        die "Ungültige Container-ID: '$CT_ID' (100–999999999 erwartet)"
    fi
    if [[ -z "$CT_HOSTNAME" ]] || ! [[ "$CT_HOSTNAME" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]]; then
        die "Ungültiger Hostname: '$CT_HOSTNAME' (RFC-1123: Buchstaben/Zahlen/Bindestrich, lowercase empfohlen)"
    fi
    if ! [[ "$UPSTREAM_REF" =~ ^[A-Za-z0-9._/-]+$ ]]; then
        die "Ungültige Upstream-Referenz: '$UPSTREAM_REF' (Release-Tag, Branch oder Commit erwartet)"
    fi
    if [[ -n "$TZ_NAME" ]] && ! [[ "$TZ_NAME" =~ ^[A-Za-z0-9_+.-]+(/[A-Za-z0-9_+.-]+)*$ ]]; then
        die "Ungültige Zeitzone: '$TZ_NAME' (z. B. Europe/Berlin)"
    fi
    if [[ "$CT_IP" != "dhcp" && ! "$CT_IP" =~ ^[0-9a-fA-F:.]+/[0-9]+$ ]]; then
        die "Ungültige --ip-Angabe: '$CT_IP' (CIDR wie 192.168.1.50/24 oder 'dhcp' erwartet)"
    fi
    if [[ "$CT_IP" != "dhcp" && -z "$CT_GATEWAY" ]]; then
        die "Statische IP '$CT_IP' verlangt --gateway (z. B. --gateway 192.168.1.1)"
    fi
    if [[ -n "$CT_GATEWAY" && ! "$CT_GATEWAY" =~ ^[0-9a-fA-F:.]+$ ]]; then
        die "Ungültiges Gateway: '$CT_GATEWAY' (IP-Adresse erwartet)"
    fi
}

print_help() {
    cat <<'EOF'
🏠 Fredy – Proxmox-Installer (Immobilien-Finder, orangecoding/fredy)

Installation:   bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/FindRealEstateServer/main/install/fredy.sh)"

Optionen (hinter dem schließenden Anführungszeichen anhängen, z. B. ... " --id 250):
  --id ID            Container-ID (Default: nächste freie ab 200)
  --hostname NAME    Container-Hostname (Default: fredy)
  --storage NAME     Storage für rootfs (Default: automatisch – Thin-Pool zuerst, mit Platzprüfung)
  --rootfs GB        Disk-Größe (Default: 10 – Node 24 + node_modules + Chromium-Cache + Daten)
  --cores N          vCPUs (Default: 2)
  --memory MB        RAM (Default: 2048)
  --swap MB          Swap (Default: 1024)
  --bridge BR        Netzwerk-Bridge (Default: vmbr0)
  --ip CIDR          Statt DHCP, z. B. 192.168.1.50/24 (+ --gateway 192.168.1.1)
  --gateway GW       Gateway für statische IP
  --password PW      Root-Passwort des CT (Default: automatisch generiert)
  --sshkey PFAD      Public-Key-Datei oder URL – ssh-key-Login als root im CT
  --tz ZONE          Zeitzone (Default: Host-Zeitzone, sonst Europe/Berlin)
  --version REF      Upstream-Release-Tag/Branch/Commit (Default: neuestes GitHub-Release,
                     Fallback gepinnt v32.2.0)
  --privileged       Privileged Container (NICHT empfohlen – mehr Host-Angriffsfläche)
  --force            Vorhandenen Container mit gleichem Hostname löschen und neu anlegen
  --yes / -y         Rückfragen/Prompts überspringen (Default-Werte verwenden)
  --non-interactive  Wie --yes (Automation ohne TTY)
  --update           Fredy im bestehenden Container aktualisieren (neuestes Release,
                     Config + SQLite-Daten bleiben erhalten; --version REF pinnt)
  --uninstall        Container stoppen und löschen (ALLE Daten inkl. DB gehen verloren!)
  --status           Status, Service, Version, Pfade und Web-UI anzeigen
  --debug            Vollständiges bash -x-Trace

  Modus:  Install (Default) / --update / --uninstall / --status / --debug

Nach der Installation: http://<CT-IP>:9998  →  Login admin / admin (sofort ändern!)
EOF
}

# ── Interaktion (nur TTY, nicht bei --yes/--non-interactive) ───────────────
ask_value() { # prompt default varname
    local prompt=$1 default=$2 __var=$3 answer=""
    if [[ -n "$default" ]]; then
        read -erp "${prompt} [${default}]: " answer || answer=""
    else
        read -erp "${prompt}: " answer || answer=""
    fi
    printf -v "$__var" '%s' "${answer:-$default}"
}

ask_yes_no() { # prompt default y|n
    local prompt=$1 default=${2:-n} answer=""
    read -r -p "${prompt} [j/N]: " answer || answer=""
    answer=${answer:-$default}
    [[ "$answer" =~ ^[jJyY]$ ]]
}

detect_interactive() {
    INTERACTIVE=false
    if ! $ASSUME_YES && ! $NON_INTERACTIVE && [[ -t 0 ]]; then
        INTERACTIVE=true
    fi
}

prompt_ct_settings() {
    $INTERACTIVE || return 0
    header "🛠️  Container-Einstellungen"

    local auto_id
    auto_id=$(find_free_id)
    while true; do
        ask_value "Container-ID" "${CT_ID:-$auto_id}" CT_ID
        if [[ "$CT_ID" =~ ^[0-9]+$ ]] && ((CT_ID >= 100 && CT_ID <= 999999999)); then
            break
        fi
        warn "Container-ID muss eine Zahl zwischen 100 und 999999999 sein."
    done
    while true; do
        ask_value "CPU-Kerne" "$CT_CORES" CT_CORES
        if [[ "$CT_CORES" =~ ^[0-9]+$ ]] && ((CT_CORES >= 1)); then break; fi
        warn "CPU-Kerne: Zahl >= 1 erwartet."
    done
    while true; do
        ask_value "RAM in MB" "$CT_MEMORY" CT_MEMORY
        if [[ "$CT_MEMORY" =~ ^[0-9]+$ ]] && ((CT_MEMORY >= 512)); then break; fi
        warn "RAM: Zahl >= 512 MB erwartet."
    done
    while true; do
        ask_value "Disk in GB" "$CT_ROOTFS" CT_ROOTFS
        if [[ "$CT_ROOTFS" =~ ^[0-9]+$ ]] && ((CT_ROOTFS >= 8)); then break; fi
        warn "Disk: Zahl >= 8 GB erwartet."
    done
    if ask_yes_no "Unprivileged Container (empfohlen)?" j; then
        UNPRIV=1
    else
        UNPRIV=0
        warn "Privileged Container: mehr Rechte im Host-Kernel – nur wenn die App es zwingend braucht."
    fi
    local ip_in=""
    [[ "$CT_IP" != "dhcp" ]] && ip_in="$CT_IP"
    while true; do
        ask_value "Statische IP (CIDR, leer = DHCP)" "$ip_in" CT_IP
        if [[ -z "$CT_IP" ]]; then
            CT_IP="dhcp"
            break
        fi
        if [[ "$CT_IP" =~ ^[0-9a-fA-F:.]+/[0-9]+$ ]]; then
            break
        fi
        warn "Ungültige IP-Angabe – CIDR wie 192.168.1.50/24 oder leer für DHCP."
        ip_in="$CT_IP"
    done
    if [[ "$CT_IP" != "dhcp" ]]; then
        while [[ -z "$CT_GATEWAY" ]]; do
            ask_value "Gateway (z. B. 192.168.1.1)" "${CT_GATEWAY:-}" CT_GATEWAY
            [[ -n "$CT_GATEWAY" ]] || warn "Gateway ist für eine statische IP erforderlich."
        done
    fi
    if [[ -z "$CT_PASSWORD" ]]; then
        local pw=""
        read -rsp "Root-Passwort für den Container (leer = automatisch generieren): " pw || pw=""
        echo
        CT_PASSWORD="$pw"
    fi
}

# ── In-Container-Setup-Script (idempotent) ─────────────────────────────────
# ACHTUNG: QUOTETER Heredoc ('INNEREOF') – nichts wird vom HOST-Script expandiert.
# Alle Werte kommen als Umgebungsvariablen via `pct exec -- env …` in den Container.
write_inner_script() {
    cat > "$TMP_DIR/setup-inner.sh" <<'INNEREOF'
#!/usr/bin/env bash
# =============================================================================
# Fredy In-Container-Setup (idempotent – safe für Update & Re-Run)
# Variablen via env: APP_DIR, APP_USER, STATE_DIR, UPSTREAM_REPO, UPSTREAM_REF,
#                    APP_PORT, NODE_MAJOR, NODE_MIN, TZ_IN, HOST_DNS
# =============================================================================
set -Eeuo pipefail
trap 'echo "✘ Setup-Fehler: exit $? in Zeile $LINENO: $BASH_COMMAND" >&2' ERR
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C   # verhindert perl/locale-Warnungen im frischen Debian-CT
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

err(){ echo "✘ $1" >&2; }
ok(){ echo "✔ $1"; }
warn(){ echo "⚠ $1"; }
die(){ err "$1"; exit 1; }

: "${APP_DIR:?APP_DIR fehlt (env)}"
: "${APP_USER:?APP_USER fehlt (env)}"
: "${STATE_DIR:?STATE_DIR fehlt (env)}"
: "${UPSTREAM_REPO:?UPSTREAM_REPO fehlt (env)}"
: "${UPSTREAM_REF:?UPSTREAM_REF fehlt (env)}"
: "${APP_PORT:?APP_PORT fehlt (env)}"
NODE_MAJOR="${NODE_MAJOR:-24}"
NODE_MIN="${NODE_MIN:-24.5.0}"
TZ_IN="${TZ_IN:-Europe/Berlin}"
SERVICE_NAME="fredy"

# shellcheck disable=SC1091  # /etc/os-release kommt aus dem Template
. /etc/os-release
CODENAME="${VERSION_CODENAME:-bookworm}"
echo ">>> System: Debian ${VERSION_ID:-?} (${CODENAME})"

echo ">>> DNS festschreiben (DHCP-DNS des Netzes ist unzuverlässig) ..."
mkdir -p /etc/dhcp/dhclient-enter-hooks.d
printf '# Fredy: resolv.conf nicht von DHCP überschreiben lassen\nmake_resolv_conf() { :; }\n' > /etc/dhcp/dhclient-enter-hooks.d/no-dns
printf 'domain home.arpa\nsearch home.arpa\nnameserver %s\nnameserver 1.1.1.1\nnameserver 8.8.8.8\nnameserver 9.9.9.9\n' "${HOST_DNS:-1.1.1.1}" > /etc/resolv.conf

echo ">>> Paketlisten aktualisieren und Abhängigkeiten installieren ..."
apt-get update -qq
BASE_PKGS=(ca-certificates curl git xz-utils python3 make g++)
# Chromium-Laufzeitbibliotheken (gleiche Liste wie im Upstream-Dockerfile).
# Debian 13 (trixie) hat die 64-bit-time_t-Paketnamen mit t64-Suffix,
# Debian 12 (bookworm) die klassischen Namen.
if [[ "$CODENAME" == "trixie" || "$CODENAME" == "sid" || "$CODENAME" == "forky" || "$CODENAME" == "duke" ]]; then
    CHROMIUM_PKGS=(
        libatomic1 fonts-liberation libasound2t64 libatk-bridge2.0-0t64
        libatk1.0-0t64 libcups2t64 libdbus-1-3 libdrm2 libegl1 libgbm1
        libgtk-3-0t64 libnspr4 libnss3 libx11-xcb1 libxcomposite1
        libxdamage1 libxrandr2 xdg-utils
        fonts-noto-color-emoji fonts-freefont-ttf fonts-unifont
        fonts-ipafont-gothic fonts-wqy-zenhei fonts-tlwg-loma-otf
    )
else
    CHROMIUM_PKGS=(
        libatomic1 fonts-liberation libasound2 libatk-bridge2.0-0
        libatk1.0-0 libcups2 libdbus-1-3 libdrm2 libegl1 libgbm1
        libgtk-3-0 libnspr4 libnss3 libx11-xcb1 libxcomposite1
        libxdamage1 libxrandr2 xdg-utils
        fonts-noto-color-emoji fonts-freefont-ttf fonts-unifont
        fonts-ipafont-gothic fonts-wqy-zenhei fonts-tlwg-loma-otf
    )
fi
apt-get install -y -qq --no-install-recommends "${BASE_PKGS[@]}" "${CHROMIUM_PKGS[@]}" >/dev/null

echo ">>> Zeitzone setzen (${TZ_IN}) ..."
if [[ "$TZ_IN" =~ ^[A-Za-z0-9_+.-]+(/[A-Za-z0-9_+.-]+)*$ ]] && [[ -f "/usr/share/zoneinfo/$TZ_IN" ]]; then
    ln -sf "/usr/share/zoneinfo/$TZ_IN" /etc/localtime
    echo "$TZ_IN" > /etc/timezone
else
    warn "Zeitzone '${TZ_IN}' nicht gefunden – Systemzeitzone bleibt unverändert."
    TZ_IN="UTC"
fi

node_ver_ok() {
    local bin="$1" v
    [[ -x "$bin" ]] || return 1
    v=$("$bin" -p 'process.versions.node' 2>/dev/null || true)
    [[ -n "$v" ]] || return 1
    [[ "$(printf '%s\n%s\n' "$NODE_MIN" "$v" | sort -V | head -1)" == "$NODE_MIN" ]]
}

echo ">>> Node.js ${NODE_MAJOR}.x (>= ${NODE_MIN}) prüfen/installieren ..."
if node_ver_ok /usr/local/bin/node; then
    ok "Node.js bereits vorhanden: $(/usr/local/bin/node --version)"
else
    case "$(uname -m)" in
        x86_64)        narch="x64" ;;
        aarch64|arm64) narch="arm64" ;;
        *) die "Architektur $(uname -m) wird nicht unterstützt (x64/arm64 erwartet)." ;;
    esac
    sums_file=$(mktemp)
    node_tar_url="https://nodejs.org/dist/latest-v${NODE_MAJOR}.x"
    curl -fsSL --retry 3 --max-time 60 "${node_tar_url}/SHASUMS256.txt" -o "$sums_file" \
        || die "Node.js-SHASUMS256.txt nicht ladbar (nodejs.org nicht erreichbar?)."
    sum_line=$(grep -E "node-v${NODE_MAJOR}\.[0-9]+\.[0-9]+-linux-${narch}\.tar\.xz$" "$sums_file" | head -1 || true)
    [[ -n "$sum_line" ]] || die "Keine Node.js-${NODE_MAJOR}.x-Distribution für linux-${narch} gefunden."
    node_sha="${sum_line%% *}"
    node_file="${sum_line##* }"
    node_tar="/tmp/${node_file}"
    echo "    lade ${node_file} ..."
    curl -fsSL --retry 3 --max-time 300 "${node_tar_url}/${node_file}" -o "$node_tar" \
        || die "Node.js-Tarball nicht ladbar: ${node_file}"
    echo "${node_sha}  ${node_tar}" | sha256sum -c - >/dev/null \
        || die "SHA-256-Prüfung des Node.js-Tarballs fehlgeschlagen!"
    tar -xJf "$node_tar" -C /usr/local --strip-components=1 --no-same-owner
    rm -f "$node_tar" "$sums_file"
    node_ver_ok /usr/local/bin/node \
        || die "Node.js-Installation fehlgeschlagen (node -v: $(/usr/local/bin/node -v 2>&1 || echo fehlt))."
    ok "Node.js installiert: $(/usr/local/bin/node --version)"
fi

if command -v yarn >/dev/null 2>&1 && [[ "$(yarn --version 2>/dev/null || true)" == 1.* ]]; then
    ok "Yarn bereits vorhanden: $(yarn --version)"
else
    echo ">>> Yarn (Classic 1.22.x, passend zu yarn.lock) installieren ..."
    npm install -g yarn@1.22.22 --no-audit --no-fund >/dev/null 2>&1 \
        || die "yarn konnte nicht installiert werden (npm install -g yarn@1.22.22)."
    ok "Yarn installiert: $(yarn --version)"
fi

echo ">>> Dienstuser und Verzeichnisse vorbereiten ..."
if ! id "$APP_USER" &>/dev/null; then
    useradd --system --user-group --home-dir "$STATE_DIR" --no-create-home --shell /usr/sbin/nologin "$APP_USER"
    ok "Systemuser '${APP_USER}' angelegt"
fi
mkdir -p "$APP_DIR" "$STATE_DIR" "$STATE_DIR/.cache"

echo ">>> Upstream-Quelle holen (${UPSTREAM_REPO} @ ${UPSTREAM_REF}) ..."
# /opt/fredy gehört dem Dienstuser fredy; root-git verweigert sonst mit
# "detected dubious ownership" (exit 128) – safe.directory nur für diese Aufrufe.
git_app() { git -c safe.directory="$APP_DIR" -C "$APP_DIR" "$@"; }
CONFIG_BAK="$(mktemp /tmp/fredy-config.XXXXXX)"
HAD_CONFIG=0
if [[ -f "$APP_DIR/conf/config.json" ]]; then
    cp -p "$APP_DIR/conf/config.json" "$CONFIG_BAK" \
        || die "Bestehende conf/config.json konnte nicht gesichert werden."
    HAD_CONFIG=1
fi
if [[ ! -d "$APP_DIR/.git" ]]; then
    if [[ -n "$(ls -A "$APP_DIR" 2>/dev/null)" ]]; then
        die "$APP_DIR ist nicht leer und kein Git-Checkout – bitte prüfen (Sicherung/Altlast?)."
    fi
    git clone --no-checkout "$UPSTREAM_REPO" "$APP_DIR" \
        || die "git clone fehlgeschlagen (GitHub nicht erreichbar?)."
else
    git_app remote set-url origin "$UPSTREAM_REPO"
    git_app fetch --tags --force origin \
        '+refs/heads/*:refs/remotes/origin/*' '+refs/tags/*:refs/tags/*' \
        || die "git fetch fehlgeschlagen (GitHub nicht erreichbar?)."
fi
if ! git_app checkout -f "$UPSTREAM_REF" 2>/dev/null; then
    git_app fetch --force origin "$UPSTREAM_REF" \
        || die "Upstream-Referenz '$UPSTREAM_REF' konnte nicht geholt werden.\n  Debug: git -C $APP_DIR fetch origin $UPSTREAM_REF"
    git_app checkout -f FETCH_HEAD || die "Checkout von FETCH_HEAD fehlgeschlagen."
fi
git_app reset --hard HEAD >/dev/null 2>&1 || true
# -fd (ohne -x) lässt ignorierte Dateien stehen: node_modules, ui/public, db/*.db*
git_app clean -fd >/dev/null 2>&1 || true
# conf/config.json kann PostgreSQL-Zugangsdaten enthalten – vor Reset gesichert und zurückgelegt
if [[ "$HAD_CONFIG" == "1" ]]; then
    cp -p "$CONFIG_BAK" "$APP_DIR/conf/config.json"
fi
rm -f "$CONFIG_BAK"
REF_SHORT=$(git_app rev-parse --short=7 HEAD)
REF_TAG=$(git_app describe --tags --always 2>/dev/null || echo "$REF_SHORT")
echo "    Upstream-Commit: ${REF_SHORT} (${REF_TAG})"
for f in index.js package.json yarn.lock lib/api/api.js vite.config.js; do
    [[ -e "$APP_DIR/$f" ]] || die "Upstream-Quelle unvollständig – '$f' fehlt in ${APP_DIR} (Referenz ${UPSTREAM_REF})."
done

mkdir -p "$APP_DIR/conf" "$APP_DIR/db"
if [[ ! -f "$APP_DIR/conf/config.json" ]]; then
    printf '{"sqlitepath":"/db"}\n' > "$APP_DIR/conf/config.json"
fi
chmod 600 "$APP_DIR/conf/config.json"
chown -R "$APP_USER:$APP_USER" "$APP_DIR" "$STATE_DIR"
ok "Upstream-Quelle bereit (${REF_TAG}, Commit ${REF_SHORT})"

as_app() {
    runuser -u "$APP_USER" -- env HOME="$STATE_DIR" PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin" "$@"
}
as_app_bash() {
    runuser -u "$APP_USER" -- env HOME="$STATE_DIR" PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
        bash -c "cd '$APP_DIR' && $1"
}

echo ">>> Abhängigkeiten installieren (yarn --frozen-lockfile, ca. 1–2 min) ..."
as_app_bash "yarn config set network-timeout 600000" >/dev/null 2>&1 || true
yarn_install_ok=0
for attempt in 1 2 3; do
    if as_app_bash "yarn --frozen-lockfile --non-interactive"; then
        yarn_install_ok=1
        break
    fi
    warn "yarn install Versuch ${attempt}/3 fehlgeschlagen – Retry in 5 s ..."
    sleep 5
done
if [[ "$yarn_install_ok" -ne 1 ]]; then
    die "yarn install nach 3 Versuchen fehlgeschlagen.\n  Debug: runuser -u ${APP_USER} -- bash -c 'cd ${APP_DIR} && yarn --frozen-lockfile'\n  (Exit 137 = OOM: CT-RAM erhöhen, z. B. --memory 3072; sonst DNS/Firewall zu registry.yarnpkg.com prüfen)"
fi
ok "node_modules installiert"

echo ">>> Frontend bauen (Vite → ui/public) ..."
as_app_bash "yarn build:frontend" || die "Frontend-Build fehlgeschlagen.\n  Debug: runuser -u ${APP_USER} -- bash -c 'cd ${APP_DIR} && yarn build:frontend'"
[[ -f "$APP_DIR/ui/public/index.html" ]] || die "Frontend-Build unvollständig – ui/public/index.html fehlt."
ok "Frontend gebaut (ui/public)"
# Yarn-Cache (~2,5 GB) nach dem Build leeren – spart Platz auf der 10-GB-Disk;
# ein späteres --update lädt die Pakete halt neu (Updates sind selten).
as_app_bash "yarn cache clean" >/dev/null 2>&1 || true

echo ">>> Native Module prüfen (better-sqlite3, sharp) ..."
as_app_bash "node -e \"const D = require('better-sqlite3'); new D(':memory:').close(); console.log('better-sqlite3 ok')\"" \
    || die "better-sqlite3 lässt sich nicht laden.\n  Debug: runuser -u ${APP_USER} -- bash -c 'cd ${APP_DIR} && node -e \"require(\\\"better-sqlite3\\\")\"'"
as_app_bash "node -e \"require('sharp'); console.log('sharp ok')\"" \
    || die "sharp lässt sich nicht laden.\n  Debug: runuser -u ${APP_USER} -- bash -c 'cd ${APP_DIR} && node -e \"require(\\\"sharp\\\")\"'"
ok "Native Module funktionieren"

echo ">>> Clearcote-Chromium vorab laden (Scraper-Browser, ~400 MB nach ${STATE_DIR}/.cache) ..."
as_app_bash "node --input-type=module -e \"import { download } from 'clearcote'; await download(); console.log('clearcote-ok');\"" \
    || die "Clearcote-Chromium konnte nicht geladen werden.\n  Debug: runuser -u ${APP_USER} -- env HOME=${STATE_DIR} bash -c 'cd ${APP_DIR} && node --input-type=module -e \"import { download } from \\\"clearcote\\\"; await download()\"'"
ok "Clearcote-Chromium geladen"

echo ">>> Paketlisten aufräumen (Build-Werkzeuge bleiben für Updates installiert) ..."
# WICHTIG: python3 (und make/g++) NICHT purgen! Im Debian-LXC-Template hängen
# ifupdown2, apt-listchanges, reportbug & Co. an python3 – ein Purge entfernt
# sie mit und kann beim nächsten Boot das Netzwerk kappen. make/g++ bleiben
# außerdem da, damit --update keine 300 MB Toolchain neu installieren muss.
rm -rf /var/lib/apt/lists/* /tmp/node-v*.tar.xz 2>/dev/null || true

echo ">>> systemd-Unit '${SERVICE_NAME}' schreiben (Restart=always) ..."
cat > /etc/systemd/system/${SERVICE_NAME}.service <<UNITEOF
[Unit]
Description=Fredy – Real Estate Finder
Documentation=https://github.com/orangecoding/fredy
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=${APP_USER}
Group=${APP_USER}
WorkingDirectory=${APP_DIR}
Environment=NODE_ENV=production
Environment=HOME=${STATE_DIR}
Environment=TZ=${TZ_IN}
ExecStart=/usr/local/bin/node index.js
Restart=always
RestartSec=5
TimeoutStopSec=30
KillMode=control-group
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
UNITEOF
systemctl daemon-reload
systemctl enable ${SERVICE_NAME} >/dev/null 2>&1 || true
systemctl restart ${SERVICE_NAME}
chown -R "$APP_USER:$APP_USER" "$APP_DIR" "$STATE_DIR"
chmod 600 "$APP_DIR/conf/config.json"

echo ">>> Warte auf Fredy (http://127.0.0.1:${APP_PORT}/, max. 180 s) ..."
http_ok=0
http_code="000"
for _ in $(seq 1 90); do
    if systemctl is-active --quiet "$SERVICE_NAME"; then
        http_code=$(curl -s -o /dev/null --max-time 3 -w '%{http_code}' "http://127.0.0.1:${APP_PORT}/" || true)
        if [[ "$http_code" =~ ^2[0-9][0-9]$ ]]; then
            http_ok=1
            break
        fi
    fi
    sleep 2
done
if [[ "$http_ok" -ne 1 ]]; then
    echo "--- journalctl -u ${SERVICE_NAME} (letzte 80 Zeilen) ---"
    journalctl -u "$SERVICE_NAME" --no-pager -n 80 2>/dev/null | sed 's/^/    /' || true
    echo "--- systemctl status ${SERVICE_NAME} ---"
    systemctl status "$SERVICE_NAME" --no-pager 2>/dev/null | tail -n 25 | sed 's/^/    /' || true
    die "Fredy antwortet nicht (letzter HTTP-Code: ${http_code:-keiner}).\n  Debug: systemctl status ${SERVICE_NAME} && journalctl -u ${SERVICE_NAME} -n 100"
fi
ok "Fredy antwortet (HTTP ${http_code} auf Port ${APP_PORT})"

echo ">>> Datenpfade prüfen ..."
[[ -f "$APP_DIR/db/listings.db" ]] || die "SQLite-Datenbank ${APP_DIR}/db/listings.db fehlt nach dem Start."
cfg_mode=$(stat -c '%a' "$APP_DIR/conf/config.json" 2>/dev/null || echo "?")
[[ "$cfg_mode" == "600" ]] || die "conf/config.json hat Modus ${cfg_mode} statt 600."
ok "Datenbank: ${APP_DIR}/db/listings.db | Config: ${APP_DIR}/conf/config.json (0600)"

echo ">>> Chromium-Funktionstest (Scraper-Engine in der LXC) ..."
CHROMIUM_JS='import { launchBrowser, closeBrowser } from "file://'"$APP_DIR"'/lib/services/extractor/puppeteerExtractor.js"; const b = await launchBrowser("https://www.kleinanzeigen.de/", {}); const p = await b.newPage(); await p.goto("about:blank"); console.log("chromium-ok " + (await b.version())); await closeBrowser(b); process.exit(0);'
if as_app_bash "timeout 90 node --input-type=module -e '$CHROMIUM_JS'"; then
    ok "Chromium startet in der LXC – Scraper-Engine einsatzbereit"
else
    die "Chromium-Funktionstest fehlgeschlagen – Web-UI läuft, aber die Scraper brauchen den Browser.\n  Debug: runuser -u ${APP_USER} -- env HOME=${STATE_DIR} bash -c 'cd ${APP_DIR} && node --input-type=module -e ...'\n  Logs: journalctl -u ${SERVICE_NAME} -n 100"
fi

echo ">>> Setup abgeschlossen."
INNEREOF
}

run_inner_setup() {
    local ct_id="$1"
    header "⚙️  Installiere Fredy im Container $ct_id"

    local host_dns
    host_dns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null \
               | awk '{print $2}' | grep -v '^127\.' | head -1 || true)

    local tz_in="$TZ_NAME"
    if [[ -z "$tz_in" ]]; then
        if [[ -r /etc/timezone ]]; then
            tz_in=$(tr -d '[:space:]' < /etc/timezone)
        elif [[ -L /etc/localtime ]]; then
            tz_in=$(readlink /etc/localtime | sed 's#.*/zoneinfo/##')
        fi
    fi
    [[ -n "$tz_in" ]] || tz_in="Europe/Berlin"
    if ! [[ "$tz_in" =~ ^[A-Za-z0-9_+.-]+(/[A-Za-z0-9_+.-]+)*$ ]]; then
        warn "Host-Zeitzone '${tz_in}' ungültig – nutze Europe/Berlin"
        tz_in="Europe/Berlin"
    fi

    write_inner_script
    pct push "$ct_id" "$TMP_DIR/setup-inner.sh" /root/setup-inner.sh
    # Variablen via env in den Container (kein Expansion-Heredoc → keine
    # Escaping-Gruben). set -o pipefail: ein Crash im Inner-Script darf nicht
    # durch `tee` maskiert werden.
    if ! pct exec "$ct_id" -- env \
        APP_DIR="$APP_DIR" \
        APP_USER="$APP_USER" \
        STATE_DIR="$STATE_DIR" \
        UPSTREAM_REPO="$UPSTREAM_REPO_URL" \
        UPSTREAM_REF="$UPSTREAM_REF" \
        APP_PORT="$APP_PORT" \
        NODE_MAJOR="$NODE_MAJOR" \
        NODE_MIN="$NODE_MIN" \
        TZ_IN="$tz_in" \
        HOST_DNS="${host_dns:-1.1.1.1}" \
        bash -c 'set -o pipefail; bash /root/setup-inner.sh 2>&1 | tee /var/log/fredy-setup.log'; then
        err "In-Container-Setup fehlgeschlagen – Details im Log oben (Setup-Log: /var/log/fredy-setup.log)."
        return 1
    fi
}

# ── Verifikation ───────────────────────────────────────────────────────────
verify_installation() {
    local ct_id="$1" tries=0 code="" active=false

    header "✅ Verifikation"

    while true; do
        if pct exec "$ct_id" -- systemctl is-active --quiet fredy 2>/dev/null; then
            active=true
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            break
        fi
        sleep 1
    done
    if $active; then
        ok "Service fredy läuft (systemctl is-active)"
    else
        die "Service fredy läuft nicht.\n  Debug: pct exec $ct_id -- journalctl -u fredy -e && pct exec $ct_id -- systemctl status fredy"
    fi

    if pct exec "$ct_id" -- systemctl is-enabled --quiet fredy 2>/dev/null; then
        ok "Service fredy ist beim Booten aktiviert (systemctl enable)"
    else
        warn "Service fredy ist nicht enabled (systemctl is-enabled meldete nein) – prüfen: pct exec $ct_id -- systemctl is-enabled fredy"
    fi

    tries=0
    code="000"
    while true; do
        code=$(pct exec "$ct_id" -- curl -s -o /dev/null --max-time 3 -w '%{http_code}' \
               "http://127.0.0.1:${APP_PORT}/" || true)
        if [[ "$code" =~ ^2[0-9][0-9]$ ]]; then
            ok "Web-UI antwortet im Container (HTTP ${code} auf Port ${APP_PORT})"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            die "Web-UI antwortet nicht im Container (letzter HTTP-Code: ${code:-unbekannt}).\n  Debug: pct exec $ct_id -- journalctl -u fredy -n 100"
        fi
        sleep 2
    done

    if pct exec "$ct_id" -- test -f "${APP_DIR}/db/listings.db" 2>/dev/null; then
        ok "SQLite-Datenbank vorhanden (${APP_DIR}/db/listings.db)"
    else
        warn "SQLite-Datei ${APP_DIR}/db/listings.db (noch) nicht gefunden – Logs prüfen."
    fi

    local cfg_mode
    cfg_mode=$(pct exec "$ct_id" -- stat -c '%a' "${APP_DIR}/conf/config.json" 2>/dev/null || true)
    if [[ "$cfg_mode" == "600" ]]; then
        ok "Config ist nur für den Dienstuser lesbar (0600)"
    else
        warn "Config-Modus unerwartet: '${cfg_mode:-unbekannt}' (erwartet 600)"
    fi

    if pct config "$ct_id" 2>/dev/null | grep -q '^onboot: 1'; then
        ok "Container startet beim Booten (onboot=1)"
    else
        warn "onboot=1 nicht bestätigt – pct config $ct_id | grep onboot prüfen"
    fi

    local ct_ip="" host_code=""
    ct_ip=$(get_ct_ip "$ct_id")
    if [[ -n "$ct_ip" ]]; then
        host_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
                    "http://${ct_ip}:${APP_PORT}/" || true)
        if [[ "$host_code" =~ ^2[0-9][0-9]$ ]]; then
            ok "Vom Host erreichbar: http://${ct_ip}:${APP_PORT} (HTTP ${host_code})"
        else
            warn "Im CT OK, aber vom Proxmox-Host nicht erreichbar (HTTP ${host_code:-000} über http://${ct_ip}:${APP_PORT})."
            info "Prüfe CT-Firewall (pct config $ct_id | grep -E 'net0|firewall') und Bridge-Setup."
        fi
    else
        warn "Container-IP konnte nicht ermittelt werden."
    fi
}

# ── Zusammenfassung ────────────────────────────────────────────────────────
print_summary() {
    header "🏠  Fredy ist bereit!"

    local ct_ip="" app_version=""
    ct_ip=$(get_ct_ip "$CT_ID")
    if [[ -z "$ct_ip" ]]; then
        ct_ip="<IP-ADRESSE>"
    fi
    app_version=$(pct exec "$CT_ID" -- /usr/local/bin/node -p \
        "require('${APP_DIR}/package.json').version" 2>/dev/null | tail -1 || true)
    [[ -n "$app_version" ]] || app_version="${UPSTREAM_REF}"

    echo ""
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo -e "  ${GREEN}  🌐 Web-UI:    http://${ct_ip}:${APP_PORT}${NC}"
    echo -e "  ${GREEN}  🔑 Login:     admin / admin  →  SOFORT ändern (Settings → Users)${NC}"
    echo -e "  ${GREEN}  🐚 Terminal:  pct enter ${CT_ID}${NC}"
    if [[ -n "$CT_PASSWORD" ]]; then
        echo -e "  ${GREEN}  🔑 Root-PW:   ${CT_PASSWORD}${NC}"
    fi
    echo -e "  ${GREEN}  🔧 Installer: v${INSTALLER_VERSION} (upstream ${UPSTREAM_OWNER}/${UPSTREAM_REPO} v${app_version})${NC}"
    echo -e "  ${GREEN}  📦 App:       ${APP_DIR} (Git-Checkout, Ref ${UPSTREAM_REF})${NC}"
    echo -e "  ${GREEN}  💾 Daten:     ${APP_DIR}/db/listings.db (SQLite)${NC}"
    echo -e "  ${GREEN}  ⚙️  Config:    ${APP_DIR}/conf/config.json (0600)${NC}"
    echo -e "  ${GREEN}  🧠 Cache:     ${STATE_DIR}/.cache (Clearcote-Chromium)${NC}"
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo ""
    echo -e "  ${CYAN}Erste Schritte in der Web-UI:${NC}"
    echo "  1. Login admin / admin → Passwort unter Settings → Users ändern"
    echo "  2. Settings → Base URL auf http://${ct_ip}:${APP_PORT} setzen (für Links in Benachrichtigungen)"
    echo "  3. Benachrichtigungskanäle anlegen (Telegram, ntfy, E-Mail …) und Job mit Such-URL anlegen"
    echo "  4. Such-URL beim Portal nach Datum sortiert kopieren und in Fredy als Job einfügen"
    echo ""
    echo -e "  ${CYAN}Nützliche Befehle (exakt kopierbar):${NC}"
    echo "  Status:    ${ONE_LINER} --status"
    echo "  Update:    ${ONE_LINER} --update"
    echo "  Deinstall: ${ONE_LINER} --uninstall"
    echo "  Logs:      pct exec ${CT_ID} -- journalctl -u fredy -f"
    echo "  Neustart:  pct exec ${CT_ID} -- systemctl restart fredy"
    echo ""
    warn "Daten (SQLite-DB + Config + Chromium-Cache) liegen unter ${APP_DIR} bzw. ${STATE_DIR} im CT – ein --update erhält sie, pct destroy löscht sie."
    warn "Für Backups: pct backup / vzdump (oder regelmäßiger Snapshot). Secrets (Notification-Tokens, Passwörter) liegen im Klartext in der DB."
    warn "Port ${APP_PORT} nur im LAN erreichbar lassen – keine pauschale Freigabe ins Internet. Für HTTPS/Reverse-Proxy (Passkeys brauchen HTTPS) siehe Upstream-Doku."
    if [[ "$CT_IP" == "dhcp" ]]; then
        warn "CT hat DHCP – empfohlen: DHCP-Reservierung im Router, damit die URL stabil bleibt."
    fi
}

# ── Install ────────────────────────────────────────────────────────────────
do_install() {
    header "🏠 Installiere Fredy (LXC)"
    info "Installer-Version: v${INSTALLER_VERSION}"

    if [[ $EUID -ne 0 ]]; then
        die "Bitte als root ausführen (auf dem Proxmox-Host)."
    fi
    if ! command -v pct >/dev/null 2>&1; then
        die "pct nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
    fi

    detect_interactive

    local existing
    existing=$(find_ct_id_by_hostname || true)
    if [[ -n "$existing" ]]; then
        if $FORCE_RECREATE; then
            warn "Container $existing ($CT_HOSTNAME) existiert – --force: lösche und lege neu an."
            pct stop "$existing" || true
            pct destroy "$existing" --purge
        elif $INTERACTIVE && ask_yes_no "Container $existing ($CT_HOSTNAME) existiert bereits – Update durchführen?" j; then
            UPDATE=true
            do_update
            exit 0
        else
            die "Container $existing mit Hostname '$CT_HOSTNAME' existiert bereits.\n  Update:  ${ONE_LINER} --update\n  Neu aufsetzen:  ${ONE_LINER} --force"
        fi
    fi

    prompt_ct_settings
    resolve_upstream_ref

    # Debian-Template sicherstellen (13 bevorzugt, Fallback 12), arch-bewusst.
    header "🧱 Container-Template"
    local arch template="" t_arch
    arch=$(host_arch)
    if [[ -z "$arch" ]]; then
        die "Host-Architektur $(uname -m) wird nicht unterstützt (amd64/arm64 erwartet)."
    fi
    info "Host-Architektur: $(uname -m) → Template-Suffix '${arch}'"

    template=$(pveam list local 2>/dev/null | awk '{print $1}' \
        | grep -o "debian-1[23]-standard[^ ]*_${arch}\\.tar[^ ]*" | sort -rV | head -1 || true)
    if [[ -z "$template" ]]; then
        info "Kein passendes Debian-12/13-Template (${arch}) vorhanden – lade es herunter ..."
        pveam update >/dev/null 2>&1 || true
        template=$(pveam available --section system 2>/dev/null \
            | grep -o "debian-1[23]-standard[^ ]*_${arch}\\.tar[^ ]*" | sort -rV | head -1 || true)
        if [[ -z "$template" ]]; then
            die "Kein debian-12/13-standard-Template für ${arch} gefunden (pveam available leer?)."
        fi
        pveam download local "$template" >/dev/null 2>&1 || true
    fi
    ok "Template: ${template} (arch ${arch})"

    t_arch="${template%.tar*}"
    t_arch="${t_arch##*_}"
    if [[ "$t_arch" != "$arch" ]]; then
        die "Template '${template}' passt nicht zur Host-Architektur ($(uname -m) → ${arch}).\n  Bitte ein ${arch}-Template bereitstellen: pveam available --section system | grep ${arch}"
    fi

    select_storage

    # ID, Passwort & Validierung
    if [[ -z "$CT_ID" ]]; then
        CT_ID=$(find_free_id)
        info "Nächste freie CT-ID: $CT_ID"
    fi
    if ! [[ "$CT_ID" =~ ^[0-9]+$ ]] || ((CT_ID < 100 || CT_ID > 999999999)); then
        die "Ungültige Container-ID: '$CT_ID' (100–999999999 erwartet)"
    fi
    if pct status "$CT_ID" &>/dev/null || { command -v qm >/dev/null 2>&1 && qm status "$CT_ID" &>/dev/null; }; then
        die "ID ${CT_ID} ist bereits belegt (CT oder VM)."
    fi
    if [[ -z "$CT_PASSWORD" ]]; then
        CT_PASSWORD=$(openssl rand -base64 18 2>/dev/null | tr -dc 'A-Za-z0-9' | cut -c1-16 || true)
        if [[ -z "$CT_PASSWORD" ]]; then
            CT_PASSWORD="${APP_SLUG}-$(date +%s)"
        fi
    fi

    # Container anlegen
    header "🚀 Erzeuge Container $CT_ID ($CT_HOSTNAME)"
    local net0="name=eth0,bridge=${CT_BRIDGE},ip=${CT_IP}"
    if [[ -n "$CT_GATEWAY" ]]; then
        net0+=",gateway=${CT_GATEWAY}"
    fi
    net0+=",firewall=0"
    local ssh_keys_args=()
    if [[ -n "$CT_SSHKEY" ]]; then
        if [[ "$CT_SSHKEY" == http://* || "$CT_SSHKEY" == https://* ]]; then
            info "Lade SSH-Public-Key herunter ..."
            wget -q --tries=3 -O "$TMP_DIR/sshkey.pub" "$CT_SSHKEY" || die "SSH-Key-URL nicht ladbar: $CT_SSHKEY"
        elif [[ -f "$CT_SSHKEY" ]]; then
            cp "$CT_SSHKEY" "$TMP_DIR/sshkey.pub"
        else
            die "SSH-Key-Datei nicht gefunden: $CT_SSHKEY"
        fi
        if [[ ! -s "$TMP_DIR/sshkey.pub" ]]; then
            die "SSH-Key-Datei ist leer: $CT_SSHKEY"
        fi
        SSH_KEY_FILE="$TMP_DIR/sshkey.pub"
        ok "SSH-Public-Key wird in den Container installiert (ssh-key-Login als root)"
        ssh_keys_args=(--ssh-public-keys "$SSH_KEY_FILE")
    fi
    pct create "$CT_ID" "local:vztmpl/${template}" \
        --hostname "$CT_HOSTNAME" \
        --cores "$CT_CORES" \
        --memory "$CT_MEMORY" \
        --swap "$CT_SWAP" \
        --rootfs "${CT_STORAGE}:${CT_ROOTFS}" \
        --net0 "$net0" \
        --unprivileged "$UNPRIV" \
        --features nesting=1,keyctl=1 \
        --onboot 1 \
        --start 1 \
        --description "${APP_NAME} – https://github.com/${UPSTREAM_OWNER}/${UPSTREAM_REPO}" \
        --password "$CT_PASSWORD" \
        "${ssh_keys_args[@]}"
    verify_ct_started "$CT_ID"

    wait_for_ct_network "$CT_ID"
    verify_ct_dns "$CT_ID"

    run_inner_setup "$CT_ID"
    verify_installation "$CT_ID"
    print_summary
}

# ── Update ─────────────────────────────────────────────────────────────────
do_update() {
    header "🔄 Update Fredy (Config + SQLite-Daten bleiben erhalten)"

    local ct_id
    ct_id="${CT_ID:-$(find_ct_id_by_hostname || true)}"
    if [[ -z "$ct_id" ]]; then
        die "Kein Container mit Hostname '$CT_HOSTNAME' gefunden.\n  Erst installieren:  ${ONE_LINER}"
    fi
    CT_ID="$ct_id"

    resolve_upstream_ref
    ensure_ct_running "$ct_id"
    verify_ct_dns "$ct_id"

    run_inner_setup "$ct_id"
    verify_installation "$ct_id"

    ok "Update abgeschlossen – Config und Daten (SQLite-DB) blieben erhalten."
    print_summary
}

# ── Uninstall ──────────────────────────────────────────────────────────────
do_uninstall() {
    header "🗑️  Deinstalliere Fredy"

    local ct_id
    ct_id="${CT_ID:-$(find_ct_id_by_hostname || true)}"
    if [[ -z "$ct_id" ]]; then
        warn "Kein Container mit Hostname '$CT_HOSTNAME' gefunden – nichts zu tun."
        return 0
    fi
    CT_ID="$ct_id"

    warn "Container $ct_id ($CT_HOSTNAME) wird GESTOPPT und GELÖSCHT."
    warn "ALLE Daten gehen verloren: SQLite-DB mit allen Listings/Jobs/Secrets, Config, Chromium-Cache."
    if ! $ASSUME_YES; then
        local answer=""
        if ! read -r -t 60 -p "Wirklich löschen? (ja/NEIN): " answer; then
            die "Keine Bestätigung erhalten (nicht-interaktiv?) – nichts gelöscht.\n  Erzwingen:  ${ONE_LINER} --uninstall --yes"
        fi
        if [[ "$answer" != "ja" ]]; then
            info "Abgebrochen – nichts gelöscht."
            return 0
        fi
    fi
    pct stop "$ct_id" || true
    pct destroy "$ct_id" --purge
    ok "Container $ct_id entfernt."
}

# ── Status ─────────────────────────────────────────────────────────────────
do_status() {
    header "📊 Status Fredy"
    info "Installer-Version: v${INSTALLER_VERSION} | Upstream-Pin: ${UPSTREAM_PIN}"

    local ct_id
    ct_id="${CT_ID:-$(find_ct_id_by_hostname || true)}"
    if [[ -z "$ct_id" ]]; then
        warn "Kein Container mit Hostname '$CT_HOSTNAME' gefunden."
        info "Installieren:  ${ONE_LINER}"
        return 0
    fi
    CT_ID="$ct_id"

    pct list 2>/dev/null | awk -v id="$ct_id" '$1==id {print "Container:  " $1 " (" $2 ") – " $NF}'

    local state
    state=$(pct status "$ct_id" 2>/dev/null | awk '{print $2}' || true)
    if [[ "$state" != "running" ]]; then
        warn "Container $ct_id ist nicht gestartet (${state:-unbekannt}) – Service/Web-UI ohne Start nicht prüfbar."
        info "Starten:    pct start $ct_id"
        return 0
    fi

    if pct exec "$ct_id" -- systemctl is-active --quiet fredy 2>/dev/null; then
        ok "Service:   fredy läuft (systemctl is-active)"
    else
        err "Service:   fredy läuft NICHT"
        info "Logs:      pct exec $ct_id -- journalctl -u fredy -e"
    fi
    if pct exec "$ct_id" -- systemctl is-enabled --quiet fredy 2>/dev/null; then
        info "Boot:      fredy ist enabled (startet automatisch)"
    else
        warn "Boot:      fredy ist NICHT enabled"
    fi

    local ver commit
    ver=$(pct exec "$ct_id" -- /usr/local/bin/node -p "require('${APP_DIR}/package.json').version" 2>/dev/null | tail -1 || true)
    commit=$(pct exec "$ct_id" -- git -c safe.directory="$APP_DIR" -C "$APP_DIR" rev-parse --short=7 HEAD 2>/dev/null | tail -1 || true)
    info "Version:   ${ver:-unbekannt} (Commit ${commit:-unbekannt})"

    local cfg_db="unbekannt"
    if pct exec "$ct_id" -- grep -q '"client"[[:space:]]*:[[:space:]]*"postgres"' "$APP_DIR/conf/config.json" 2>/dev/null; then
        cfg_db="PostgreSQL (Einstellungen in conf/config.json)"
    elif pct exec "$ct_id" -- test -f "$APP_DIR/conf/config.json" 2>/dev/null; then
        cfg_db="SQLite (${APP_DIR}/db/listings.db)"
    fi
    info "Datenbank: ${cfg_db}"

    local db_size=""
    db_size=$(pct exec "$ct_id" -- du -sh "$APP_DIR/db" 2>/dev/null | awk '{print $1}' || true)
    [[ -n "$db_size" ]] && info "DB-Größe:  ${db_size}"
    local cache_size=""
    cache_size=$(pct exec "$ct_id" -- du -sh "${STATE_DIR}/.cache" 2>/dev/null | awk '{print $1}' || true)
    [[ -n "$cache_size" ]] && info "Cache:     ${cache_size} (${STATE_DIR}/.cache)"

    if pct exec "$ct_id" -- curl -s -o /dev/null --max-time 3 -w '%{http_code}' "http://127.0.0.1:${APP_PORT}/" 2>/dev/null | grep -qE '^2[0-9][0-9]$'; then
        ok "Web-UI:    antwortet im Container auf Port ${APP_PORT}"
    else
        warn "Web-UI:    antwortet im Container nicht (Port ${APP_PORT})"
    fi

    local ip code=""
    ip=$(get_ct_ip "$ct_id")
    if [[ -n "$ip" ]]; then
        code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${ip}:${APP_PORT}/" || true)
        if [[ "$code" =~ ^2[0-9][0-9]$ ]]; then
            ok "URL:       http://${ip}:${APP_PORT}  (HTTP ${code})"
        else
            warn "URL:       HTTP-Code ${code:-unbekannt} von http://${ip}:${APP_PORT}"
        fi
    else
        warn "Container hat keine IP (läuft er?)."
    fi
}

# ── Main ───────────────────────────────────────────────────────────────────
parse_args "$@"

TMP_DIR=$(mktemp -d)

if $UNINSTALL; then
    do_uninstall
elif $UPDATE; then
    do_update
elif $STATUS_CHECK; then
    do_status
else
    do_install
fi
