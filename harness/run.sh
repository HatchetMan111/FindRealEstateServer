#!/usr/bin/env bash
# =============================================================================
#  🧪 Fredy-Proxmox – Mock-Harness
#  Testet install/fredy.sh End-to-End gegen gemockte Proxmox-Werkzeuge:
#   - `unshare -rm` mappt den Harness-User auf root (EUID-Prüfung des Scripts)
#   - pct/qm/pvesm/pveam/curl/wget/openssl/uname als Mocks (Fakebin)
#   - Der Host-Teil des Installers läuft ECHT, `pct exec` wird gemockt
#     (In-Container-Setup wird anhand der Env-Variablen + Exit-Code simuliert)
#   - Statische Prüfung des In-Container-Setups (Node 24, Vite-Build, systemd,
#     Config-Schutz, Chromium-Test)
#
#  Usage: bash harness/run.sh [-v]   (Exit 0 = alle Cases grün)
# =============================================================================
set -uo pipefail

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/install/fredy.sh"
[[ -f "$SCRIPT" ]] || { echo "✘ Installer nicht gefunden: $SCRIPT"; exit 1; }

# Root-Rechte im User-Namespace (EUID 0) für die Root-Prüfung des Installers
if [[ "${FREDY_HARNESS_INNER:-}" != "1" ]]; then
    if command -v unshare >/dev/null 2>&1 && unshare -rm true 2>/dev/null; then
        exec unshare -rm env FREDY_HARNESS_INNER=1 bash "$0" "$@"
    fi
    echo "✘ unshare -rm nicht verfügbar – Harness braucht User-Namespaces." >&2
    exit 1
fi

MK=$(mktemp -d /tmp/fredy-harness.XXXXXX)
KEEP="${HARNESS_KEEP:-0}"
trap 'if [[ "$KEEP" == "1" ]]; then echo "(Behalten: $MK)"; else rm -rf "$MK"; fi' EXIT
HS="$MK/state"
BIN="$MK/bin"
CASES="$MK/cases"
mkdir -p "$HS" "$BIN" "$CASES"
export HARNESS_STATE="$HS"

CT_IP="10.120.5.42"
PASS="MockCTPassw0rd12"
PIN="32.2.0"
LATEST="32.9.9"

PASSED=0; FAILED=0; CUR_NAME=""; CUR_DIR=""; OUT=""; RC=0
VERBOSE=0
[[ "${1:-}" == "-v" ]] && VERBOSE=1

pass() { PASSED=$((PASSED + 1)); echo "  ✔ $CUR_NAME – $1"; }
fail() { FAILED=$((FAILED + 1)); echo "  ✘ $CUR_NAME – $1"; [[ -n "${2:-}" ]] && echo "      ↳ $2"; }
t() { CUR_NAME="$1"; CUR_DIR=$(mktemp -d "$CASES/case.XXXXXX"); }
assert_rc() {
    if [[ "$RC" == "$1" ]]; then pass "exit=$1"; else fail "exit=$RC, erwartet $1"; [[ "$VERBOSE" == 1 ]] && tail -n 30 "$CUR_DIR/out.log"; fi
}
assert_out() {
    if grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then pass "Ausgabe enthält: $1"; else fail "Ausgabe enthält NICHT: $1"; fi
}
assert_no_out() {
    if grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then fail "Ausgabe enthält (sollte nicht): $1"; else pass "Ausgabe enthält nicht (korrekt): $1"; fi
}
assert_file() { [[ -f "$1" ]] && pass "Datei: $(basename "$1")" || fail "Datei fehlt: $1"; }
assert_fcontains() {
    if [[ -f "$1" ]] && grep -qF -- "$2" "$1"; then pass "$(basename "$1") enthält: $2"; else fail "$(basename "$1") enthält NICHT: $2"; fi
}
assert_no_fcontains() {
    if [[ -f "$1" ]] && grep -qF -- "$2" "$1"; then fail "$(basename "$1") enthält (sollte nicht): $2"; else pass "$(basename "$1") enthält nicht (korrekt): $2"; fi
}
assert_calls() { # needle
    if grep -qF -- "$1" "$HS/calls.log" 2>/dev/null; then pass "Call geloggt: $1"; else fail "Call fehlt: $1"; fi
}
assert_no_calls() { # needle
    if grep -qF -- "$1" "$HS/calls.log" 2>/dev/null; then fail "Call unerwartet: $1"; else pass "Call nicht vorhanden (korrekt): $1"; fi
}

run_installer() {
    OUT=$(HARNESS_STATE="$HS" PATH="$BIN:$PATH" bash "$SCRIPT" "$@" </dev/null 2>&1)
    RC=$?
    printf '%s\n' "$OUT" > "$CUR_DIR/out.log"
    return 0
}

# ── Mock-Suite schreiben ───────────────────────────────────────────────────
cat > "$BIN/_common.sh" <<'EOF'
state_get() { cat "$HARNESS_STATE/$1" 2>/dev/null; }
log_call() { echo "$(basename "$0") $*" >> "$HARNESS_STATE/calls.log"; }
ct_has() { awk -v id="$1" '$1==id {f=1} END {exit !f}' "$HARNESS_STATE/ct_list" 2>/dev/null; }
EOF

cat > "$BIN/pct" <<'EOF'
#!/usr/bin/env bash
source "$(dirname "$0")/_common.sh"
log_call "$@"
cmd="${1:-}"
case "$cmd" in
  list)
    echo "VMID       Status     Lock         Name"
    cat "$HARNESS_STATE/ct_list" 2>/dev/null || true
    exit 0
    ;;
  create)
    id="$2"; shift 2
    printf '%s\n' "$*" > "$HARNESS_STATE/pct-create.args"
    host=""
    prev=""
    for a in "$@"; do
      [[ "$prev" == "--hostname" ]] && host="$a"
      prev="$a"
    done
    echo "$id running $host" >> "$HARNESS_STATE/ct_list"
    echo "Created container $id"
    exit 0
    ;;
  push)
    exit 0
    ;;
esac
id="${2:-}"; shift 2 2>/dev/null || shift $#
[[ "${1:-}" == "--" ]] && shift
args="$*"
case "$cmd" in
  status)
    if ct_has "$id"; then
      st=$(awk -v id="$id" '$1==id {print $2; exit}' "$HARNESS_STATE/ct_list")
      echo "status: $st"; exit 0
    fi
    exit 1
    ;;
  config)
    if ct_has "$id"; then
      echo "onboot: $(state_get onboot | head -1)"; exit 0
    fi
    exit 1
    ;;
  start|stop)
    if ct_has "$id"; then
      new="running"; [[ "$cmd" == "stop" ]] && new="stopped"
      awk -v id="$id" -v st="$new" '$1==id {$2=st} {print}' "$HARNESS_STATE/ct_list" > "$HARNESS_STATE/ct_list.tmp"
      mv "$HARNESS_STATE/ct_list.tmp" "$HARNESS_STATE/ct_list"
      exit 0
    fi
    exit 1
    ;;
  destroy)
    if ct_has "$id"; then
      awk -v id="$id" '$1!=id' "$HARNESS_STATE/ct_list" > "$HARNESS_STATE/ct_list.tmp"
      mv "$HARNESS_STATE/ct_list.tmp" "$HARNESS_STATE/ct_list"
      exit 0
    fi
    exit 1
    ;;
  exec)
    if [[ "$args" == *"setup-inner.sh"* ]]; then
      : > "$HARNESS_STATE/inner-env.txt"
      for a in "$@"; do
        [[ "$a" == *=* ]] && echo "$a" >> "$HARNESS_STATE/inner-env.txt"
      done
      if [[ "$(state_get inner_fail)" == "1" ]]; then
        echo "✘ Setup-Fehler: exit 1 in Zeile 99: mock"
        exit 1
      fi
      echo "✔ Mock-In-Container-Setup abgeschlossen"
      exit 0
    fi
    if [[ "$args" == *"hostname -I"* ]]; then
      cat "$HARNESS_STATE/ct_ip" 2>/dev/null || echo "10.120.5.42"
      exit 0
    fi
    if [[ "$args" == *"getent hosts"* ]]; then
      [[ "$(state_get dns_ok)" == "1" ]] && exit 0 || exit 2
    fi
    if [[ "$args" == *"systemctl is-active"* ]]; then
      [[ "$(state_get service_active)" == "1" ]] && exit 0 || exit 3
    fi
    if [[ "$args" == *"systemctl is-enabled"* ]]; then
      [[ "$(state_get service_enabled)" == "1" ]] && exit 0 || exit 1
    fi
    if [[ "$args" == *"curl"* && "$args" == *"127.0.0.1"* ]]; then
      state_get inner_http_code || echo "200"
      exit 0
    fi
    if [[ "$args" == *"test -f"*"listings.db"* ]]; then
      [[ "$(state_get db_exists)" == "1" ]] && exit 0 || exit 1
    fi
    if [[ "$args" == *"stat -c"* ]]; then
      state_get cfg_mode || echo "600"
      exit 0
    fi
    if [[ "$args" == *"rev-parse"* ]]; then
      state_get ct_commit || echo "abc1234"
      exit 0
    fi
    if [[ "$args" == *"/usr/local/bin/node -p"* ]]; then
      state_get ct_version || echo "32.9.9"
      exit 0
    fi
    if [[ "$args" == *"du -sh"* ]]; then
      echo "2.0M"
      exit 0
    fi
    if [[ "$args" == *"grep -q"* ]]; then
      exit 1
    fi
    if [[ "$args" == *"tail -n 40 /var/log/fredy-setup.log"* || "$args" == *"journalctl -u fredy"* ]]; then
      echo "mock journal: service failed"
      exit 0
    fi
    exit 0
    ;;
esac
exit 0
EOF

cat > "$BIN/qm" <<'EOF'
#!/usr/bin/env bash
source "$(dirname "$0")/_common.sh"
log_call "$@"
case "${1:-}" in
  list) echo "VMID NAME STATUS"; cat "$HARNESS_STATE/qm_list" 2>/dev/null || true; exit 0 ;;
  status) grep -q "^${2:-} " "$HARNESS_STATE/qm_list" 2>/dev/null && exit 0 || exit 1 ;;
esac
exit 0
EOF

cat > "$BIN/pvesm" <<'EOF'
#!/usr/bin/env bash
source "$(dirname "$0")/_common.sh"
log_call "$@"
if [[ "${1:-}" == "status" ]]; then
  echo "Name             Type     Status     Total (KiB)      Used (KiB)      Available (KiB)      %"
  cat "$HARNESS_STATE/pvesm.txt" 2>/dev/null || true
fi
exit 0
EOF

cat > "$BIN/pveam" <<'EOF'
#!/usr/bin/env bash
source "$(dirname "$0")/_common.sh"
log_call "$@"
case "${1:-}" in
  list) cat "$HARNESS_STATE/templates.txt" 2>/dev/null || true ;;
  available) cat "$HARNESS_STATE/available_templates.txt" 2>/dev/null || true ;;
  update) : ;;
  download)
    name="${3:-}"
    echo "local:vztmpl/$name" >> "$HARNESS_STATE/templates.txt"
    ;;
esac
exit 0
EOF

cat > "$BIN/curl" <<'EOF'
#!/usr/bin/env bash
source "$(dirname "$0")/_common.sh"
log_call "$@"
url=""
for a in "$@"; do [[ "$a" == http://* || "$a" == https://* ]] && url="$a"; done
if [[ "$url" == *"api.github.com"* ]]; then
  if [[ "$(state_get release_fail)" == "1" ]]; then exit 22; fi
  printf '{\n  "tag_name": "%s",\n  "name": "v%s"\n}\n' "$(state_get latest_tag)" "$(state_get latest_tag)"
  exit 0
fi
if [[ "$url" == http://* ]]; then
  if [[ "$(state_get host_http_fail)" == "1" ]]; then echo -n "000"; else state_get host_http_code || echo -n "200"; fi
  exit 0
fi
exit 22
EOF

cat > "$BIN/wget" <<'EOF'
#!/usr/bin/env bash
source "$(dirname "$0")/_common.sh"
log_call "$@"
out=""
prev=""
for a in "$@"; do
  [[ "$prev" == "-O" ]] && out="$a"
  prev="$a"
done
if [[ -n "$out" ]]; then echo "ssh-ed25519 AAAAMockKey test@mock" > "$out"; fi
exit 0
EOF

cat > "$BIN/openssl" <<'EOF'
#!/usr/bin/env bash
echo "MockCTPassw0rd12"
EOF

cat > "$BIN/uname" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-m" ]]; then cat "$HARNESS_STATE/host_arch_m" 2>/dev/null || echo "x86_64"; else echo "Linux"; fi
EOF

chmod +x "$BIN"/pct "$BIN"/qm "$BIN"/pvesm "$BIN"/pveam "$BIN"/curl "$BIN"/wget "$BIN"/openssl "$BIN"/uname

# ── State-Helfer ───────────────────────────────────────────────────────────
reset_state() {
    : > "$HS/calls.log"
    : > "$HS/ct_list"
    : > "$HS/qm_list"
    : > "$HS/inner-env.txt"
    rm -f "$HS/pct-create.args"
    echo "$CT_IP" > "$HS/ct_ip"
    echo "x86_64" > "$HS/host_arch_m"
    echo "1" > "$HS/dns_ok"
    echo "1" > "$HS/service_active"
    echo "1" > "$HS/service_enabled"
    echo "1" > "$HS/db_exists"
    echo "600" > "$HS/cfg_mode"
    echo "1" > "$HS/onboot"
    echo "200" > "$HS/inner_http_code"
    echo "200" > "$HS/host_http_code"
    echo "32.9.9" > "$HS/ct_version"
    echo "abc1234" > "$HS/ct_commit"
    echo "$LATEST" > "$HS/latest_tag"
    echo "0" > "$HS/release_fail"
    echo "0" > "$HS/host_http_fail"
    echo "0" > "$HS/inner_fail"
    cat > "$HS/templates.txt" <<'T'
local:vztmpl/debian-12-standard_12.12-1_amd64.tar.zst
local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst
T
    cp "$HS/templates.txt" "$HS/available_templates.txt"
    sed -i 's|^local:vztmpl/|system          |' "$HS/available_templates.txt"
    # local-lvm ist fast voll (4 GB frei) -> Installer muss auf 'local' (20 GB) ausweichen
    cat > "$HS/pvesm.txt" <<'P'
local            dir      active     71126168        46854932        20612480            65.88
local-lvm        lvmthin  active     165195776       160586813       4200000             97.21
P
}

inner_env() { grep -F -- "$1" "$HS/inner-env.txt" 2>/dev/null | head -1; }

# ── Cases ──────────────────────────────────────────────────────────────────
case_help() {
    t "help"
    run_installer --help
    assert_rc 0
    assert_out "--update"
    assert_out "--non-interactive"
    assert_out "--version REF"
    assert_out "admin / admin"
}

case_unknown_option() {
    t "unknown-option"
    run_installer --gibtsnicht
    assert_rc 1
    assert_out "Unbekannte Option: --gibtsnicht"
}

case_arg_validation() {
    t "arg-validation"
    run_installer --cores 0 --non-interactive
    assert_rc 1; assert_out "Ungültige CPU-Anzahl"
    run_installer --memory 100 --non-interactive
    assert_rc 1; assert_out "Ungültige RAM-Größe"
    run_installer --rootfs 2 --non-interactive
    assert_rc 1; assert_out "Ungültige Disk-Größe"
    run_installer --rootfs 6 --non-interactive
    assert_rc 1; assert_out "Ungültige Disk-Größe"
    run_installer --id abc --non-interactive
    assert_rc 1; assert_out "Ungültige Container-ID"
    run_installer --id 50 --non-interactive
    assert_rc 1; assert_out "Ungültige Container-ID"
    run_installer --ip 192.168.1.50/24 --non-interactive
    assert_rc 1; assert_out "verlangt --gateway"
    run_installer --tz "bad tz" --non-interactive
    assert_rc 1; assert_out "Ungültige Zeitzone"
    run_installer --version "bad;ref" --non-interactive
    assert_rc 1; assert_out "Ungültige Upstream-Referenz"
    run_installer --hostname "-bad" --non-interactive
    assert_rc 1; assert_out "Ungültiger Hostname"
    run_installer --gateway "kein-ip" --non-interactive
    assert_rc 1; assert_out "Ungültiges Gateway"
    assert_no_calls "pct create"
}

case_fresh_install() {
    t "fresh-install"
    reset_state
    run_installer --non-interactive
    assert_rc 0
    assert_out "Kein Thin-Pool mit 8 GB freiem Platz (local-lvm (4 GB frei))"
    assert_out "nutze stattdessen 'local (19 GB frei)'"
    assert_out "Upstream-Release: ${LATEST}"
    assert_out "Template: debian-13-standard_13.6-1_amd64.tar.zst"
    assert_out "Fredy ist bereit!"
    assert_out "http://${CT_IP}:9998"
    assert_out "admin / admin"
    assert_out "Root-PW:   ${PASS}"
    assert_out "--update"
    assert_out "--status"

    local c="$HS/pct-create.args"
    assert_file "$c"
    assert_fcontains "$c" "--hostname fredy"
    assert_fcontains "$c" "--cores 2"
    assert_fcontains "$c" "--memory 2048"
    assert_fcontains "$c" "--swap 1024"
    assert_fcontains "$c" "--rootfs local:10"
    assert_fcontains "$c" "--net0 name=eth0,bridge=vmbr0,ip=dhcp,firewall=0"
    assert_fcontains "$c" "--unprivileged 1"
    assert_fcontains "$c" "--features nesting=1,keyctl=1"
    assert_fcontains "$c" "--onboot 1"
    assert_fcontains "$c" "--start 1"
    assert_fcontains "$c" "--password ${PASS}"
    assert_fcontains "$c" "local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst"
    assert_fcontains "$c" "Fredy – https://github.com/orangecoding/fredy"

    assert_file "$HS/inner-env.txt"
    assert_fcontains "$HS/inner-env.txt" "APP_DIR=/opt/fredy"
    assert_fcontains "$HS/inner-env.txt" "APP_USER=fredy"
    assert_fcontains "$HS/inner-env.txt" "STATE_DIR=/var/lib/fredy"
    assert_fcontains "$HS/inner-env.txt" "UPSTREAM_REF=${LATEST}"
    assert_fcontains "$HS/inner-env.txt" "APP_PORT=9998"
    assert_fcontains "$HS/inner-env.txt" "NODE_MAJOR=24"
    assert_fcontains "$HS/inner-env.txt" "NODE_MIN=24.5.0"
    assert_fcontains "$HS/inner-env.txt" "TZ_IN=Europe/Berlin"
    assert_calls "pct push 200"
    assert_out "Service fredy läuft"
    assert_out "Vom Host erreichbar: http://${CT_IP}:9998 (HTTP 200)"
    assert_out "Config ist nur für den Dienstuser lesbar (0600)"
}

case_thin_storage() {
    t "thin-storage"
    reset_state
    cat > "$HS/pvesm.txt" <<'P'
local            dir      active     71126168        46854932        20612480            65.88
local-lvm        lvmthin  active     165195776       80000000        85000000            50.00
P
    run_installer --non-interactive
    assert_rc 0
    assert_out "Storage automatisch gewählt: local-lvm"
    assert_fcontains "$HS/pct-create.args" "--rootfs local-lvm:10"

    t "explicit-storage"
    reset_state
    run_installer --non-interactive --storage local-lvm
    assert_rc 0
    assert_fcontains "$HS/pct-create.args" "--rootfs local-lvm:10"
    assert_no_out "Kein Thin-Pool"

    t "invalid-storage"
    reset_state
    run_installer --non-interactive --storage gibt-es-nicht
    assert_rc 1
    assert_out "Storage 'gibt-es-nicht' existiert nicht"
}

case_host_storage_scenario() {
    t "host-storage-scenario"
    reset_state
    # Aktueller ProxSmartHome-Zustand: local ~8,7 GB frei (>= 8 GB nötig),
    # local-lvm (thin) nur ~6,1 GB frei -> local gewinnt, Thin-Pool wird übersprungen
    cat > "$HS/pvesm.txt" <<'P'
local            dir      active     71126168        58324896        9142520             82.00
local-lvm        lvmthin  active     165195776       158786179       6409596             96.12
P
    run_installer --non-interactive
    assert_rc 0
    assert_out "Kein Thin-Pool mit 8 GB freiem Platz (local-lvm (6 GB frei))"
    assert_out "nutze stattdessen 'local (8 GB frei)'"
    assert_fcontains "$HS/pct-create.args" "--rootfs local:10"
}

case_template_download() {
    t "template-download"
    reset_state
    : > "$HS/templates.txt"
    run_installer --non-interactive
    assert_rc 0
    assert_out "Kein passendes Debian-12/13-Template (amd64) vorhanden"
    assert_calls "pveam update"
    assert_calls "pveam download local debian-13-standard_13.6-1_amd64.tar.zst"
    assert_fcontains "$HS/pct-create.args" "local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst"
}

case_arm64_template() {
    t "arm64-template"
    reset_state
    echo "aarch64" > "$HS/host_arch_m"
    cat > "$HS/templates.txt" <<'T'
local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst
local:vztmpl/debian-13-standard_13.6-1_arm64.tar.zst
local:vztmpl/debian-12-standard_12.12-1_arm64.tar.zst
T
    cp "$HS/templates.txt" "$HS/available_templates.txt"
    run_installer --non-interactive
    assert_rc 0
    assert_out "Template-Suffix 'arm64'"
    assert_out "Template: debian-13-standard_13.6-1_arm64.tar.zst"
    assert_fcontains "$HS/pct-create.args" "--rootfs local:10"
    assert_no_fcontains "$HS/pct-create.args" "amd64"
}

case_existing_ct() {
    t "existing-ct"
    reset_state
    echo "250 stopped fredy" > "$HS/ct_list"
    run_installer --non-interactive
    assert_rc 1
    assert_out "Container 250 mit Hostname 'fredy' existiert bereits"
    assert_no_calls "pct create"

    t "force-recreate"
    reset_state
    echo "250 stopped fredy" > "$HS/ct_list"
    run_installer --non-interactive --force
    assert_rc 0
    assert_out "--force: lösche und lege neu an"
    assert_calls "pct stop 250"
    assert_calls "pct destroy 250 --purge"
    assert_fcontains "$HS/pct-create.args" "--hostname fredy"
}

case_id_conflict() {
    t "id-conflict-ct"
    reset_state
    echo "260 running other" > "$HS/ct_list"
    run_installer --non-interactive --id 260
    assert_rc 1
    assert_out "ID 260 ist bereits belegt"
    assert_no_calls "pct create"

    t "id-conflict-vm"
    reset_state
    echo "260 othervm" > "$HS/qm_list"
    run_installer --non-interactive --id 260
    assert_rc 1
    assert_out "ID 260 ist bereits belegt"
    assert_no_calls "pct create"
}

case_static_ip_sshkey() {
    t "static-ip-sshkey-version"
    reset_state
    printf 'ssh-ed25519 AAAAMockKey test@mock\n' > "$MK/key.pub"
    run_installer --non-interactive --id 270 --hostname immo \
        --ip 192.168.1.50/24 --gateway 192.168.1.1 --password SecretPW \
        --cores 4 --memory 4096 --rootfs 16 --tz Europe/Berlin \
        --sshkey "$MK/key.pub" --version "$PIN"
    assert_rc 0
    assert_out "Upstream-Version (--version): ${PIN}"
    assert_no_calls "api.github.com"
    assert_out "SSH-Public-Key wird in den Container installiert"
    assert_out "http://192.168.1.50:9998"
    assert_out "Root-PW:   SecretPW"
    local c="$HS/pct-create.args"
    assert_fcontains "$c" "--hostname immo"
    assert_fcontains "$c" "--cores 4"
    assert_fcontains "$c" "--memory 4096"
    assert_fcontains "$c" "--rootfs local:16"
    assert_fcontains "$c" "--net0 name=eth0,bridge=vmbr0,ip=192.168.1.50/24,gateway=192.168.1.1,firewall=0"
    assert_fcontains "$c" "--ssh-public-keys"
    assert_fcontains "$HS/inner-env.txt" "UPSTREAM_REF=${PIN}"
    assert_fcontains "$HS/inner-env.txt" "TZ_IN=Europe/Berlin"
}

case_release_fallback() {
    t "release-fallback"
    reset_state
    echo "1" > "$HS/release_fail"
    run_installer --non-interactive
    assert_rc 0
    assert_out "GitHub-Release-Abfrage fehlgeschlagen – nutze gepinnte Version ${PIN}"
    assert_fcontains "$HS/inner-env.txt" "UPSTREAM_REF=${PIN}"
}

case_dns_fallback() {
    t "dns-fallback"
    reset_state
    echo "0" > "$HS/dns_ok"
    run_installer --non-interactive
    assert_rc 1
    assert_out "DNS im Container defekt – schreibe Fallback-Nameserver"
    assert_out "DNS im Container weiterhin ohne Funktion"
    assert_calls "no-dns"
}

case_install_failure() {
    t "inner-setup-failure"
    reset_state
    echo "1" > "$HS/inner_fail"
    run_installer --non-interactive
    assert_rc 1
    assert_out "In-Container-Setup fehlgeschlagen"
    assert_out "Container 200 wurde NICHT gelöscht"
    assert_out "pct enter 200"
    assert_calls "journalctl -u fredy"
}

case_update() {
    t "update"
    reset_state
    echo "250 running fredy" > "$HS/ct_list"
    run_installer --update --non-interactive
    assert_rc 0
    assert_out "Upstream-Release: ${LATEST}"
    assert_out "Update abgeschlossen"
    assert_out "http://${CT_IP}:9998"
    assert_no_calls "pct create"
    assert_fcontains "$HS/inner-env.txt" "UPSTREAM_REF=${LATEST}"
    assert_no_out "Container mit Hostname 'fredy' gefunden" # kein Fehler

    t "update-pinned-and-stopped"
    reset_state
    echo "250 stopped fredy" > "$HS/ct_list"
    run_installer --update --non-interactive --version "$PIN"
    assert_rc 0
    assert_out "Container 250 läuft nicht"
    assert_calls "pct start 250"
    assert_fcontains "$HS/inner-env.txt" "UPSTREAM_REF=${PIN}"
    assert_no_calls "api.github.com"

    t "update-missing-ct"
    reset_state
    run_installer --update --non-interactive
    assert_rc 1
    assert_out "Kein Container mit Hostname 'fredy' gefunden"
}

case_status() {
    t "status-running"
    reset_state
    echo "250 running fredy" > "$HS/ct_list"
    run_installer --status
    assert_rc 0
    assert_out "Service:   fredy läuft"
    assert_out "Version:   32.9.9 (Commit abc1234)"
    assert_out "Datenbank: SQLite (/opt/fredy/db/listings.db)"
    assert_out "URL:       http://${CT_IP}:9998  (HTTP 200)"

    t "status-stopped"
    reset_state
    echo "250 stopped fredy" > "$HS/ct_list"
    run_installer --status
    assert_rc 0
    assert_out "ist nicht gestartet"
    assert_out "Starten:    pct start 250"

    t "status-http-warn"
    reset_state
    echo "250 running fredy" > "$HS/ct_list"
    echo "1" > "$HS/host_http_fail"
    run_installer --status
    assert_rc 0
    assert_out "HTTP-Code 000"

    t "status-no-ct"
    reset_state
    run_installer --status
    assert_rc 0
    assert_out "Kein Container mit Hostname 'fredy' gefunden"
}

case_uninstall() {
    t "uninstall-needs-confirm"
    reset_state
    echo "250 running fredy" > "$HS/ct_list"
    run_installer --uninstall
    assert_rc 1
    assert_out "Keine Bestätigung erhalten"
    assert_no_calls "pct destroy"

    t "uninstall-yes"
    reset_state
    echo "250 running fredy" > "$HS/ct_list"
    run_installer --uninstall --yes
    assert_rc 0
    assert_calls "pct stop 250"
    assert_calls "pct destroy 250 --purge"
    assert_out "Container 250 entfernt"

    t "uninstall-no-ct"
    reset_state
    run_installer --uninstall --yes
    assert_rc 0
    assert_out "nichts zu tun"
    assert_no_calls "pct destroy"
}

case_inner_script_static() {
    t "inner-script-static"
    local inner="$CUR_DIR/setup-inner.sh"
    sed -n "/cat > \"\$TMP_DIR\/setup-inner.sh\" <<'INNEREOF'/,/^INNEREOF$/p" "$SCRIPT" | sed '1d;$d' > "$inner"
    assert_file "$inner"
    if bash -n "$inner" 2>"$CUR_DIR/inner-syntax.err"; then pass "In-Container-Setup: bash -n OK"; else fail "In-Container-Setup: bash -n fehlgeschlagen" "$(cat "$CUR_DIR/inner-syntax.err")"; fi

    assert_fcontains "$inner" 'node_tar_url="https://nodejs.org/dist/latest-v${NODE_MAJOR}.x"'
    assert_fcontains "$inner" "SHASUMS256.txt"
    assert_fcontains "$inner" "sha256sum -c -"
    assert_fcontains "$inner" "tar -xJf \"\$node_tar\" -C /usr/local --strip-components=1"
    assert_fcontains "$inner" "npm install -g yarn@1.22.22"
    assert_fcontains "$inner" "yarn --frozen-lockfile --non-interactive"
    assert_fcontains "$inner" "yarn build:frontend"
    assert_fcontains "$inner" "require('better-sqlite3')"
    assert_fcontains "$inner" "require('sharp')"
    assert_fcontains "$inner" "import { download } from 'clearcote'"
    assert_fcontains "$inner" "launchBrowser"
    assert_fcontains "$inner" "chromium-ok"
    assert_fcontains "$inner" "libasound2t64"
    assert_fcontains "$inner" "libasound2 libatk-bridge2.0-0"
    assert_fcontains "$inner" "fonts-noto-color-emoji"
    assert_fcontains "$inner" "git_app() { git -c safe.directory=\"\$APP_DIR\" -C \"\$APP_DIR\" \"\$@\"; }"
    assert_fcontains "$inner" "git_app clean -fd"
    assert_no_fcontains "$inner" "clean -fdx"
    assert_fcontains "$inner" "cp -p \"\$CONFIG_BAK\" \"\$APP_DIR/conf/config.json\""
    assert_fcontains "$inner" "chmod 600 \"\$APP_DIR/conf/config.json\""
    assert_fcontains "$inner" "useradd --system --user-group --home-dir \"\$STATE_DIR\""
    assert_fcontains "$inner" "Environment=NODE_ENV=production"
    assert_fcontains "$inner" "Environment=HOME=\${STATE_DIR}"
    assert_fcontains "$inner" "WorkingDirectory=\${APP_DIR}"
    assert_fcontains "$inner" "ExecStart=/usr/local/bin/node index.js"
    assert_fcontains "$inner" "Restart=always"
    assert_fcontains "$inner" "systemctl enable \${SERVICE_NAME}"
    assert_fcontains "$inner" "systemctl restart \${SERVICE_NAME}"
    assert_fcontains "$inner" "http://127.0.0.1:\${APP_PORT}/"
    assert_no_fcontains "$inner" "apt-get purge"
    assert_no_fcontains "$inner" "apt-get autoremove"
    assert_fcontains "$inner" "yarn cache clean"
    assert_fcontains "$inner" "printf '{\"sqlitepath\":\"/db\"}\\n'"
    assert_fcontains "$inner" "make_resolv_conf() { :; }"
    assert_no_fcontains "$inner" "IS_DOCKER"
    assert_no_fcontains "$inner" "docker"
}

# ── Run ────────────────────────────────────────────────────────────────────
case_help
case_unknown_option
case_arg_validation
case_fresh_install
case_thin_storage
case_host_storage_scenario
case_template_download
case_arm64_template
case_existing_ct
case_id_conflict
case_static_ip_sshkey
case_release_fallback
case_dns_fallback
case_install_failure
case_update
case_status
case_uninstall
case_inner_script_static

echo ""
echo "════════════════════════════════════════════"
if ((FAILED == 0)); then
    echo "✅ Harness: ${PASSED}/${PASSED} Assertions grün"
    exit 0
else
    echo "❌ Harness: ${PASSED} grün, ${FAILED} rot (von $((PASSED + FAILED)))"
    exit 1
fi
