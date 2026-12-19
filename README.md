# dependency-checker

Prüft die Abhängigkeiten aller Fabric-Mods in einem oder mehreren Ordnern, bevor der Server beim Start daran scheitert.

- liest die `fabric.mod.json` jeder `.jar`, auch eingebettete Jars aus `META-INF/jars`
- meldet fehlende Abhängigkeiten, falsche Versionen und Konflikte (`breaks`)
- erkennt Mods für die falsche Seite (Client-only-Mods auf dem Server und umgekehrt)
- versteht Fabric-Versionsangaben nach SemVer (`>=`, `~`, `^`, `x`-Platzhalter, `-`-Vorabversionen, `+build`)
- sucht auf [Modrinth](https://modrinth.com) nach neuen Versionen der Abhängigkeiten und nach Versionen, die fehlende Mods, falsche Versionen und Konflikte beheben
- **simuliert das Update**: lädt die Kandidaten herunter, liest deren `fabric.mod.json` und prüft, ob danach noch alle Mods zueinander passen; neue Abhängigkeiten werden Runde für Runde aufgelöst
- stellt Updates zurück, die andere Mods inkompatibel machen würden
- wählt nur Versionen, die zu Minecraft- und Java-Version passen und Obergrenzen anderer Mods (z. B. `<2.0`) einhalten
- wendet den Plan auf Wunsch an, mit Backup der ersetzten Jars und anschließender Kontrolle
- `mixinextras` gilt als im Fabric-Loader enthalten und wird nicht als fehlend gemeldet

## Nutzung mit Docker

```bash
docker build -t dependency-checker .

# prüfen und Update simulieren (ändert nichts)
docker run --rm -v /pfad/zum/server/mods:/mods:ro dependency-checker

# Update-Plan anwenden (Server vorher stoppen; alte Jars landen in /backup/<Zeitstempel>)
docker run --rm -e MODE=update \
  -v /pfad/zum/server/mods:/mods \
  -v /pfad/zu/mod-backups:/backup \
  dependency-checker

# Client-Modpack prüfen
docker run --rm -e SIDE=client -v /pfad/zu/client/mods:/mods:ro dependency-checker
```

Mehrere Ordner gehen auch, zum Beispiel Server- und Modpack-Mods zusammen:

```bash
docker run --rm -v /srv/mods:/a:ro -v /srv/extra:/b:ro dependency-checker /a /b
```

## Nutzung ohne Docker

Benötigt `bash`, `curl`, `jq` und `unzip`.

```bash
./dependency-checker.sh /pfad/zu/mods
```

## Einstellungen

| Variable | Standard | Bedeutung |
|---|---|---|
| `MC_VERSION` | `26.3` | Minecraft-Version |
| `JAVA_VERSION` | `25` | Java-Version des Servers |
| `LOADER_VERSION` | leer | Fabric-Loader-Version; leer = nicht prüfen |
| `LOADER` | `fabric` | Mod-Loader für die Modrinth-Suche |
| `SIDE` | `server` | `server` meldet Client-only-Mods, `client` meldet Server-only-Mods, `any` = aus |
| `CHECK_OPTIONAL` | `false` | `true` prüft auch empfohlene Mods (`recommends`) |
| `LOOKUP` | `true` | `false` = gar nicht auf Modrinth suchen |
| `UPDATE_SCOPE` | `deps` | `none` = nur prüfen, `problems` = nur Versionen, die Probleme beheben, `deps` = zusätzlich neue Versionen aller Mods, von denen andere abhängen, `all` = zusätzlich neue Versionen aller Mods |
| `MODE` | `check` | `check` = anzeigen und simulieren, `update` = Plan anwenden (`install` wird wie `update` behandelt) |
| `ALLOW_BETA` | `false` | auch Beta-/Alpha-Versionen verwenden |
| `ALLOW_DOWNGRADE` | `false` | ältere Version erlauben, wenn es nicht anders geht |
| `MAX_ROUNDS` | `5` | Runden zum Auflösen neuer Abhängigkeiten |
| `MAX_CANDIDATES` | `8` | geprüfte Versionen pro Mod und Projekt |
| `INSTALL_DIR` | erster Ordner | Zielordner für neu hinzukommende Mods |
| `BACKUP_DIR` | `/backup` | Ziel für ersetzte Jars; `MODE=update` bricht ab, wenn der Ordner fehlt |
| `FORCE` | `false` | Plan auch anwenden, wenn er neue Probleme verursachen würde |

`MODE=update` wendet den Plan nur an, wenn er keine **neuen** Probleme verursacht. Probleme, die schon vorher bestanden und sich nicht über Modrinth lösen lassen, werden nur angezeigt.

Rückgabewert: `0` = alles in Ordnung, `1` = Probleme gefunden (bei `MODE=update`: Zustand nach dem Anwenden). Damit lässt sich das Skript in Cronjobs oder CI einbauen.

## Lizenz

MIT, siehe [LICENSE](LICENSE).
