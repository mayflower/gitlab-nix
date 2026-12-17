---
name: update-pkgs
description: Apply update.py patches, run nix-update via update.py, then sequentially build every package in the manifest. Drive the hypothesis-repair loop on build failures (DESIGN §9, §11). The largest and most failure-rich phase — most bootstrap pain lives here.
---

# update-pkgs — Patches, update.py, sequential build-loop

DESIGN §9 (patches, update.py, build-loop) and §11 (test-failure-handling). Runs after `import-pkgs`. Produces N+M microcommits: one for the patch-apply, plus one per package whose files changed and which built green (the version bump rides in that build-commit — no separate update.py commit), plus zero-or-more agent-extension patches.

## Inputs

Invoked as `update-pkgs <linie> <version> <nixpkgs-rev>` (DESIGN §15). Bind the injected args **once**, here — the only place the arg-injection touches. Everything below uses these named globals; the helper functions read them directly and take per-call inputs via **named env vars** (e.g. `pkg=… update_pkgs_build_one`), so no bare `$1`/`$2`/`$N` (function params *or* awk/sed field refs) survives to be clobbered (TODO #6):

```bash
LINIE="$1"; VERSION="$2"; NIXPKGS_REV="$3"
```

- `LINIE` — active line.
- `VERSION` — `X.Y.Z` target.
- `NIXPKGS_REV` — pinned rev (used only for short-rev in patch microcommits).

## Execution environment

Run every bash snippet below inside `nix develop -c bash -c '…'` — the ambient non-interactive PATH has intermittently lacked coreutils (`sha256sum`/`awk`/`ls` → `command not found`), which silently corrupts hash validation (TODO #3). The lazy-`packages` fix in `flake.nix` is verified: a broken package attr fails `nix build .#<pkg>` but leaves `nix develop` green.

## Layout (DESIGN §9 split-storage)

- `<linie>/patches/<NN>-<name>.patch` — committed per line. Each line carries its own copy and may diverge.
- `.claude/patches/update-py/<NN>-<name>.toml` — gitignored metadata, line-agnostic intent.

Bootstrap set (NN 00..03, dauerhaft):

| NN  | name                                       | intent                                                            |
|-----|--------------------------------------------|-------------------------------------------------------------------|
| 00  | gitlab-repo-search-param                   | `search` query param on `GitLabRepo.tags` (older tags off-window) |
| 01  | omnibus-container-registry-version-lookup  | resolve container-registry tag from omnibus' `registry.rb`        |
| 02  | update-gitlab-runner-command               | add `update-gitlab-runner` CLI + helpers to update.py             |
| 03  | update-all-passes-rev                      | thread rev/commit through `update_all` sub-invocations            |

Plus any line-local agent-extension patches (NN ≥ 04, `origin = "agent"`).

## Sequence

```
1. prune obsolete patches (per .toml obsolete_if)
2. seed bootstrap .toml metadata if missing
3. apply-pyramide (patch → git apply --3way → agent regen → escalate)
4. microcommit:   <linie>: patches: apply update-py patches
5. run-update.py: nix run .#gitlab-nix-update -- --verbosity DEBUG update-all --rev v<X.Y.Z>-ee
     → rewrites data.json + sub-package hashes; leaves the working tree DIRTY. NO commit here.
6. for pkg in (overlay attrs), gitlab FIRST:
     6a. nix build .#${pkg}     (sequential, NO --keep-going parallel batch)
     6b. on success: stage ONLY this package's own files, then commit
         <linie>: pkgs: build <pkg> @ <pkg-version>   (skip if no diff)
     6c. on failure: hypothesis-repair loop (§11); commit only after a green build

There is NO monolithic "run update.py" commit. The version bump each package
received in step 5 is committed as part of that package's own build-commit in
step 6, and only once the build is green (memory: feedback_per_package_build_commit).
```

## 1. Pruning

For each `<linie>/patches/<NN>-*.patch`, look up `./.claude/patches/update-py/<NN>-*.toml`. If `obsolete_if` is set, run it as a POSIX shell snippet inside the `<linie>/pkgs/` directory; exit 0 → patch is obsolete. Remove both the `.patch` and the `.toml`, microcommit:

```
<linie>: patches: prune <NN> (obsolete: <reason>)
```

The four bootstrap patches (00..03) have no `obsolete_if` (DESIGN §9 — dauerhaft). They never prune.

Reads the `LINIE` global (no positional arg — injection convention, TODO #6):

```bash
update_pkgs_prune() {
  local patches_dir="$LINIE/patches"
  local meta_dir=".claude/patches/update-py"
  [ -d "$patches_dir" ] || return 0
  local p toml obsolete_if reason removed=0
  for p in "$patches_dir"/*.patch; do
    [ -f "$p" ] || continue
    local nn=$(basename "$p" | sed -nE 's/^([0-9]+)-.*$/\1/p')
    toml=$(ls "$meta_dir/$nn-"*.toml 2>/dev/null | head -1)
    [ -n "$toml" ] || continue
    obsolete_if=$(dasel -i toml -o json < "$toml" | jq -r '.obsolete_if // empty')
    [ -n "$obsolete_if" ] || continue
    if (cd "$LINIE/pkgs" && eval "$obsolete_if") >/dev/null 2>&1; then
      reason=$(dasel -i toml -o json < "$toml" | jq -r '.description // "obsolete"' | head -1)
      rm -f "$p" "$toml"
      git add "$p"   # records the deletion
      git commit -m "$LINIE: patches: prune $nn ($reason)"
      removed=$((removed+1))
    fi
  done
  return 0
}
```

## 2. Seed bootstrap .toml

If `.claude/patches/update-py/` is empty (fresh clone), seed the four bootstrap TOML files from the constants embedded in this skill. The constants are reproduced verbatim from DESIGN §9 + the Phase-1 commit body of `0a7aac2 legacy: patches: split update.py.patch into 00-03 bootstrap set`.

For agent-origin patches (NN ≥ 04), the `.toml` body is recovered from the patch's introducing commit (search for the fenced ```toml block in the commit body). See "Recover agent .toml" below.

`_seed` takes its per-call fields via named env vars (`nn=`/`name=`/`desc=`) — no positional `$1`/`$2`/`$3` (TODO #6):

```bash
update_pkgs_seed_bootstrap() {
  local meta_dir=.claude/patches/update-py
  mkdir -p "$meta_dir"

  _seed() {
    local out="$meta_dir/$nn-$name.toml"
    [ -e "$out" ] && return 0
    cat > "$out" <<EOF
description = "$desc"
added_on = "2026-05-18"
origin = "bootstrap"
added_for_version = "18.2.8"
EOF
  }

  nn=00 name=gitlab-repo-search-param \
    desc='Add search query param to GitLabRepo.tags so tag lookups can return tags older than the default 100-most-recent window.' _seed
  nn=01 name=omnibus-container-registry-version-lookup \
    desc="Resolve the gitlab-container-registry tag from omnibus-gitlab's config/software/registry.rb when invoked with a specific gitlab rev (instead of always taking the newest container-registry tag)." _seed
  nn=02 name=update-gitlab-runner-command \
    desc='Add update-gitlab-runner CLI command + helpers to update.py, so update-all also bumps gitlab-runner to the rev-matching release.' _seed
  nn=03 name=update-all-passes-rev \
    desc='Thread --rev and --commit through update_all so the container-registry and runner sub-invocations bump to the version matching the gitlab rev rather than the latest tag.' _seed
}
```

Agent-extended TOMLs are reconstructed when the patch is introduced — see `update_pkgs_recover_agent_toml` further down.

## 3. Apply-Pyramide

Per `<linie>/patches/<NN>-*.patch`, in numeric order, try each stage; advance to the next stage only on failure.

Both read the `LINIE` global; `update_pkgs_apply_one` takes the patch path via the named env var `p=` (TODO #6):

```bash
update_pkgs_apply() {
  local p
  for p in "$LINIE"/patches/*.patch; do
    [ -f "$p" ] || continue
    p="$p" update_pkgs_apply_one || return 1
  done
}

update_pkgs_apply_one() {
  # Patch hunks reference `a/pkgs/by-name/gi/gitlab/update.py`. With `-p1` (strip
  # leading `a/`) the resolved target is `pkgs/by-name/gi/gitlab/update.py` —
  # which sits inside `<linie>/`, not `<linie>/pkgs/`. So apply from `<linie>/`.
  local apply_dir="$LINIE"

  # Stage 1: strict forward patch.
  if (cd "$apply_dir" && patch --forward --no-backup-if-mismatch --dry-run -p1 < "../$p") >/dev/null 2>&1; then
    (cd "$apply_dir" && patch --forward --no-backup-if-mismatch -p1 < "../$p")
    return 0
  fi

  # Stage 2: 3-way git apply.
  if (cd "$apply_dir" && git apply --3way --whitespace=fix -p1 "../$p") 2>/dev/null; then
    return 0
  fi

  # Stage 3: agent-driven regen (single attempt).
  local nn=$(basename "$p" | sed -nE 's/^([0-9]+)-.*$/\1/p')
  local toml; toml=$(ls ".claude/patches/update-py/$nn-"*.toml 2>/dev/null | head -1)
  local intent
  intent=$(dasel -i toml -o json < "$toml" 2>/dev/null | jq -r '.description // empty')
  if [ -z "$intent" ]; then
    echo "update-pkgs: $p apply failed and has no .description for regen — escalating" >&2
    return 1
  fi
  echo "update-pkgs: $p does not apply; agent must regen against $LINIE/pkgs/by-name/gi/gitlab/update.py" >&2
  echo "             intent:" >&2
  echo "$intent" | sed 's/^/             | /' >&2
  echo "             reproduce the same effect against the current update.py, overwrite $p, retry." >&2
  return 1  # control returns to the agent; the agent rewrites $p and re-runs update_pkgs_apply
}
```

Stage 3 returns control to the agent: the agent reads `update.py` + `.toml.description` + the failing patch, produces a new diff that achieves the same intent, **overwrites** the patch file, and re-runs `update_pkgs_apply`. The regen-limit is exactly **1** attempt per patch (DESIGN §9); a re-failure escalates to Stage 4.

Stage 4 is operator escalation:
- Worklist item → `failed`.
- `RECOVERY.md` (write directly here — `recovery_check` only runs at loop-start).
- Loop exits.

## 4. Apply microcommit

```bash
git add "$LINIE/patches" "$LINIE/pkgs"
git commit -m "$LINIE: patches: apply update-py patches"
```

## 5. Run update.py via flake app

Per memory `feedback_run_update_py_via_flake_app`: always invoke through `nix run .#gitlab-nix-update -- …` so the flake app reads `branch.nix` and cd's into the correct line's `pkgs/by-name/gi/gitlab/`. Never `cd $linie/pkgs/by-name/gi/gitlab && ./update.py …` directly.

Reads the `VERSION` global. **Transient-retry (TODO #5):** the gitlab tarball at `gitlab.com/-/archive/` is generated on-demand and the first hit is notoriously flaky/slow (HTTP 5xx / timeout); a transient infra error must not abort the iteration. Retry up to 3× on transient signatures only — genuine errors (patch defect, hash mismatch) fall straight through to the hypothesis loop.

**Exit-code capture (TODO #4):** the log is streamed via `tee`, but the retry decision reads `${PIPESTATUS[0]}` (update.py's real exit), never `tee`'s — a pipeline's last-command exit masks the real failure.

```bash
update_pkgs_run_update_py() {
  local attempt rc log max=3
  mkdir -p .claude/worklog
  for attempt in 1 2 3; do
    log=".claude/worklog/update-all-attempt-$attempt.log"
    nix run .#gitlab-nix-update -- --verbosity DEBUG update-all --rev "v${VERSION}-ee" 2>&1 | tee "$log"
    rc=${PIPESTATUS[0]}
    [ "$rc" -eq 0 ] && return 0
    # Retry only on transient infra signatures; escalate real errors immediately.
    if grep -qE 'HTTP (5[0-9][0-9])|Timeout was reached|Operation too slow|Connection reset|Could not resolve host' "$log"; then
      echo "update-pkgs: update-all attempt $attempt/$max hit a transient infra error (rc=$rc) — retrying" >&2
      continue
    fi
    echo "update-pkgs: update-all failed non-transiently (rc=$rc) — escalating to hypothesis loop" >&2
    return 1
  done
  echo "update-pkgs: update-all still failing after $max transient retries — escalating" >&2
  return 1
}
```

If you run this long step as a **background task**, the wrapper must mirror the real exit code — `cmd; rc=$?; echo "…EXIT=$rc…"; exit $rc` — never end on a bare `echo` whose own exit (0) masks the failure (TODO #4). Stream the full output to the log file (not `| tail`) so the user can `tail -f` it (memory: `feedback_bg_task_no_tail`).

This step rewrites `data.json` and the sub-package hashes/version pins under `<linie>/pkgs/by-name/gi/`. It leaves the working tree **dirty** — there is **no** commit at this step (memory: `feedback_per_package_build_commit`). Each package's bump is committed later, in step 6, coupled to that package's green build. The `commit_*` helpers inside update.py are not used by us (we never pass `--commit`); we own the git history.

## 6. Sequential build-loop (per-package commit)

Per memory `feedback_sequential_build_loop` and DESIGN §9: **sequential** — one `nix build` invocation per package, never `nix build .#a .#b ... --keep-going`. Load-sensitive tests (e.g. `gitlab-container-registry/registry/datastore TestLivenessProber_BeginCheck/same_host` with the 30 ms `time.Sleep` inside `WithMinProbeInterval`) fail under CPU contention but pass deterministically in solo builds.

**Per-package commit** (memory: `feedback_per_package_build_commit`): after a package builds green, stage **only that package's own files** and commit `<linie>: pkgs: build <pkg> @ <version>`. This commit carries the version bump update.py wrote in step 5 for that package. There is no monolithic update.py commit. A package whose files did not change (e.g. gitlab-shell on a patch bump) builds green but produces no commit — that's fine.

**Build order: gitlab FIRST**, then the remaining attrs. Rationale: `gitlab/data.json` carries the gitlab version *and* the `passthru` version pins (`GITALY_SERVER_VERSION`, `GITLAB_KAS_VERSION`, …) consumed by the component packages, so the file holding the umbrella pins must land in the first (gitlab) commit.

**File→package mapping** (`_pkg_pathspec`): each overlay attr maps to the directory of its `callPackage` entry file in `<linie>/overlays.nix`. `gitlab-workhorse` lives physically under `gitlab/gitlab-workhorse/` but is its own overlay package, so the `gitlab` commit **excludes** that subdirectory (git pathspec `:(exclude)`), and `gitlab-workhorse` commits it separately.

All three read the `LINIE` global; the per-package helpers take `pkg=` (and `_pkg_pathspec` reads it) via a named env var. Overlay-attr extraction uses `sed` backrefs, not `awk '$1'` — so nothing collides with the arg-injection (TODO #6). Build exit is read from `${PIPESTATUS[0]}`, not `tee`'s exit (TODO #4).

```bash
# Extract the overlay attr names (was `awk '{print $1}'` — now a $N-free sed backref).
_overlay_attrs() {
  sed -nE 's/^[[:space:]]*([^ ]+) = final\.callPackage.*/\1/p' "$LINIE/overlays.nix"
}

update_pkgs_build_loop() {
  local attrs ordered pkg
  attrs=$(_overlay_attrs)
  # gitlab first, then the rest in overlay order.
  ordered=$(printf '%s\n' "$attrs" | grep -x gitlab; printf '%s\n' "$attrs" | grep -vx gitlab)
  while read -r pkg; do
    [ -n "$pkg" ] || continue
    pkg="$pkg" update_pkgs_build_one || return 1
  done <<< "$ordered"
}

# Emit the git pathspec(s) that belong to $pkg — the dir of its callPackage entry
# file, minus any nested sub-component that is itself an overlay attr. Reads $LINIE + $pkg.
_pkg_pathspec() {
  local rel
  rel=$(sed -nE "s|^    $pkg = final\.callPackage \./(pkgs/[^ ]+)/[^/ ]+ \{ \}.*|\1|p" "$LINIE/overlays.nix")
  [ -n "$rel" ] || { echo "$LINIE/pkgs"; return; }   # fallback: whole pkgs tree
  local dir="$LINIE/$rel"
  printf '%s\n' "$dir"
  # Exclude nested sub-component dirs that are their own overlay attrs (e.g. gitlab-workhorse under gitlab).
  local sub subrel subdir
  while read -r sub; do
    subrel=$(sed -nE "s|^    $sub = final\.callPackage \./(pkgs/[^ ]+)/[^/ ]+ \{ \}.*|\1|p" "$LINIE/overlays.nix")
    subdir="$LINIE/$subrel"
    case "$subdir/" in "$dir/"*/) [ "$subdir" != "$dir" ] && printf ':(exclude)%s\n' "$subdir" ;; esac
  done < <(_overlay_attrs | grep -vx "$pkg")
}

update_pkgs_build_one() {
  local log_path=".claude/worklog/build-$pkg.log"
  mkdir -p .claude/worklog
  nix build ".#$pkg" --no-link 2>&1 | tee "$log_path"
  if [ "${PIPESTATUS[0]}" -eq 0 ]; then
    local pkg_version
    pkg_version=$(nix eval --raw ".#$pkg.version" 2>/dev/null)
    local -a ps; mapfile -t ps < <(_pkg_pathspec)
    git add -- "${ps[@]}"
    # Possibly nothing to commit if this package's files didn't change — that's fine.
    git diff --cached --quiet || git commit -m "$LINIE: pkgs: build $pkg @ $pkg_version"
    return 0
  fi
  log_path="$log_path" update_pkgs_hypothesis_loop
}
```

## Hypothesis-repair loop (DESIGN §11)

On a build failure, run a bounded loop of hypothesis-driven fixes:

- **Iteration ceiling N=5.** After 5 distinct hypotheses without a fix, item → `failed`, write `RECOVERY.md` with all 5 hypotheses + logs.
- **Identical-signature stop.** Normalise the failure into `(test_name, final_assertion_message_no_paths_no_timestamps_no_pids, first_3_stack_frames_no_addresses)`, hash it. If two consecutive iterations produce the same hash, the agent is not learning — escalate immediately.
- **Pre-commit guard.** Before any microcommit inside the hypothesis loop, `git diff --cached` must not contain regex `^\+.*(skip|xfail|meta\.broken\s*=\s*true|pendingTest|mock|TODO\(skip\))`. A hit blocks the commit and marks the item `failed`.

### Parity-zu-GitLab leitprinzip

Every fix preserves GitLab's intended functionality. **No** test skips, **no** mocks, **no** behavioural degradations. The pre-commit guard is the mechanical enforcer; the leitprinzip is the why. If a "fix" disables a test, the test is gone forever from our matrix — operators will not notice the regression until a customer does.

### Hypothesis types (non-exhaustive)

- **Patch defect** — update.py emitted broken substitution, or a recipe-bump assumption is no longer valid. Action: add a new agent-extension patch (NN ≥ 04). See "Agent extension" below.
- **Ruby gem set** — `gemset.nix` mismatch after version bump. Action: regenerate via update.py.
- **Hash mismatch** — `repo_hash`, `yarn_hash`, etc. drift. Action: nix-update --commit --version <X.Y.Z> to recompute.
- **Test load sensitivity** — `time.Sleep`-bounded tests fail under parallel CPU pressure. Action: re-run sequentially (this is already enforced; if it persists, the test is genuinely broken — escalate, don't skip).
- **Missing dep** — recipe references an attr that doesn't exist on the pinned nixpkgs. Action: patch the recipe (agent extension) or pin a newer nixpkgs (operator decision).

### Pre-commit guard

```bash
update_pkgs_pre_commit_guard() {
  local forbidden='^\+.*(skip|xfail|meta\.broken\s*=\s*true|pendingTest|mock|TODO\(skip\))'
  if git diff --cached | rg -q "$forbidden"; then
    echo "update-pkgs: pre-commit guard blocked staged change — forbidden token in diff" >&2
    git diff --cached | rg --color=never "$forbidden" >&2 | head -5
    return 1
  fi
  return 0
}
```

Call this before every `git commit` inside the hypothesis loop. The release-pipeline catches its non-zero return and marks the item `failed`.

### Failure-signature normalisation

Takes the log path via the named env var `log=` (TODO #6):

```bash
update_pkgs_failure_signature() {
  rg -o 'FAIL: \S+|--- FAIL: \S+|FAILED \S+' "$log" | head -1
  rg -A0 'panic:|expected|got' "$log" \
    | sed -E -e 's|/nix/store/[a-z0-9]+|/nix/store/<hash>|g' \
             -e 's|[0-9]+\.?[0-9]*(ms|s|µs)|<dur>|g' \
             -e 's|pid=[0-9]+|pid=<n>|g' \
    | head -3
}
```

Hash via `sha256sum` and compare across iterations.

## Agent extension (new patch on the fly)

When the hypothesis is "patch defect / missing upstream rewrite", the fix is a new patch under `<linie>/patches/`. Microcommit body carries the `.toml` metadata as a fenced ```toml block (DESIGN §9 — reproducibility source for fresh clones).

Reads the `LINIE`/`VERSION` globals; takes per-call fields via named env vars (`name=`/`description=`/`obsolete_if=`) — no positional `$1`/`$2` (TODO #6):

```bash
update_pkgs_agent_extend() {
  # name        e.g. 04-fix-container-registry-rev-template
  # description multi-line, embedded in the commit body
  # obsolete_if optional
  local patch_path="$LINIE/patches/$name.patch"
  local toml_path=".claude/patches/update-py/$name.toml"
  # The actual diff has been written to $patch_path by the agent already.

  # Write line-agnostic .toml (gitignored).
  {
    printf 'description = """\n%s\n"""\n' "$description"
    printf 'added_on = "%s"\n' "$(date -u +%Y-%m-%d)"
    printf 'origin = "agent"\n'
    printf 'added_for_version = "%s"\n' "$VERSION"
    [ -n "${obsolete_if:-}" ] && printf 'obsolete_if = "%s"\n' "$obsolete_if"
  } > "$toml_path"

  # Commit the .patch with the .toml in the body.
  git add "$patch_path"
  {
    printf '%s: patches: add %s (agent)\n\n' "$LINIE" "$name"
    printf '%s\n\n' "$description"
    printf '\`\`\`toml\n'
    cat "$toml_path"
    printf '\`\`\`\n'
  } | git commit -F -
}
```

## Recover agent .toml

When a fresh clone runs the loop, the `.toml` metadata for agent-origin patches must be reconstructed from the patch-introducing commit. Algorithm: for each `NN ≥ 04` `.patch` without a corresponding `.toml`, find the commit that introduced it (`git log --diff-filter=A -- $patch`), extract the fenced ```toml block from the commit body, and write it to `.claude/patches/update-py/`.

```bash
update_pkgs_recover_agent_toml() {   # reads $LINIE
  local meta_dir=.claude/patches/update-py
  mkdir -p "$meta_dir"
  local p toml nn
  for p in "$LINIE"/patches/*.patch; do
    [ -f "$p" ] || continue
    nn=$(basename "$p" | sed -nE 's/^([0-9]+)-.*$/\1/p')
    [ "$nn" -ge 4 ] 2>/dev/null || continue
    local name=$(basename "$p" .patch)
    toml="$meta_dir/$name.toml"
    [ -f "$toml" ] && continue
    local commit; commit=$(git log --diff-filter=A --pretty=%H -- "$p" | tail -1)
    [ -n "$commit" ] || { echo "update-pkgs: cannot recover .toml for $p (no introducing commit)" >&2; continue; }
    git log -1 --pretty=%B "$commit" \
      | awk '/^```toml$/{flag=1; next} /^```$/{flag=0} flag' > "$toml"
  done
}
```

Run this at the start of the iteration (between `prune` and `seed`).

## Invariants

- Build-loop is sequential, never `nix build A B C --keep-going` (memory: `feedback_sequential_build_loop`).
- update.py runs through `nix run .#gitlab-nix-update --` (memory: `feedback_run_update_py_via_flake_app`).
- nixpkgs pin is set by `pin-nixpkgs` via `nix flake lock --override-input`; never edit `flake.nix` (memory: `feedback_nixpkgs_pin_via_override_input`).
- Tests that fail in the upstream-derived test suite never get skipped/mocked — fix the underlying issue or escalate (memory: `feedback_test_failures_runtime_impact` + DESIGN §11 leitprinzip).
- Iteration ceiling N=5 + identical-signature stop bound cost.
- `.claude/patches/update-py/*.toml` is gitignored; never `git add` it.

## Failure modes

- update.py exits non-zero → log the stderr, attempt hypothesis loop (most likely a patch defect — see Stage 3 of apply-pyramide).
- `nix build .#<pkg>` fails persistently → hypothesis loop, then escalate per N=5 / same-signature.
- A package present in `<linie>/overlays.nix` has no `pkgs.<name>.version` attribute → fallback to omitting the version from the microcommit subject (or evaluate `.#${pkg}.outPath` to confirm it built).
