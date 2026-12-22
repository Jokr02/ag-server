# ag-server

Server und Einrichtungsassistent für eine Schul-AG mit Linux-Laptops. Alles ist
als Code beschrieben (Ansible) und lässt sich auf einem leeren Rechner neu
aufbauen. Die Konfiguration der Laptops liegt im Schwester-Repo `ag-laptops`.

## Was der Server macht

| Dienst | Zweck | Adresse |
|---|---|---|
| dnsmasq | DNS für `ag.internal`, auf Wunsch auch DHCP | Port 53 |
| apt-cacher-ng | Pakete nur einmal aus dem Internet laden | Port 3142 |
| Forgejo | Git-Server für die AG und für die Laptop-Konfiguration | `http://ag-server.ag.internal:3000` |
| Samba | Austauschordner, löscht Dateien nach 30 Tagen | `smb://ag-server.ag.internal/austausch` |
| MeshCentral | Fernwartung, Desktop nur mit Zustimmung am Laptop | `https://mesh.ag.internal` |
| SFTP-Ablage | Laptop-Images für Clonezilla | Konto `clonezilla` |

Die Laptops holen sich ihre Konfiguration alle 30 Minuten selbst
(`ansible-pull`). Der Server muss sie dafür nicht erreichen.

## Voraussetzungen

- Admin-Laptop mit Linux Mint 22 oder 27, Benutzer mit sudo-Recht
- entweder ein Proxmox-Host (ab Version 9) oder ein Rechner mit frischem
  Debian 13 und fester Adresse
- eigenes Netz mit Internetzugang, zum Beispiel an einer FritzBox
- ein Passwortmanager für die Passwörter, die unterwegs entstehen

## Einrichten

Auf dem Admin-Laptop, als normaler Benutzer:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/DEIN-NAME/ag-server/v1.0/setup.sh)"
```

Der Assistent geht diese Teile durch und fragt dazwischen, ob es weitergehen
soll:

1. Werte abfragen, Konfiguration und verschlüsselten Vault schreiben
2. Server anlegen und einrichten
3. Repos ins neue Forgejo pushen, Laptops konfigurieren
4. Mesh-ID aus MeshCentral eintragen
5. den Admin-Laptop selbst einrichten
6. Schüler-Laptop aufnehmen, für jeden Laptop einmal

Später startet man ihn mit `bash ~/ag/ag-server/setup.sh` und wählt den Teil im
Menü.

**DHCP:** Es darf nur einen DHCP-Server im Netz geben. Am einfachsten verteilt
ag-server die Adressen, und DHCP in der FritzBox wird ausgeschaltet. Die andere
Variante (FritzBox verteilt, ag-server ist nur DNS-Server) ist vorgesehen, aber
noch nicht getestet.

## Diese Dinge sichern

- das Vault-Passwort (`~/.ag-vault-pass`)
- die Passphrase und den Schlüssel `~/.ssh/ag_admin`
- den privaten Veyon-Schlüssel `~/ag/geheim/veyon_lehrer_privat.pem`

## Aufbau des Repos

- `setup.sh`: Einrichtungsassistent
- `site.yml`: Playbook für den Server, Rollen unter `roles/`
- `inventories/beispiel/`: Vorlage für eine Umgebung
- `inventories/aktiv`: Link auf die benutzte Umgebung. Er ist nicht im Git und
  muss nach einem frischen Klon neu angelegt werden, zum Beispiel mit
  `ln -s schule inventories/aktiv`.
- `werkzeuge/`: Server-VM anlegen, Export der öffentlichen Fassung

Änderungen am Server spielt man vom Admin-Laptop aus ein:

```bash
cd ~/ag/ag-server
ansible-playbook site.yml
```

## Datenschutz

Mit Veyon sieht die Lehrkraft die Bildschirme der Laptops, ohne dass dort eine
Abfrage erscheint. Kinder und Eltern müssen das vorher wissen. In Forgejo gibt
es nur Pseudonyme (`rob01`, `rob02` und so weiter), die Zuordnung gehört auf
Papier.

## Lizenz

MIT, siehe `LICENSE`.
