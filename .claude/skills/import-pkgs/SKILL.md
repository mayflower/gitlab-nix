---
name: import-pkgs
description: Discover the gitlab/gitlab-runner package set from the pinned nixpkgs revision, copy the relevant files into <linie>/pkgs/, write the manifest, validate, and regenerate <linie>/overlays.nix. Two microcommits (DESIGN §8).
---

# import-pkgs — Algorithmic discovery + copy + manifest + overlay

DESIGN §8. Run after `pin-nixpkgs` has updated `flake.lock`. The pinned nixpkgs lives at `./nixpkgs` (gitignored clone, see `pin-nixpkgs/SKILL.md`); the rev to use comes from `worklist[idx].nixpkgs-rev`.

## Inputs

- `LINIE` — active line.
- `NIXPKGS_REV` — full rev from worklist.
- `./nixpkgs/.git` — local checkout (must already have the rev locally; `git -C nixpkgs fetch` if not).

Invoked as `import-pkgs <linie> <nixpkgs-rev>` (DESIGN §15). Bind the injected args **once**, here — the only place the arg-injection touches. Everything below uses these named globals; the helper functions read them directly, and awk/rg field extraction is rewritten `$N`-free (sed backrefs / `cut`), so no bare `$1`/`$2`/`$N` survives to be clobbered (TODO #6):

```bash
LINIE="$1"; NIXPKGS_REV="$2"
```

## Sequence (DESIGN §8)

1. Derive discovery set (a ∪ b ∪ c).
2. Clear `<linie>/pkgs/`.
3. Copy files from the nixpkgs worktree at `NIXPKGS_REV`.
4. Write `<linie>/pkgs/.manifest.toml`.
5. Validate (manifest = discovery; bytes match nixpkgs at `NIXPKGS_REV`).
6. Microcommit: `<linie>: pkgs: import from nixpkgs@<short>`.
7. Regenerate `<linie>/overlays.nix`.
8. `nix flake show --json` as eval check.
9. Microcommit: `<linie>: pkgs: regenerate overlays.nix`.

## Discovery (a ∪ b ∪ c)

Entry points are **hardcoded**: `gitlab`, `gitlab-runner` (DESIGN §8 — these are the stable root names).

### Source (a): self + immediate subdir-tree

For each entry point, include:

- The entry's own dir: `pkgs/by-name/gi/<entry>/`.
- Every immediate sub-directory that has its own `package.nix` or `default.nix` (e.g. `gitlab/gitlab-workhorse/`). This rule covers sub-components that inherit `data.owner` from the parent and have no `owner = …` literal of their own.

```bash
NIXPKGS=./nixpkgs
REV="$NIXPKGS_REV"
# Use a worktree at REV so the discovery sees REV's tree, not the checkout's HEAD.
NIXPKGS_TREE=$(mktemp -d -p . nixpkgs-tree.XXXXXX)
trap 'rm -rf "$NIXPKGS_TREE"' EXIT
git -C "$NIXPKGS" archive "$REV" pkgs/by-name/gi | tar -x -C "$NIXPKGS_TREE"

discover_a() {
  local entry root
  for entry in gitlab gitlab-runner; do
    root="$NIXPKGS_TREE/pkgs/by-name/gi/$entry"
    [ -d "$root" ] || continue
    # The entry-dir itself.
    printf '%s\n' "pkgs/by-name/gi/$entry"
    # Any subdir that has its own package.nix or default.nix.
    find "$root" -mindepth 1 -maxdepth 2 -type d \
      \( -exec test -e {}/package.nix \; -o -exec test -e {}/default.nix \; \) \
      -print | sed "s|$NIXPKGS_TREE/||"
  done | sort -u
}
```

### Source (b): `_call_nix_update` siblings

`update.py` lives at `pkgs/by-name/gi/gitlab/update.py`. Parse its `_call_nix_update("X", ...)` calls; for each `X`, if `pkgs/by-name/gi/<basename-of-X>/` exists in the nixpkgs tree, include that directory.

Important: `_call_nix_update('gitlab-elasticsearch-indexer.codeParserBindings', …)` has a dotted name. Take the basename before the first dot (`gitlab-elasticsearch-indexer`).

```bash
discover_b() {
  local up="$NIXPKGS_TREE/pkgs/by-name/gi/gitlab/update.py"
  [ -f "$up" ] || return 0
  sed -nE "s/.*_call_nix_update\((['\"])([^'\"]+)['\"].*/\2/p" "$up" \
    | cut -d. -f1 \
    | sort -u \
    | while read -r name; do
        local d="pkgs/by-name/gi/$name"
        [ -d "$NIXPKGS_TREE/$d" ] && printf '%s\n' "$d"
      done
}
```

### Source (c): module-refs

After `import-modules-tests` has copied modules into `<linie>/nixos/`, scan them for `pkgs.<X>` references and intersect with `pkgs/by-name/gi/<X>/`. Source (c) is **deferred to the second pass** of the iteration — on the *first* import-pkgs run we only have (a) ∪ (b); (c) is folded in when `import-modules-tests` runs and finds a `pkgs.gitlab-something` that wasn't picked up.

Practically: in Phase 1 the modules referenced `pkgs.gitaly`, `pkgs.gitlab-pages`, `pkgs.gitlab-shell`, `pkgs.gitlab-workhorse`, `pkgs.gitlab-container-registry`, `pkgs.gitlab-elasticsearch-indexer`, `pkgs.gitlab-runner` — all already covered by (a) ∪ (b). So a degenerate (c) is fine for the bootstrap; record it as a hook for later.

## File enumeration per discovered directory

Each discovery yields a directory path. The *files* to copy are every regular file under that directory in `NIXPKGS_TREE` (recursive). No symlinks, no special files.

```bash
enumerate_files() {
  local dir
  while read -r dir; do
    find "$NIXPKGS_TREE/$dir" -type f -print | sed "s|$NIXPKGS_TREE/||"
  done | sort -u
}
```

## Clear + copy

```bash
import_pkgs_clear_copy() {
  # linie from the named global (TODO #6).
  rm -rf "$LINIE/pkgs"
  mkdir -p "$LINIE/pkgs"
  while read -r src; do
    # src is "pkgs/by-name/gi/<…>/<file>"; dst keeps the leading "pkgs/" so the
    # final layout is <linie>/pkgs/by-name/gi/…/<file>. Manifest paths (below)
    # are relative to <linie>/pkgs/ and therefore start with "by-name/…".
    local dst="$LINIE/$src"
    mkdir -p "$(dirname "$dst")"
    # `cp --preserve=mode` keeps the executable bit on scripts such as update.py.
    # `install -m 0644` would strip +x and the flake-app then fails on `exec ./update.py`.
    cp --preserve=mode "$NIXPKGS_TREE/$src" "$dst"
  done
}
```

## Manifest

`<linie>/pkgs/.manifest.toml` — header line is `source = "github:NixOS/nixpkgs?rev=<full-rev>"`, then one `[[files]]` block per copied file. Phase 1 wrote the entries in discovery order. We hand-write the TOML (no dasel round-trip — pkgs manifest is generated from scratch each import, so there's no header to preserve).

```bash
import_pkgs_write_manifest() {
  # linie/rev from the named globals (TODO #6).
  local manifest="$LINIE/pkgs/.manifest.toml"
  {
    printf 'source = "github:NixOS/nixpkgs?rev=%s"\n' "$NIXPKGS_REV"
    find "$LINIE/pkgs" -type f ! -name .manifest.toml -print | sort | while read -r f; do
      local rel=${f#"$LINIE/pkgs/"}
      local sha; sha=$(sha256sum "$f" | cut -d' ' -f1)
      printf '\n[[files]]\npath = "%s"\nsha256 = "%s"\n' "$rel" "$sha"
    done
  } > "$manifest"
}
```

## Validation

Two checks (DESIGN §8 step 5):

1. **Manifest = discovery** — every discovered file appears in the manifest and vice versa.
2. **Identity** — bytes of each manifest file match the corresponding file in `NIXPKGS_TREE`.

```bash
import_pkgs_validate() {
  # linie from the named global (TODO #6).
  local manifest="$LINIE/pkgs/.manifest.toml"
  # Identity check: sha256 of <linie>/pkgs/<rel> must match nixpkgs/<rel-with-pkgs-prefix>.
  dasel -i toml -o json < "$manifest" | jq -r '.files[] | "\(.path) \(.sha256)"' \
    | while read -r path sha; do
        local nx_sha; nx_sha=$(sha256sum "$NIXPKGS_TREE/pkgs/$path" 2>/dev/null | cut -d' ' -f1)
        if [ "$sha" != "$nx_sha" ]; then
          echo "import-pkgs: identity mismatch: $path (manifest=$sha, nixpkgs=$nx_sha)" >&2
          return 1
        fi
      done
  # Manifest=discovery: every copied file under <linie>/pkgs/ (minus .manifest.toml) is listed.
  local missing
  missing=$(comm -23 \
    <(find "$LINIE/pkgs" -type f ! -name .manifest.toml -print | sed "s|^$LINIE/pkgs/||" | sort) \
    <(dasel -i toml -o json < "$manifest" | jq -r '.files[].path' | sort))
  [ -z "$missing" ] || { echo "import-pkgs: files not in manifest: $missing" >&2; return 1; }
}
```

## Microcommit 1

```
<linie>: pkgs: import from nixpkgs@<short>
```

(8-char rev short, as in the Phase-1 commit `legacy: pkgs: import from nixpkgs@6251e94`.)

```bash
git add "$LINIE/pkgs"
git commit -m "$LINIE: pkgs: import from nixpkgs@${NIXPKGS_REV:0:7}"
```

## Overlay regeneration

`<linie>/overlays.nix` follows the Phase-1 shape:

```nix
final: prev:
let
  gitlab-nix = {
    <pkg> = final.callPackage ./pkgs/<rel-to-entry-file> { };
    …
  };
in
gitlab-nix // { inherit gitlab-nix; }
```

One key per discovered top-level package (directory under `pkgs/by-name/gi/`) **plus one per sub-component** (directory inside an entry that itself has `package.nix`/`default.nix` — e.g. `gitlab-workhorse`). The attribute name is the directory's basename; the entry-file is `package.nix` if present, else `default.nix`.

```bash
import_pkgs_regen_overlay() {
  # linie from the named global (TODO #6).
  local out="$LINIE/overlays.nix"
  {
    printf 'final: prev:\nlet\n  gitlab-nix = {\n'
    # Top-level packages: every directory directly under <linie>/pkgs/by-name/gi/.
    find "$LINIE/pkgs/by-name/gi" -mindepth 1 -maxdepth 1 -type d | sort | while read -r d; do
      local name=${d##*/}
      local entry
      if [ -e "$d/package.nix" ]; then entry=package.nix
      elif [ -e "$d/default.nix" ]; then entry=default.nix
      else continue
      fi
      printf '    %s = final.callPackage ./pkgs/by-name/gi/%s/%s { };\n' "$name" "$name" "$entry"
      # Sub-components.
      find "$d" -mindepth 1 -maxdepth 1 -type d | sort | while read -r sub; do
        local subname=${sub##*/}
        local subentry
        if [ -e "$sub/package.nix" ]; then subentry=package.nix
        elif [ -e "$sub/default.nix" ]; then subentry=default.nix
        else continue
        fi
        printf '    %s = final.callPackage ./pkgs/by-name/gi/%s/%s/%s { };\n' \
          "$subname" "$name" "$subname" "$subentry"
      done
    done
    printf '  };\nin\ngitlab-nix // { inherit gitlab-nix; }\n'
  } > "$out"
}
```

Edge case: the sub-component loop only emits an entry if the subdir has its *own* package.nix/default.nix. Plain `rubyEnv/` (with Gemfile etc.) doesn't qualify and stays internal to `gitlab/`.

## Eval validation

After regenerating the overlay, verify the flake still evaluates:

```bash
nix flake show --json --no-warn-dirty >/dev/null
```

If this fails, the overlay generator produced a broken file — surface the error, do not commit. (Common causes: callPackage on a directory missing its dependencies, or a discovery hit on a directory that doesn't have a valid Nix entry.)

## Microcommit 2

```
<linie>: pkgs: regenerate overlays.nix
```

```bash
git add "$LINIE/overlays.nix"
git commit -m "$LINIE: pkgs: regenerate overlays.nix"
```

## Invariants

- `<linie>/pkgs/` is rebuilt from scratch every iteration. Never preserve files across the import step (DESIGN §8 step 2).
- The manifest's `source` field must always equal `github:NixOS/nixpkgs?rev=<full-rev>` (no shorthand, no other prefix). Operators can `nix prefetch-url` against this URL to verify provenance.
- The `nixpkgs` checkout is gitignored; `import-pkgs` never `git add`s it.
- No file under `<linie>/pkgs/` is hand-edited. All mutation goes through `update-pkgs` (patches + update.py).

## Failure modes

- `git archive $REV` fails → run `git -C nixpkgs fetch --all`.
- Discovery yields empty → an entry-point relocated upstream (DESIGN §8 "Bei Bruch: fail-fast"). Operator must update the entry-point list or path skeleton.
- Identity validation fails → tampering / partial copy / wrong rev cached. Abort.
- `nix flake show --json` fails → overlay generator has a bug for this iteration's discovery set. Inspect `<linie>/overlays.nix`, fix the generator, re-run; do not commit the broken state.
