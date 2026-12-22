#!/usr/bin/env bash
# Einrichtungsassistent für die AG-Infrastruktur.
# Läuft auf dem Admin-Laptop (Linux Mint/Debian) als normaler Benutzer mit sudo-Recht.
#
# Teil 1: Programme installieren, Repos holen, Werte abfragen,
#         Variablen und Vault schreiben. Am Server ändert Teil 1 nichts.
# Teil 2: SSH-Schlüssel, Server-VM auf Proxmox (oder vorhandener
#         Debian-Rechner), danach richtet Ansible den Server ein.
# Teil 3: Repos ins neue Forgejo pushen, Schlüssel dort eintragen,
#         Variablen und Veyon-Schlüssel für die Laptops erzeugen.
# Teil 4: Mesh-ID eintragen.
# Teil 5: diesen Admin-Laptop selbst einrichten (Rolle lehrer).
# Teil 6: einen Schüler-Laptop aufnehmen, beliebig oft wiederholbar.
#
# Einstellungen per Umgebungsvariable (für Tests):
#   AG_ORDNER   Zielordner der Repos            (Standard: ~/ag)
#   AG_QUELLE   Ort der öffentlichen Repos      (Standard: GitHub)
#   AG_VERSION  Tag oder Branch                 (Standard: main)
#   ANSIBLE_VAULT_PASSWORD_FILE  Vault-Passwort (Standard: ~/.ag-vault-pass)
set -euo pipefail

GITHUB_KONTO="Jokr02"
AG_ORDNER=${AG_ORDNER:-$HOME/ag}
AG_QUELLE=${AG_QUELLE:-https://github.com/$GITHUB_KONTO}
AG_VERSION=${AG_VERSION:-main}
export ANSIBLE_VAULT_PASSWORD_FILE=${ANSIBLE_VAULT_PASSWORD_FILE:-$HOME/.ag-vault-pass}
export PATH="$HOME/.local/bin:$PATH"

TITEL="AG-Einrichtung"
SERVER_REPO=$AG_ORDNER/ag-server
LAPTOP_REPO=$AG_ORDNER/ag-laptops
ADMIN_KEY=$HOME/.ssh/ag_admin
DEPLOY_KEY=$HOME/.ssh/ag_laptops_deploy
# Privater Veyon-Schlüssel: liegt außerhalb der Repos, kommt nie ins Git
VEYON_PRIVAT=$AG_ORDNER/geheim/veyon_lehrer_privat.pem

# Temporäres, wird beim Beenden aufgeräumt
ARBEIT=$(mktemp -d)
NEU=""
PVE=""
EIGENER_AGENT=""
aufraeumen() {
  if [ -n "$PVE" ]; then ssh -o ControlPath="$ARBEIT/pve" -O exit "$PVE" 2>/dev/null || true; fi
  if [ -n "$EIGENER_AGENT" ]; then ssh-agent -k >/dev/null || true; fi
  if [ -n "$NEU" ]; then rm -rf "$NEU"; fi
  rm -rf "$ARBEIT"
}
trap aufraeumen EXIT

# --- Hilfsfunktionen -------------------------------------------------------

meldung() { echo "==> $*"; }
abbruch() { echo "ABBRUCH: $*" >&2; exit 1; }

# whiptail zeichnet auf stdout und antwortet auf stderr, deshalb der Tausch.
dialog_rufen() {
  whiptail --title "$TITEL" --ok-button OK --cancel-button Abbrechen \
    --yes-button Ja --no-button Nein "$@" 3>&1 1>&2 2>&3
}
info() { dialog_rufen --msgbox "$1" 20 74; }
ja_nein() { dialog_rufen --yesno "$1" 20 74; }

# frage <Variable> <Text> <Vorgabe> <Prüffunktion>
frage() {
  local antwort=$3 fehler=""
  while true; do
    antwort=$(dialog_rufen --inputbox "$fehler$2" 16 74 "$antwort") \
      || abbruch "Eingabe abgebrochen, es wurde nichts geschrieben."
    if "$4" "$antwort"; then break; fi
    fehler="UNGÜLTIG: '$antwort'"$'\n\n'
  done
  printf -v "$1" '%s' "$antwort"
}

# frage_passwort <Variable> <Text> [Mindestlänge]
frage_passwort() {
  local eins zwei fehler="" min=${3:-12}
  while true; do
    eins=$(dialog_rufen --passwordbox "$fehler$2"$'\n\nMindestens '"$min"' Zeichen, keine geschweiften Klammern.' 16 74) \
      || abbruch "Eingabe abgebrochen, es wurde nichts geschrieben."
    if [ ${#eins} -lt "$min" ]; then fehler=$'ZU KURZ.\n\n'; continue; fi
    if [[ $eins == *[{}]* ]]; then fehler=$'Geschweifte Klammern sind nicht erlaubt.\n\n'; continue; fi
    zwei=$(dialog_rufen --passwordbox "Bitte wiederholen:" 16 74) \
      || abbruch "Eingabe abgebrochen, es wurde nichts geschrieben."
    if [ "$eins" = "$zwei" ]; then break; fi
    fehler=$'Die Eingaben waren verschieden.\n\n'
  done
  printf -v "$1" '%s' "$eins"
}

# zufall <Länge>: ohne leicht verwechselbare Zeichen (0/o, 1/l/i)
zufall() {
  python3 -c 'import secrets, sys
print("".join(secrets.choice("abcdefghjkmnpqrstuvwxyz23456789") for _ in range(int(sys.argv[1]))))' "$1"
}

# --- Prüfungen -------------------------------------------------------------

ist_umgebung() { [[ $1 =~ ^[a-z][a-z0-9]*$ && $1 != beispiel && $1 != aktiv ]]; }
ist_anzahl() { [[ $1 =~ ^[1-9][0-9]?$ ]]; }
ist_netz() {
  python3 -c 'import ipaddress, sys
n = ipaddress.IPv4Network(sys.argv[1])
sys.exit(not (n.is_private and 16 <= n.prefixlen <= 28))' "$1" 2>/dev/null
}
ist_ip() { python3 -c 'import ipaddress, sys; ipaddress.IPv4Address(sys.argv[1])' "$1" 2>/dev/null; }
ist_ip_im_netz() {
  python3 -c 'import ipaddress, sys
n = ipaddress.IPv4Network(sys.argv[2])
a = ipaddress.IPv4Address(sys.argv[1])
sys.exit(not (a in n and a not in (n.network_address, n.broadcast_address)))' "$1" "$NETZ" 2>/dev/null
}
ist_server_ip() { [ "$1" != "$GATEWAY" ] && ist_ip_im_netz "$1"; }
ist_dhcp_ende() {
  ist_ip_im_netz "$1" && python3 -c 'import ipaddress, sys
s, e, server, gw = map(ipaddress.IPv4Address, sys.argv[1:])
sys.exit(not (s <= e and not s <= server <= e and not s <= gw <= e))' \
    "$DHCP_START" "$1" "$SERVER_IP" "$GATEWAY"
}
# netz_adresse <n>: n-te Adresse im AG-Netz
netz_adresse() {
  python3 -c 'import ipaddress, sys
print(ipaddress.IPv4Network(sys.argv[1])[int(sys.argv[2])])' "$NETZ" "$1"
}

# --- Schritte --------------------------------------------------------------

vorpruefung() {
  [ "$(id -u)" -ne 0 ] || abbruch "Bitte als normaler Benutzer starten, nicht als root."
  command -v apt-get >/dev/null || abbruch "Nur für Linux Mint, Ubuntu und Debian."
  [ -t 0 ] || abbruch "Kein Terminal. Bitte so starten: bash setup.sh"
}

programme_installieren() {
  local paket fehlend=()
  for paket in git pipx whiptail openssl openssh-client python3 iproute2 \
    iputils-ping curl bind9-dnsutils; do
    dpkg-query -W -f='${Status}' "$paket" 2>/dev/null | grep -q 'ok installed' || fehlend+=("$paket")
  done
  if [ ${#fehlend[@]} -gt 0 ]; then
    meldung "Installiere: ${fehlend[*]}"
    sudo apt-get update
    sudo apt-get install -y "${fehlend[@]}"
  fi
  if ! command -v ansible-vault >/dev/null; then
    meldung "Installiere Ansible (dauert ein paar Minuten)"
    pipx install --include-deps ansible
    pipx ensurepath >/dev/null
  fi
}

repos_holen() {
  local repo
  mkdir -p "$AG_ORDNER"
  for repo in ag-server ag-laptops; do
    if [ -d "$AG_ORDNER/$repo/.git" ]; then
      meldung "$repo ist schon da, wird nicht verändert"
    else
      meldung "Hole $repo ($AG_VERSION)"
      git clone --origin github --branch "$AG_VERSION" "$AG_QUELLE/$repo" "$AG_ORDNER/$repo"
    fi
  done
}

werte_abfragen() {
  local geraet
  # Vorschläge aus der aktuellen Netzverbindung dieses Rechners
  read -r GATEWAY geraet < <(ip -4 route show default | awk 'NR==1 {print $3, $5}') || true
  NETZ=$(ip -4 -o addr show dev "${geraet:-lo}" | awk 'NR==1 {print $4}')
  NETZ=$(python3 -c 'import ipaddress, sys; print(ipaddress.IPv4Interface(sys.argv[1]).network)' "$NETZ")

  frage UMGEBUNG "Kurzname der Umgebung (Kleinbuchstaben und Ziffern).
So heißen Inventar und Variablendateien." schule ist_umgebung

  if [ -e "$SERVER_REPO/inventories/$UMGEBUNG" ]; then
    ja_nein "Die Umgebung '$UMGEBUNG' gibt es schon.

Neu abfragen? Die alten Dateien werden umbenannt, nicht gelöscht.
ACHTUNG: Neue Passwörter passen nicht mehr zu einem Server, der
schon läuft. Er müsste dann neu aufgebaut werden." \
      || abbruch "Umgebung '$UMGEBUNG' bleibt unverändert."
  fi

  frage NETZ "AG-Netz, z. B. 192.168.178.0/24.
Der Vorschlag stammt aus der aktuellen Verbindung dieses Rechners." "$NETZ" ist_netz
  ist_ip_im_netz "${GATEWAY:-x}" || GATEWAY=$(netz_adresse 1)
  frage GATEWAY "Gateway im AG-Netz (meist die FritzBox)." "$GATEWAY" ist_ip_im_netz
  frage DNS "DNS-Server für Anfragen ins Internet (meist auch die FritzBox)." "$GATEWAY" ist_ip

  while true; do
    frage SERVER_IP "Feste Adresse für ag-server.
Sie muss frei sein und außerhalb des DHCP-Bereichs liegen." "$(netz_adresse 10)" ist_server_ip
    ping -c1 -W1 "$SERVER_IP" >/dev/null 2>&1 || break
    if ja_nein "$SERVER_IP antwortet bereits auf Ping.

Ist das der Rechner, der ag-server werden soll?
Bei Nein kannst du eine andere Adresse eingeben."; then break; fi
  done

  DHCP=$(dialog_rufen --radiolist "Wer verteilt die Adressen (DHCP) im AG-Netz?
Es darf nur einen DHCP-Server geben." 16 74 2 \
    fritzbox "FritzBox, sie nennt ag-server als DNS-Server" ON \
    server "ag-server, DHCP der FritzBox wird ausgeschaltet" OFF) \
    || abbruch "Eingabe abgebrochen, es wurde nichts geschrieben."
  DHCP_START=$(netz_adresse 100)
  DHCP_ENDE=$(netz_adresse 199 2>/dev/null || netz_adresse -2)
  if [ "$DHCP" = server ]; then
    DHCP_AN=true
    frage DHCP_START "Erste Adresse, die ag-server verteilt." "$DHCP_START" ist_ip_im_netz
    frage DHCP_ENDE "Letzte Adresse, die ag-server verteilt.
Server und Gateway dürfen nicht im Bereich liegen." "$DHCP_ENDE" ist_dhcp_ende
  else
    DHCP_AN=false
  fi

  frage ANZAHL "Wie viele Forgejo-Konten für Schüler (1-99)?
Sie heißen rob01, rob02 usw. Welches Kind welches Konto hat,
gehört nur auf eine Liste auf Papier." 6 ist_anzahl

  frage_passwort PW_SUDO "sudo-Passwort für agadmin auf ag-server"
  frage_passwort PW_FORGEJO "Passwort für das Forgejo-Admin-Konto agadmin"
  frage_passwort PW_CLONEZILLA "Passwort für das Konto clonezilla (Ablage der Laptop-Images)"

  ja_nein "Stimmt alles?

Umgebung:       $UMGEBUNG
AG-Netz:        $NETZ
Gateway:        $GATEWAY
DNS extern:     $DNS
ag-server:      $SERVER_IP
DHCP:           $DHCP $([ "$DHCP_AN" = true ] && echo "($DHCP_START bis $DHCP_ENDE)")
Schülerkonten:  $ANZAHL

Bei Ja werden die Dateien geschrieben." || abbruch "Es wurde nichts geschrieben."
}

vault_passwort_sicherstellen() {
  if [ -s "$ANSIBLE_VAULT_PASSWORD_FILE" ]; then
    meldung "Vault-Passwort ist schon da: $ANSIBLE_VAULT_PASSWORD_FILE"
    return
  fi
  local passwort
  passwort=$(zufall 32)
  mkdir -p "$(dirname "$ANSIBLE_VAULT_PASSWORD_FILE")"
  (umask 077; printf '%s\n' "$passwort" > "$ANSIBLE_VAULT_PASSWORD_FILE")
  info "Neues Vault-Passwort:

    $passwort

Bitte JETZT im Passwortmanager speichern. Ohne dieses Passwort
sind alle verschlüsselten Werte verloren, wenn dieser Laptop ausfällt.

Es liegt außerdem in $ANSIBLE_VAULT_PASSWORD_FILE." || true
}

inventar_schreiben() {
  local inv=$SERVER_REPO/inventories/$UMGEBUNG i konto
  NEU=$(mktemp -d "$SERVER_REPO/inventories/.neu-XXXXXX")
  mkdir -p "$NEU/group_vars/all"
  cp "$SERVER_REPO/inventories/beispiel/hosts.yml" "$NEU/hosts.yml"

  {
    cat <<EOT
# Erzeugt von setup.sh. Änderungen von Hand sind erlaubt.
umgebung: $UMGEBUNG
domain: ag.internal
zeitzone: Europe/Berlin

ag_netz: $NETZ
ag_gateway: $GATEWAY
upstream_dns:
  - $DNS

server_hostname: ag-server
server_ip: $SERVER_IP
server_aliases:
  - mesh

# true  = ag-server verteilt die Adressen (DHCP der FritzBox AUS)
# false = FritzBox macht DHCP und verteilt ag-server als DNS-Server
dhcp_enabled: $DHCP_AN
dhcp_start: $DHCP_START
dhcp_end: $DHCP_ENDE
dhcp_reservierungen: []

ansible_user: agadmin
ansible_ssh_private_key_file: ~/.ssh/ag_admin
ansible_become_password: "{{ vault_agadmin_sudo_passwort }}"

forgejo_schueler:
EOT
    for ((i = 1; i <= ANZAHL; i++)); do printf '  - rob%02d\n' "$i"; done
  } > "$NEU/group_vars/all/vars.yml"

  # Der Klartext geht nur durch die Pipe und landet nie auf der Platte.
  {
    printf 'vault_agadmin_sudo_passwort: %s\n' "$(yaml_text <<<"$PW_SUDO")"
    printf 'vault_forgejo_admin_passwort: %s\n' "$(yaml_text <<<"$PW_FORGEJO")"
    printf 'vault_clonezilla_passwort_hash: %s\n' \
      "$(openssl passwd -6 -stdin <<<"$PW_CLONEZILLA" | yaml_text)"
    echo 'vault_forgejo_startpasswoerter:'
    for ((i = 1; i <= ANZAHL; i++)); do
      printf -v konto 'rob%02d' "$i"
      printf '  %s: "%s"\n' "$konto" "$(zufall 10)"
    done
  } | (cd "$SERVER_REPO" && ansible-vault encrypt --output "$NEU/group_vars/all/vault.yml")

  if [ -e "$inv" ]; then mv "$inv" "$inv.alt-$(date +%Y%m%d-%H%M%S)"; fi
  mv "$NEU" "$inv"
  NEU=""
  ln -sfn "$UMGEBUNG" "$SERVER_REPO/inventories/aktiv"
}

# Liest eine Zeile und gibt sie als YAML-Text in Anführungszeichen aus.
yaml_text() { python3 -c 'import json, sys; print(json.dumps(sys.stdin.readline().rstrip("\n")))'; }

inventar_pruefen() {
  cd "$SERVER_REPO"
  meldung "Prüfe das Inventar"
  ansible-inventory --graph
  # Zeigt nur die Namen der Einträge, nie die Werte.
  meldung "Einträge im Vault:"
  ansible-vault view inventories/aktiv/group_vars/all/vault.yml | cut -d: -f1
}

# --- Teil 2: Server --------------------------------------------------------

# wert <Name>: einfachen Wert aus der vars.yml der aktiven Umgebung lesen
wert() { sed -n "s/^$1: *//p" "$SERVER_REPO/inventories/aktiv/group_vars/all/vars.yml"; }

konfiguration_laden() {
  UMGEBUNG=$(readlink "$SERVER_REPO/inventories/aktiv") \
    || abbruch "Noch keine Umgebung eingerichtet. Bitte zuerst Teil 1."
  NETZ=$(wert ag_netz)
  GATEWAY=$(wert ag_gateway)
  SERVER_IP=$(wert server_ip)
  DNS=$(sed -n '/^upstream_dns:/{n;s/^ *- *//p}' \
    "$SERVER_REPO/inventories/aktiv/group_vars/all/vars.yml")
  ist_server_ip "$SERVER_IP" || abbruch "server_ip in der vars.yml passt nicht zum AG-Netz."
}

schluessel_bereitstellen() {
  local status=0
  if [ ! -f "$ADMIN_KEY" ]; then
    meldung "Erzeuge den Admin-Schlüssel $ADMIN_KEY"
    echo "    Gleich fragt ssh-keygen nach einer Passphrase. Sie schützt den Schlüssel,"
    echo "    falls der Laptop verloren geht. Bitte im Passwortmanager speichern."
    (umask 077; mkdir -p "$HOME/.ssh")
    ssh-keygen -t ed25519 -f "$ADMIN_KEY" -C "ag-admin $UMGEBUNG"
  fi
  ssh-add -l >/dev/null 2>&1 || status=$?
  if [ "$status" -eq 2 ]; then   # 2 = es läuft kein Agent
    eval "$(ssh-agent -s)" >/dev/null
    EIGENER_AGENT=ja
  fi
  if ! ssh-add -l 2>/dev/null | grep -qF "$(ssh-keygen -lf "$ADMIN_KEY.pub" | awk '{print $2}')"; then
    meldung "Lade den Admin-Schlüssel (Passphrase)"
    ssh-add "$ADMIN_KEY"
  fi
}

# Befehl auf dem Proxmox-Host. Alle Aufrufe teilen sich eine Verbindung,
# deshalb fragt ssh nur einmal nach dem root-Passwort.
pve() {
  ssh -o ControlMaster=auto -o ControlPersist=15m -o ControlPath="$ARBEIT/pve" "$PVE" "$@"
}

ist_vmid() { [[ $1 =~ ^[1-9][0-9]{2,8}$ ]]; }
ist_vmname() { [[ $1 =~ ^[a-z][a-z0-9-]*[a-z0-9]$ ]]; }
ist_ram() { [[ $1 =~ ^[0-9]+$ ]] && [ "$1" -ge 2048 ]; }
ist_disk() { [[ $1 =~ ^[0-9]+$ ]] && [ "$1" -ge 20 ]; }

# auswahl <Variable> <Text> <Einträge ...>
auswahl() {
  local variable=$1 text=$2 eintrag liste=() antwort
  shift 2
  for eintrag in "$@"; do liste+=("$eintrag" ""); done
  antwort=$(dialog_rufen --menu "$text" 18 74 8 "${liste[@]}") \
    || abbruch "Eingabe abgebrochen, es wurde keine VM angelegt."
  printf -v "$variable" '%s' "$antwort"
}

# vault_wert <Name>: einen Wert aus dem Vault ausgeben (nur in Pipe oder Variable!)
vault_wert() {
  (cd "$SERVER_REPO" && ansible-vault view inventories/aktiv/group_vars/all/vault.yml) \
    | python3 -c 'import json, sys
for zeile in sys.stdin:
    name, _, wert = zeile.partition(":")
    if name == sys.argv[1]:
        wert = wert.strip()
        print(json.loads(wert) if wert.startswith("\"") else wert.strip("\x27"))' "$1"
}

vm_anlegen() {
  local host vmid name bridge storage ram disk praefix hash ablage bridges storages
  frage host "Adresse des Proxmox-Hosts.
Gleich danach fragt ssh nach dem root-Passwort des Hosts." "$GATEWAY" ist_ip
  PVE=root@$host
  meldung "Verbinde mit $PVE"
  pve true || abbruch "Keine Verbindung zu $PVE."
  pve command -v qm >/dev/null || abbruch "$host ist kein Proxmox-Host."

  mapfile -t bridges < <(pve "ls /sys/class/net | grep '^vmbr'")
  mapfile -t storages < <(pve "pvesm status --content images" | awk 'NR > 1 && $3 == "active" {print $1}')
  [ ${#bridges[@]} -gt 0 ] || abbruch "Auf $host gibt es keine Bridge (vmbr…)."
  [ ${#storages[@]} -gt 0 ] || abbruch "Auf $host gibt es keinen Speicher für VM-Festplatten."

  while true; do
    frage vmid "Nummer der neuen VM (VMID, ab 100)." 110 ist_vmid
    pve "qm status $vmid" >/dev/null 2>&1 || break
    info "VM $vmid gibt es schon. Bitte eine andere Nummer wählen." || true
  done
  frage name "Name der VM." ag-server ist_vmname
  auswahl bridge "Netzwerk-Bridge, an der das AG-Netz $NETZ hängt." "${bridges[@]}"
  auswahl storage "Speicher für die Festplatte der VM." "${storages[@]}"
  frage ram "Arbeitsspeicher in MB (mindestens 2048)." 4096 ist_ram
  frage disk "Festplatte in GB (mindestens 20, jedes Laptop-Image braucht etwa 3)." 60 ist_disk

  ja_nein "VM jetzt anlegen?

Proxmox-Host:  $host
VM:            $vmid ($name)
Adresse:       $SERVER_IP an $bridge
Speicher:      $storage, $disk GB
RAM:           $ram MB" || abbruch "Es wurde keine VM angelegt."

  praefix=${NETZ#*/}
  hash=$(vault_wert vault_agadmin_sudo_passwort | openssl passwd -6 -stdin)
  ablage=$(pve mktemp -d)
  pve "cat > $ablage/anlegen.sh" < "$SERVER_REPO/werkzeuge/server-vm-anlegen.sh"
  pve "cat > $ablage/key.pub" < "$ADMIN_KEY.pub"
  pve "GATEWAY=$GATEWAY DNS=$DNS BRIDGE=$bridge STORAGE=$storage RAM=$ram DISK=${disk}G \
    PASSWORT_HASH='$hash' bash $ablage/anlegen.sh $vmid $name $SERVER_IP/$praefix $ablage/key.pub" \
    || abbruch "Die VM wurde nicht fertig angelegt. Bitte VM $vmid in Proxmox ansehen."
  pve "rm -rf $ablage"

  # Neuer Server, neuer Fingerabdruck: einen alten Eintrag vergessen
  if [ -f "$HOME/.ssh/known_hosts" ]; then
    ssh-keygen -R "$SERVER_IP" >/dev/null 2>&1 || true
    ssh-keygen -R "[$SERVER_IP]:2222" >/dev/null 2>&1 || true
  fi
}

server_ssh() {
  ssh -n -i "$ADMIN_KEY" -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new \
    -o ConnectTimeout=5 -o BatchMode=yes "agadmin@$SERVER_IP" "$@"
}

vorhandenen_server_vorbereiten() {
  info "Voraussetzungen auf dem Rechner $SERVER_IP:

- Debian 13 ohne Desktop, SSH-Server installiert
- feste Adresse $SERVER_IP
- Benutzer agadmin in der Gruppe sudo, mit dem sudo-Passwort
  aus Teil 1

Als Nächstes wird dein Schlüssel dorthin kopiert. ssh fragt dabei
nach dem Passwort von agadmin." || abbruch "Der Server wurde nicht verändert."
  server_ssh true 2>/dev/null || ssh-copy-id -i "$ADMIN_KEY.pub" "agadmin@$SERVER_IP"
}

auf_server_warten() {
  local versuch
  meldung "Warte auf SSH an $SERVER_IP (höchstens 5 Minuten)"
  for ((versuch = 1; versuch <= 60; versuch++)); do
    if server_ssh true 2>/dev/null; then break; fi
    [ "$versuch" -lt 60 ] || abbruch "$SERVER_IP ist per SSH nicht erreichbar."
    sleep 5
  done
  if server_ssh command -v cloud-init >/dev/null; then
    meldung "Warte, bis cloud-init fertig ist (Updates, einige Minuten)"
    server_ssh cloud-init status --wait || meldung "cloud-init meldet Warnungen, es geht trotzdem weiter"
  fi
}

# dienst_pruefen <Name> <URL>
dienst_pruefen() {
  local versuch code
  for ((versuch = 1; versuch <= 12; versuch++)); do
    code=$(curl -sk -o /dev/null -m 5 -w '%{http_code}' "$2" || true)
    if [[ $code == [23]* ]]; then echo "    ok      $1"; return; fi
    sleep 5
  done
  echo "    FEHLER  $1 ($2, HTTP $code)"
  FEHLER=1
}

server_pruefen() {
  FEHLER=0
  meldung "Prüfe die Dienste"
  if [ "$(dig +short +time=3 +tries=2 ag-server.ag.internal "@$SERVER_IP" || true)" = "$SERVER_IP" ]; then
    echo "    ok      DNS"
  else
    echo "    FEHLER  DNS"
    FEHLER=1
  fi
  dienst_pruefen Forgejo "http://$SERVER_IP:3000"
  dienst_pruefen MeshCentral "https://$SERVER_IP"
  dienst_pruefen Paketcache "http://$SERVER_IP:3142/acng-report.html"
  [ "$FEHLER" -eq 0 ] || abbruch "Nicht alle Dienste antworten."
}

# --- Teil 3: Repos und Laptop-Konfiguration ---------------------------------

# forgejo <Methode> <Pfad> [JSON]: Antwort in $ARBEIT/antwort, HTTP-Code in CODE.
# Das Passwort geht über stdin an curl, damit es nicht in der Prozessliste steht.
forgejo() {
  local pw=${FORGEJO_PW//\\/\\\\}
  pw=${pw//\"/\\\"}
  CODE=$(curl -sS -K - -m 30 -o "$ARBEIT/antwort" -w '%{http_code}' -X "$1" \
    -H 'Content-Type: application/json' ${3:+--data "$3"} \
    "http://$SERVER_IP:3000/api/v1$2" <<<"user = \"agadmin:$pw\"") \
    || abbruch "Forgejo auf $SERVER_IP antwortet nicht."
}

forgejo_fehler() { abbruch "Forgejo: $1 (HTTP $CODE): $(head -c 300 "$ARBEIT/antwort")"; }

# schluessel_eintragen <API-Pfad> <Titel> <Datei.pub> <nur lesen: true|false>
schluessel_eintragen() {
  local inhalt
  inhalt=$(awk '{print $1, $2}' "$3")
  forgejo GET "$1"
  [ "$CODE" = 200 ] || forgejo_fehler "Schlüssel abfragen"
  if grep -qF "$inhalt" "$ARBEIT/antwort"; then
    echo "    ist da   Schlüssel $2"
    return
  fi
  forgejo POST "$1" "{\"title\": \"$2\", \"key\": \"$inhalt\", \"read_only\": $4}"
  [ "$CODE" = 201 ] || forgejo_fehler "Schlüssel $2 eintragen"
  echo "    neu      Schlüssel $2"
}

forgejo_vorbereiten() {
  local repo
  meldung "Richte Organisation, Repos und Schlüssel in Forgejo ein"
  FORGEJO_PW=$(vault_wert vault_forgejo_admin_passwort)

  forgejo GET /orgs/ag-infra
  if [ "$CODE" = 404 ]; then
    forgejo POST /orgs '{"username": "ag-infra", "visibility": "private"}'
    [ "$CODE" = 201 ] || forgejo_fehler "Organisation anlegen"
    echo "    neu      Organisation ag-infra"
  elif [ "$CODE" != 200 ]; then
    forgejo_fehler "Organisation abfragen"
  fi

  for repo in ag-server ag-laptops; do
    forgejo GET "/repos/ag-infra/$repo"
    if [ "$CODE" = 404 ]; then
      forgejo POST /orgs/ag-infra/repos \
        "{\"name\": \"$repo\", \"private\": true, \"default_branch\": \"main\"}"
      [ "$CODE" = 201 ] || forgejo_fehler "Repo $repo anlegen"
      echo "    neu      Repo $repo"
    elif [ "$CODE" != 200 ]; then
      forgejo_fehler "Repo $repo abfragen"
    fi
  done

  if [ ! -f "$DEPLOY_KEY" ]; then
    ssh-keygen -q -t ed25519 -N "" -C "ag-laptops deploy (nur lesen)" -f "$DEPLOY_KEY"
  fi
  schluessel_eintragen /user/keys "ag-admin" "$ADMIN_KEY.pub" false
  schluessel_eintragen /repos/ag-infra/ag-laptops/keys "laptops-lesen" "$DEPLOY_KEY.pub" true
}

ist_laptopzahl() { [[ $1 =~ ^[1-9][0-9]?$ ]]; }

laptop_variablen_schreiben() {
  local datei=$LAPTOP_REPO/vars/$UMGEBUNG.yml laptops passwort hash i laptop_domain=ag.internal
  # Verteilt die FritzBox die Adressen, kennt nur sie die Namen der Laptops
  if [ "$(wert dhcp_enabled)" != true ]; then laptop_domain=fritz.box; fi
  if [ -e "$datei" ]; then
    if ! ja_nein "Die Laptop-Variablen für '$UMGEBUNG' gibt es schon.

Neu abfragen? Die alte Datei wird dann überschrieben,
auch die Mesh-ID und die Liste der Laptops."; then
      meldung "vars/$UMGEBUNG.yml bleibt unverändert"
      return
    fi
  fi
  frage laptops "Wie viele Schüler-Laptops gibt es (1-99)?
Sie heißen ag-client-01, ag-client-02 usw. Weitere kannst du
später aufnehmen." 6 ist_laptopzahl
  frage_passwort passwort "Passwort für das gemeinsame Konto 'ag' auf den Laptops.
Alle Kinder kennen es, also nichts Privates nehmen." 6
  hash=$(openssl passwd -6 -stdin <<<"$passwort" | yaml_text)
  {
    cat <<EOT
# Erzeugt von setup.sh. Änderungen von Hand sind erlaubt.
# Diese Datei können alle Laptops lesen: keine Passwörter im Klartext!
domain: ag.internal
server_fqdn: ag-server.ag.internal
git_url: ssh://git@ag-server.ag.internal:2222/ag-infra/ag-laptops.git
apt_proxy_port: 3142

# Benutzer auf dem Admin-Laptop, bekommt die Starter auf den Schreibtisch
ag_lehrer_user: $(id -un)

ag_konto_passwort_hash: $hash

meshcentral_url: https://mesh.ag.internal
# Leer = Laptops richten den MeshCentral-Agenten noch nicht ein
meshcentral_meshid: $(yaml_text <<<"")

# Unter <Name>.<Domain> sucht Veyon die Laptops. Verteilt ag-server die
# Adressen, ist das ag.internal, sonst fritz.box.
veyon_domain: $laptop_domain
ag_laptops:
EOT
    for ((i = 1; i <= laptops; i++)); do printf '  - ag-client-%02d\n' "$i"; done
  } > "$datei"
  meldung "vars/$UMGEBUNG.yml geschrieben"
}

veyon_schluessel_erzeugen() {
  local oeffentlich=$LAPTOP_REPO/roles/veyon/files/lehrer_public_key.pem
  if [ ! -f "$VEYON_PRIVAT" ]; then
    meldung "Erzeuge das Veyon-Schlüsselpaar"
    (umask 077
     mkdir -p "$(dirname "$VEYON_PRIVAT")"
     openssl genpkey -quiet -algorithm RSA -pkeyopt rsa_keygen_bits:4096 -out "$VEYON_PRIVAT")
  fi
  mkdir -p "$(dirname "$oeffentlich")"
  openssl pkey -in "$VEYON_PRIVAT" -pubout -out "$oeffentlich"
}

# repo_pushen <Ordner> <Name> <Pfade, die committet werden ...>
repo_pushen() {
  local ordner=$1 name=$2 url
  shift 2
  url="ssh://git@$SERVER_IP:2222/ag-infra/$name.git"
  cd "$ordner"
  # Ein geklonter Tag hat keinen Branch, Forgejo und die Laptops brauchen main
  git symbolic-ref -q HEAD >/dev/null || git switch -q -C main
  git config user.name >/dev/null || git config user.name "AG Admin"
  git config user.email >/dev/null || git config user.email "admin@ag.internal"
  git config core.sshCommand \
    "ssh -i $ADMIN_KEY -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new"
  if git remote get-url origin >/dev/null 2>&1; then
    git remote set-url origin "$url"
  else
    git remote add origin "$url"
  fi
  # -f: Test-Umgebungen stehen teils in der .gitignore
  git add -f -- "$@"
  if ! git diff --cached --quiet; then git commit -q -m "Umgebung $UMGEBUNG eingerichtet (setup.sh)"; fi
  git push -q -u origin main || abbruch "Push von $name nach Forgejo ist gescheitert."
  echo "    ok       $name"
}

deploy_key_pruefen() {
  local url="ssh://git@$SERVER_IP:2222/ag-infra/ag-laptops.git"
  GIT_SSH_COMMAND="ssh -i $DEPLOY_KEY -o IdentitiesOnly=yes -o IdentityAgent=none -o BatchMode=yes" \
    git ls-remote --exit-code "$url" refs/heads/main >/dev/null \
    || abbruch "Der Deploy-Key kann ag-laptops nicht lesen."
  echo "    ok       Deploy-Key liest ag-laptops"
}

# --- Teil 4 bis 6: MeshCentral, Admin-Laptop, Schüler-Laptops ---------------

laptop_konfiguration_laden() {
  konfiguration_laden
  LAPTOP_VARS=$LAPTOP_REPO/vars/$UMGEBUNG.yml
  [ -f "$LAPTOP_VARS" ] || abbruch "vars/$UMGEBUNG.yml fehlt. Bitte zuerst Teil 3."
}

laptop_vars_pushen() {
  meldung "Pushe die Änderung nach Forgejo"
  repo_pushen "$LAPTOP_REPO" ag-laptops "vars/$UMGEBUNG.yml"
}

ist_meshid() { [[ $1 =~ ^[A-Za-z0-9@\$]{64}$ ]]; }

meshid_eintragen() {
  local id
  info "Im Browser dieses Laptops:

1. https://mesh.ag.internal öffnen (nicht die IP-Adresse),
   Zertifikatswarnung bestätigen
2. Konto 'agadmin' erstellen (das erste Konto wird Admin)
3. Gerätegruppe 'AG-Laptops' anlegen, 'Mit Agent verwalten'
4. In der Gruppe die Benutzerzustimmung einstellen: für den Desktop
   'Benachrichtigen' und 'Zustimmung anfordern'
5. 'Agent hinzufügen', 'Linux / BSD': Die Mesh-ID ist der lange Text
   in Anführungszeichen am Ende des Befehls. Kopieren.

Danach hier weiter mit OK." || abbruch "Die Mesh-ID wurde nicht geändert."
  frage id "Mesh-ID einfügen, ohne Anführungszeichen (64 Zeichen).
Einfügen im Terminal: Strg+Umschalt+V" "" ist_meshid
  MESHID=$id python3 - "$LAPTOP_VARS" <<'PYTHON'
import json, os, re, sys
pfad = sys.argv[1]
text = open(pfad, encoding="utf-8").read()
zeile = "meshcentral_" + "meshid: " + json.dumps(os.environ["MESHID"])
text, treffer = re.subn(r"(?m)^meshcentral_meshid:.*$", lambda _: zeile, text)
if treffer != 1:
    sys.exit("Zeile für die Mesh-ID nicht gefunden")
open(pfad, "w", encoding="utf-8").write(text)
PYTHON
}

# Ein Laptop gehört zu genau einer Umgebung. Schützt z. B. den Test-Aufbau
# davor, von einem Probelauf überschrieben zu werden.
umgebung_dieses_laptops_pruefen() {
  local fakt=/etc/ansible/facts.d/ag.fact andere
  [ -f "$fakt" ] || return 0
  andere=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["umgebung"])' "$fakt")
  [ "$andere" = "$UMGEBUNG" ] \
    || abbruch "Dieser Laptop gehört schon zur Umgebung '$andere', nicht zu '$UMGEBUNG'."
}

loest_auf() { [ "$(getent ahostsv4 ag-server.ag.internal | awk 'NR==1 {print $1}')" = "$SERVER_IP" ]; }

dns_sicherstellen() {
  local verbindung
  if loest_auf; then return; fi
  verbindung=$(nmcli -t -f NAME,TYPE con show --active | grep -E ':(802-3-ethernet|802-11-wireless)$' \
    | head -1 | sed 's/:[^:]*$//; s/\\:/:/g') || true
  [ -n "$verbindung" ] || abbruch "ag-server.ag.internal wird nicht gefunden. DNS bitte auf $SERVER_IP stellen."
  ja_nein "Dieser Laptop findet ag-server.ag.internal noch nicht.

Soll die Verbindung '$verbindung' ab jetzt $SERVER_IP als
DNS-Server benutzen? Andere WLANs bleiben unverändert." \
    || abbruch "Ohne DNS über ag-server geht es nicht weiter."
  sudo nmcli con mod "$verbindung" ipv4.dns "$SERVER_IP" ipv4.ignore-auto-dns yes
  sudo nmcli con up "$verbindung" >/dev/null
  sleep 3
  loest_auf || abbruch "ag-server.ag.internal wird immer noch nicht gefunden."
}

veyon_privat_einrichten() {
  local ziel=/etc/veyon/keys/private/lehrer/key
  [ -f "$VEYON_PRIVAT" ] || abbruch "$VEYON_PRIVAT fehlt. Bitte aus dem Passwortmanager wiederherstellen."
  if sudo test -f "$ziel"; then
    sudo cat "$ziel" | openssl pkey -pubout 2>/dev/null \
      | cmp -s - "$LAPTOP_REPO/roles/veyon/files/lehrer_public_key.pem" \
      || abbruch "Auf diesem Laptop liegt schon ein anderer privater Veyon-Schlüssel: $ziel"
  else
    sudo veyon-cli authkeys import lehrer/private "$VEYON_PRIVAT"
  fi
  sudo veyon-cli authkeys setaccessgroup lehrer/private "$(id -gn)"
}

ist_laptopname() { [[ $1 =~ ^[a-z][a-z0-9-]{0,30}[a-z0-9]$ ]]; }

# Trägt den Laptop in ag_laptops ein. Rückgabe 1, wenn er schon dort steht.
laptop_eintragen() {
  python3 - "$LAPTOP_VARS" "$1" <<'PYTHON'
import sys
pfad, name = sys.argv[1:]
zeilen = open(pfad, encoding="utf-8").read().splitlines()
start = zeilen.index("ag_laptops:")
ende = start + 1
while ende < len(zeilen) and zeilen[ende].lstrip().startswith("- "):
    if zeilen[ende].split("- ", 1)[1].strip() == name:
        sys.exit(1)
    ende += 1
zeilen.insert(ende, "  - " + name)
open(pfad, "w", encoding="utf-8").write("\n".join(zeilen) + "\n")
PYTHON
}

laptop_aufnehmen() {
  local name adresse ssh_opts
  info "Vorbereitung am neuen Laptop:

1. Grundimage mit Clonezilla aufspielen, starten
2. Mit dem AG-Netz verbinden und als 'agadmin' anmelden
3. Im Terminal:
     sudo apt update && sudo apt install -y openssh-server
     ip -br a
4. Die angezeigte Adresse merken

Danach hier weiter mit OK." || abbruch "Es wurde kein Laptop aufgenommen."
  frage name "Name des Laptops (steht auch auf dem Aufkleber)." ag-client-01 ist_laptopname
  frage adresse "Aktuelle Adresse des Laptops." "" ist_ip_im_netz

  if ssh-keygen -F "$adresse" >/dev/null 2>&1; then
    if ja_nein "Unter $adresse war schon einmal ein Gerät bekannt.

Ist das ein neuer oder neu aufgesetzter Laptop?
Bei Ja wird der alte Fingerabdruck vergessen."; then
      ssh-keygen -R "$adresse" >/dev/null 2>&1
    fi
  fi
  ssh_opts=(-i "$ADMIN_KEY" -o IdentitiesOnly=yes)
  meldung "Kopiere den Admin-Schlüssel (Passwort von agadmin auf dem Laptop)"
  ssh-copy-id -i "$ADMIN_KEY.pub" -o StrictHostKeyChecking=accept-new "agadmin@$adresse"
  # shellcheck disable=SC2016
  [ "$(ssh -n "${ssh_opts[@]}" "agadmin@$adresse" \
    'getent ahostsv4 ag-server.ag.internal | awk "NR==1 {print \$1}"')" = "$SERVER_IP" ] \
    || abbruch "Der Laptop findet ag-server.ag.internal nicht. DNS im AG-Netz prüfen."

  if laptop_eintragen "$name"; then laptop_vars_pushen; fi

  meldung "Richte $name ein (beim ersten Mal 20 bis 40 Minuten)"
  echo "    'BECOME password' ist das sudo-Passwort von agadmin auf dem Laptop."
  (cd "$LAPTOP_REPO" && ansible-playbook bootstrap.yml -i "$adresse," -u agadmin \
    --private-key "$ADMIN_KEY" -K -e "umgebung=$UMGEBUNG" -e rolle=schueler \
    -e "laptop_name=$name") \
    || abbruch "Das Einrichten von $name ist gescheitert. Teil 6 kann wiederholt werden."
  meldung "$name ist fertig und startet als Schüler-Laptop."
}

# --- Ablauf ----------------------------------------------------------------

teil1() {
  werte_abfragen
  vault_passwort_sicherstellen
  inventar_schreiben
  inventar_pruefen
  meldung "Teil 1 fertig. Umgebung '$UMGEBUNG' liegt in $SERVER_REPO/inventories/$UMGEBUNG"
}

teil2() {
  local art
  konfiguration_laden
  schluessel_bereitstellen
  art=$(dialog_rufen --menu "Umgebung '$UMGEBUNG', ag-server auf $SERVER_IP.
Worauf soll ag-server laufen?" 16 74 3 \
    neu "Neue VM auf einem Proxmox-Host anlegen" \
    da "Debian 13 ist auf $SERVER_IP schon installiert") \
    || abbruch "Der Server wurde nicht verändert."
  if [ "$art" = neu ]; then vm_anlegen; else vorhandenen_server_vorbereiten; fi
  auf_server_warten
  meldung "Ansible richtet den Server ein (10 bis 20 Minuten)"
  (cd "$SERVER_REPO" && ansible-playbook site.yml) \
    || abbruch "Ansible ist gescheitert. Nach der Korrektur im Menü Teil 2 mit 'da' wiederholen."
  server_pruefen
  meldung "Teil 2 fertig. ag-server läuft auf $SERVER_IP."
}

teil3() {
  konfiguration_laden
  head -1 "$SERVER_REPO/inventories/aktiv/group_vars/all/vault.yml" | grep -q 'ANSIBLE_VAULT' \
    || abbruch "vault.yml ist nicht verschlüsselt. So wird sie nicht gepusht."
  schluessel_bereitstellen
  laptop_variablen_schreiben
  veyon_schluessel_erzeugen
  forgejo_vorbereiten
  meldung "Pushe die Repos nach Forgejo"
  repo_pushen "$SERVER_REPO" ag-server "inventories/$UMGEBUNG"
  repo_pushen "$LAPTOP_REPO" ag-laptops "vars/$UMGEBUNG.yml" roles/veyon/files/lehrer_public_key.pem
  deploy_key_pruefen
  meldung "Teil 3 fertig. Bitte auch im Passwortmanager sichern:"
  echo "    $VEYON_PRIVAT"
}

teil4() {
  laptop_konfiguration_laden
  # MeshCentral nimmt Anmeldungen nur unter seinem Namen an, nicht per IP
  umgebung_dieses_laptops_pruefen
  dns_sicherstellen
  schluessel_bereitstellen
  meshid_eintragen
  laptop_vars_pushen
  meldung "Teil 4 fertig. Die Laptops holen sich den Agenten beim nächsten Pull."
}

teil5() {
  laptop_konfiguration_laden
  umgebung_dieses_laptops_pruefen
  ja_nein "Diesen Laptop ($(hostname)) jetzt als Admin-Laptop einrichten?

Er bekommt dieselbe Software wie die Schüler-Laptops, dazu Veyon
Master und die Starter. Dein Konto $(id -un) bleibt, wie es ist." \
    || abbruch "Dieser Laptop wurde nicht verändert."
  dns_sicherstellen
  meldung "Richte diesen Laptop ein (beim ersten Mal 20 bis 40 Minuten)"
  echo "    'BECOME password' ist dein eigenes sudo-Passwort auf diesem Laptop."
  (cd "$LAPTOP_REPO" && ansible-playbook bootstrap.yml -i localhost, -c local -K \
    -e "umgebung=$UMGEBUNG" -e rolle=lehrer) \
    || abbruch "Das Einrichten ist gescheitert. Teil 5 kann wiederholt werden."
  veyon_privat_einrichten
  meldung "Teil 5 fertig. Bitte einmal ab- und wieder anmelden."
}

teil6() {
  laptop_konfiguration_laden
  schluessel_bereitstellen
  laptop_aufnehmen
}

weiter() { ja_nein "$1" || exit 0; }

vorpruefung
programme_installieren
repos_holen
if [ ! -L "$SERVER_REPO/inventories/aktiv" ]; then
  teil1
  weiter "Die Konfiguration ist fertig. Weiter mit Teil 2 (Server anlegen)?"
  teil2
  weiter "Der Server läuft. Weiter mit Teil 3 (Repos und Laptop-Konfiguration)?"
  teil3
  weiter "Die Repos sind im Forgejo. Weiter mit Teil 4 (MeshCentral)?"
  teil4
  weiter "Weiter mit Teil 5 (diesen Admin-Laptop einrichten)?"
  teil5
else
  VORWAHL=2
  if [ -f "$LAPTOP_REPO/vars/$(readlink "$SERVER_REPO/inventories/aktiv").yml" ]; then VORWAHL=6; fi
  WAHL=$(dialog_rufen --default-item "$VORWAHL" --menu "Aktive Umgebung: $(readlink "$SERVER_REPO/inventories/aktiv")" 18 74 6 \
    1 "Werte neu abfragen, Konfiguration schreiben" \
    2 "Server anlegen und einrichten" \
    3 "Repos nach Forgejo pushen, Laptops konfigurieren" \
    4 "Mesh-ID aus MeshCentral eintragen" \
    5 "Diesen Admin-Laptop einrichten" \
    6 "Schüler-Laptop aufnehmen") || exit 0
  "teil$WAHL"
fi
