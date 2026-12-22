#!/usr/bin/env bash
# Legt die ag-server-VM aus dem Debian-13-Cloud-Image an.
# Läuft auf dem Proxmox-Host als root.
# Aufruf: server-vm-anlegen.sh <VMID> <Name> <IP/Präfix> <SSH-Schlüssel.pub>
# Weitere Werte per Umgebungsvariable (Standard = Testnetz):
#   GATEWAY, DNS, BRIDGE, STORAGE, DISK, RAM, KERNE, DOMAIN
#   PASSWORT_HASH (openssl passwd -6); fehlt er, fragt das Skript nach
set -euo pipefail

if [ $# -ne 4 ]; then
  echo "Aufruf: $0 <VMID> <Name> <IP/Präfix> <SSH-Schlüssel.pub>" >&2
  exit 1
fi
VMID=$1; NAME=$2; IP=$3; SCHLUESSEL=$4
GATEWAY=${GATEWAY:-10.20.30.1}
DNS=${DNS:-192.168.178.1}
BRIDGE=${BRIDGE:-vmbr1}
STORAGE=${STORAGE:-local-lvm}
DISK=${DISK:-60G}
RAM=${RAM:-4096}
KERNE=${KERNE:-2}
DOMAIN=${DOMAIN:-ag.internal}
PASSWORT_HASH=${PASSWORT_HASH:-}

QUELLE=https://cloud.debian.org/images/cloud/trixie/latest
DATEI=debian-13-genericcloud-amd64.qcow2
ABLAGE=/var/lib/vz/import

[ "$(id -u)" -eq 0 ] || { echo "Bitte als root ausführen." >&2; exit 1; }
command -v qm >/dev/null || { echo "Kein Proxmox-Host (qm fehlt)." >&2; exit 1; }
[ -r "$SCHLUESSEL" ] || { echo "Schlüsseldatei $SCHLUESSEL fehlt." >&2; exit 1; }
if qm status "$VMID" >/dev/null 2>&1; then
  echo "VM $VMID gibt es schon. Abbruch, es wird nichts überschrieben." >&2
  exit 1
fi

if [ -z "$PASSWORT_HASH" ]; then
  echo "==> sudo-Passwort für agadmin (dasselbe wie im Vault)"
  PASSWORT_HASH=$(openssl passwd -6)
fi
[ -n "$PASSWORT_HASH" ] || { echo "Kein Passwort angegeben." >&2; exit 1; }

echo "==> Cloud-Image prüfen"
mkdir -p "$ABLAGE"
cd "$ABLAGE"
wget -q -O SHA512SUMS "$QUELLE/SHA512SUMS"
if ! grep " $DATEI\$" SHA512SUMS | sha512sum -c --status 2>/dev/null; then
  echo "==> Lade $DATEI"
  wget -q --show-progress -O "$DATEI" "$QUELLE/$DATEI"
  grep " $DATEI\$" SHA512SUMS | sha512sum -c
fi

echo "==> VM $VMID ($NAME) anlegen"
qm create "$VMID" --name "$NAME" --ostype l26 --machine q35 --cpu host \
  --cores "$KERNE" --memory "$RAM" --scsihw virtio-scsi-single \
  --agent enabled=1 --net0 "virtio,bridge=$BRIDGE" --serial0 socket --vga serial0
qm set "$VMID" --scsi0 "$STORAGE:0,import-from=$ABLAGE/$DATEI,discard=on,iothread=1"
qm disk resize "$VMID" scsi0 "$DISK"
qm set "$VMID" --ide2 "$STORAGE:cloudinit" --boot order=scsi0
qm set "$VMID" --ciuser agadmin --cipassword "$PASSWORT_HASH" --sshkeys "$SCHLUESSEL" \
  --ipconfig0 "ip=$IP,gw=$GATEWAY" --nameserver "$DNS" --searchdomain "$DOMAIN"
qm set "$VMID" --onboot 1
qm start "$VMID"
echo "==> Fertig. In etwa 1-2 Minuten: ssh agadmin@${IP%/*}"
