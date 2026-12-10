#!/bin/bash
set -euo pipefail

# Staging-DB mit einem PSEUDONYMISIERTEN Klon der Prod-DB neu befüllen.
#
# Seit 12/2026 landen auf Staging keine Klarnamen mehr: Nachnamen, Geburtstage
# (Tag und Monat), Mailadressen, Schiri-Adressen, Telefonnummern und Freitexte
# werden direkt nach dem Restore ersetzt, Dokumente durch Platzhalter. Was im
# Einzelnen passiert, steht im API-Repo unter lib/staging/. Benutzerkonten
# (users) bleiben unverändert; nach Schritt 4 sind das nur noch die
# administrativen Konten (Admin/SBK/RSK/Ansetzer) und die Demo-Konten.
# Geschützt bleibt das Zweitsystem zusätzlich durch Basic Auth + noindex;
# ausgehende Mails fängt Mailpit ab.
#
# Da der Klon echte Prod-Passwörter einspielt, die man nicht kennt, legt
# Schritt 5 die kuratierten Demo-Konten (ein Login je Rolle, bekanntes
# Passwort) neu an, damit sich beliebige Rollen testen lassen.
#
# Ablauf:
#   1. pg_dump aus dem Prod-Postgres (read-only auf Prod)
#   2. Schema verwerfen, Restore in den isolierten Staging-Postgres,
#      db:migrate (falls staging Prod voraus ist), alte Staging-Dateien und
#      den Staging-Redis leeren
#   3. Pseudonymisieren (staging:pseudonymize). Scheitert der Schritt, leert
#      der EXIT-trap die Staging-DB, damit kein Klartext-Klon stehen bleibt.
#   4. Reine VM-/TM-/Schiedsrichter-Konten entfernen
#      (staging:prune_limited_users)
#   5. Demo-/Test-Benutzer je Rolle anlegen (staging:seed_demo_users); die
#      Passwörter kommen aus der gitignorierten .env (siehe env_value unten)
#   6. Dateien: Staging-Storage leeren, nur Logos/Banner/Vorlagen von Prod
#      kopieren (staging:storage_keep_list), für alle übrigen Dateien
#      Platzhalter schreiben (staging:storage_placeholders). Anzahl und
#      Prüfstatus der Lizenzdokumente bleiben so gleich, der Inhalt nicht.
#   7. Staging-Redis leeren (Tabellen, Scorer usw. hielten sonst die alten
#      Namen bis zu ihrem Ablauf)
#
# VORAUSSETZUNG: Die Tasks aus Schritt 3 und 6 kommen aus dem API-Repo. Der
# Staging-Container muss einen Stand laufen haben, der sie kennt (seit
# api#1039). Sonst bricht Schritt 3 ab und der trap leert die Staging-DB.
#
# Auf dem Prod-Server ausführen:
#   /opt/saisonmanager/saisonmanager-docker/scripts/staging-db-refresh.sh
#
# ACHTUNG: Schritt 2 verwirft den aktuellen Staging-DB-Inhalt vollständig,
# Schritt 6 alle Dateien im Staging-Storage.

DOCKER_DIR="/opt/saisonmanager/saisonmanager-docker"
COMPOSE="docker compose \
  -f $DOCKER_DIR/docker-compose.yml \
  -f $DOCKER_DIR/docker-compose.prod.yml \
  -f $DOCKER_DIR/docker-compose.staging.yml"

PROD_PG="saisonmanager_postgres"
STAGING_PG="saisonmanager_postgres_staging"
PROD_API="saisonmanager_rails_api"
STAGING_API="saisonmanager_rails_api_staging"
STAGING_REDIS="saisonmanager_redis_staging"
STORAGE_DIR="/app/storage"
DB="saisonmanager"
ENV_FILE="$DOCKER_DIR/.env"

# Passwörter der Demo-Konten (Schritt 4). Die Werte gehören NICHT ins Repo (es
# ist öffentlich) und stehen daher in der gitignorierten .env:
#   STAGING_USER_PASSWORD=...    gemeinsames Passwort aller demo_*-Konten
#   STAGING_ADMIN_PASSWORD=...   abweichendes Passwort nur für demo_admin
# Beide sind Pflicht: Der Rake-Task kennt seit api#913 keinen Standardwert mehr
# und bricht ohne sie ab. Geprüft wird hier VOR Schritt 1, denn in Schritt 4
# wären die Staging-DB schon ersetzt und die Konten schon gelöscht, und .dev
# stünde ohne ein einziges demo_*-Konto da.
# Gelesen wird gezielt Zeile für Zeile, statt die .env zu sourcen: so landen
# keine unbeteiligten Secrets in der Umgebung dieses Skripts.
env_value() {
  local key="$1"
  [ -f "$ENV_FILE" ] || return 0
  sed -n "s/^[[:space:]]*${key}=//p" "$ENV_FILE" | tail -n1 | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/"
}

STAGING_USER_PASSWORD="$(env_value STAGING_USER_PASSWORD)"
STAGING_ADMIN_PASSWORD="$(env_value STAGING_ADMIN_PASSWORD)"
for key in STAGING_USER_PASSWORD STAGING_ADMIN_PASSWORD; do
  if [ -z "${!key}" ]; then
    echo "ABBRUCH: $key fehlt in $ENV_FILE. Es wurde nichts verändert." >&2
    exit 1
  fi
done

# Der Dump enthält echte personenbezogene Daten (ein Volldump der Prod-DB).
# mktemp legt ihn mit 0600 an; per Umleitung unter der Standard-Umask (auf dem
# Server 0644) wäre er bis 12/2026 für jedes lokale Konto lesbar gewesen. Die
# umask deckt zusätzlich alles ab, was dieses Skript sonst anlegt.
umask 077
DUMP="$(mktemp /tmp/sm_prod_dump_XXXXXX.sql.gz)"
KEEP_LIST="$(mktemp /tmp/sm_storage_keep_XXXXXX.txt)"

# Zwischen Restore (Schritt 2) und Pseudonymisierung (Schritt 3) liegt auf
# Staging ein Klartext-Klon. Endet das Skript in diesem Fenster (Fehler,
# Abbruch, Strg-C), wird die Staging-DB geleert: lieber ein kaputtes .dev bis
# zum nächsten Lauf als echte Daten ohne Pseudonymisierung.
RESTORED=0
PSEUDONYMIZED=0
#
# set +e und Leeren VOR jeder Ausgabe: Reißt die SSH-Verbindung ab, schlägt
# schon ein echo auf stderr fehl, und mit set -e endete der trap genau dort,
# ohne die DB zu leeren. Ausgaben daher alle mit "|| true".
wipe_staging_db() {
  docker exec "$STAGING_PG" psql -q -U "$DB" -d "$DB" -c \
    "DROP SCHEMA public CASCADE; CREATE SCHEMA public;" >/dev/null 2>&1
}
cleanup() {
  set +e
  rm -f "$DUMP" "$KEEP_LIST"
  if [ "$RESTORED" = 1 ] && [ "$PSEUDONYMIZED" = 0 ]; then
    if wipe_staging_db; then
      echo "!!! Pseudonymisierung nicht abgeschlossen: Staging-DB wurde geleert." >&2 || true
    else
      echo "!!! Pseudonymisierung nicht abgeschlossen UND Leeren fehlgeschlagen." \
           "Staging-DB SOFORT von Hand leeren." >&2 || true
    fi
  fi
  # Der Cache kann Namen aus dem Klartext-Fenster halten (Schritt 2 bis 3).
  docker exec "$STAGING_REDIS" redis-cli flushall >/dev/null 2>&1 || true
}

# Bei JEDEM Abbruch aufräumen, nicht nur im Erfolgsfall (set -e würde sonst den
# Dump auf der Platte lassen). Direkt nach mktemp, damit es keinen Moment gibt,
# in dem die Datei existiert, aber kein trap sie aufräumt.
trap cleanup EXIT
trap 'exit 130' INT TERM
trap 'exit 129' HUP

echo "==> 1/7  Prod-Dump erstellen ($DUMP)"
docker exec "$PROD_PG" pg_dump -U "$DB" --no-owner --no-privileges --clean --if-exists "$DB" \
  | gzip > "$DUMP"

echo "==> 2/7  Restore in Staging-Postgres, alte Dateien und Cache leeren"
RESTORED=1
# Verbindungen kappen, Schema komplett verwerfen (sonst blieben Tabellen, die
# es nur auf Staging gibt, samt Inhalt aus dem letzten Klon stehen), dann
# Dump einspielen.
docker exec "$STAGING_PG" psql -U "$DB" -d postgres -c \
  "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname='$DB' AND pid <> pg_backend_pid();" || true
wipe_staging_db
gunzip -c "$DUMP" | docker exec -i "$STAGING_PG" psql -q -v ON_ERROR_STOP=1 -U "$DB" -d "$DB" >/dev/null
# Ist staging der Produktion voraus, fehlen dem Klon dessen Migrationen.
$COMPOSE run --rm -T -e RAILS_ENV=production rails-api-staging \
  bundle exec rails db:migrate </dev/null
# Alte Dateien sofort weg, nicht erst in Schritt 6: Bis 12/2026 lagen hier
# vollständige Kopien aller Prod-Dokumente (Atteste, Scans), und scheitert ein
# späterer Schritt, sollen sie nicht stehen bleiben.
docker exec "$STAGING_API" sh -c "find '$STORAGE_DIR' -mindepth 1 -delete"
docker exec "$STAGING_REDIS" redis-cli flushall

echo "==> 3/7  Pseudonymisieren"
$COMPOSE run --rm -T -e RAILS_ENV=production rails-api-staging \
  bundle exec rails staging:pseudonymize </dev/null
PSEUDONYMIZED=1

echo "==> 4/7  Reine VM-/TM-/Schiedsrichter-Konten entfernen"
$COMPOSE run --rm -T -e RAILS_ENV=production rails-api-staging \
  bundle exec rails staging:prune_limited_users </dev/null

echo "==> 5/7  Demo-/Test-Benutzer je Rolle anlegen"
$COMPOSE run --rm -T -e RAILS_ENV=production \
  -e "STAGING_USER_PASSWORD=$STAGING_USER_PASSWORD" \
  -e "STAGING_ADMIN_PASSWORD=$STAGING_ADMIN_PASSWORD" \
  rails-api-staging \
  bundle exec rails staging:seed_demo_users </dev/null

echo "==> 6/7  Dateien: Logos/Banner/Vorlagen kopieren, Rest als Platzhalter"
# Der DB-Klon bringt nur die active_storage_blobs-/-attachments-Records mit,
# nicht die Dateien. Beide Umgebungen speichern als :local-Disk unter
# $STORAGE_DIR (geleert in Schritt 2).
# Die Liste kommt aus der (schon pseudonymisierten) Staging-DB; die Blob-Keys
# sind dieselben wie auf Prod. Nur Zeilen mit "KEEP " zählen, Rails-Logzeilen
# auf stdout fallen so heraus.
$COMPOSE run --rm -T -e RAILS_ENV=production rails-api-staging \
  bundle exec rails staging:storage_keep_list </dev/null \
  | sed -n 's/^KEEP //p' > "$KEEP_LIST"
echo "    Echte Dateien zu kopieren: $(wc -l < "$KEEP_LIST")"
# --ignore-failed-read: Fehlt eine dieser Dateien schon auf Prod, bricht der
# Lauf nicht ab. Platzhalter gibt es nur für die übrigen Blobs, die Datei
# fehlt dann wie auf Prod.
docker exec -i "$PROD_API" tar -C "$STORAGE_DIR" --ignore-failed-read -cf - -T - < "$KEEP_LIST" \
  | docker exec -i "$STAGING_API" tar -C "$STORAGE_DIR" -xf -
$COMPOSE run --rm -T -e RAILS_ENV=production rails-api-staging \
  bundle exec rails staging:storage_placeholders </dev/null
echo "    Storage-Dateien auf Staging: $(docker exec "$STAGING_API" sh -c "find $STORAGE_DIR -type f | wc -l")"

echo "==> 7/7  Staging-Cache leeren"
docker exec "$STAGING_REDIS" redis-cli flushall

# Dump- und Listen-Aufräumen übernimmt der EXIT-trap (oben).
echo "Staging-DB als pseudonymisierter Prod-Klon neu befüllt, reine VM/TM/Schiri-Konten entfernt, Demo-User angelegt, Dateien ersetzt, Cache geleert."
