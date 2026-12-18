26-12-17: https://www.filemail.com/d/pjxlzttfevindyl

# Archive-Repos.sh — v0.333 „larp“

Linux rewrite und Weiterentwicklung des Windows/PowerShell-Konzepts **Repo Archiver**.

Projektstatus: **larp / v0.333** — stabiler Produktivlauf, Mirror-Theme-Dashboard, Delta-Manifeste und Content-Addressed Pack-Dedupe.

Gebaut von **opencode** für **Viki** — 17.12.2026.

## Ziel

Robuste, speicherfreundliche Langzeitarchivierung von Git-Repositories:

- Bare Mirrors (`git clone --mirror`, `git fetch --prune --tags`)
- SHA-256-Fingerprint über `HEAD` + alle Refs
- Nur bei Änderung ein neues LZMA2-7z-Snapshot (`-mx=9`)
- Atomare `.part`-Dateien + `7z t`-Integritätsprüfung
- GFS-Retention: hourly / daily / weekly / monthly
- Logs, CSV-Telemetrie, Problemlog, HTML-Dashboard mit Suche
- Fehlerklassifizierung + Retry bei Network/RateLimit
- Non-interactive Git-Credentials (DMCA/403/404 werden nicht retryed)
- GitHub Releases (nur `serious`, Token aus `--token`, `GITHUB_TOKEN` oder `~/.config/gh/hosts.yml`)
- Lockfile gegen parallele Läufe
- Echte Parallelität mit `-j N`
- Delta-Manifeste pro Snapshot (`*.manifest.tsv`, `*.delta.tsv`) mit `+/-`-Highlights im HTML
- Content-addressed Pack-Dedupe über `.dedup/packs/<sha256>` (identische `.pack`-Dateien werden gehardlinkt)
- Dashboard im Mirror/Cyber-Theming inkl. Version `v0.333`

## Modi

```bash
./Archive-Repos.sh                 # dry (Default): Mirror/Fetch + Fingerprint, keine Snapshots
./Archive-Repos.sh -m serious      # Produktiv: Snapshots, Retention, Releases, 7z-Check
```

`test` gibt es bewusst nicht mehr.

## Schnellstart

```bash
cd /home/alex/Desktop

# Erster Lauf erzeugt RepoArchive/repos.txt aus der eingebetteten Liste und endet mit Exit 3
./Archive-Repos.sh

# Danach: Liste prüfen, TODOs ergänzen, dann:
./Archive-Repos.sh -j 6
```

Der Default-Root ist `/home/alex/Desktop/RepoArchive`.

## Wichtige Optionen

```text
-m, --mode MODE          dry | serious
-r, --root DIR           Archiv-Root
-j, --jobs N             parallele Repos
--token TOKEN            GitHub API Token
--delay SEC / --jitter SEC   Pause zwischen Repos (bei -j 1)
--min-free-gb GB         Mindestfreiraum für Snapshots
--hourly / --daily / --weekly / --monthly  Retention-Anzahlen
--retries N              Network/RateLimit-Retries
--allow-git-prompt       interaktive Credentials erlauben
--quiet                  weniger Konsolenoutput
--7z PATH                explizites 7z-Binary
```

Exit-Codes: `0` ok, `1` Probleme, `2` Lock aktiv, `3` Setup-Fehler / `repos.txt` neu erzeugt.

## Struktur

```text
RepoArchive/
├── repos.txt
├── lock.pid
├── index.html
├── status-YYYY-MM.csv
├── problems-YYYY-MM.csv
├── logs/run-YYYYMMDD-HHmmss.log
├── snapshots/<host>/<owner>/<repo>/
│   ├── repo.git/
│   ├── snap-history.csv
│   ├── snap-YYYYMMDD-HHmmss.7z
│   ├── releases/
│   └── releases.7z
└── .state/
```

## Hinweise

- Fehlerhafte/404/403/DMCA-URLs werden festgehalten, aber der Lauf geht weiter.
- Probleme werden pro Tag + URL + Fehlerklasse dedupliziert.
- Token-Quellen: `--token`, Env `GITHUB_TOKEN`, `~/.config/gh/hosts.yml`.
- Bei `--allow-git-prompt` wird der leere `credential.helper` entfernt.
- Das alte `git-repo-saver.sh` bleibt für die täglichen `mirrors/<YY-MM-DD>`-Spiegel mit eigenem `index.html` erhalten.

— **Viki + opencode**
