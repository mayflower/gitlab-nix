---
name: import-modules-tests
description: Discover gitlab/gitlab-runner NixOS modules + tests in the pinned nixpkgs, copy them transitively into <linie>/nixos/, run the 6-pass rename pipeline (services.gitlab → services.gitlab-nix), inject the anti-collision assertion, write the manifest, and verify with nix flake check. DESIGN §10.
---

# import-modules-tests — NixOS modules + tests + rename + assertion

DESIGN §10. Runs after `update-pkgs` has produced a green build set. The phase emits several microcommits: import, rename, assertion injection, and any post-hoc fixes (e.g. transitive deps the first sweep missed).

## Inputs

- `LINIE` — active line.
- `NIXPKGS_REV` — pinned rev.
- `./nixpkgs` — local checkout containing `NIXPKGS_REV`.
- `NIXPKGS_TREE` — a worktree at `NIXPKGS_REV`. The import-pkgs skill already creates this; this skill assumes it is available (or creates its own).

Invoked as `import-modules-tests <linie> <nixpkgs-rev>` (DESIGN §15). Bind the injected args **once**, here — the only place the arg-injection touches. Everything below uses these named globals; the helper functions read them directly and take per-call inputs (`file`, `seed`) via **named env vars** (except `rename_one`, which is invoked positionally by `xargs` and therefore reads the injection-safe braced `${1}`), and sha256sum field extraction uses `cut` — so no bare `$1`/`$2`/`$N` survives to be clobbered (TODO #6):

```bash
LINIE="$1"; NIXPKGS_REV="$2"
```

## Sequence

1. Discover modules (declarations of `options.services.gitlab(-runner)?`).
2. Discover tests (declarations of `services.gitlab(-runner)?.enable`, plus `all-tests.nix` entries).
3. Resolve transitive deps for each test.
4. Copy into `<linie>/nixos/` with the path mapping `nixos/modules/services/misc/gitlab.nix → modules/services/misc/gitlab-nix.nix` etc.
5. Write `<linie>/nixos/.manifest.toml` (with `src` + `dst` + `sha256`).
6. Microcommit: `<linie>: nixos: import modules from nixpkgs@<short>`.
7. Run the 6-pass rename pipeline + list-of-strings extension over copied `.nix` and `.md` files.
8. Microcommit: `<linie>: nixos: rename services.gitlab → services.gitlab-nix`.
9. Inject anti-collision assertion into `gitlab-nix.nix` and `gitlab-nix-runner.nix`.
10. Microcommit: `<linie>: nixos: inject anti-collision assertion`.
11. `nix flake check` (or at minimum `nix flake show --json`) to verify the modules eval.

## 1+2. Discovery (DESIGN §10)

```bash
discover_modules() {
  # Files declaring options.services.gitlab\b or options.services.gitlab-runner\b.
  rg -l '^\s*options\.services\.gitlab(-runner)?\b|services\.gitlab(-runner)?\s*=' \
     "$NIXPKGS_TREE/nixos" --type=nix \
    | rg '/(modules)/' \
    || true
}

discover_tests() {
  # Any test file that references services.gitlab(-runner) under nixos/tests/.
  # A narrower probe like `services\.gitlab(-runner)?\.enable\s*=\s*true` misses
  # the very common multi-line form `services.gitlab = { enable = true; }` — that
  # bit on 18.5.5's tests/gitlab.nix and produced an empty discovery set. Broaden
  # to `services\.gitlab\b`; the tests/ path filter keeps the result precise.
  rg -l 'services\.gitlab(-runner)?\b' "$NIXPKGS_TREE/nixos/tests" --type=nix || true
  # all-tests.nix references (informational; the entries themselves are not copied as files —
  # we emit our own tests.nix that uses runTest).
  rg '^\s*gitlab[^=]*=\s' "$NIXPKGS_TREE/nixos/tests/all-tests.nix" || true
}
```

In Phase 1 this surfaced:

- Module: `nixos/modules/services/misc/gitlab.nix`
- Module: `nixos/modules/services/continuous-integration/gitlab-runner.nix`
- Module doc: `nixos/modules/services/misc/gitlab.md`
- Test: `nixos/tests/gitlab.nix`

No standalone `gitlab-pages` module (DESIGN §10 — `gitlab-pages` is internal to the gitlab module).

## 3. Transitive deps (DESIGN §10 algorithm)

Scan each discovered test for any path literal `\b[\w./-]+\.nix\b`. For each literal, resolve relative to the test file, filter to existing files in `nixpkgs/nixos/`, and recurse on its content. This captures both `import ./X.nix` and `imports = [ X.nix Y.nix ]` forms — Phase 1 missed `common/user-account.nix` on the first pass and required a follow-up commit (`5a8d2b4 legacy: nixos: import missing transitive test dep common/user-account.nix`). The algorithm here closes that gap.

```bash
resolve_transitive() {
  # file is a per-call input via named env var (TODO #6).
  local base; base=$(dirname "$file")
  # `realpath -m` always emits absolute paths. `$NIXPKGS_TREE` from the caller is
  # typically a relative `./tmpdir.XXXXXX`, which makes the literal prefix-match
  # below silently miss every candidate. Resolve both sides to absolute form.
  local tree_abs; tree_abs=$(realpath -m "$NIXPKGS_TREE")
  rg -oP '[\w./-]+\.nix\b' "$file" \
    | sort -u \
    | while read -r candidate; do
        # Resolve relative to the test file; tolerate ../ traversals.
        local abs; abs=$(cd "$base" 2>/dev/null && realpath -m "$candidate" 2>/dev/null) || continue
        # Only count paths inside the nixpkgs/nixos tree.
        case "$abs" in "$tree_abs/nixos/"*) ;; *) continue ;; esac
        [ -f "$abs" ] && printf '%s\n' "$abs"
      done
}

resolve_transitive_closure() {
  # seed is a per-call input via named env var (TODO #6).
  local seen=$(mktemp); local queue=$(mktemp)
  printf '%s\n' "$seed" > "$queue"
  while [ -s "$queue" ]; do
    local cur; cur=$(head -1 "$queue"); sed -i '1d' "$queue"
    grep -qxF "$cur" "$seen" 2>/dev/null && continue
    printf '%s\n' "$cur" >> "$seen"
    file="$cur" resolve_transitive >> "$queue"
  done
  sort -u "$seen"
  rm -f "$seen" "$queue"
}
```

False positives — paths that exist only in comments or docstrings, or doc-only `.nix` literals — are filtered by the `[ -f "$abs" ]` existence check.

## 4. Copy + path mapping

Path mapping (Phase-1 manifest):

| nixpkgs src                                                              | dst under `<linie>/nixos/`                                          |
|--------------------------------------------------------------------------|---------------------------------------------------------------------|
| `nixos/modules/services/misc/gitlab.nix`                                 | `modules/services/misc/gitlab-nix.nix`                              |
| `nixos/modules/services/misc/gitlab.md`                                  | `modules/services/misc/gitlab-nix.md`                               |
| `nixos/modules/services/continuous-integration/gitlab-runner.nix`        | `modules/services/continuous-integration/gitlab-nix-runner.nix`     |
| `nixos/tests/gitlab.nix`                                                 | `tests/gitlab.nix`                                                  |
| `nixos/tests/ssh-keys.nix`                                               | `tests/ssh-keys.nix`                                                |
| `nixos/tests/common/user-account.nix`                                    | `tests/common/user-account.nix`                                     |

Rule: for modules, the basename is renamed (`gitlab → gitlab-nix`, `gitlab-runner → gitlab-nix-runner`). For tests and their transitive deps, the basename is preserved (rename happens *inside* the file via the 6-pass pipeline, not on the filename).

```bash
import_mt_copy() {
  # linie from the named global (TODO #6).
  rm -rf "$LINIE/nixos"
  mkdir -p "$LINIE/nixos"
  # … iterate discovery + transitive results, apply mapping, install -m 0644 …
}
```

## 5. Manifest

`<linie>/nixos/.manifest.toml`:

```toml
source = "github:NixOS/nixpkgs?rev=<full-rev>"

[[files]]
src = "nixos/modules/services/misc/gitlab.nix"
dst = "modules/services/misc/gitlab-nix.nix"
sha256 = "<sha-of-src-file>"

[[files]]
…
```

Note: `sha256` is of the *unrenamed* source bytes (so identity can be re-verified later). The rename pipeline modifies the dst file after manifest writing, which is fine — the manifest documents provenance, not the current dst contents.

```bash
import_mt_write_manifest() {
  # linie/rev from the named globals (TODO #6).
  local manifest="$LINIE/nixos/.manifest.toml"
  {
    printf 'source = "github:NixOS/nixpkgs?rev=%s"\n' "$NIXPKGS_REV"
    # For every (src,dst) tuple from the copy step:
    while read -r src dst; do
      local sha; sha=$(sha256sum "$NIXPKGS_TREE/$src" | cut -d' ' -f1)
      printf '\n[[files]]\nsrc = "%s"\ndst = "%s"\nsha256 = "%s"\n' "$src" "$dst" "$sha"
    done < "$LINIE/nixos/.copy-list.tmp"
    rm -f "$LINIE/nixos/.copy-list.tmp"
  } > "$manifest"
}
```

## 6. Import microcommit

```bash
# modules.nix and tests.nix are emitted at this point too (they reference the just-copied paths).
import_mt_emit_modules_nix() {
  # linie from the named global (TODO #6).
  cat > "$LINIE/modules.nix" <<'EOF'
{ ... }:
{
  imports = [
    ./nixos/modules/services/misc/gitlab-nix.nix
    ./nixos/modules/services/continuous-integration/gitlab-nix-runner.nix
  ];
}
EOF
}

import_mt_emit_tests_nix() {
  # linie from the named global (TODO #6).
  cat > "$LINIE/tests.nix" <<'EOF'
{ pkgs, ... }:
{
  gitlab-nix = pkgs.testers.runNixOSTest {
    imports = [ ./nixos/tests/gitlab.nix ];
    defaults.imports = [ ./modules.nix ];
  };
}
EOF
}

git add "$LINIE/nixos" "$LINIE/modules.nix" "$LINIE/tests.nix"
git commit -m "$LINIE: nixos: import modules from nixpkgs@${NIXPKGS_REV:0:7}"
```

If a follow-up sweep discovers a missing transitive dep (e.g. someone added a `imports = [ common/X.nix ]` later), do a separate microcommit:

```
<linie>: nixos: import missing transitive test dep <name>
```

## 7. Rename pipeline (DESIGN §10, 6 passes)

Applied to every `.nix` and `.md` file under `<linie>/nixos/`. Idempotent.

```bash
rename_one() {
  # rename_one is invoked positionally by `xargs -n1` (see rename_all), so it reads
  # the injection-safe braced ${1} rather than a named env var (TODO #6).
  local file=${1}
  # Pass 1: protect systemd.services.* unit names from being rewritten as services.* options.
  sed -i 's|systemd\.services\.|__SYSTEMDX__.|g' "$file"
  # Pass 2: dotted services.gitlab-runner.* → services.gitlab-nix-runner.*
  sed -i -E 's|services\.gitlab-runner([^a-zA-Z0-9_-])|services.gitlab-nix-runner\1|g' "$file"
  # Pass 3: dotted services.gitlab.* → services.gitlab-nix.* (NOT when 'gitlab' is followed by [-_a-zA-Z0-9])
  sed -i -E 's|services\.gitlab([^a-zA-Z0-9_-])|services.gitlab-nix\1|g' "$file"
  # Pass 4: list-of-strings option-paths inside imports = [ … ] (gitlab-runner first to avoid prefix collision)
  sed -i '/^  imports = \[$/,/^  \];$/ s|"gitlab-runner"|"gitlab-nix-runner"|g' "$file"
  # Pass 5: list-of-strings option-paths inside imports = [ … ] (gitlab bare)
  sed -i '/^  imports = \[$/,/^  \];$/ s|"gitlab"|"gitlab-nix"|g' "$file"
  # Pass 6: restore systemd-unit refs (undoing the Pass-1 placeholder).
  sed -i 's|__SYSTEMDX__\.|systemd.services.|g' "$file"
  # Pass 7: rewrite intra-file path literals to renamed *module* files. Modules get their
  #   basename renamed on disk (§6 map: gitlab→gitlab-nix, gitlab-runner→gitlab-nix-runner);
  #   in-file refs to them (e.g. `meta.doc = ./gitlab.md`) must follow or they dangle. Scoped
  #   to the three renamed basenames so non-renamed refs (tests, ssh-keys, user-account) are
  #   untouched. Idempotent: the renamed forms no longer match their own patterns.
  sed -i -E 's|(\./)gitlab\.md\b|\1gitlab-nix.md|g; s|(\./)gitlab\.nix\b|\1gitlab-nix.nix|g; s|(\./)gitlab-runner\.nix\b|\1gitlab-nix-runner.nix|g' "$file"
}

rename_all() {
  # linie from the named global (TODO #6).
  find "$LINIE/nixos" -type f \( -name '*.nix' -o -name '*.md' \) -print0 \
    | xargs -0 -n1 rename_one
}
```

The list-of-strings rename (passes 4+5) catches `mkRenamedOptionModule [ "services" "gitlab" "stateDir" ] [ "services" "gitlab" "statePath" ]` and `mkRemovedOptionModule [ "services" "gitlab" … ]`. Phase 1 needed a follow-up commit `legacy: nixos: extend rename to mkRenamed/mkRemoved list-paths` because passes 4+5 were missing on the first attempt — the pipeline here ships them by default.

### Validation after rename

```bash
rename_validate() {
  # file is a per-call input via named env var (TODO #6).
  # Check A: dotted-pattern leftovers (outside systemd.services.).
  local leftover
  leftover=$(rg 'services\.gitlab[^a-zA-Z0-9_-]' "$file" | rg -v 'systemd\.services\.gitlab')
  [ -z "$leftover" ] || { echo "rename incomplete (dotted): $file"; echo "$leftover"; return 1; }
  # Check B: list-of-strings leftovers inside imports=[…]-blocks.
  local list_leftover
  list_leftover=$(awk '/^  imports = \[$/,/^  \];$/' "$file" | rg '"gitlab(-runner)?"')
  [ -z "$list_leftover" ] || { echo "rename incomplete (list-strings): $file"; echo "$list_leftover"; return 1; }
  # Check C: every relative path literal must resolve to an existing file. Catches the
  #   `meta.doc = ./gitlab.md` dangling-ref class — a sibling was renamed but the in-file
  #   reference was not. `nix flake check` does NOT catch this: meta.doc is only forced by
  #   the manual/nixosOptionsDoc build, so the standard gate stays green while a latent
  #   docs-build breakage ships (the silent-regression class, cf. release-fod-gate). Pass 7
  #   fixes the known cases; Check C fails loudly on anything it missed.
  #   Only *unquoted* relative-path literals are Nix paths that must resolve locally; a quoted
  #   `"./x.nix"` is a string (e.g. `import (nixRepo + "./docker.nix")` — fetched at runtime, no
  #   local file). Strip comments, then exclude quoted refs via the negative lookbehind, else a
  #   legit comment/string would false-positive and block every future import run.
  local dir badpath
  dir=$(dirname "$file")
  badpath=$(sed 's/#.*//' "$file" \
    | rg -oP '(?<!")\.\.?/[[:alnum:]._/-]*\.(nix|md)' | sort -u \
    | while read -r p; do [ -e "$dir/$p" ] || echo "$p"; done)
  [ -z "$badpath" ] || { echo "dangling path literal(s) in $file:"; echo "$badpath"; return 1; }
}
```

`nix flake check` catches any remaining `mkRenamedOptionModule` paths that bypass both static checks (via duplicate-option-declaration errors at module load).

## 8. Rename microcommit

```bash
git add "$LINIE/nixos"
git commit -m "$LINIE: nixos: rename services.gitlab → services.gitlab-nix"
```

## 9. Anti-collision assertion (DESIGN §10)

Inject into `gitlab-nix.nix` and `gitlab-nix-runner.nix`:

```nix
assertions = [
  {
    assertion = !(config.services.gitlab.enable or false);   # gitlab-nix-runner uses gitlab-runner
    message = "services.gitlab-nix and services.gitlab cannot be enabled simultaneously.";
  }
];
```

For `gitlab-nix-runner.nix` the assertion targets `config.services.gitlab-runner.enable`. Both prevent unit/path conflict if a consumer accidentally enables both the vanilla and the gitlab-nix module simultaneously.

Insertion point: into the module's `config = { … };` block. Concretely, find the `config = mkIf cfg.enable {` line in each module and append the assertion as a leading attribute (so it short-circuits before anything else runs). When the existing module already has an `assertions = …` list, append our clause to it instead of duplicating.

Practical sed-based recipe — works because both module files have stable, unique
anchors right before the assertion lists:

- `gitlab-nix.nix`: an outer `assertions = [\n      {\n        assertion = databaseActuallyCreateLocally`
  — insert our clause as the first list element above it.
- `gitlab-nix-runner.nix`: a single `assertions = mapAttrsToList` — splice the new
  clause as the first element and `++` the mapAttrsToList onto it.

```bash
inject_anti_collision() {
  # linie from the named global (TODO #6).

  # gitlab-nix.nix — prepend the clause to the existing assertions list.
  # The 4-space leading indent matches `config = mkIf cfg.enable { assertions = [ … }`.
  sed -i '/^    assertions = \[$/a\
      {\
        assertion = !(config.services.gitlab.enable or false);\
        message = "services.gitlab-nix and services.gitlab cannot be enabled simultaneously.";\
      }' "$LINIE/nixos/modules/services/misc/gitlab-nix.nix"

  # gitlab-nix-runner.nix — wrap mapAttrsToList in [ {clause} ] ++ …
  sed -i 's|^\(    \)assertions = mapAttrsToList|\1assertions = [\n      {\n        assertion = !(config.services.gitlab-runner.enable or false);\n        message = "services.gitlab-nix-runner and services.gitlab-runner cannot be enabled simultaneously.";\n      }\n    ] ++ mapAttrsToList|' \
    "$LINIE/nixos/modules/services/continuous-integration/gitlab-nix-runner.nix"
}
```

Idempotency: re-running on a file that already has the clause is a no-op (the
`assertions = mapAttrsToList` anchor is gone after the first pass; the `^    assertions = \[$`
match still fires but the duplicate clause would be a `nix flake check` failure —
guard with `rg -q 'gitlab-nix and services.gitlab cannot' <file>` before applying.

Operator can verify by `rg 'services.gitlab.enable or false' $LINIE/nixos/modules/services/{misc,continuous-integration}/`.

## 10. Assertion microcommit

```bash
git add "$LINIE/nixos"
git commit -m "$LINIE: nixos: inject anti-collision assertion"
```

## 11. Final flake-check

```bash
nix flake check --no-warn-dirty
```

A clean pass is the semantic guarantee: modules type-check, the rename didn't break anything, no duplicate option declarations remain. If this fails, the operator inspects the error, makes a hypothesis-driven fix (using the same loop as `update-pkgs` §11), and commits with subject `<linie>: nixos: fix <thing>`.

## Migration-friendly defaults (DESIGN §10)

The rename **only** rewrites the option root path. Everything else stays at the vanilla defaults so existing GitLab installations migrate cleanly:

- systemd unit names: `gitlab`, `gitlab-workhorse`, `gitlab-sidekiq`, etc. — unchanged (protected by Pass 1).
- `services.gitlab-nix.user` default — still `gitlab`.
- `services.gitlab-nix.statePath` default — still `/var/gitlab/state`.
- GitLab-internal config schemas — unchanged.
- Test VM node names (e.g. `nodes.gitlab` in test definitions) — unchanged (only the inner `services.gitlab.*` gets renamed).

## Invariants

- The rename pipeline is **idempotent**. Running it twice produces the same result.
- Pass 1 (systemd placeholder) and Pass 6 (restoration) bracket the dangerous substitutions; do not reorder them.
- `<linie>/nixos/` is rebuilt from scratch on every iteration; never preserve files (DESIGN §10).
- The manifest's `sha256` is of the **source** file in nixpkgs, not the post-rename dst.
- Anti-collision assertion uses `or false` so the check works even when the user has never defined `services.gitlab`.

## Failure modes

- Rename-validate trips on `services.gitlab.foo` → typically a string literal in a comment ("Use services.gitlab.foo for X"). Decide case-by-case: extend the rename, or accept the comment-leftover as documentation.
- `nix flake check` reports duplicate-option declaration → likely a remaining `mkRenamedOptionModule [ "services" "gitlab" … ]` that the list-string passes didn't catch (wrong indentation, multiline form). Apply the fix as a follow-up microcommit; do not abandon the iteration.
- Transitive-dep discovery missed a path → import the missing file with a dedicated microcommit (`<linie>: nixos: import missing transitive test dep <name>`).
