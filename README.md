# dependency-checker

Prüft die Abhängigkeiten aller Fabric-Mods in einem oder mehreren Ordnern, bevor der Server beim Start daran scheitert.

- liest die `fabric.mod.json` jeder `.jar`, auch eingebettete Jars aus `META-INF/jars`
- meldet fehlende Abhängigkeiten, falsche Versionen und Konflikte (`breaks`)
- erkennt Mods für die falsche Seite (Client-only-Mods auf dem Server und umgekehrt)
- versteht Fabric-Versionsangaben nach SemVer (`>=`, `~`, `^`, `x`-Platzhalter, `-`-Vorabversionen, `+build`)
- sucht fehlende Mods auf [Modrinth](https://modrinth.com) und kann sie auf Wunsch herunterladen
- `mixinextras` gilt als im Fabric-Loader enthalten und wird nicht als fehlend gemeldet

## Nutzung mit Docker

```bash
docker build -t dependency-checker .

# nur prüfen
docker run --rm -v /pfad/zum/server/mods:/mods:ro dependency-checker

# fehlende Mods automatisch herunterladen
docker run --rm -e MODE=install -v /pfad/zum/server/mods:/mods dependency-checker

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
| `LOOKUP` | `true` | fehlende Mods auf Modrinth suchen |
| `MODE` | `check` | `install` lädt fehlende Mods herunter |
| `ALLOW_BETA` | `false` | beim Installieren auch Beta-/Alpha-Versionen erlauben |
| `INSTALL_DIR` | erster Ordner | Zielordner für `MODE=install` |

Rückgabewert: `0` = alles in Ordnung, `1` = Probleme gefunden. Damit lässt sich das Skript in Cronjobs oder CI einbauen.

## Lizenz

MIT, siehe [LICENSE](LICENSE).
