#!/usr/bin/env bash

# Required parameters:
# @raycast.schemaVersion 1
# @raycast.title Teams: Video Call (Select Person + Tenant)
# @raycast.mode silent
# @raycast.packageName Teams
# @raycast.description Pick a person from a private CSV (or call the only match directly), then open a Teams video call
# @raycast.shellPath /usr/bin/env bash
# @raycast.argument1 { "type": "text", "placeholder": "Search (name or email)", "optional": true }

set -euo pipefail
umask 077

CSV_FILE="${TEAMS_PEOPLE_CSV:-$HOME/.config/raycast/teams-people.csv}"
QUERY="${1:-}"
OPEN_CMD="${TEAMS_CALL_OPEN_CMD:-/usr/bin/open}"
# Nix substitutes the pinned choose-gui binary for the placeholder.
CHOOSE_CMD="${TEAMS_CALL_CHOOSE_CMD:-@choose@}"
STATE_DIR="${TEAMS_CALL_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/raycast-teams-call}"
STATUS_FILE="$STATE_DIR/status"

private_directory_mode() {
  local directory="$1"
  [[ ! -L "$directory" && -d "$directory" ]] || return 1
  [[ "$(/usr/bin/stat -f '%Lp' "$directory" 2>/dev/null || true)" == 700 ]]
}

initialize_private_state() {
  local parent="${STATE_DIR%/*}"
  [[ "$parent" != "$STATE_DIR" ]] || return 1

  if [[ -L "$STATE_DIR" || ( -e "$STATE_DIR" && ! -d "$STATE_DIR" ) ]]; then
    return 1
  fi
  if [[ -d "$STATE_DIR" ]] && ! private_directory_mode "$STATE_DIR"; then
    return 1
  fi

  /bin/mkdir -p "$STATE_DIR"
  private_directory_mode "$STATE_DIR"
}

write_status() {
  local status="$1"
  local temporary="$STATE_DIR/.status.$$"

  printf '%s\n' "$status" > "$temporary"
  /bin/chmod 600 "$temporary"
  /bin/mv -f "$temporary" "$STATUS_FILE"
}

if ! initialize_private_state; then
  echo "Das Teams-Statusverzeichnis ist nicht privat (erwartet: Modus 700)." >&2
  echo "Bitte die Rechte bewusst manuell mit chmod 700 korrigieren." >&2
  exit 1
fi
write_status "Bereit"

CONFIG_DIR="${CSV_FILE%/*}"
if ! private_directory_mode "$CONFIG_DIR"; then
  write_status "Fehler"
  echo "Das Teams-Konfigurationsverzeichnis ist nicht privat (erwartet: Modus 700)." >&2
  echo "Bitte einmal ausführen: chmod 700 ~/.config/raycast" >&2
  exit 1
fi

# Percent-encodes byte by byte, so UTF-8 becomes valid %XX sequences in any
# caller locale. bash 3.2 (Raycast's /bin/bash) sign-extends bytes above 0x7F,
# hence the mask.
urlencode() {
  local LC_ALL=C
  local value="$1"
  local encoded=""
  local character
  local byte
  local i

  for ((i = 0; i < ${#value}; i++)); do
    character="${value:i:1}"
    case "$character" in
      [a-zA-Z0-9.~_-]) encoded+="$character" ;;
      *)
        printf -v byte '%d' "'$character"
        printf -v character '%%%02X' $(( byte & 255 ))
        encoded+="$character"
        ;;
    esac
  done

  printf '%s' "$encoded"
}

private_file_mode() {
  local file="$1"
  local mode=""

  # macOS only: GNU stat prints file system info for -f, so no fallback.
  mode="$(/usr/bin/stat -f '%Lp' "$file" 2>/dev/null || true)"

  [[ "$mode" == 600 ]]
}

if [[ -L "$CSV_FILE" || ! -f "$CSV_FILE" || ! -r "$CSV_FILE" ]]; then
  write_status "Fehler"
  echo "Die private Teams-Kontaktdatei fehlt oder ist nicht lesbar." >&2
  echo "Erwartet wird ~/.config/raycast/teams-people.csv." >&2
  exit 1
fi

if ! private_file_mode "$CSV_FILE"; then
  write_status "Fehler"
  echo "Die Teams-Kontaktdatei hat nicht den erwarteten Modus 600." >&2
  echo "Bitte einmal ausführen: chmod 600 ~/.config/raycast/teams-people.csv" >&2
  exit 1
fi

OWNER_UID="$(/usr/bin/stat -f '%u' "$CSV_FILE" 2>/dev/null || true)"
if [[ "$OWNER_UID" != "$(/usr/bin/id -u)" ]]; then
  write_status "Fehler"
  echo "Die Teams-Kontaktdatei gehört nicht dem aktuellen Benutzer." >&2
  exit 1
fi

WORK_DIR="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/raycast-teams-call.XXXXXX")"
/bin/chmod 700 "$WORK_DIR"
# Signals end the script with 128+signal; the EXIT trap then cleans up once.
trap '/bin/rm -rf "$WORK_DIR"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

CONTACTS_FILE="$WORK_DIR/contacts.tsv"
DISPLAY_FILE="$WORK_DIR/display.txt"

# The temporary files are private (0600 through umask). Personal data is never
# written to the shared /tmp log used by the previous implementation. Skipped
# rows are reported by line number only.
# The query goes through the environment: awk -v would interpret backslashes in it.
TEAMS_QUERY="$QUERY" awk '
  # Splits one CSV line into f[1..n]. A field may be double-quoted, with ""
  # for a literal quote, so "Doe, John" stays one name. Returns -1 when a
  # quote is never closed.
  function split_csv(line, f,    n, i, c, field, quoted) {
    n = 1
    field = ""
    quoted = 0
    for (i = 1; i <= length(line); i++) {
      c = substr(line, i, 1)
      if (quoted) {
        if (c != "\"") {
          field = field c
        } else if (substr(line, i + 1, 1) == "\"") {
          field = field c
          i++
        } else {
          quoted = 0
        }
      } else if (c == "\"") {
        quoted = 1
      } else if (c == ",") {
        f[n++] = field
        field = ""
      } else {
        field = field c
      }
    }
    f[n] = field
    return quoted ? -1 : n
  }
  function skip(line) {
    printf "teams-people.csv:%d: Zeile übersprungen (erwartet: name,email,tenantId)\n", line > "/dev/stderr"
  }
  # tolower() only knows ASCII in the C locale, which macOS gives GUI apps, so
  # "özlem" would not find "Özlem". Maps the usual capitals here by itself.
  function fold(text,    pairs, i, n) {
    n = split("Ä ä Ö ö Ü ü É é Č č Ć ć Đ đ Š š Ž ž", pairs, " ")
    for (i = 1; i < n; i += 2) gsub(pairs[i], pairs[i + 1], text)
    return tolower(text)
  }
  BEGIN { count = 0; query = fold(ENVIRON["TEAMS_QUERY"]) }
  $0 ~ /^[[:space:]]*(#|$)/ { next }
  {
    split("", fields)
    if (split_csv($0, fields) < 3) { skip(NR); next }
    name = fields[1]
    email = fields[2]
    tenant = fields[3]
    gsub(/^[[:space:]]+|[[:space:]]+$/, "", name)
    gsub(/^[[:space:]]+|[[:space:]]+$/, "", email)
    gsub(/^[[:space:]]+|[[:space:]]+$/, "", tenant)
    gsub(/[\t\r\n]/, " ", name)
    gsub(/[\t\r\n]/, "", email)
    gsub(/[\t\r\n]/, "", tenant)
    # The documented column names may be kept as a header line.
    if (tolower(name) == "name" && tolower(email) == "email" && tolower(tenant) == "tenantid") next
    if (name == "" || tenant == "" || email !~ /^[^@[:space:]]+@[^@[:space:]]+$/) { skip(NR); next }
    searchable = fold(name " " email)
    if (query == "" || index(searchable, query) > 0) {
      count++
      print count "\t" name " — " email "\t" name "\t" email "\t" tenant
    }
  }
' "$CSV_FILE" > "$CONTACTS_FILE"
/bin/chmod 600 "$CONTACTS_FILE"

MATCH_COUNT="$(awk 'END { print NR + 0 }' "$CONTACTS_FILE")"
if [[ "$MATCH_COUNT" -eq 0 ]]; then
  write_status "Fehler"
  echo "Keine passenden Teams-Kontakte gefunden." >&2
  exit 1
fi

# One row per match, numbered so typing the number filters to that row.
# A name that occurs more than once (the same person in two tenants) is shown
# with its e-mail address, so the rows can be told apart.
awk -F '\t' 'NR == FNR { n[$3]++; next } { printf "%-4s %s\n", $1, (n[$3] > 1 ? $2 : $3) }' \
  "$CONTACTS_FILE" "$CONTACTS_FILE" > "$DISPLAY_FILE"
/bin/chmod 600 "$DISPLAY_FILE"

if [[ "$MATCH_COUNT" -eq 1 ]]; then
  SELECTED_ID=1
else
  if [[ ! -x "$CHOOSE_CMD" ]]; then
    write_status "Fehler"
    echo "Die Auswahlanzeige (choose) ist nicht verfügbar." >&2
    exit 1
  fi

  # The picker reads the names from stdin, so no contact data ends up in
  # process args. It prints the 0-based index of the picked row, or -1 with
  # exit status 1 when cancelled (Esc, Cmd-Q or switching away).
  ROWS=$(( MATCH_COUNT < 12 ? MATCH_COUNT : 12 ))
  PICKED_INDEX="$("$CHOOSE_CMD" -i -a -n "$ROWS" -w 28 -s 20 -f "Helvetica Neue" \
    -c 0A84FF -b 3A3A3C -p "Wen anrufen? ↑↓ ⏎ oder ⌘1–9" < "$DISPLAY_FILE" || true)"
  SELECTED_ID=""
  if [[ "$PICKED_INDEX" =~ ^[0-9]+$ ]]; then
    SELECTED_ID=$(( PICKED_INDEX + 1 ))
  fi
fi

if [[ -z "$SELECTED_ID" ]]; then
  write_status "Abgebrochen"
  echo "Abgebrochen."
  exit 0
fi

SELECTED_ROW="$(awk -F '\t' -v selected="$SELECTED_ID" '$1 == selected { print; exit }' "$CONTACTS_FILE")"
if [[ -z "$SELECTED_ROW" ]]; then
  write_status "Fehler"
  echo "Ungültige Auswahl." >&2
  exit 1
fi

IFS=$'\t' read -r _ _ NAME EMAIL TENANT_ID <<< "$SELECTED_ROW"
if [[ -z "$NAME" || -z "$EMAIL" || -z "$TENANT_ID" ]]; then
  write_status "Fehler"
  echo "Ungültiger Kontakteintrag." >&2
  exit 1
fi

EMAIL_ENCODED="$(urlencode "$EMAIL")"
TENANT_ID_ENCODED="$(urlencode "$TENANT_ID")"
CALL_URL="msteams://teams.microsoft.com/l/call/0/0?users=${EMAIL_ENCODED}&withVideo=true&tenantId=${TENANT_ID_ENCODED}&source=raycast"

if [[ "${TEAMS_CALL_DRY_RUN:-0}" == "1" ]]; then
  echo "Teams-Videoanruf würde geöffnet."
else
  if [[ ! -x "$OPEN_CMD" ]]; then
    write_status "Fehler"
    echo "Das Werkzeug zum Öffnen des Teams-Links ist nicht verfügbar." >&2
    exit 1
  fi
  "$OPEN_CMD" "$CALL_URL"
  echo "Teams-Videoanruf wird geöffnet."
fi
write_status "Anruf gestartet"
