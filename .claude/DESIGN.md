# gitlab-nix — Design Decisions

Ergebnis der Grill-Session vom 2026-05-14. Alle Entscheidungen sind getroffen und gelten als Architektur-Vertrag. Dieses Dokument ist die Quelle der Wahrheit; bei Widersprüchen zwischen Code und Doc wird neu gegrillt, nicht eigenmächtig abgewichen.

## 1. Mission

Nix-Flake, die GitLab EE Server-Stack für drei gleitende Release-Linien (`latest`, `stable`, `legacy`) verlässlich für NixOS-Production-Konsumenten bereitstellt. Konsumenten können per `github:<flake>/X.Y.Z+<linie>` (Tag) oder `github:<flake>/<linie>` (Branch) konsumieren. Das System wird agentisch gepflegt (Skills + Ralph-Loops).

## 2. Repo-Modell

- **Mono-`main`-Branch** enthält alle drei Linien-Verzeichnisse (`latest/`, `stable/`, `legacy/`) simultan.
- **`branch.nix`** ist ein Single-String-Schalter (`"latest"|"stable"|"legacy"`), der dem Flake sagt, welches Linien-Verzeichnis pro Commit aktiv ist (treibt `nix build .#default`, `checks`, `nix flake show`). Wird zu Beginn jeder Iteration auf die Ziel-Linie geflippt (siehe §14, `begin`-Marker).
- **Jedes Upgrade einer Linie startet auf dem aktuellen `main`** (vorher `git pull --ff-only`), nie auf einem Linien-Branch oder Tag. Linien-Branches werden ausschließlich per FF auf `main`-Commits nachgezogen (§14 `release`).
- **Linien-Branches** (`latest`, `stable`, `legacy`) sind FF-only und repräsentieren den jüngsten Forward-Release dieser Linie. Sie existieren lokal von Anfang an (initial bei `main`-HEAD), werden aber erst gepusht, wenn alle drei Linien mindestens einen Release-Tag haben (siehe §13).
- **Tags** `X.Y.Z+<linie>` zeigen auf den Commit, an dem die Version X.Y.Z für die jeweilige Linie fertiggestellt wurde.
- **Doppel-Tagging** ist akzeptiert: Bei Rotation kann eine Versions-Code-Stand zwei Tags haben (z.B. `18.6.2+latest` vor Rotation und `18.6.2+stable` nach Rotation), die zu unterschiedlichen Commits gehören aber inhaltsidentischen Linien-Code liefern.
- An inaktiven Linien-Verzeichnissen wird im Versionsupdate-Commit nicht gerührt; sie bleiben in dem Zustand, in dem sie zuletzt aktiv waren.

## 3. Bootstrap-Order und Worklist

- **Aufsteigend pro Linie**, niemals rückwärts. FF-Regel der Linien-Branches gilt damit immer.
- **Bootstrap-Start** (Stand 2026-05-14): drei verordnete Upgrade-Stops auf legacy — `18.2.8+legacy`, `18.5.5+legacy`, `18.8.9+legacy` (jeweils der letzte Patch der Minor zum Zeitpunkt ihrer legacy-Rotation).
- **Nach 18.8.9+legacy**: alle Patches in chronologischer Reihenfolge bis heute, jeder mit Linien-Klassifikation = Linie auf der die Major.Minor zum *GitLab-Release-Datum* der Version stand (Lookup in der endoflife-Tabelle).
- **Worklist** liegt in `.claude/WORKLIST.toml`, global (eine Datei für alle drei Linien), gitignored. Status-Werte: `pending | in_progress | done | failed | skipped`.
- **Eintrags-Schema** (alle Felder als `[[items]]`-Array):
  - `type`: `"versionsupdate" | "rotation"` — bestimmt Dispatch in §6.
  - `linie`: `"latest" | "stable" | "legacy"` — Ziel-Linie der Iteration.
  - `version`: `"X.Y.Z"` — der zu produzierende GitLab-Versions-Tag-Body.
  - `status`: siehe oben.
  - `nixpkgs-rev`: nullable, gecachte Resolution gemäß §7.
  - `source_linie`: nullable, nur bei `type=rotation` — Quell-Linie für Code-Copy (z.B. `"stable"` wenn legacy-Rotation `stable`-Inhalt übernimmt).
  - `fresh_minor`: bool, nur bei `type=versionsupdate` — `true` wenn `<linie>/` vorab geleert wird (Erst-Befüllung einer Linie nach Rotation).
  - `notes`: optional, freitext.
- **Worklist ist deterministisch regenerierbar** aus `git tag --list '*+*'` (markiere `done`) + endoflife.date + docs.gitlab.com/releases + Pflicht-Stops. Kein Force-Add, keine Git-Persistenz.

## 4. Linien-Klassifikation

Primärquelle: **`https://docs.gitlab.com/releases/all-releases.xml`** (Atom-Feed). Die Entry-Titel sind selbst-klassifizierend:

- **Patch-Bundles** — Titel `GitLab Patch Release: A.B.C, D.E.F, G.H.I` am Tag D. GitLab synchronisiert Patch-Bundles über alle aktiven Linien und listet sie absteigend nach Version. Damit:
  - Position 1 → `latest`, Position 2 → `stable`, Position 3 → `legacy`.
  - Bei **<3 Versionen** im Titel (z.B. Out-of-Band-Hotfix nur für eine Linie) ist die Position-Heuristik mehrdeutig. Fallback: Cycle-Lookup gegen den **aktuellen** Stand von `endoflife.date/products/gitlab.md` — für jede Version aus dem Titel die Major.Minor → Cycle bestimmen, und über `releaseDate`/`eol` der Cycle-Tabelle die zu D gültige Linie ableiten.
- **Minor-GA-Entries** — Titel `GitLab X.Y release notes` am Tag D. Emittiert direkt `X.Y.0+latest` mit `published`=D. (Die `X.Y.0`-Version taucht in keinem späteren `Patch Release:`-Bundle auf — ohne diese Behandlung würde sie unter den Tisch fallen.)

**Out-of-line-Releases existieren nicht**: GitLab released ausschließlich für die drei zum Zeitpunkt aktiven Linien. Die Atom-Feed-Klassifikation ist damit eindeutig, sobald die ≥3-Position-Heuristik bzw. der Fallback greift.

Sekundär-Quellen:
- `endoflife.date/gitlab` — nur als Fallback für mehrdeutige Patch-Bundles (Cycle-Tabelle, aktueller Stand). Keine historischen Snapshots nötig.
- `gitlab-com.gitlab.io/support/toolbox/upgrade-path` — Pflicht-Stops für Bootstrap-Backfill (siehe §3); statisch im `generate-worklist`-Skill gepflegt, kein automatisches Scraping.

Klassifikations-Regel (Implementierung im `generate-worklist`-Skill):
1. Atom-Feed via `curl https://docs.gitlab.com/releases/all-releases.xml` ziehen.
2. Pro Entry: Titel parsen → Versions-Liste + Typ (`patch-bundle` | `minor-ga`).
3. Für `patch-bundle` mit ≥3 Versionen: Position → Linie.
4. Für `patch-bundle` mit <3 Versionen: Cycle-Lookup gegen `endoflife.date` (aktuell), `releaseDate ≤ published ≤ eol` der Cycle bestimmt die Linie zum Zeitpunkt `published`.
5. Für `minor-ga`: `X.Y.0+latest` mit `published`.

## 5. Rotation

- **Cadence**: monatlich auf Minor-Ebene (neue Minor wird latest, alte ältste rotiert raus). Major-Rotation passiert implizit über mehrere Monate.
- **Trigger**: manuell oder per Issue. Detektion automatisch durch Worklist-Generator, Ausführung freigabepflichtig.
- **Drei separate Worklist-Items**, in zwingender Reihenfolge — jedes Item ist eine eigene Iteration (§6) mit eigenem Tag, eigenem FF, eigener Failure-Granularität:
  1. **legacy** (`type=rotation`, `source_linie="stable"`, `version=<stable-tip>`): `./legacy` leeren, Inhalt von `./stable` kopieren, Release. Tag `<stable-tip>+legacy`. FF legacy-Branch.
  2. **stable** (`type=rotation`, `source_linie="latest"`, `version=<latest-tip>`): `./stable` leeren, Inhalt von `./latest` kopieren, Release. Tag `<latest-tip>+stable`. FF stable-Branch.
  3. **latest** (`type=versionsupdate`, `fresh_minor=true`, `version=<new-minor>.0`): `./latest` leeren, frisch aus nixpkgs aufbauen für neue Minor, voller Versionsupdate-Flow. Tag `<new-minor>.0+latest`. FF latest-Branch.
- **Lazy-Enqueuing**: Item 2 wird erst in die Worklist gelegt, wenn Item 1 `done` ist; analog Item 3 nach Item 2. Vermeidet `pending`-Items, deren Eingaben (z.B. `<latest-tip>` für Item 2) sich noch ändern könnten.
- **Failure-Granularität**: Bricht Item 3, bleiben Tags und Linien-FFs aus Item 1+2 gültig. Recovery (§12) gilt nur für das brechende Item.
- **Bootstrap während Rotation**: laufenden Bootstrap (z.B. 18.x-Patches) zu Ende fertigstellen; Tags sind historisch.

## 6. Loop-Architektur

- **Ein universeller Loop** (Ralph-Loop), nicht mehrere spezialisierte. Bootstrap und Steady-State teilen sich denselben Mechanismus.
- **Iteration = ein Worklist-Item** = ein Linien-Advance mit genau einem Tag. Microcommits passieren *innerhalb* einer Iteration, nicht zwischen Iterationen. Rotation ist als drei separate Items modelliert (§5).
- **Dispatch nach `type`-Feld**:
  - `type=versionsupdate`: voller Flow `pin-nixpkgs` → (optional `clear-linie` wenn `fresh_minor=true`) → `import-pkgs` → `update-pkgs` → `import-modules-tests` → `release`.
  - `type=rotation`: `copy-from-line` (`<linie>/` leeren + `<source_linie>/`-Inhalt kopieren) → `release`. Kein `update-pkgs`, kein `import-*`.
- **Loop-Logik als eingechecktes Skill** (`.claude/skills/release-pipeline/SKILL.md`), Iterations-Inputs aus `.claude/WORKLIST.toml`.
- **Phasen-Invocation via Skill-Tool**: release-pipeline ruft jede Phase (`recovery`, `loop-lock`, `worklist`, `pin-nixpkgs`, `import-pkgs`, `update-pkgs`, `import-modules-tests`, `release`; bei Rotation `rotate-linie`) als separaten `Skill(skill=..., args=...)`-Aufruf auf. **Kein bash-Sourcing zwischen Skills, kein Inline-Paste der Skill-Bodies.** Phasen-Skills sind in sich abgeschlossen; ihre embedded bash-Funktionen sind Implementation der jeweiligen Skill-Invocation, nicht für externes Sourcing gedacht. Args sind positionale Strings, Vertrag in §15. Begründung: harte Phase-Grenzen, klarer Audit-Trail per Skill-Tool-Calls, fokussierter Sub-Kontext pro Phase, Verhinderung des stillen Phase-Skip-Drifts (beobachtet im 18.8.9-Lauf: `loop-lock` und `recovery` waren nicht beweisbar invoked, weil das pseudo-bash der release-pipeline keine harte Skill-Grenze setzte).
- **Stop-Konditionen**:
  - Worklist leer → exit (kein `pending`).
  - Item `failed` → fail-fast, stop.
  - Catastrophic mid-iteration → recovery branch (siehe §12).

## 7. nixpkgs-Pin

- **Channel**: nixos-unstable, **first-parent only**. Side-Branch-Commits (z.B. Staging-Zwischenschritte) sind zwar reachable, gehören aber technisch nicht zum veröffentlichten Zustand von nixos-unstable und sind via `github:NixOS/nixpkgs/<rev>`-Flake-Input nicht zuverlässig reproduzierbar.
- **4-Stage-Heuristik** für Version X.Y.Z, gegen `git log --first-parent origin/nixos-unstable -- $(rg 'owner = "gitlab-org"' nixpkgs/pkgs -l)`:
  1. **Exact-Subject-Match** `gitlab: ... -> X.Y.Z`. Bei mehreren Treffern (Bump + Merge-Commit): Merge-Commit präferiert.
  2. **Major.Minor-Match (rückwärts)**: höchster Patch-Bump derselben Major.Minor mit Patch ≤ Z, d.h. `gitlab: ... -> X.Y.<≤Z>`, first-parent. Greift, weil nixos-unstable Patch-Bumps oft überspringt und direkt auf die nächste Minor bumpt (Beispiel: 18.2.x endet auf nixos-unstable bei 18.2.5; für 18.2.8 → 18.2.5-Commit als Recipe-Basis).
  3. **Major.Minor-Match (vorwärts)**: niedrigster Patch-Bump derselben Major.Minor mit Patch > Z. Greift, wenn nixpkgs eine ältere Patch-Version der Major.Minor übersprungen hat (Beispiel: nixpkgs springt von 18.1.x direkt auf 18.2.5; für Target 18.2.3 → 18.2.5-Commit als Recipe-Basis). Begründung: `update.py --rev v<X.Y.Z>-ee` rewrited Hashes/SHAs ohnehin, die Recipe-Struktur ist innerhalb einer Minor stabil.
  4. **Datums-Fallback**: aktuellster first-parent-Commit auf nixos-unstable innerhalb 7d-Toleranz nach GitLab-Release-Datum. Nur falls Stage 2 und 3 leer (Major.Minor war nie in nixpkgs).
- **Backfill-Override**: Solange kein `*+latest`-Tag existiert (Bootstrap), ist die Basis statt nixos-unstable der neueste `nixos-XX.YY`-Stable-Branch, dynamisch per `ls-remote` ermittelt (`bootstrap_base_ref` in release-pipeline). Begründung: Backfill-Versionen liegen auf Release-Branches; auf nixos-unstable ist gitlab über deren Major.Minor längst hinweg. Heuristik Stage 1–4 bleibt gleich, nur die Branch-Basis wechselt.
- **Single-Pin-Output**: ein Rev pro Iteration. Externe Deps (System-Libs, Sprach-Toolchains) kommen damit aus dem Recipe-zeitigen nixpkgs-Stand und sind potentiell älter als das Target-Release-Datum. **Drift wird durch Build-Loop + Agent-Patches (§9, §11) gefangen, nicht durch hybrides Pinning.** Falls Phase-1-Lessons zeigen, dass Drift zu oft bricht, kann später auf Hybrid-Pinning (Recipe-Pin + Deps-Pin) eskaliert werden — bis dahin YAGNI.
- **Pin-Storage**: `flake.nix`-Input + `flake.lock` (via `nix flake lock --override-input nixpkgs github:NixOS/nixpkgs/<rev>`). Plus gecached in WORKLIST-Eintrag.
- **Pin verfolgt nur `gitlab:`-Subject**, nicht `gitlab-runner`/`gitlab-container-registry` etc. Die werden vom gepatchten update.py auf passende Versionen gezogen (gitlab-runner aus gitlab-org/gitlab-runner, container-registry aus omnibus-gitlab).
- **Out-of-scope**: private/Fork-Branches (z.B. Mayflower-Backports `gitlab-17.5.5`, `gitlab-18.2.6`). Diese Flake **löst** solche manuelle Backport-Hackerei ab und darf sie nicht als Input nutzen — Konsumenten brauchen kein privates Repo.

## 8. pkgs Importieren

- **Algorithmische Discovery** via Entry-Point-Rekursion. Entry-Points = `{gitlab, gitlab-runner}`, hartkodiert im `import-pkgs`-Skill (das sind die stabilen Wurzel-Namen, die GitLab-Community auch in Jahren so heißt). Drei Recursion-Quellen:
  - (a) **Self + Subdir-Tree pro Entry-Point**: Datei `pkgs/by-name/gi/<entry>/package.nix` (oder `default.nix`) selbst + alle Sub-Verzeichnisse mit eigener `default.nix`/`package.nix` (fängt z.B. `gitlab/gitlab-workhorse/` ein, das selbst nicht via `owner = "gitlab-org"` discoverbar ist sondern `data.owner` via Parent ererbt).
  - (b) **`_call_nix_update`-Siblings**: Argumente zu `_call_nix_update("X", ...)` in `update.py` (`update.py` selbst via Content-Search innerhalb des Entry-Trees gefunden). Filter: `pkgs/by-name/gi/<basename>/` muss als Verzeichnis existieren (bei `gitaly.git`: `basename=gitaly`).
  - (c) **Modul-Refs**: `pkgs.X`-Referenzen in den dynamisch entdeckten gitlab/gitlab-runner-Modulen (§10). Filter wie (b).
  - Discovery-Set = (a) ∪ (b) ∪ (c).
- **Path-Stabilitäts-Annahme**: `pkgs/by-name/gi/<entry>/` ist die heute gültige nixpkgs-Konvention. Frühere Migrationen (`pkgs/applications/version-management/gitlab/` → `pkgs/by-name/gi/gitlab/`; `default.nix` → `package.nix`) zeigen, dass diese Annahme nicht ewig hält. **Bei Bruch**: Skill findet keine Pakete → fail-fast → Skill manuell nachziehen. Kein Versuch, automatisch alle historischen Layouts zu unterstützen (YAGNI).
- **Robust gegen Drift innerhalb der Annahme**: Neue Sub-Komponenten unter `gitlab/`, neue `_call_nix_update`-Calls, neue Modul-Refs werden automatisch erfasst, ohne Skill-Änderung.
- **Reihenfolge im `import-pkgs`-Skill**:
  1. Discovery-Liste herleiten.
  2. `<linie>/pkgs/` leeren (vor Copy).
  3. Dateien aus nixpkgs kopieren.
  4. `<linie>/pkgs/.manifest.toml` schreiben (Pfad+SHA pro Datei).
  5. Validate: `validate-pkgs-manifest` (Discovery=Manifest), `validate-pkgs-identity` (Byte-Match).
  6. Microcommit: `<linie>: pkgs: import from nixpkgs@<short-rev>`.
  7. `<linie>/overlays.nix` regenerieren.
  8. `nix flake show --json` als Eval-Validierung.
  9. Microcommit: `<linie>: pkgs: regenerate overlays.nix`.

## 9. pkgs Updaten und update.py-Patches

- **Split-Storage**:
  - **`.patch`-Files**: per-Linie unter `<linie>/patches/<NN>-<name>.patch`, **committed**. Jede Linie hat ihre eigene Kopie und kann temporär divergieren (z.B. weil legacys update.py-Baseline aus älterem nixpkgs-Recipe stammt und ein leicht anderer Diff-Kontext gilt).
  - **`.toml`-Metadaten**: global unter `./.claude/patches/update-py/<NN>-<name>.toml`, **gitignored** (kein force-add). `.toml` beschreibt das line-agnostische Intent; die `.patch` ist der konkrete Diff pro Linie.
- **Reproduzierbarkeit von `.toml`** beim Frisch-Clone (`.claude/` initial leer):
  - **Bootstrap-Patches** (origin=`bootstrap`): `.toml`-Inhalt ist als Konstante im `update-pkgs`-Skill-Source-Code. Skill seedt `./.claude/patches/update-py/<NN>.toml` bei jedem Lauf, falls Datei fehlt.
  - **Agent-extended Patches** (origin=`agent`): `.toml`-Inhalt ist im Commit-Body des Patches-anlegenden Microcommits als Markdown-Codeblock (siehe §14). Skill rekonstruiert `.toml` per `git log -p <linie>/patches/<NN>.patch` + Block-Extract.
- **Per-Feature-Split** mit numerischem Prefix (Bootstrap-Set):
  - `00-gitlab-repo-search-param`: `search`-Parameter in `GitLabRepo.tags`, notwendig weil historische Tags ausserhalb der Default-100-most-recent-Window fallen.
  - `01-omnibus-container-registry-version-lookup`
  - `02-update-gitlab-runner-command`
  - `03-update-all-passes-rev`
- **`.toml`-Schema** pro Patch: `description`, `added_on`, `origin` (`bootstrap | agent | manual`), `added_for_version`, optional `obsolete_if` (POSIX-Shell-Snippet, exit 0 = obsolet).
- **Die vier Bootstrap-Patches haben kein `obsolete_if`** — dauerhaft.
- **Apply-Pyramide**:
  1. `patch --forward` (strict).
  2. `git apply --3way --whitespace=fix`.
  3. **Regen-Iteration durch Agent** (Intent-Driven, genau eine): Agent liest `.toml.description` + aktuelles (post-pin) `update.py` + nicht-anwendbaren `.patch`, erzeugt neuen Diff der das gleiche Intent gegen den neuen Kontext realisiert, schreibt neuen `.patch` (überschreibt alten), versucht Apply nochmal. **Hard-Stop bei leerer `.toml.description`** — ohne Intent kein Regen, direkt zu Stage 4. **Regen-Limit = 1** — bei Re-Failure direkt zu Stage 4.
  4. Eskalieren (Item als `failed`, RECOVERY.md, Mensch entscheidet).
- **Pruning** am Anfang jeder Versionsupdate-Iteration, direkt nach `pin-nixpkgs`, bevor `apply`. Pruning entfernt `<linie>/patches/<NN>.patch` und `./.claude/patches/update-py/<NN>.toml`. Microcommit: `<linie>: patches: prune <NN> (obsolete: <reason>)`.
- **Agent-Extension**: bei build-failure durch Patch-Defekt fügt Agent einen neuen `<linie>/patches/<NN>-<name>.patch` hinzu (committed) und schreibt parallel `./.claude/patches/update-py/<NN>-<name>.toml` (lokal, gitignored). `origin = "agent"`. `obsolete_if` falls maschinen-evaluierbar formulierbar, sonst leer. Commit-Body enthält `.toml`-Inhalt als Markdown-Codeblock (Reproduzierbarkeits-Quelle, siehe oben).
- **`run-update-py`**: `./update.py --verbosity DEBUG update-all --rev v<X.Y.Z>-ee` im `<linie>/pkgs/by-name/gi/gitlab/`-Verzeichnis. Lässt den Working-Tree **dirty** — **kein** Commit an dieser Stelle (kein monolithischer „run update.py"-Commit, der alle geänderten Dateien bündelt).
- **Build-Loop**: für jedes Manifest-Paket `nix build` — **sequentiell, ein Paket pro `nix build`-Call**, kein `nix build .#a .#b … --keep-going`-Parallel-Batch. Bei Erfolg **ein Commit pro Paket** `<linie>: pkgs: build <pkg> @ <version>`, der **nur die Dateien dieses Pakets** staged und den in `run-update-py` erzeugten Version-Bump dieses Pakets mit-committet — also erst nach grünem Build. Kein Diff → kein Commit. Bei Fehler: Hypothesen-Reparatur (siehe §11), Commit erst nach grünem Build. **Build-Reihenfolge: gitlab zuerst**, dann die restlichen Attrs — weil `gitlab/data.json` die gitlab-Version *plus* die `passthru`-Versionspins der Komponenten (`GITALY_SERVER_VERSION`, `GITLAB_KAS_VERSION`, …) trägt und damit in den gitlab-Commit gehört. `gitlab-workhorse` liegt physisch unter `gitlab/gitlab-workhorse/`, ist aber eigenes Overlay-Paket → der gitlab-Commit **exkludiert** dieses Unterverzeichnis (eigener Commit). Begründung sequentiell: load-sensitive Tests (beobachtet 2026-05-18 bei `gitlab-container-registry/registry/datastore` `TestLivenessProber_BeginCheck/same_host` mit 30ms-`time.Sleep` innerhalb 50ms-`WithMinProbeInterval`) failen unter konkurrierender CPU-Last reproduzierbar; Solo-Build derselben drv passt deterministisch. Production-Verhalten ist korrekt, der Test ist load-sensitive — sequentieller Build vermeidet das ohne Test-Skip.

## 10. modules/tests Importieren und Renames

- **Dynamische Discovery**, kein Pfad-Hardcode:
  - **Modules**: Dateien in `nixpkgs/nixos/**` die `options.services.gitlab\b` oder `options.services.gitlab-runner\b` deklarieren (Declaration, nicht nur Reference).
  - **Tests**: Dateien in `nixpkgs/nixos/tests/**` die `services.gitlab(-runner)?.enable = true` setzen, plus Einträge in `all-tests.nix` mit gitlab*/gitaly*/gitlab-runner*-Namen.
- **Transitive Test-Dependencies**: entdeckte Test-Files werden auf JEDE Form von Datei-Referenz gescannt — sowohl `import ./X.nix`/`import ../X.nix` (Funktions-Imports) als auch `imports = [ X.nix Y.nix ]` (NixOS-`imports`-Liste mit bare-paths, einzeilig oder mehrzeilig). Dependencies werden rekursiv mitkopiert (z.B. `tests/gitlab.nix` → `tests/ssh-keys.nix` UND `tests/common/user-account.nix`). Algorithmus: aus jedem Test-File alle `\b[\w./-]+\.nix\b`-Pfad-Literale extrahieren (z.B. `rg -oP '[\w./-]+\.nix\b'`), durch relative Resolution zur Test-Datei in absolute Pfade umrechnen, gegen den nixpkgs-Tree filtern (nur existente Files), kopieren, auf deren Refs rekursieren. Kommentare/Docstrings können false-positive Pfade enthalten — wenn non-existent im nixpkgs-Tree, ignorieren.
- **Heutiger Stand** (für Plan-Tests, nicht hardcoded): 1 Modul jeweils (`misc/gitlab.nix` + `continuous-integration/gitlab-runner.nix`), 1 Test (`tests/gitlab.nix` mit Dependency auf `tests/ssh-keys.nix`). Es gibt **kein** separates `gitlab-pages`-NixOS-Modul — `gitlab-pages` ist nur als interner `systemd.services.gitlab-pages` im gitlab-Modul.
- **`<linie>/modules.nix`** importiert beide entdeckten Module.
- **`<linie>/tests.nix`** exposed alle entdeckten Tests via `runTest`-Pattern wie in nixpkgs `all-tests.nix`.
- **Rename-Pipeline** (Bash + `sed`, 6 Passes pro File, idempotent):
  ```sh
  # Pass 1: systemd-Unit-Refs taggen (schützen vor Pass 2/3)
  sed -i 's|systemd\.services\.|__SYSTEMDX__.|g' "$file"
  # Pass 2: dotted services.gitlab-runner.* → services.gitlab-nix-runner.*
  sed -i -E 's|services\.gitlab-runner([^a-zA-Z0-9_-])|services.gitlab-nix-runner\1|g' "$file"
  # Pass 3: dotted services.gitlab.* → services.gitlab-nix.* (matched NICHT wenn 'gitlab' von Word/Hyphen gefolgt wird)
  sed -i -E 's|services\.gitlab([^a-zA-Z0-9_-])|services.gitlab-nix\1|g' "$file"
  # Pass 4: List-of-Strings option-paths innerhalb imports=[…]-Block (gitlab-runner zuerst)
  sed -i '/^  imports = \[$/,/^  \];$/ s|"gitlab-runner"|"gitlab-nix-runner"|g' "$file"
  # Pass 5: List-of-Strings option-paths innerhalb imports=[…]-Block (gitlab bare)
  sed -i '/^  imports = \[$/,/^  \];$/ s|"gitlab"|"gitlab-nix"|g' "$file"
  # Pass 6: systemd-Tag rückgängig
  sed -i 's|__SYSTEMDX__\.|systemd.services.|g' "$file"
  ```
  - Geschützt durch Pass 1: alle `systemd.services.gitlab*`-Unit-Namen (gitlab, gitlab-workhorse, gitlab-sidekiq, gitlab-backup, gitlab-pages, gitlab-runner-clear-docker-cache, gitaly, etc.) — bleiben unverändert.
  - Korrekt umbenannt: `services.gitlab`, `services.gitlab.host`, `services.gitlab.statePath`, `services.gitlab.pages.settings.*`, `services.gitlab-runner`, `services.gitlab-runner.services.*`, sowie Test-Refs `nodes.gitlab.services.gitlab.*` (nur das mittlere `services.gitlab` wird ersetzt, `nodes.gitlab` bleibt als VM-Node-Name) und List-of-Strings option-paths innerhalb `imports = [...]`-Block (z.B. `[ "services" "gitlab" "workDir" ]` in `mkRenamedOptionModule`/`mkRemovedOptionModule`-Calls).
  - **Validation nach Rename** (zwei statische Checks; `nix flake check` ist der semantische Final-Check):
    ```sh
    # Check A: dotted-pattern leftovers (außerhalb systemd.services.)
    leftover=$(rg 'services\.gitlab[^a-zA-Z0-9_-]' "$file" | rg -v 'systemd\.services\.gitlab')
    [ -z "$leftover" ] || { echo "rename incomplete (dotted): $leftover"; exit 1; }
    # Check B: list-of-strings leftovers innerhalb imports=[…]-Block
    list_leftover=$(awk '/^  imports = \[$/,/^  \];$/' "$file" | rg '"gitlab(-runner)?"')
    [ -z "$list_leftover" ] || { echo "rename incomplete (list-strings): $list_leftover"; exit 1; }
    ```
    `nix flake check` fängt etwaige verbleibende Duplikate (z.B. `mkRenamedOptionModule`-Pfade die statischen Checks entgehen) durch duplicate-option-declaration-Fehler beim Modul-Load.
- **Doku-Datei**: `gitlab.md` (das Manual-Snippet aus `nixos/modules/services/misc/`) → `gitlab-nix.md` mit gleicher Rename-Pipeline angewendet (Code-Beispiele und Option-Referenzen automatisch umgeschrieben).
- **Migration-Friendly Defaults**: NUR die Option-Wurzel wird umbenannt. KEEP unverändert: systemd-Unit-Namen (`gitlab`, `gitlab-workhorse`, `gitlab-sidekiq`, etc.), Default-OS-User (`services.gitlab.user`-Default), Default-`statePath`, GitLab-interne Config-Schemas, Test-VM-Node-Namen.
- **Anti-Collision-Assertion** in `gitlab-nix.nix` und `gitlab-nix-runner.nix`:
  ```nix
  assertions = [
    {
      assertion = !(config.services.gitlab.enable or false);
      message = "services.gitlab-nix and services.gitlab cannot be enabled simultaneously.";
    }
  ];
  ```
  Analog für `gitlab-runner`. Verhindert Unit-/Pfad-Konflikt zur Laufzeit, wenn jemand versehentlich beides aktiviert.
- **Manifest-File** `<linie>/nixos/.manifest.toml` analog zu pkgs.

## 11. Test-Failure-Handling

- **Alle Integrationstests laufen, jedes Mal** (`nix flake check`). Mehrtägiger Bootstrap akzeptiert. Production-Verlässlichkeit > Tempo.
- **Hypothesen-Loop**:
  - Pro Failure-Iteration: Test-Log lesen, Hypothese formulieren, gezielte Korrektur, re-run.
  - **Stop-Kriterium 1 — Normalisierte Failure-Signatur**: aus dem Test-Log wird ein Tupel `(Test-Name, finale Assertion-Message ohne Pfade/Timestamps/PIDs, erste 3 Stack-Frames ohne Adressen)` extrahiert und gehasht. Roh-Diff der Log-Zeilen wird **nicht** verwendet (Timestamps, `/nix/store/<hash>`-Pfade, VM-PIDs würden den Diff fast nie leer machen). Wenn die Signatur über zwei aufeinanderfolgende Failure-Iterationen identisch ist → kein Lern-Fortschritt → eskalieren.
  - **Stop-Kriterium 2 — Hartes Iterations-Ceiling N=5**: nach 5 inhaltlich verschiedenen Hypothesen ohne Fix wird das Item `failed`, RECOVERY.md geschrieben (alle 5 Hypothesen + Logs), Mensch entscheidet. Begründung: nach 5 Fehlversuchen ist die Wahrscheinlichkeit, dass die 6. die richtige ist, niedriger als die, dass das Modell auf falscher Fährte ist. Cost-Cap.
  - **Stop-Kriterium 3 — Pre-Commit-Guard auf verbotene Tokens**: vor jedem Microcommit innerhalb des Hypothesen-Loops läuft Regex-Check auf `git diff --cached` gegen `(?:^\+).*(skip|xfail|meta\.broken\s*=\s*true|pendingTest|mock|TODO\(skip\))`. Treffer → Commit blockiert, Iteration als `failed` markiert, RECOVERY.md. Mechanische Durchsetzung des Parity-Leitprinzips.
  - **Parity-zu-GitLab als Leitprinzip**: jede Korrektur muss GitLab's intendierte Funktionalität bewahren. Keine Test-Skips, keine Mocks, keine Verhaltens-Degradationen. (Stop-Kriterium 3 ist der mechanische Enforcer.)

## 12. Catastrophic Recovery

- **Lockfile**: `.claude/loop.pid` mit PID + ISO-Timestamp. Loop-Start ruft `loop-lock acquire`:
  - Existiert + PID alive (`kill -0`) → abort.
  - Existiert + PID dead → stale, claimen.
  - Existiert nicht → claimen.
  - Loop-Ende oder Crash-Trap ruft `loop-lock release`.
- **Detection beim Restart**: `worklist`-Scan auf `in_progress`-Items. 0 = normal, 1 = catastrophic recovery, >1 = bug.
- **Recovery-Policy R1 (defensive)**:
  - Item auf `failed` setzen mit Note "catastrophic mid-iteration, see RECOVERY.md".
  - `.claude/RECOVERY.md` schreiben mit Snapshot: letzter Microcommit-Subject, Branch/HEAD, Working-Tree-Status, recent microcommits seit Iterations-Anker, Linien-Branches, Tags, Handlungs-Empfehlungen.
  - Loop terminiert fail-fast.
  - Mensch entscheidet: revert (`git reset --hard <anker>`), manuell weitermachen, oder skip.
- **Iterations-Anker** = Marker-Commit `<linie>: begin <X.Y.Z>` als erster Microcommit jeder Iteration. Erleichtert `git log --grep`-basiertes Anker-Finding.

## 13. Push-Policy

- **Nur der Mensch pushed**. Agent committed und tagged ausschließlich lokal, niemals `git push`.
- **Bootstrap-Phase**: kein Push, bis alle drei Linien-Branches (`legacy`, `stable`, `latest`) mindestens einen Release-Tag haben. Bis dahin ist die Repo local-only. Damit sehen Konsumenten nie einen halbleeren `github:flake/stable`-Branch.
- **Erster Push** (am Ende von Bootstrap): `git push origin main legacy stable latest --tags`.
- **Steady-State**: nach Release-Batch ruft Mensch `summarize-pending-push`-Skill auf für Pre-Push-Review, dann manuell `git push origin main <linien-branches> --tags`.

## 14. Microcommit-Konventionen

- **Format**: `<linie>: [<scope>:] <imperative verb> <object>`.
- **Iterations-Klammer**: erste und letzte Microcommit jeder Iteration sind Marker-Commits `<linie>: begin <X.Y.Z>` und `<linie>: end <X.Y.Z>+<linie>`. Letzterer Body enthält Release-Summary (GitLab-Version, nixpkgs-rev, Tests pass, Tag).
- **`begin`-Marker carries den `branch.nix`-Flip** zur Iterations-Linie. Falls die vorherige Iteration dieselbe Linie hatte und `branch.nix` damit unverändert bleibt, wird der `begin`-Commit per `git commit --allow-empty` erzeugt — der Marker bleibt als Iterations-Anker (§12) eindeutig per `git log --grep '^<linie>: begin'` auffindbar.
- **Subject-Beispiele**:
  - `legacy: pin nixpkgs to a481b62 for 18.2.8`
  - `legacy: pkgs: clear before re-import`
  - `legacy: pkgs: import from nixpkgs@a481b62`
  - `legacy: pkgs: write manifest`
  - `legacy: pkgs: regenerate overlays.nix`
  - `legacy: patches: prune 02-... (upstream absorbed)`
  - `legacy: patches: apply update-py patches`
  - `legacy: pkgs: build gitlab @ 18.2.8` (gitlab zuerst; trägt `data.json` inkl. passthru-Pins + Bump)
  - `legacy: pkgs: build gitaly @ 18.2.8` (trägt gitalys eigenen Bump; kein separater update.py-Commit)
  - `legacy: pkgs: fix gitaly: bump ruby gem set`
  - `legacy: nixos: import modules from nixpkgs@a481b62`
  - `legacy: nixos: rename services.gitlab → services.gitlab-nix`
  - `legacy: nixos: inject anti-collision assertion`
  - `legacy: release: tag 18.2.8+legacy`
- **Body**: leer für Routine, kurze Hypothese für build-fix-Commits, TOML-Metadaten als Markdown für agent-extended patches, Release-Summary für `end`-Marker.
- **Trailer** `Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>` nur an `begin`/`end`-Marker-Commits (Iterations-Klammer), nicht an internen Microcommits.
- **Tense**: imperativ ("add foo", nicht "added foo").

## 15. Skill-Inventar

13 Skills + 1 Entry-Point. Granularität F2 (Phasen-grob). Status: ✓ = vorhanden, ⏳ = TBD (im Inventar gelistet, aber noch nicht implementiert — `.claude/skills/<name>/SKILL.md` fehlt).

### Entry-Point
- `release-pipeline` ✓ — Ralph-Loop-Orchestrator. Ruft per Skill-Tool: `recovery` → `loop-lock acquire` → `worklist pick-next` → begin-Marker (inline bash) → Dispatch (Versionsupdate vs. Rotation) → Phasen-Skills → `release` → `loop-lock release`.

### Phasen-Skills
1. `worklist` ✓ — TOML I/O. Subcmds: `pick-next`, `mark-status`, `add-item`, `get`.
2. `pin-nixpkgs` ✓ — 4-stage Heuristik + `flake.lock`-Update + Worklist-rev-Caching.
3. `import-pkgs` ✓ — Discovery + leeren + copy + manifest + overlay + Validate.
4. `update-pkgs` ✓ — Patches (seed/prune/apply/extend) + update.py-Run + Build-Loop + Hypothesen-Reparatur.
5. `import-modules-tests` ✓ — Discovery + copy + regen + rename + Assertion + flake-check.
6. `release` ✓ — End-Marker + FF + Tag + Worklist-done.
7. `rotate-linie` ⏳ — Per-Ziel-Linie Rotation. Wird erst bei erster Rotation gebraucht (nicht im Bootstrap-Pfad).

### Loop-Infrastruktur
8. `loop-lock` ✓ — PID-Mutex (acquire/release).
9. `recovery` ✓ — in_progress-Detection + RECOVERY.md.

### Mensch-Skills (außerhalb Loop)
10. `generate-worklist` ⏳ — initiale Worklist aus externen Quellen + Tags. Bisher manuell befüllt.
11. `detect-new-releases` ⏳ — Steady-State Worklist-Append. Gebraucht erst nach Bootstrap-Abschluss.
12. `summarize-pending-push` ⏳ — Pre-Push-Review. Gebraucht vor erstem Push am Ende von Bootstrap.
13. `list-agent-patches` ⏳ — Review agent-origin Patches.

### Invocation-Vertrag

Alle Phasen-Skills + Loop-Infrastruktur werden von `release-pipeline` via Skill-Tool aufgerufen (§6). Args-Format: ein einzelner String, Felder space-separated, positional. Skills, die Werte zurückgeben (z.B. `worklist pick-next`), drucken shell-assignments auf stdout (z.B. `LINIE=legacy\nVERSION=18.9.0\n…`), die das aufrufende release-pipeline per `eval "$(…)"` einliest.

| Skill | Args | Returns auf stdout |
|---|---|---|
| `recovery` | `check` | (nichts; non-zero exit + RECOVERY.md bei catastrophic state) |
| `loop-lock` | `acquire` \| `release` | (nichts; non-zero exit bei live PID) |
| `worklist` | `pick-next` | `INDEX=… LINIE=… VERSION=… TYPE=… SOURCE_LINIE=… FRESH_MINOR=… NIXPKGS_REV=… NOTES=…` (oder leer = EMPTY) |
| `worklist` | `get <idx>` | shell-assignments wie pick-next |
| `worklist` | `mark-status <idx> <status> [notes=...]` | (nichts) |
| `worklist` | `add-item <toml-fragment>` | (nichts) |
| `pin-nixpkgs` | `<linie> <version> <idx> <base-ref>` | (nichts; cached rev in worklist) |
| `import-pkgs` | `<linie> <nixpkgs-rev>` | (nichts) |
| `update-pkgs` | `<linie> <version> <nixpkgs-rev>` | (nichts) |
| `import-modules-tests` | `<linie> <nixpkgs-rev>` | (nichts) |
| `release` | `<linie> <version> <nixpkgs-rev> <idx>` | (nichts; tag + FF + mark-done) |
| `rotate-linie` ⏳ | `<linie> <source-linie>` | (nichts) |

Non-zero exit eines beliebigen Phasen-Skills bricht die release-pipeline-Iteration ab; das in_progress-Item bleibt für den nächsten Loop-Start sichtbar, wo `recovery` es als orphan erkennt (DESIGN §12).

**Arg-Injection-Konvention (Pflicht für jedes SKILL.md).** Die Skill-Arg-Injection ersetzt bare `$1`/`$2`/…/`$9` (und `$ARGUMENTS`) **textuell im gesamten Body — auch in Code-Fences**. Ein `awk '{print $1}'` oder ein Helper-`local x=$1` wird dadurch mit den Aufruf-Args überschrieben. Regel:

1. Die injizierten Positional-Args **genau einmal** an benannte UPPERCASE-Globals binden (`LINIE="$1"; VERSION="$2"; …`). Das ist die **einzige** Zeile mit bare `$N`.
2. Alles darunter nutzt die benannten Globals; Helper lesen sie direkt oder bekommen Per-Call-Inputs über **benannte Env-Vars** (`pkg="$p" my_helper`), nie über Positional-Params.
3. awk/sed/rg-Field-Refs `$N`-frei schreiben: `awk '{print $1}'`→`cut`, `awk -F. '{print $1}'`→`cut -d.`, `rg -r '$1'`→`sed -nE 's/…(cap)…/\1/p'`. Injection-**sicher** sind: sed-Backrefs `\1`, `${1}`/`${PIPESTATUS[0]}` (braced), `$@`/`$*`, awk-Programme nur mit benannten Vars.

Helper, die positional von Dritten aufgerufen werden (z.B. `worklist_mark_status <idx> <status>` per `xargs`), nutzen die braced Form `${1}`/`${2}`.

## 16. Tooling

- **Bash + Standard Linux CLI only** für alle Skript-Implementierungen. Kein Python, kein Node.js, keine anderen Runtime-Sprachen.
- **TOML**: `dasel` (Erstwahl), Alternativen `tq`/`taplo`. Erstwahl im `devShells.default` der flake bereitstellen.
- **JSON**: `jq`.
- **HTTP**: `curl`.
- **Diff/Patch**: heredoc + `diff` + `patch` + `git apply`.
- **Version-Compare**: `sort -V` oder `dpkg --compare-versions`.
- **Search**: `rg` (ripgrep).
- **Subprocess-Aufrufe in upstream Python-Tools** (z.B. `update.py`) sind erlaubt — wir invoken sie, implementieren sie nicht.

## 17. .claude/-Layout

Committed sind nur `DESIGN.md` und die Skills, die eine Iteration fährt (`release-pipeline`, `worklist`, `loop-lock`, `recovery`, `pin-nixpkgs`, `import-pkgs`, `update-pkgs`, `import-modules-tests`, `release`) — Whitelist in `.gitignore`. Alles andere ist lokal: `WORKLIST.toml` legt jeder Operator selbst an bzw. hängt das Ziel-Item an; die `.toml`-Metadaten regenerieren `update-pkgs` (Bootstrap-Konstanten, Agent-Patches aus dem Commit-Body). Patch-Trennung beachten: `.patch`-Files liegen in `<linie>/patches/` (committed), nur die `.toml`-Metadaten leben hier (§9).

```
.claude/
├── WORKLIST.toml              # Worklist-State (Scheduler)
├── loop.pid                   # Lockfile
├── RECOVERY.md                # Bei catastrophic abort
├── DESIGN.md                  # Dieses Dokument
├── cache/
│   ├── all-releases.xml       # GitLab Atom-Feed (§4 Primärquelle), via curl on-demand
│   └── endoflife-gitlab.md    # Aktueller Stand von endoflife.date/products/gitlab.md (§4 Fallback für <3-Versionen-Bundles), via curl on-demand
├── patches/
│   └── update-py/             # NUR .toml-Metadaten (line-agnostic Intent)
│       ├── 00-gitlab-repo-search-param.toml
│       ├── 01-omnibus-container-registry-version-lookup.toml
│       ├── 02-update-gitlab-runner-command.toml
│       ├── 03-update-all-passes-rev.toml
│       └── ... (weitere Agent-extended .toml)
├── worklog/                   # Build-Logs, Test-Logs, transient
└── skills/
    ├── grill-me/              # bereits vorhanden, force-added (Ausnahme)
    ├── release-pipeline/      # Entry-Point-Prompt
    ├── worklist/
    ├── pin-nixpkgs/
    ├── import-pkgs/
    ├── update-pkgs/
    ├── import-modules-tests/
    ├── release/
    ├── rotate-linie/
    ├── loop-lock/
    ├── recovery/
    ├── generate-worklist/
    ├── detect-new-releases/
    ├── summarize-pending-push/
    └── list-agent-patches/
```

## 18. Konsumenten-Vertrag (Public Interface)

- `github:<flake>/<linie>` (Branch) — neueste Version der Linie.
- `github:<flake>/X.Y.Z+<linie>` (Tag) — exakt diese Version dieser Linie.
- `flake.overlays.gitlab-nix` (auch `overlays.default`) — überschreibt `pkgs.gitlab`, `pkgs.gitaly`, etc. mit linien-versionierten Builds und exposed zusätzlich `pkgs.gitlab-nix.{gitlab,gitaly,...}`.
- `flake.nixosModules.gitlab-nix` (auch `nixosModules.default`) — stellt `services.gitlab-nix.*` und `services.gitlab-nix-runner.*` zur Verfügung. Migrations-friendly (Unit-Namen/User/statePath = vanilla-Defaults). Anti-Collision-Assertion verhindert Parallel-Aktivierung mit vanilla.
