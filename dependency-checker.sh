#!/usr/bin/env bash
# Prüft die Abhängigkeiten aller Fabric-Mods in den angegebenen Ordnern:
# liest fabric.mod.json jeder .jar (inklusive eingebetteter Jars in META-INF/jars),
# meldet fehlende Abhängigkeiten, falsche Versionen, Konflikte ("breaks") und
# Mods für die falsche Seite (Client/Server). Fehlende Mods sucht es auf Modrinth.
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
#   LOOKUP           true = fehlende Mods auf Modrinth suchen     (Standard: true)
#   MODE             check = nur anzeigen,
#                    install = fehlende Mods herunterladen        (Standard: check)
#   ALLOW_BETA       true = auch Beta/Alpha installieren          (Standard: false)
#   INSTALL_DIR      Ziel für MODE=install       (Standard: erster angegebener Ordner)
#
# Rückgabewert: 0 = alles in Ordnung, 1 = Probleme gefunden

set -uo pipefail

MC_VERSION="${MC_VERSION:-26.3}"
JAVA_VERSION="${JAVA_VERSION:-25}"
LOADER_VERSION="${LOADER_VERSION:-}"
LOADER="${LOADER:-fabric}"
SIDE="${SIDE:-server}"
CHECK_OPTIONAL="${CHECK_OPTIONAL:-false}"
LOOKUP="${LOOKUP:-true}"
MODE="${MODE:-check}"
ALLOW_BETA="${ALLOW_BETA:-false}"
API="https://api.modrinth.com/v2"
UA="dependency-checker/1.0 (SMP server maintenance)"

DIRS=("$@")
[ ${#DIRS[@]} -eq 0 ] && DIRS=("/mods")
INSTALL_DIR="${INSTALL_DIR:-${DIRS[0]}}"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
MODS="$TMP/mods.jsonl"     # eine Zeile pro gefundener Mod (auch eingebettete)
: > "$MODS"
UNREADABLE=()

# --- 1. Metadaten einsammeln ------------------------------------------------
# $1 = Jar-Datei, $2 = Anzeigename (Herkunft), $3 = Tiefe, $4 = top (true/false)
read_jar() {
  local jar="$1" label="$2" depth="$3" top="$4" raw nested i=0
  raw=$(unzip -p "$jar" fabric.mod.json 2>/dev/null) || return 0
  [ -z "$raw" ] && return 0
  # Steuerzeichen (z. B. Zeilenumbrüche in Strings) entfernen, die jq stören
  raw=$(tr -d '\000-\010\013\014\016-\037' <<<"$raw")
  if ! jq -e . >/dev/null 2>&1 <<<"$raw"; then
    UNREADABLE+=("$label  (fabric.mod.json nicht lesbar)")
    return 0
  fi
  jq -c --arg src "$label" --argjson top "$top" '{
      id, version: (.version // "?"), name: (.name // .id),
      env: (.environment // "*"),
      depends: (.depends // {}), breaks: (.breaks // {}),
      recommends: (.recommends // {}), provides: (.provides // []),
      src: $src, top: $top }' <<<"$raw" >> "$MODS"

  [ "$depth" -ge 3 ] && return 0
  nested=$(jq -r '.jars[]?.file // empty' <<<"$raw")
  while IFS= read -r inner; do
    [ -z "$inner" ] && continue
    i=$((i+1))
    local out="$TMP/n_${depth}_${i}_$RANDOM.jar"
    unzip -p "$jar" "$inner" > "$out" 2>/dev/null || continue
    read_jar "$out" "$label > $(basename "$inner")" $((depth+1)) false
  done <<<"$nested"
}

n_jars=0
for dir in "${DIRS[@]}"; do
  if [ ! -d "$dir" ]; then
    echo "WARNUNG: Ordner $dir existiert nicht, übersprungen." >&2
    continue
  fi
  shopt -s nullglob
  for f in "$dir"/*.jar; do
    n_jars=$((n_jars+1))
    read_jar "$f" "$(basename "$f")" 0 true
  done
  shopt -u nullglob
done

if [ "$n_jars" -eq 0 ]; then
  echo "Keine .jar-Dateien gefunden in: ${DIRS[*]}"
  exit 0
fi

n_mods=$(jq -s 'map(select(.top)) | length' "$MODS")
n_nested=$(jq -s 'map(select(.top | not)) | length' "$MODS")
echo "Prüfe $n_jars Jars ($n_mods Fabric-Mods, $n_nested eingebettet) für Minecraft $MC_VERSION ..."
echo

# --- 2. Verfügbare IDs: installierte Mods, "provides", eingebaute ------------
declare -A HAVE=()     # mod-id -> Version
declare -A HAVE_SRC=() # mod-id -> Herkunft
while IFS=$'\t' read -r id ver src; do
  [ -z "$id" ] && continue
  # Bei mehreren Kopien die höhere Version behalten
  if [ -z "${HAVE[$id]+x}" ] || [ "$(printf '%s\n%s\n' "${HAVE[$id]}" "$ver" | sort -V | tail -1)" = "$ver" ]; then
    HAVE[$id]="$ver"; HAVE_SRC[$id]="$src"
  fi
done < <(jq -r '[.id, .version, .src] , (.provides[] as $p | [$p, .version, .src]) | @tsv' "$MODS")

HAVE[minecraft]="$MC_VERSION"; HAVE_SRC[minecraft]="Minecraft"
HAVE[java]="$JAVA_VERSION";    HAVE_SRC[java]="Java"
HAVE[fabricloader]="${LOADER_VERSION:-*}"; HAVE_SRC[fabricloader]="Fabric Loader"
HAVE[fabric-loader]="${HAVE[fabricloader]}"
# Der Fabric Loader bringt MixinExtras selbst in aktueller Version mit
HAVE[mixinextras]="*"; HAVE_SRC[mixinextras]="Fabric Loader"

# --- 3. Versionsprüfung (Fabric-Versionsangaben) ----------------------------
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
  local have="$1" pred="$2" op ver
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
  local have="$1" json="$2" alt tok ok
  while IFS= read -r alt; do
    ok=0
    for tok in $alt; do check_one "$have" "$tok" || { ok=1; break; }; done
    [ "$ok" -eq 0 ] && return 0
  done < <(jq -r 'if type == "array" then .[] else . end' <<<"$json")
  return 1
}

pretty() { jq -r 'if type == "array" then join(" oder ") else . end' <<<"$1"; }

# --- 4. Auswerten ------------------------------------------------------------
MISSING=(); WRONGVER=(); CONFLICT=(); WRONGSIDE=(); OPTIONAL=()
declare -A MISSING_IDS=()

while IFS=$'\t' read -r kind id name src dep pred; do
  [ -z "$kind" ] && continue
  case "$kind" in
    depends|recommends)
      if [ -z "${HAVE[$dep]+x}" ]; then
        if [ "$kind" = depends ]; then
          MISSING+=("$name ($src) braucht: $dep $(pretty "$pred")")
          MISSING_IDS[$dep]="$(pretty "$pred")"
        else
          OPTIONAL+=("$name empfiehlt: $dep $(pretty "$pred")")
        fi
      elif ! satisfies "${HAVE[$dep]}" "$pred"; then
        [ "$kind" = depends ] && \
          WRONGVER+=("$name braucht $dep $(pretty "$pred"), installiert: ${HAVE[$dep]} (${HAVE_SRC[$dep]})")
      fi ;;
    breaks)
      if [ -n "${HAVE[$dep]+x}" ] && satisfies "${HAVE[$dep]}" "$pred"; then
        CONFLICT+=("$name verträgt sich nicht mit $dep ${HAVE[$dep]} (${HAVE_SRC[$dep]})")
      fi ;;
  esac
done < <(jq -r --arg opt "$CHECK_OPTIONAL" '
    . as $m
    | ( ($m.depends | to_entries[] | ["depends", $m.id, $m.name, $m.src, .key, (.value | tojson)]),
        ($m.breaks  | to_entries[] | ["breaks",  $m.id, $m.name, $m.src, .key, (.value | tojson)]),
        (if $opt == "true" then ($m.recommends | to_entries[] | ["recommends", $m.id, $m.name, $m.src, .key, (.value | tojson)]) else empty end)
      ) | @tsv' "$MODS")

# Falsche Seite: nur oberste Mods, eingebettete erben die Seite der Hauptmod
if [ "$SIDE" = server ] || [ "$SIDE" = client ]; then
  wrong="client"; [ "$SIDE" = client ] && wrong="server"
  while IFS=$'\t' read -r name src; do
    [ -n "$name" ] && WRONGSIDE+=("$name ($src) ist nur für den ${wrong^}")
  done < <(jq -r --arg w "$wrong" 'select(.top and .env == $w) | [.name, .src] | @tsv' "$MODS")
fi

# --- 5. Fehlende Mods auf Modrinth suchen ------------------------------------
declare -A FOUND=()   # mod-id -> Version-JSON auf Modrinth
LOOKUP_LINES=()
if [ "$LOOKUP" = true ] && [ ${#MISSING_IDS[@]} -gt 0 ]; then
  for dep in "${!MISSING_IDS[@]}"; do
    case "$dep" in minecraft|java|fabricloader|fabric-loader) continue ;; esac
    proj=$(curl -sS --fail --retry 2 -H "User-Agent: $UA" "$API/project/$dep" 2>/dev/null || true)
    if [ -z "$proj" ]; then
      LOOKUP_LINES+=("$dep: auf Modrinth nicht unter diesem Namen gefunden, bitte manuell suchen")
      continue
    fi
    slug=$(jq -r '.slug' <<<"$proj"); title=$(jq -r '.title' <<<"$proj")
    vers=$(curl -sS --fail --retry 2 -G -H "User-Agent: $UA" \
      --data-urlencode "loaders=[\"$LOADER\"]" --data-urlencode "game_versions=[\"$MC_VERSION\"]" \
      "$API/project/$slug/version" 2>/dev/null || echo '[]')
    if [ "$ALLOW_BETA" = true ]; then
      best=$(jq -c 'first // empty' <<<"$vers")
    else
      best=$(jq -c 'map(select(.version_type == "release")) | first // empty' <<<"$vers")
    fi
    if [ -z "$best" ]; then
      LOOKUP_LINES+=("$dep: \"$title\" hat keine passende Version für $MC_VERSION ($LOADER) - https://modrinth.com/mod/$slug")
      continue
    fi
    FOUND[$dep]="$best"
    LOOKUP_LINES+=("$dep: \"$title\" $(jq -r '.version_number' <<<"$best") - https://modrinth.com/mod/$slug")
  done
fi

# --- 6. Bericht ----------------------------------------------------------------
print_section() {  # $1 = Titel, Rest = Zeilen
  local title="$1"; shift
  [ $# -eq 0 ] && return
  echo "== $title =="
  printf '%s\n' "$@" | sort -fu | sed 's/^/  /'
  echo
}

print_section "Fehlende Abhängigkeiten (${#MISSING[@]})"  "${MISSING[@]+"${MISSING[@]}"}"
print_section "Auf Modrinth gefunden"                    "${LOOKUP_LINES[@]+"${LOOKUP_LINES[@]}"}"
print_section "Falsche Version (${#WRONGVER[@]})"         "${WRONGVER[@]+"${WRONGVER[@]}"}"
print_section "Konflikte (${#CONFLICT[@]})"               "${CONFLICT[@]+"${CONFLICT[@]}"}"
print_section "Nur für die andere Seite (${#WRONGSIDE[@]}) - harmlos, wird dort ignoriert"          "${WRONGSIDE[@]+"${WRONGSIDE[@]}"}"
print_section "Empfohlen, aber nicht installiert (${#OPTIONAL[@]})" "${OPTIONAL[@]+"${OPTIONAL[@]}"}"
print_section "Nicht lesbar (${#UNREADABLE[@]})"          "${UNREADABLE[@]+"${UNREADABLE[@]}"}"

problems=$(( ${#MISSING[@]} + ${#WRONGVER[@]} + ${#CONFLICT[@]} ))
if [ "$problems" -eq 0 ]; then
  echo "Alle Pflicht-Abhängigkeiten sind erfüllt."
  exit 0
fi

# --- 7. Optional: fehlende Mods installieren ---------------------------------
if [ "$MODE" != install ] || [ ${#FOUND[@]} -eq 0 ]; then
  if [ "$MODE" != install ] && [ ${#FOUND[@]} -gt 0 ]; then
    echo "Zum Installieren der gefundenen Mods mit MODE=install erneut starten."
  elif [ "$MODE" = install ]; then
    echo "Nichts zu installieren: Für die gemeldeten Probleme gibt es keinen fehlenden Mod auf Modrinth."
  fi
  exit 1
fi

echo "Installiere ${#FOUND[@]} fehlende Mods nach $INSTALL_DIR ..."
for dep in "${!FOUND[@]}"; do
  fileinfo=$(jq -c '(.files | map(select(.primary)) | first) // .files[0]' <<<"${FOUND[$dep]}")
  url=$(jq -r '.url' <<<"$fileinfo")
  newname=$(jq -r '.filename' <<<"$fileinfo")
  want_sha=$(jq -r '.hashes.sha1' <<<"$fileinfo")
  if [ -e "$INSTALL_DIR/$newname" ]; then
    echo "  übersprungen, existiert schon: $newname"; continue
  fi
  tmp=$(mktemp -p "$TMP")
  if ! curl -sS --fail --retry 3 -L -H "User-Agent: $UA" -o "$tmp" "$url"; then
    echo "  FEHLER beim Download: $newname" >&2; continue
  fi
  if [ "$(sha1sum "$tmp" | cut -d' ' -f1)" != "$want_sha" ]; then
    echo "  FEHLER Hash stimmt nicht: $newname" >&2; continue
  fi
  mv "$tmp" "$INSTALL_DIR/$newname"
  chmod 644 "$INSTALL_DIR/$newname"
  echo "  OK  $newname  (für $dep)"
done

echo
echo "Fertig. Neu installierte Mods können selbst Abhängigkeiten haben -"
echo "den Checker danach noch einmal laufen lassen."
exit 1
