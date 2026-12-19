#!/usr/bin/env bash
# Prüft die Abhängigkeiten aller Fabric-Mods in den angegebenen Ordnern:
# liest fabric.mod.json jeder .jar (inklusive eingebetteter Jars in META-INF/jars),
# meldet fehlende Abhängigkeiten, falsche Versionen, Konflikte ("breaks") und
# Mods für die falsche Seite (Client/Server).
#
# Danach sucht es auf Modrinth nach neueren Versionen der Abhängigkeiten und
# nach Versionen, die die gefundenen Probleme beheben. Alle Änderungen werden
# erst SIMULIERT: Das Skript lädt die neuen Jars herunter, liest deren
# fabric.mod.json und prüft, ob danach noch alle Mods zueinander passen.
# Updates, die etwas kaputt machen würden, werden zurückgestellt.
#
# Aufruf:  dependency-checker.sh [ORDNER ...]          (Standard: /mods)
#
# Umgebungsvariablen:
#   MC_VERSION       Minecraft-Version                            (Standard: 26.3)
#   JAVA_VERSION     Java-Version des Servers                     (Standard: 25)
#   LOADER_VERSION   Fabric-Loader-Version, leer = nicht prüfen   (Standard: leer)
#   LOADER           Mod-Loader für die Modrinth-Suche            (Standard: fabric)
#   SIDE             server = Client-only-Mods melden,
#                    client = Server-only-Mods melden, any = aus  (Standard: server)
#   CHECK_OPTIONAL   true = auch empfohlene Mods ("recommends")   (Standard: false)
#   LOOKUP           false = gar nicht auf Modrinth suchen        (Standard: true)
#   UPDATE_SCOPE     Wonach auf Modrinth gesucht wird:            (Standard: deps)
#                      none     = nichts, nur prüfen
#                      problems = nur Versionen, die Probleme beheben
#                      deps     = zusätzlich neue Versionen aller Mods, von
#                                 denen andere Mods abhängen (Bibliotheken)
#                      all      = zusätzlich neue Versionen aller Mods
#   MODE             check  = nur anzeigen und simulieren,
#                    update = Plan anwenden (alte Jars ins Backup)  (Standard: check)
#                    (install wird wie update behandelt)
#   ALLOW_BETA       true = auch Beta/Alpha verwenden             (Standard: false)
#   ALLOW_DOWNGRADE  true = ältere Version erlaubt, wenn nötig    (Standard: false)
#   MAX_ROUNDS       Runden zum Auflösen neuer Abhängigkeiten     (Standard: 5)
#   MAX_CANDIDATES   geprüfte Versionen pro Mod und Projekt       (Standard: 8)
#   INSTALL_DIR      Ziel für neu hinzukommende Mods (Standard: erster Ordner)
#   BACKUP_DIR       Ziel für ersetzte Jars bei MODE=update       (Standard: /backup)
#   FORCE            true = Plan auch anwenden, wenn er neue Probleme
#                    verursachen würde                            (Standard: false)
#   MODRINTH_API     API-Adresse (nur zum Testen ändern)
#
# Rückgabewert: 0 = alles in Ordnung, 1 = Probleme gefunden (bei MODE=update:
# Zustand nach dem Anwenden)

set -uo pipefail

MC_VERSION="${MC_VERSION:-26.3}"
JAVA_VERSION="${JAVA_VERSION:-25}"
LOADER_VERSION="${LOADER_VERSION:-}"
LOADER="${LOADER:-fabric}"
SIDE="${SIDE:-server}"
CHECK_OPTIONAL="${CHECK_OPTIONAL:-false}"
LOOKUP="${LOOKUP:-true}"
UPDATE_SCOPE="${UPDATE_SCOPE:-deps}"
MODE="${MODE:-check}"
[ "$MODE" = install ] && MODE=update
ALLOW_BETA="${ALLOW_BETA:-false}"
ALLOW_DOWNGRADE="${ALLOW_DOWNGRADE:-false}"
MAX_ROUNDS="${MAX_ROUNDS:-5}"
MAX_CANDIDATES="${MAX_CANDIDATES:-8}"
BACKUP_DIR="${BACKUP_DIR:-/backup}"
FORCE="${FORCE:-false}"
API="${MODRINTH_API:-https://api.modrinth.com/v2}"
UA="dependency-checker/2.0 (SMP server maintenance)"

DIRS=("$@")
[ ${#DIRS[@]} -eq 0 ] && DIRS=("/mods")
INSTALL_DIR="${INSTALL_DIR:-${DIRS[0]}}"

case "$UPDATE_SCOPE" in none|problems|deps|all) ;; *)
  echo "UPDATE_SCOPE muss none, problems, deps oder all sein." >&2; exit 2 ;; esac
case "$MODE" in check|update) ;; *)
  echo "MODE muss check oder update sein." >&2; exit 2 ;; esac
[ "$LOOKUP" != true ] && UPDATE_SCOPE=none

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/cache" "$TMP/dl" "$TMP/meta" "$TMP/x"
BASE="$TMP/base.jsonl"     # eine Zeile pro gefundener Mod (auch eingebettete)
SIM="$TMP/sim.jsonl"       # derselbe Bestand nach dem geplanten Update
BUILTIN_IDS=" minecraft java fabricloader fabric-loader mixinextras "

is_builtin() { [[ "$BUILTIN_IDS" == *" $1 "* ]]; }
sha1_of() { sha1sum "$1" | cut -d' ' -f1; }

# --- 1. Metadaten einsammeln ------------------------------------------------
# $1 Jar, $2 Anzeigename, $3 Tiefe, $4 top (true/false), $5 oberste Jar, $6 Ausgabedatei
read_jar() {
  local jar="$1" label="$2" depth="$3" top="$4" topjar="$5" out="$6" raw nested inner nj i=0
  raw=$(unzip -p "$jar" fabric.mod.json 2>/dev/null) || return 0
  [ -z "$raw" ] && return 0
  # Steuerzeichen (z. B. Zeilenumbrüche in Strings) entfernen, die jq stören
  raw=$(tr -d '\000-\010\013\014\016-\037' <<<"$raw")
  if ! jq -e . >/dev/null 2>&1 <<<"$raw"; then
    echo "$label  (fabric.mod.json nicht lesbar)" >> "$out.unreadable"
    return 0
  fi
  jq -c --arg src "$label" --argjson top "$top" --arg jar "$topjar" '{
      id, version: ((.version // "?") | tostring), name: (.name // .id),
      env: (.environment // "*"),
      depends: (.depends // {}), breaks: (.breaks // {}),
      recommends: (.recommends // {}), provides: (.provides // []),
      src: $src, top: $top, jar: $jar }' <<<"$raw" >> "$out"

  [ "$depth" -ge 3 ] && return 0
  nested=$(jq -r '.jars[]?.file // empty' <<<"$raw")
  while IFS= read -r inner; do
    [ -z "$inner" ] && continue
    i=$((i+1))
    nj="$TMP/x/n_${depth}_${i}_${RANDOM}${RANDOM}.jar"
    unzip -p "$jar" "$inner" > "$nj" 2>/dev/null || continue
    read_jar "$nj" "$label > $(basename "$inner")" $((depth+1)) false "$topjar" "$out"
  done <<<"$nested"
}

# Metadaten einer heruntergeladenen Jar (einmal einlesen, dann aus dem Cache)
meta_of() {
  local jar="$1" f
  f="$TMP/meta/$(sha1_of "$jar").jsonl"
  if [ ! -e "$f" ]; then
    : > "$f"
    read_jar "$jar" "$(basename "$jar")" 0 true "$jar" "$f"
  fi
  echo "$f"
}

collect() {  # $1 = Ausgabedatei
  local out="$1" dir f
  : > "$out"; rm -f "$out.unreadable"
  N_JARS=0
  for dir in "${DIRS[@]}"; do
    if [ ! -d "$dir" ]; then
      echo "WARNUNG: Ordner $dir existiert nicht, übersprungen." >&2
      continue
    fi
    shopt -s nullglob
    for f in "$dir"/*.jar; do
      N_JARS=$((N_JARS+1))
      read_jar "$f" "$(basename "$f")" 0 true "$f" "$out"
    done
    shopt -u nullglob
  done
}

# --- 2. Versionsprüfung (Fabric-Versionsangaben) ----------------------------
strip_build() { local v="${1%%+*}"; echo "${v#v}"; }

# Zwei Werte vergleichen: Zahlen numerisch, sonst wie sort -V
cmp_part() {
  local x="$1" y="$2"
  [ "$x" = "$y" ] && { echo 0; return; }
  if [[ "$x" =~ ^[0-9]+$ && "$y" =~ ^[0-9]+$ ]]; then
    if [ $((10#$x)) -lt $((10#$y)) ]; then echo -1; elif [ $((10#$x)) -gt $((10#$y)) ]; then echo 1; else echo 0; fi
    return
  fi
  if [ "$(printf '%s\n%s\n' "$x" "$y" | sort -V | head -1)" = "$x" ]; then echo -1; else echo 1; fi
}

# Gibt -1, 0 oder 1 aus (a < b, a = b, a > b), nach SemVer-Regeln:
# Build-Info (+...) zählt nicht, 1.0 = 1.0.0, Vorabversion (1.0-rc) < Release (1.0),
# "1.0-" ist die kleinstmögliche Vorabversion von 1.0
vercmp() {
  local a b ac bc ap="" bp="" i n c
  a=$(strip_build "$1"); b=$(strip_build "$2")
  [ "$a" = "$b" ] && { echo 0; return; }
  ac="${a%%-*}"; bc="${b%%-*}"
  [[ "$a" == *-* ]] && ap="-${a#*-}"
  [[ "$b" == *-* ]] && bp="-${b#*-}"
  local -a x y
  IFS=. read -ra x <<<"$ac"; IFS=. read -ra y <<<"$bc"
  n=${#x[@]}; [ ${#y[@]} -gt "$n" ] && n=${#y[@]}
  for ((i=0; i<n; i++)); do
    c=$(cmp_part "${x[$i]:-0}" "${y[$i]:-0}")
    [ "$c" != 0 ] && { echo "$c"; return; }
  done
  # Gleicher Kern: Release > Vorabversion
  if [ "$ap" = "$bp" ]; then echo 0
  elif [ -z "$ap" ]; then echo 1
  elif [ -z "$bp" ]; then echo -1
  else cmp_part "${ap#-}" "${bp#-}"
  fi
}

# Nächste Version: $1 = Version, $2 = Stelle (0 = Major, 1 = Minor)
bump() {
  local IFS=. parts; read -ra parts <<<"$(strip_build "$1")"
  local idx="$2"
  while [ ${#parts[@]} -le "$idx" ]; do parts+=(0); done
  parts[$idx]=$(( ${parts[$idx]//[^0-9]/} + 1 ))
  local out="${parts[0]}" k
  for ((k=1; k<=idx; k++)); do out+=".${parts[$k]}"; done
  echo "$out"
}

# Ein einzelnes Kriterium wie ">=1.2", "~3.1", "1.20.x", "*"
check_one() {
  local have="$1" pred="$2" op="" ver="$2"
  [ -z "$pred" ] || [ "$pred" = "*" ] && return 0
  [ "$have" = "*" ] || [ "$have" = "?" ] || [[ "$have" == *'$'* ]] && return 0
  if [[ "$pred" =~ ^(\>=|\<=|\>|\<|=|~|\^)?(.*)$ ]]; then op="${BASH_REMATCH[1]}"; ver="${BASH_REMATCH[2]}"; fi
  ver=$(strip_build "$ver")   # "+26.x" ist nur Build-Info, kein Platzhalter
  # Platzhalter wie 1.20.x oder 1.20.* = Präfix-Vergleich
  if [[ "$ver" =~ ^(.*)\.[xX*]$ ]]; then
    local prefix="${BASH_REMATCH[1]}"
    [[ "$(strip_build "$have")" == "$prefix" || "$(strip_build "$have")" == "$prefix."* ]] && return 0 || return 1
  fi
  local c; c=$(vercmp "$have" "$ver")
  case "$op" in
    ">=") [ "$c" -ge 0 ] ;;
    "<=") [ "$c" -le 0 ] ;;
    ">")  [ "$c" -gt 0 ] ;;
    "<")  [ "$c" -lt 0 ] ;;
    "~")  [ "$c" -ge 0 ] && [ "$(vercmp "$have" "$(bump "$ver" 1)")" -lt 0 ] ;;
    "^")  [ "$c" -ge 0 ] && [ "$(vercmp "$have" "$(bump "$ver" 0)")" -lt 0 ] ;;
    *)    [ "$c" -eq 0 ] ;;
  esac
}

# Kriterium als JSON: String (Leerzeichen = UND) oder Array (= ODER)
satisfies() {
  local -; set -f   # "*" nicht als Dateimuster auflösen
  local have="$1" json="$2" alt tok ok alts
  if [[ "$json" =~ ^\"([^\"\\]*)\"$ ]]; then alts="${BASH_REMATCH[1]}"
  else alts=$(jq -r 'if type == "array" then .[] else . end' <<<"$json"); fi
  while IFS= read -r alt; do
    ok=0
    for tok in $alt; do check_one "$have" "$tok" || { ok=1; break; }; done
    [ "$ok" -eq 0 ] && return 0
  done <<<"$alts"
  return 1
}

pretty() {
  if [[ "$1" =~ ^\"([^\"\\]*)\"$ ]]; then echo "${BASH_REMATCH[1]}"
  else jq -r 'if type == "array" then join(" oder ") else . end' <<<"$1"; fi
}

# --- 3. Auswerten ------------------------------------------------------------
# Liest eine Bestandsdatei und füllt die Ergebnis-Arrays.
analyze() {
  local f="$1" id ver src jar kind name dep pred wrong
  unset HAVE HAVE_SRC HAVE_JAR REQS FIX_MISSING FIX_WRONG FIX_CONFLICT
  declare -gA HAVE=() HAVE_SRC=() HAVE_JAR=() REQS=()
  declare -gA FIX_MISSING=() FIX_WRONG=() FIX_CONFLICT=()
  MISSING=(); WRONGVER=(); CONFLICT=(); WRONGSIDE=(); OPTIONAL=()

  while IFS=$'\t' read -r id ver src jar; do
    [ -z "$id" ] && continue
    # Bei mehreren Kopien die höhere Version behalten
    if [ -z "${HAVE[$id]+x}" ] || [ "$(printf '%s\n%s\n' "${HAVE[$id]}" "$ver" | sort -V | tail -1)" = "$ver" ]; then
      HAVE[$id]="$ver"; HAVE_SRC[$id]="$src"; HAVE_JAR[$id]="$jar"
    fi
  done < <(jq -r '[.id, .version, .src, .jar] , (.provides[] as $p | [$p, .version, .src, .jar]) | @tsv' "$f")

  HAVE[minecraft]="$MC_VERSION"; HAVE_SRC[minecraft]="Minecraft"
  HAVE[java]="$JAVA_VERSION";    HAVE_SRC[java]="Java"
  HAVE[fabricloader]="${LOADER_VERSION:-*}"; HAVE_SRC[fabricloader]="Fabric Loader"
  HAVE[fabric-loader]="${HAVE[fabricloader]}"; HAVE_SRC[fabric-loader]="Fabric Loader"
  # Der Fabric Loader bringt MixinExtras selbst in aktueller Version mit
  HAVE[mixinextras]="*"; HAVE_SRC[mixinextras]="Fabric Loader"

  while IFS=$'\t' read -r kind id name src jar dep pred; do
    [ -z "$kind" ] && continue
    case "$kind" in
      depends|breaks) REQS[$dep]+="$kind"$'\t'"$name"$'\t'"$jar"$'\t'"$pred"$'\n' ;;
    esac
    case "$kind" in
      depends|recommends)
        if [ -z "${HAVE[$dep]+x}" ]; then
          if [ "$kind" = depends ]; then
            MISSING+=("$name ($src) braucht: $dep $(pretty "$pred")")
            FIX_MISSING[$dep]=1
          else
            OPTIONAL+=("$name empfiehlt: $dep $(pretty "$pred")")
          fi
        elif ! satisfies "${HAVE[$dep]}" "$pred"; then
          if [ "$kind" = depends ]; then
            WRONGVER+=("$name braucht $dep $(pretty "$pred"), installiert: ${HAVE[$dep]} (${HAVE_SRC[$dep]})")
            FIX_WRONG[$dep]+="$jar"$'\n'
          fi
        fi ;;
      breaks)
        if [ -n "${HAVE[$dep]+x}" ] && satisfies "${HAVE[$dep]}" "$pred"; then
          CONFLICT+=("$name verträgt sich nicht mit $dep ${HAVE[$dep]} (${HAVE_SRC[$dep]})")
          FIX_CONFLICT[$dep]+="$jar"$'\n'
        fi ;;
    esac
  done < <(jq -r --arg opt "$CHECK_OPTIONAL" '
      . as $m
      | ( ($m.depends | to_entries[] | ["depends", $m.id, $m.name, $m.src, $m.jar, .key, (.value | tojson)]),
          ($m.breaks  | to_entries[] | ["breaks",  $m.id, $m.name, $m.src, $m.jar, .key, (.value | tojson)]),
          (if $opt == "true" then ($m.recommends | to_entries[] | ["recommends", $m.id, $m.name, $m.src, $m.jar, .key, (.value | tojson)]) else empty end)
        ) | @tsv' "$f")

  # Falsche Seite: nur oberste Mods, eingebettete erben die Seite der Hauptmod
  if [ "$SIDE" = server ] || [ "$SIDE" = client ]; then
    wrong="client"; [ "$SIDE" = client ] && wrong="server"
    while IFS=$'\t' read -r name src; do
      [ -n "$name" ] && WRONGSIDE+=("$name ($src) ist nur für den ${wrong^}")
    done < <(jq -r --arg w "$wrong" 'select(.top and .env == $w) | [.name, .src] | @tsv' "$f")
  fi

  NPROB=$(( ${#MISSING[@]} + ${#WRONGVER[@]} + ${#CONFLICT[@]} ))
}

print_section() {  # $1 = Titel, Rest = Zeilen
  local title="$1"; shift
  [ $# -eq 0 ] && return
  echo "== $title =="
  printf '%s\n' "$@" | sort -fu | sed 's/^/  /'
  echo
}

print_problems() {  # $1 = Präfix für Überschriften
  local p="$1"
  print_section "${p}Fehlende Abhängigkeiten (${#MISSING[@]})" "${MISSING[@]+"${MISSING[@]}"}"
  print_section "${p}Falsche Version (${#WRONGVER[@]})"        "${WRONGVER[@]+"${WRONGVER[@]}"}"
  print_section "${p}Konflikte (${#CONFLICT[@]})"              "${CONFLICT[@]+"${CONFLICT[@]}"}"
}

problem_lines() { printf '%s\n' "${MISSING[@]+"${MISSING[@]}"}" "${WRONGVER[@]+"${WRONGVER[@]}"}" "${CONFLICT[@]+"${CONFLICT[@]}"}" | sed '/^$/d' | sort -u; }

# --- 4. Modrinth ---------------------------------------------------------------
uri() { jq -rn --arg s "$1" '$s | @uri'; }

mr() {  # GET mit Cache; leere Ausgabe bei Fehler
  local url="$API$1" f
  f="$TMP/cache/$(printf '%s' "$url" | sha1sum | cut -c1-40)"
  if [ ! -e "$f" ]; then
    curl -sS --fail --retry 2 -m 30 -H "User-Agent: $UA" "$url" > "$f" 2>/dev/null || : > "$f"
  fi
  cat "$f"
}

# Versionen eines Projekts für MC_VERSION/LOADER, neueste zuerst, eine JSON-Zeile je Version
versions_of() {
  mr "/project/$1/version?loaders=$(uri "[\"$LOADER\"]")&game_versions=$(uri "[\"$MC_VERSION\"]")" \
    | jq -c --argjson beta "$ALLOW_BETA" --argjson max "$MAX_CANDIDATES" '
        if type == "array" then . else [] end
        | (if $beta then . else map(select(.version_type == "release")) end) | .[:$max][]' 2>/dev/null
}

primary_file() { jq -c '(.files | map(select(.primary)) | first) // .files[0]' <<<"$1"; }

# Lädt die Hauptdatei einer Version (geprüft per SHA1) und gibt den Pfad aus
fetch_version() {
  local finfo url name sha dest
  finfo=$(primary_file "$1"); url=$(jq -r '.url' <<<"$finfo")
  name=$(jq -r '.filename' <<<"$finfo"); sha=$(jq -r '.hashes.sha1' <<<"$finfo")
  dest="$TMP/dl/$sha/$name"
  [ -s "$dest" ] && { echo "$dest"; return 0; }
  mkdir -p "$TMP/dl/$sha"
  curl -sS --fail --retry 3 -m 120 -L -H "User-Agent: $UA" -o "$dest.part" "$url" 2>/dev/null || { rm -f "$dest.part"; return 1; }
  [ "$(sha1_of "$dest.part")" = "$sha" ] || { rm -f "$dest.part"; return 1; }
  mv "$dest.part" "$dest"; echo "$dest"
}

project_of_jar() { mr "/version_file/$(sha1_of "$1")?algorithm=sha1" | jq -r '.project_id // empty' 2>/dev/null; }

# Mögliche Modrinth-Projekte für eine Mod-ID (der Treffer wird später an der
# fabric.mod.json der heruntergeladenen Jar überprüft)
projects_for_id() {
  local dep="$1" facets
  {
    # Module der Fabric API (fabric-xyz-api-v1 usw.) stecken alle in "fabric-api"
    if [ "$dep" = fabric-api-base ] || [[ "$dep" =~ ^fabric-.*-v[0-9]+$ ]]; then echo fabric-api; fi
    mr "/project/$(uri "$dep")" | jq -r '.id // empty' 2>/dev/null
    facets="[[\"categories:$LOADER\"],[\"versions:$MC_VERSION\"],[\"project_type:mod\"]]"
    mr "/search?query=$(uri "$dep")&limit=5&facets=$(uri "$facets")" | jq -r '.hits[]?.project_id' 2>/dev/null
  } | awk 'NF && !seen[$0]++'
}

ver_in_meta() { jq -r --arg d "$2" 'select(.id == $d or (.provides | index($d))) | .version' "$1" | head -1; }
main_id_of() { jq -r --arg j "$2" 'select(.top and .jar == $j) | .id' "$1" | head -1; }

# Passt eine Kandidaten-Jar zu Minecraft/Java/Loader?
candidate_ok() {
  local meta="$1" dep pred
  while IFS=$'\t' read -r dep pred; do
    [ -z "$dep" ] && continue
    satisfies "${HAVE[$dep]}" "$pred" || return 1
  done < <(jq -r 'select(.top) | .depends | to_entries[]
                 | select(.key | IN("minecraft","java","fabricloader","fabric-loader"))
                 | [.key, (.value | tojson)] | @tsv' "$meta")
  return 0
}

# Erfüllt Version $2 von $1 alle "depends" und keine "breaks" der anderen Mods?
reqs_ok() {
  local dep="$1" ver="$2" kind name jar pred
  while IFS=$'\t' read -r kind name jar pred; do
    [ -z "$kind" ] && continue
    if [ "$kind" = depends ]; then satisfies "$ver" "$pred" || return 1
    else satisfies "$ver" "$pred" && return 1; fi
  done <<<"${REQS[$dep]:-}"
  return 0
}

# Sucht eine Version, die Mod-ID $1 liefert und alle Anforderungen erfüllt.
# $2 = installierte Version (leer, wenn sie fehlt), $3 = installierte Jar
choose_fix() {
  local dep="$1" curver="$2" curjar="$3" proj v jar meta ver cursha=""
  [ -n "$curjar" ] && [ -f "$curjar" ] && cursha=$(sha1_of "$curjar")
  { [ -n "$curjar" ] && [ -f "$curjar" ] && project_of_jar "$curjar"; projects_for_id "$dep"; } \
    | awk 'NF && !seen[$0]++' > "$TMP/projlist"
  while IFS= read -r proj; do
    while IFS= read -r v; do
      [ -z "$v" ] && continue
      [ -n "$cursha" ] && [ "$(primary_file "$v" | jq -r '.hashes.sha1')" = "$cursha" ] && continue
      jar=$(fetch_version "$v") || continue
      meta=$(meta_of "$jar")
      ver=$(ver_in_meta "$meta" "$dep"); [ -z "$ver" ] && continue
      candidate_ok "$meta" || continue
      if [ -n "$curver" ] && [ "$ALLOW_DOWNGRADE" != true ] && [ "$(vercmp "$ver" "$curver")" -lt 0 ]; then continue; fi
      reqs_ok "$dep" "$ver" || continue
      echo "$jar"; return 0
    done < <(versions_of "$proj")
  done < "$TMP/projlist"
  return 1
}

# Neueste Version einer installierten Jar, die neuer ist und zu den anderen
# Mods passt. $1 = Jar, $2 = Bestandsdatei
choose_update() {
  local cur="$1" f="$2" proj id curver cursha v jar meta ver
  proj=$(project_of_jar "$cur"); [ -z "$proj" ] && return 2
  id=$(main_id_of "$f" "$cur"); [ -z "$id" ] && return 1
  curver=$(ver_in_meta "$f" "$id")
  [ -f "$cur" ] && cursha=$(sha1_of "$cur") || cursha=""
  while IFS= read -r v; do
    [ -z "$v" ] && continue
    [ "$(primary_file "$v" | jq -r '.hashes.sha1')" = "$cursha" ] && return 1
    jar=$(fetch_version "$v") || continue
    meta=$(meta_of "$jar")
    ver=$(ver_in_meta "$meta" "$id"); [ -z "$ver" ] && continue
    [ "$(vercmp "$ver" "$curver")" -le 0 ] && return 1
    candidate_ok "$meta" || continue
    reqs_ok "$id" "$ver" || continue
    echo "$jar"; return 0
  done < <(versions_of "$proj")
  return 1
}

# --- 5. Plan und Simulation ----------------------------------------------------
# PLAN: Schlüssel = ersetzte Jar (Pfad) oder "neu:<mod-id>", Wert = neue Jar
declare -A UPDATES=() HELD=() PLAN=() ORIGIN=() REASON=() TRIED=()
NOT_ON_MR=()

key_for_jar() { if [ -n "${ORIGIN[$1]+x}" ]; then echo "${ORIGIN[$1]}"; else echo "$1"; fi; }

set_plan() {  # $1 Schlüssel, $2 neue Jar, $3 Grund
  local k="$1" old="${PLAN[$1]:-}"
  [ -n "$old" ] && unset 'ORIGIN[$old]'
  PLAN[$k]="$2"; ORIGIN[$2]="$k"; REASON[$k]="$3"
}

simulate() {
  local k rm_json
  rm_json=$(for k in "${!PLAN[@]}"; do [[ "$k" == neu:* ]] || printf '%s\n' "$k"; done | jq -R . | jq -sc .)
  jq -c --argjson rm "$rm_json" 'select(.jar as $j | $rm | index($j) | not)' "$BASE" > "$SIM"
  for k in "${!PLAN[@]}"; do cat "$(meta_of "${PLAN[$k]}")" >> "$SIM"; done
  analyze "$SIM"
}

# Requirer-Jars aktualisieren (wenn sich das Problem nicht über die Abhängigkeit lösen lässt)
try_update_requirers() {  # $1 = Liste von Jars (Zeilen), $2 = Grund
  local rj key new added=1
  while IFS= read -r rj; do
    [ -z "$rj" ] && continue
    key=$(key_for_jar "$rj")
    [ -n "${TRIED["req:$key"]+x}" ] && continue
    TRIED["req:$key"]=1
    new=$(choose_update "$rj" "$SIM") || continue
    set_plan "$key" "$new" "$2"; added=0
  done < <(printf '%s' "$1" | sort -u)
  return $added
}

# Plan aus den gewählten Updates aufbauen und Folgeprobleme Runde für Runde beheben
resolve() {
  local k r dep added cur key new
  PLAN=(); ORIGIN=(); REASON=(); TRIED=()
  for k in "${!UPDATES[@]}"; do
    [ -n "${HELD[$k]+x}" ] && continue
    set_plan "$k" "${UPDATES[$k]}" "neue Version"
  done
  for ((r=1; r<=MAX_ROUNDS; r++)); do
    simulate
    [ "$NPROB" -eq 0 ] && return
    added=0
    for dep in "${!FIX_MISSING[@]}"; do
      is_builtin "$dep" && continue
      [ -n "${TRIED["m:$dep"]+x}" ] && continue; TRIED["m:$dep"]=1
      new=$(choose_fix "$dep" "" "") || continue
      set_plan "neu:$dep" "$new" "fehlt (benötigt als $dep)"; added=1
    done
    for dep in "${!FIX_WRONG[@]}"; do
      is_builtin "$dep" && continue
      [ -n "${TRIED["w:$dep"]+x}" ] && continue; TRIED["w:$dep"]=1
      cur="${HAVE_JAR[$dep]}"; key=$(key_for_jar "$cur")
      if new=$(choose_fix "$dep" "${HAVE[$dep]}" "$cur"); then
        set_plan "$key" "$new" "passende Version von $dep"; added=1
      else
        try_update_requirers "${FIX_WRONG[$dep]}" "akzeptiert $dep ${HAVE[$dep]}" && added=1
      fi
    done
    for dep in "${!FIX_CONFLICT[@]}"; do
      is_builtin "$dep" && continue
      [ -n "${TRIED["c:$dep"]+x}" ] && continue; TRIED["c:$dep"]=1
      cur="${HAVE_JAR[$dep]}"; key=$(key_for_jar "$cur")
      if new=$(choose_fix "$dep" "${HAVE[$dep]}" "$cur"); then
        set_plan "$key" "$new" "Version von $dep ohne Konflikt"; added=1
      else
        try_update_requirers "${FIX_CONFLICT[$dep]}" "Konflikt mit $dep behoben" && added=1
      fi
    done
    [ "$added" -eq 0 ] && return
  done
  simulate
}

display_name() {  # Jar-Pfad oder neu:-Schlüssel -> lesbarer Name
  case "$1" in neu:*) echo "(fehlt: ${1#neu:})" ;; *) basename "$1" ;; esac
}

# --- 6. Ablauf -------------------------------------------------------------------
collect "$BASE"
if [ "$N_JARS" -eq 0 ]; then
  echo "Keine .jar-Dateien gefunden in: ${DIRS[*]}"
  exit 0
fi
n_mods=$(jq -s 'map(select(.top)) | length' "$BASE")
n_nested=$(jq -s 'map(select(.top | not)) | length' "$BASE")
echo "Prüfe $N_JARS Jars ($n_mods Fabric-Mods, $n_nested eingebettet) für Minecraft $MC_VERSION ..."
echo

analyze "$BASE"
BASE_NPROB=$NPROB
problem_lines > "$TMP/base_problems"
UNREADABLE=(); [ -e "$BASE.unreadable" ] && mapfile -t UNREADABLE < "$BASE.unreadable"

echo "######## Aktueller Stand ########"
echo
print_problems ""
print_section "Nur für die andere Seite (${#WRONGSIDE[@]}) - harmlos, wird dort ignoriert" "${WRONGSIDE[@]+"${WRONGSIDE[@]}"}"
print_section "Empfohlen, aber nicht installiert (${#OPTIONAL[@]})" "${OPTIONAL[@]+"${OPTIONAL[@]}"}"
print_section "Nicht lesbar (${#UNREADABLE[@]})" "${UNREADABLE[@]+"${UNREADABLE[@]}"}"
[ "$BASE_NPROB" -eq 0 ] && { echo "Alle Pflicht-Abhängigkeiten sind erfüllt."; echo; }

if [ "$UPDATE_SCOPE" = none ]; then
  [ "$BASE_NPROB" -eq 0 ] && exit 0 || exit 1
fi

# Kandidaten für normale Updates sammeln
echo "Suche auf Modrinth nach neuen Versionen (Bereich: $UPDATE_SCOPE) ..."
SCOPE_JARS=()
case "$UPDATE_SCOPE" in
  all)  mapfile -t SCOPE_JARS < <(jq -r 'select(.top) | .jar' "$BASE" | sort -u) ;;
  deps) for dep in "${!REQS[@]}"; do
          is_builtin "$dep" && continue
          [ -n "${HAVE_JAR[$dep]+x}" ] || continue
          grep -q $'^depends\t' <<<"${REQS[$dep]}" || continue
          printf '%s\n' "${HAVE_JAR[$dep]}"
        done | sort -u > "$TMP/scope"
        mapfile -t SCOPE_JARS < "$TMP/scope" ;;
esac
cp "$BASE" "$SIM"   # choose_update liest Versionen aus dem aktuellen Bestand
for j in "${SCOPE_JARS[@]+"${SCOPE_JARS[@]}"}"; do
  new=$(choose_update "$j" "$BASE"); rc=$?
  if [ "$rc" -eq 0 ]; then UPDATES[$j]="$new"
  elif [ "$rc" -eq 2 ]; then NOT_ON_MR+=("$(basename "$j")"); fi
done

resolve
best=$NPROB
# Updates, die Probleme verursachen, einzeln zurückstellen
if [ "$best" -gt 0 ] && [ ${#UPDATES[@]} -gt 0 ]; then
  for k in $(printf '%s\n' "${!UPDATES[@]}" | sort); do
    HELD[$k]=1
    resolve
    if [ "$NPROB" -lt "$best" ]; then best=$NPROB; else unset 'HELD[$k]'; fi
  done
  resolve
fi

echo
echo "######## Update-Plan ########"
echo
if [ ${#PLAN[@]} -eq 0 ]; then
  echo "  Keine passenden neuen Versionen gefunden."
  echo
else
  for k in "${!PLAN[@]}"; do
    printf '%s  ->  %s   [%s]\n' "$(display_name "$k")" "$(basename "${PLAN[$k]}")" "${REASON[$k]}"
  done | sort -f | sed 's/^/  /'
  echo
fi
if [ ${#HELD[@]} -gt 0 ]; then
  echo "== Zurückgestellt: neue Version würde andere Mods inkompatibel machen =="
  for k in "${!HELD[@]}"; do
    printf '%s  ->  %s\n' "$(basename "$k")" "$(basename "${UPDATES[$k]}")"
  done | sort -f | sed 's/^/  /'
  echo
fi
print_section "Nicht auf Modrinth gefunden (manuell prüfen)" "${NOT_ON_MR[@]+"${NOT_ON_MR[@]}"}"

echo "######## Ergebnis nach dem Update (simuliert) ########"
echo
problem_lines > "$TMP/sim_problems"
NEWPROB=$(comm -13 "$TMP/base_problems" "$TMP/sim_problems")
if [ "$NPROB" -eq 0 ]; then
  echo "Alle Pflicht-Abhängigkeiten sind erfüllt - alle Mods sind nach dem Update kompatibel."
else
  print_problems ""
  if [ -n "$NEWPROB" ]; then
    echo "== Davon NEU durch das Update =="
    sed 's/^/  /' <<<"$NEWPROB"
    echo
  fi
  echo "Vorher $BASE_NPROB Problem(e), nach dem Update $NPROB."
fi
echo

if [ "$MODE" != update ]; then
  if [ ${#PLAN[@]} -gt 0 ]; then
    echo "Zum Anwenden mit MODE=update erneut starten (Server vorher stoppen, /backup mounten)."
  fi
  [ "$BASE_NPROB" -eq 0 ] && exit 0 || exit 1
fi

# --- 7. Plan anwenden ------------------------------------------------------------
if [ ${#PLAN[@]} -eq 0 ]; then
  echo "Nichts anzuwenden."
  [ "$BASE_NPROB" -eq 0 ] && exit 0 || exit 1
fi
if [ -n "$NEWPROB" ] && [ "$FORCE" != true ]; then
  echo "NICHT angewendet: Das Update würde neue Probleme verursachen (siehe oben)."
  echo "Mit FORCE=true trotzdem anwenden."
  exit 1
fi
[ "$NPROB" -gt 0 ] && echo "Hinweis: $NPROB Problem(e) bestehen schon jetzt und lassen sich nicht über Modrinth lösen."
if [ ! -d "$BACKUP_DIR" ]; then
  echo "FEHLER: Backup-Ordner $BACKUP_DIR existiert nicht." >&2
  echo "Beim Docker-Start mit -v /pfad/zu/mod-backups:$BACKUP_DIR einbinden." >&2
  exit 1
fi

DEST_BACKUP="$BACKUP_DIR/$(date +%Y-%m-%d_%H-%M-%S)"
mkdir -p "$DEST_BACKUP"
echo "Wende ${#PLAN[@]} Änderung(en) an (alte Jars -> $DEST_BACKUP) ..."
for k in "${!PLAN[@]}"; do
  new="${PLAN[$k]}"; name=$(basename "$new")
  if [[ "$k" == neu:* ]]; then
    dir="$INSTALL_DIR"
    if [ -e "$dir/$name" ]; then echo "  übersprungen, existiert schon: $name"; continue; fi
  else
    dir=$(dirname "$k")
    mv "$k" "$DEST_BACKUP/" || { echo "  FEHLER: konnte $(basename "$k") nicht sichern" >&2; continue; }
  fi
  cp "$new" "$dir/$name"
  chown --reference="$dir" "$dir/$name" 2>/dev/null || true
  chmod 644 "$dir/$name"
  echo "  OK  $(display_name "$k")  ->  $name"
done

echo
echo "######## Kontrolle nach dem Anwenden ########"
echo
collect "$BASE"
analyze "$BASE"
if [ "$NPROB" -eq 0 ]; then
  echo "Alle Pflicht-Abhängigkeiten sind erfüllt."
  echo "Denk daran, das Client-Modpack (.mrpack / AutoModpack) neu zu bauen."
  exit 0
fi
print_problems ""
echo "Zum Zurücksetzen die Jars aus $DEST_BACKUP zurückkopieren."
exit 1
