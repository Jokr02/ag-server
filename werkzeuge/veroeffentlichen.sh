#!/usr/bin/env bash
# Kopiert den Code beider Repos ohne umgebungsspezifische Dateien
# in einen Ordner, der nach GitHub gepusht werden kann.
# Aufruf: werkzeuge/veroeffentlichen.sh [Zielordner]   (Standard: ~/ag/public)
set -euo pipefail

QUELLE="$HOME/ag"
ZIEL="${1:-$HOME/ag/public}"

# Reihenfolge wichtig: rsync nimmt die erste passende Regel
SERVER_REGELN=(--exclude=.git --exclude='*.retry' --exclude='.vault_pass*'
  --include='/inventories/beispiel/***' --exclude='/inventories/*')
LAPTOP_REGELN=(--exclude=.git --exclude='*.retry'
  --include='/vars/beispiel.yml' --exclude='/vars/*'
  --exclude='/roles/veyon/files/lehrer_public_key.pem')

mkdir -p "$ZIEL/ag-server" "$ZIEL/ag-laptops"
rsync -a --delete "${SERVER_REGELN[@]}" "$QUELLE/ag-server/" "$ZIEL/ag-server/"
rsync -a --delete "${LAPTOP_REGELN[@]}" "$QUELLE/ag-laptops/" "$ZIEL/ag-laptops/"

# Sicherheitsnetz: nichts Geheimes darf im Ergebnis stehen
FUNDE=$(grep -rIl --exclude-dir=.git --exclude=veroeffentlichen.sh \
  -e 'ANSIBLE_VAULT;' -e '\$6\$' -e 'PRIVATE KEY' -e 'BEGIN PUBLIC KEY' \
  -e "meshcentral_meshid: *['\"][^<]" "$ZIEL" || true)
if [ -n "$FUNDE" ]; then
  echo "ABBRUCH: Moegliche Geheimnisse gefunden in:"
  echo "$FUNDE"
  exit 1
fi

echo "Sauber. Ergebnis in $ZIEL:"
for repo in ag-server ag-laptops; do
  echo "--- $repo"
  git -C "$ZIEL/$repo" status --short 2>/dev/null || echo "(noch kein Git-Repo)"
done
