---
name: pin-nixpkgs
description: Resolve the nixpkgs revision that ships the gitlab recipe closest to the target version, update flake.lock via --override-input, cache the rev in the worklist, and microcommit. DESIGN §7 (4-stage heuristic) with the DESIGN §7 backfill override (current NixOS stable instead of nixos-unstable while backfilling). Resolves the canonical nixos/nixpkgs remote by URL and fetches the base branch before resolving.
---

# pin-nixpkgs — Resolve and apply the per-iteration nixpkgs pin

DESIGN §7. Picks the rev that ships the closest available gitlab recipe for `X.Y.Z`, locks it into `flake.lock`, caches it in the worklist row, and commits.

## Inputs

- `LINIE` — active line (from `worklist pick-next`).
- `VERSION` — `X.Y.Z` target (from `worklist pick-next`).
- `INDEX` — worklist row index (so we can cache `nixpkgs-rev` back).
- Bootstrap-mode flag: while backfilling, branch base is the newest `nixos-XX.YY` stable branch; in steady state `nixos-unstable` (DESIGN §7 Backfill-Override).

## Arguments (Invocation-Vertrag, DESIGN §15)

Invoked as `pin-nixpkgs <linie> <version> <idx> <base-branch>`. `<base-branch>` is a **plain branch name** (e.g. `nixos-26.05` or `nixos-unstable`) — *not* a `remote/branch` ref. The skill resolves the canonical remote itself (see below) and never assumes `origin`.

Bind the injected args **once**, here — this is the only place the Skill arg-injection touches. Everything below uses the named variables; no other `$1`/`$2`/`$N` appears in this file (awk/sed field extraction uses `cut`/`read`/backrefs), so the injection can never clobber e.g. an `awk '$1'` (TODO #6):

```bash
LINIE="$1"; VERSION="$2"; INDEX="$3"; BASE_BRANCH="$4"
```

## Execution environment

Run every bash snippet below inside `nix develop -c bash -c '…'` so `dasel`/`jq`/`git`/`nix`/`awk`/`sha256sum` are on PATH. Do not rely on the ambient shell — the non-interactive PATH has intermittently lacked even coreutils, which silently corrupted hash-based validation (TODO #3). The lazy-`packages` fix in `flake.nix` (`packages = pkgs.gitlab-nix;`) is verified: a broken package attr fails `nix build .#<pkg>` but leaves `nix develop` green.

## Channel selection

- Steady state → `BASE_BRANCH=nixos-unstable` (DESIGN §7).
- Bootstrap (DESIGN §7 backfill window) → `BASE_BRANCH=nixos-XX.YY` (current NixOS stable; the release-pipeline derives this dynamically — see its `bootstrap_base_ref`).

The base branch is resolved against a **freshly fetched remote-tracking ref** on the canonical nixos/nixpkgs remote (see "Prereq" below), never a bare local branch which may be stale or checked out elsewhere. We never query GitHub over the network for the log sweep — only a targeted `git fetch` of the one base branch up front.

## 4-stage heuristic (DESIGN §7)

For target `X.Y.Z` (e.g. `18.2.8`):

1. **Exact-subject-match** — `git log --first-parent BASE_REF -- $RECIPE_PATHS` for subject literal `gitlab: ... -> X.Y.Z`. On multiple hits prefer the merge commit (the bump and its merge commit are both reachable; the merge commit is what `flake-input github:NixOS/nixpkgs/<rev>` actually resolves to on the channel).
2. **Major.Minor backward** — highest `gitlab: ... -> X.Y.<≤Z>` on the same `X.Y` line (first-parent). Justification: nixos-unstable skips patch versions; the recipe structure within a minor is stable enough that `update.py --rev v<X.Y.Z>-ee` rewrites the hashes/SHAs on top.
3. **Major.Minor forward** — lowest `gitlab: ... -> X.Y.<>Z>` on the same `X.Y` line (first-parent). Triggers when nixpkgs jumped to a later patch than our target.
4. **Date fallback** — most recent first-parent commit on `BASE_REF` within 7 days after the GitLab release date. Only if stages 2 and 3 are empty (the X.Y was never in nixpkgs).

If all four fail → abort and let the operator decide. Pin is mandatory.

## Recipe path filter

Path filter for `git log`: the single directory **`pkgs/by-name/gi/gitlab/`**. Justification:

- DESIGN §7's original suggestion `rg 'owner = "gitlab-org"'` only matches Nix files with the literal `owner = "gitlab-org"`. The actual version-bump file is `gitlab/data.json` (JSON, no owner literal), and `gitlab/package.nix` uses `fetchFromGitLab` with `owner = data.owner` — both fall outside the regex. (The repo memory `feedback_…` flags this; DESIGN §7 should be reconciled on the next grill pass.)
- A multi-path filter combined with `--full-history` exhibits a path-simplification quirk on nixpkgs branches where some of the listed paths only exist later in history (e.g. `gitlab-kas/package.nix`). The query then returns empty for older bumps.
- Single-dir filter `-- pkgs/by-name/gi/gitlab/` plus `--full-history` is stable across both `nixos-unstable` and `nixos-25.11`, and is the directory every `gitlab: ... -> X.Y.Z` merge touches via `data.json`. Verified: returns `6251e94 18.2.5` as the Stage-2 hit for target `18.2.8` (matches the Phase-1 hand-walk pin).

If a future refactor relocates the gitlab recipe out of `pkgs/by-name/gi/gitlab/`, the skill fails fast (empty Stage 1-3) and the operator updates this filter.

## Prereq: local nixpkgs checkout + canonical remote

We need a clone of nixpkgs to grep `git log --first-parent`. Standard location for this repo (already gitignored): `./nixpkgs`. Bootstrap with:

```bash
[ -d nixpkgs/.git ] || git clone --filter=blob:none https://github.com/NixOS/nixpkgs nixpkgs
```

**Do not assume `origin`.** In this repo's clone `origin` is the mayflower *fork*; the real `nixos/nixpkgs` is under a different remote name (`upstream`). For reproducibility via `github:NixOS/nixpkgs/<rev>` (DESIGN §7) the resolved rev **must** live on the real nixos/nixpkgs — a fork- or stale-local rev is not guaranteed reproducible (TODO #1). Resolve the canonical remote by URL, then fetch the base branch before resolving:

```bash
resolve_canonical_remote() {
  # The remote whose fetch URL is github.com/NixOS/nixpkgs (matches https and ssh forms).
  git -C ./nixpkgs remote -v \
    | grep -iE 'github(\.com)?[:/]nixos/nixpkgs(\.git)?[[:space:]]+\(fetch\)$' \
    | head -1 | cut -f1
}
```

The clone is gitignored; never `git add nixpkgs`.

## Recipe (the actual sequence)

Args are already bound to `LINIE`/`VERSION`/`INDEX`/`BASE_BRANCH` (see "Arguments" above). The recipe below is deliberately **`$N`-free** below the binding line: bump extraction runs through a `while read -r rev ver` loop and integer patch comparison in shell, so no awk/sed field reference (`$1`/`$2`) exists that the arg-injection could clobber (TODO #6).

```bash
set -o pipefail
NIXPKGS_CHECKOUT=./nixpkgs
WORKLIST=.claude/WORKLIST.toml
recipe_dir=pkgs/by-name/gi/gitlab/

# 1. Canonical remote + up-front fetch of the one base branch. Resolve against the
#    remote-tracking ref, never a bare local branch (TODO #1).
remote=$(resolve_canonical_remote)
[ -n "$remote" ] || { echo "pin-nixpkgs: no remote points at nixos/nixpkgs in $NIXPKGS_CHECKOUT" >&2; exit 1; }
git -C "$NIXPKGS_CHECKOUT" fetch --quiet "$remote" "$BASE_BRANCH" \
  || { echo "pin-nixpkgs: fetch $remote $BASE_BRANCH failed" >&2; exit 1; }
BASE_REF="$remote/$BASE_BRANCH"

# Emits "<rev> <to-version>" for `gitlab: ... -> X.Y.Z` bumps, newest-first (first-parent).
# Tolerates `[Backport …]` / `[25.11]` prefixes. sed backrefs (\1 \2) are injection-safe.
_bumps() {
  git -C "$NIXPKGS_CHECKOUT" log --first-parent --full-history "$BASE_REF" \
    --pretty='%H %s' -- "$recipe_dir" \
  | sed -nE 's/^([0-9a-f]+) .*gitlab: .* -> ([0-9]+\.[0-9]+\.[0-9]+).*$/\1 \2/p'
}

rev=""; stage=""
xy=${VERSION%.*}; tgt_patch=${VERSION##*.}

# Stage 1: exact subject match -> X.Y.Z (first-parent ⇒ merge commit when both exist).
while read -r r ver; do
  [ "$ver" = "$VERSION" ] && { rev=$r; stage=1; break; }
done < <(_bumps)

# Stage 2: same Major.Minor backward (highest patch ≤ Z; excludes the exact match — Stage 1).
if [ -z "$rev" ]; then
  best=-1
  while read -r r ver; do
    case $ver in
      "$xy".*) p=${ver##*.}
        if [ "$p" -le "$tgt_patch" ] && [ "$p" -gt "$best" ]; then best=$p; rev=$r; fi ;;
    esac
  done < <(_bumps)
  [ -n "$rev" ] && stage=2
fi

# Stage 3: same Major.Minor forward (lowest patch > Z).
if [ -z "$rev" ]; then
  best=1000000
  while read -r r ver; do
    case $ver in
      "$xy".*) p=${ver##*.}
        if [ "$p" -gt "$tgt_patch" ] && [ "$p" -lt "$best" ]; then best=$p; rev=$r; fi ;;
    esac
  done < <(_bumps)
  [ -n "$rev" ] && stage=3
fi

# Stage 4: date fallback (only if 2 and 3 both empty).
# Caller must export GITLAB_RELEASE_DATE (ISO-8601). We don't synthesise it.
if [ -z "$rev" ] && [ -n "${GITLAB_RELEASE_DATE:-}" ]; then
  upper=$(date -u -d "$GITLAB_RELEASE_DATE +7 days" +%Y-%m-%d)
  rev=$(git -C "$NIXPKGS_CHECKOUT" log --first-parent "$BASE_REF" \
        --since="$GITLAB_RELEASE_DATE" --until="$upper" \
        --pretty='%H' -- "$recipe_dir" | head -1)
  [ -n "$rev" ] && stage=4
fi

[ -n "$rev" ] || { echo "pin-nixpkgs: heuristic stages 1-4 exhausted for $VERSION on $BASE_REF" >&2; exit 1; }
printf 'pin-nixpkgs: stage %s rev %s (%s)\n' "$stage" "$rev" "$BASE_REF" >&2

# Apply via override-input (DESIGN §7, memory: nixpkgs-Pin via override-input).
nix flake lock --override-input nixpkgs "github:NixOS/nixpkgs/$rev"

# Cache in worklist row.
worklist_mark_status "$INDEX" in_progress nixpkgs-rev="$rev"

# Microcommit (DESIGN §14: "<linie>: pin nixpkgs to <short> for <X.Y.Z>").
short=${rev:0:7}
git add flake.lock
git commit -m "$LINIE: pin nixpkgs to $short for $VERSION"
```

## Bootstrap-base override (DESIGN §7)

While the worklist contains bootstrap-stop items (`type=versionsupdate` for legacy with versions in the backfill range), callers pass the current NixOS stable branch (e.g. `nixos-26.05`) as `<base-branch>`. The release-pipeline derives this **dynamically** (`bootstrap_base_ref` — highest `nixos-XX.YY` on the canonical remote), never hardcoded (TODO #2). Steady state uses `nixos-unstable`. Either way the skill passes a plain branch name and resolves the remote itself.

## Validation

After `nix flake lock --override-input` the agent should run a cheap sanity check to confirm the pin actually moved:

```bash
jq -r '.nodes.nixpkgs.locked.rev' flake.lock
# must equal $rev
```

Heavier validation (does the pin produce a buildable `pkgs.gitlab`?) is the job of the `import-pkgs` + `update-pkgs` phases — not this skill.

## Invariants

- Never edit `flake.nix` to change the nixpkgs URL — always use `--override-input` (memory: `feedback_nixpkgs_pin_via_override_input`). Subsequent iterations re-override; the lockfile is the truth.
- Never `git push`. Only the human pushes (DESIGN §13).
- One rev per iteration. No hybrid pins (DESIGN §7 — drift is caught downstream).
- The microcommit subject is `<linie>: pin nixpkgs to <short> for <X.Y.Z>` (DESIGN §14 example).

## Failure modes

- `nixpkgs/` checkout missing or stale → re-clone; the up-front `git fetch "$remote" "$BASE_BRANCH"` already refreshes the base branch each run, so a stale local branch can no longer cause a false "stages exhausted".
- No remote points at nixos/nixpkgs (only fork remotes) → `git -C nixpkgs remote add upstream https://github.com/NixOS/nixpkgs`.
- Stage 1-4 all empty → operator decision required. Common cause: nixpkgs never carried this X.Y line. Document via `worklist_mark_status $idx failed notes="pin-nixpkgs exhausted"` and stop the loop.
- `nix flake lock --override-input` exits non-zero → flake parse error or input name mismatch. Surface the error, do not commit.
