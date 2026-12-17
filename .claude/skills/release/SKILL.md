---
name: release
description: Close out an iteration. Runs nix flake check + a clean-room fixed-output-derivation gate, writes the end-marker microcommit (with release-summary body), tags X.Y.Z+linie, fast-forwards the linien-branch, and marks the worklist item done. DESIGN §5/§6/§14/§13.
---

# release — Iteration close-out

DESIGN §6 step 6 (the final phase of `type=versionsupdate`) and §5 step 1-3 (the final step of each rotation sub-item). Runs after every preceding phase committed successfully. Produces exactly one new commit (the `end`-marker), one tag, and one branch fast-forward.

## Inputs (from the worklist row + iteration context)

- `LINIE` — active line.
- `VERSION` — `X.Y.Z`.
- `NIXPKGS_REV` — pinned rev (full).
- `INDEX` — worklist row.
- `ANCHOR_SHA` — SHA of the `<linie>: begin <VERSION>` commit. Recovered with `git log --grep="^${LINIE}: begin ${VERSION}\$" --pretty=%H -n1`.

The skill optionally accepts a release-summary body (multi-line string). If omitted, the body is auto-generated from the iteration's commits.

Invoked as `release <linie> <version> <nixpkgs-rev> <idx>` (DESIGN §15). Bind the injected args **once**, here — the only place the arg-injection touches. Everything below uses these named globals; the helper functions read them directly and take per-call inputs (`channel`, `body`) via **named env vars**, so no bare `$1`/`$2`/`$N` survives to be clobbered (TODO #6):

```bash
LINIE="$1"; VERSION="$2"; NIXPKGS_REV="$3"; INDEX="$4"
```

## Sequence

```
1.  nix flake check    (semantic final gate, DESIGN §11)
1b. clean-room FOD gate (fixed-output-hash mismatch guard, DESIGN §11)
2.  assemble end-marker body
3.  git commit --allow-empty (end-marker)
4.  git tag X.Y.Z+linie HEAD
5.  git branch -f <linie> HEAD   (FF; refuses if not strictly ahead)
6.  worklist_mark_status $INDEX done
```

## 1. Final flake-check

```bash
release_flake_check() {
  nix flake check --no-warn-dirty
}
```

A failing flake-check at this stage is unusual — every preceding phase should have run its own validation. If it fails here, treat it as a hypothesis-repair situation (DESIGN §11) and *do not* tag a broken release.

## 1b. Clean-room FOD gate

`nix flake check` and the §9 build-loop **cannot** catch a fixed-output-derivation hash mismatch on the tag machine: the machine that just built gitlab has every FOD valid in its store, so Nix substitutes each by store path and never re-runs its fetcher. That is exactly how the `frontend_islands_yarn_hash` bug (18.8.9+legacy) stayed invisible at tag time and only blew up on a downstream cold-cache build (`hash mismatch in fixed-output derivation '…-offline.drv'`). The class: `update.py` writes a hash computed from one file while `package.nix` builds the FOD from another; the two agree by luck until upstream diverges.

This gate re-realises every FOD **whose hash we pin** with the fetcher forced to re-run and substitution disabled, so a mismatch fails **here** instead of downstream. `--rebuild` forces re-fetch-and-compare on an already-valid output; on a cold path a plain build already verifies the FOD hash (fallback below).

The FOD set is **discovered, never hardcoded** — it stays correct when `update.py` grows new pinned hashes without ever editing this skill:

- **(a) data.json-pinned FODs.** Every `sha256-`/`sha512-` value `update.py` writes into `<linie>/pkgs/by-name/gi/gitlab/data.json`, matched to its derivation in the recursive closure of `.#gitlab` by declared output hash. Today that resolves to `src` (`repo_hash`), `assets.yarnOfflineCache` (`yarn_hash`), and `assets.frontendIslandsYarnOfflineCache` (`frontend_islands_yarn_hash`); a new `*_hash` key is picked up automatically.
- **(b) gem FODs.** Every `*.gem` FOD in the `rubyEnv` closure (all pinned by our `gemset.nix`). Gated by `RELEASE_FOD_GEMS` (default on). This is the expensive part — it re-fetches every gem (~700), minutes of network. Set `RELEASE_FOD_GEMS=0` to skip the gem pass when you knowingly accept that risk; the cheap data.json pass — the actual `frontend_islands` bug class — always runs.

```bash
release_fod_check() {
  # linie/version from the named globals (TODO #6). `.#gitlab` resolves to $LINIE
  # because branch.nix already points there by release time (same attr the §9
  # build-loop uses). DESIGN §11.
  local pkg=".#gitlab"
  local dj="$LINIE/pkgs/by-name/gi/gitlab/data.json"

  # Guard: the active flake line really is this iteration's version.
  local got; got=$(nix eval --raw "$pkg.version" 2>/dev/null) || got=""
  if [ "$got" != "$VERSION" ]; then
    echo "release: FOD-gate: $pkg resolves to '$got', expected $VERSION — branch.nix mispointed" >&2
    return 1
  fi

  local tmp; tmp=$(mktemp -d)
  # (a) data.json-pinned FODs: match each recorded sha-value to its FOD by output hash.
  nix derivation show -r "$pkg" > "$tmp/gl.json"
  jq -r '.. | strings | select(startswith("sha256-") or startswith("sha512-"))' "$dj" \
    | sort -u > "$tmp/dj"
  local drvs
  drvs=$(jq -r --slurpfile h <(jq -R . "$tmp/dj") '
      .derivations | to_entries[]
      | select(.value.outputs.out.hash as $oh | ($h|index($oh)) != null)
      | "/nix/store/\(.key)"' "$tmp/gl.json")

  # (b) gem FODs (all from our gemset.nix). Expensive; toggle with RELEASE_FOD_GEMS.
  if [ "${RELEASE_FOD_GEMS:-1}" = 1 ]; then
    nix derivation show -r "$pkg.rubyEnv" > "$tmp/re.json"
    drvs=$drvs$'\n'$(jq -r '.derivations | to_entries[]
        | select(.value.outputs.out.hash != null and (.value.name|endswith(".gem")))
        | "/nix/store/\(.key)"' "$tmp/re.json")
  fi

  local drv rc=0 n=0
  while IFS= read -r drv; do
    [ -n "$drv" ] || continue
    n=$((n + 1))
    # Ensure valid so --rebuild can re-realise-and-compare; substitute=false = clean room.
    nix build "${drv}^out" --no-link >/dev/null 2>&1 || true
    if ! nix build "${drv}^out" --rebuild --option substitute false --no-link 2>"$tmp/err"; then
      # Cold-path fallback: a fresh build (fetcher runs) also verifies the FOD hash.
      if grep -q "not valid" "$tmp/err" \
         && nix build "${drv}^out" --option substitute false --no-link 2>"$tmp/err"; then :; else
        echo "release: FOD MISMATCH — $drv" >&2; sed -n '1,15p' "$tmp/err" >&2; rc=1
      fi
    fi
  done < <(printf '%s\n' "$drvs" | sort -u)
  rm -rf "$tmp"
  echo "release: FOD-gate re-realised $n fixed-output derivation(s) clean-room (rc=$rc)" >&2
  return "$rc"
}
```

A non-zero return is a **hard stop** — same treatment as a failing flake-check: do **not** tag. A mismatch here means the recorded hash does not describe what actually gets built; tagging it ships the exact latent break this gate exists to prevent. Fix the offending hash (re-run the fetcher, write its true value) before retrying.

## 2. Assemble end-marker body

The body follows the Phase-1 shape (commit `7b7e892 legacy: end 18.2.8+legacy`):

```
<linie>: end <X.Y.Z>+<linie>

GitLab-Version: <X.Y.Z> (rev v<X.Y.Z>-ee)
nixpkgs-rev: <full-rev> (<channel>, <pin-stage-note>)
Pkgs: gitlab @ <X.Y.Z>, gitaly @ <…>, gitlab-shell @ <…>, …
Patches: <NN..MM bootstrap + agent-extension list>
Tests: nix flake check passed (<list>, <walltime>)
Tag: <X.Y.Z>+<linie>

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>
```

```bash
release_assemble_body() {
  # linie/version/rev read the named globals; channel is a per-call input via named env var (TODO #6).
  local anchor; anchor=$(git log --grep="^${LINIE}: begin ${VERSION}\$" --pretty=%H -n1)

  # Pkgs list: from the build microcommits in the iteration.
  local pkgs
  pkgs=$(git log "$anchor"..HEAD --format='%s' \
         | sed -nE 's/^[^:]+: pkgs: build (\S+) @ (\S+).*$/\1 @ \2/p' \
         | paste -sd, - | sed 's/, /,\n      /g')

  # Patches list: count NN entries actually applied this iteration.
  local patches
  patches=$(ls "$LINIE"/patches/*.patch 2>/dev/null \
            | sed -nE 's|^.*/([0-9]+)-.*\.patch$|\1|p' \
            | sort -n | paste -sd, -)

  # Tests: best-effort from the last flake-check log (if captured).
  local test_summary=${RELEASE_TEST_SUMMARY:-"nix flake check passed"}

  cat <<EOF
$LINIE: end $VERSION+$LINIE

GitLab-Version: $VERSION (rev v$VERSION-ee)
nixpkgs-rev: $NIXPKGS_REV ($channel)
Pkgs: $pkgs
Patches: $patches
Tests: $test_summary
Tag: $VERSION+$LINIE

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>
EOF
}
```

The `Co-Authored-By` trailer is only on the `begin` and `end` markers (DESIGN §14), not on internal microcommits.

## 3. End-marker commit

```bash
release_end_marker() {
  # body (the assembled release-summary) is a per-call input via named env var (TODO #6).
  # The end-marker is empty if all preceding microcommits already absorbed every change.
  # That is the normal case for versionsupdate — at this point the working tree is clean.
  if ! git diff --quiet HEAD; then
    echo "release: working tree not clean — somebody forgot to commit" >&2
    git status --short >&2
    return 1
  fi
  printf '%s\n' "$body" | git commit --allow-empty -F -
}
```

`--allow-empty` is required: the working tree is already clean, and we want the marker for its body content (release summary) and as the iteration tail (DESIGN §14).

## 4. Tag

```bash
release_tag() {
  local tag="$VERSION+$LINIE"   # version/linie from named globals (TODO #6)
  # Refuse if the tag already exists locally (orphan from a prior failed attempt).
  if git rev-parse --verify "refs/tags/$tag" >/dev/null 2>&1; then
    echo "release: tag $tag already exists — investigate before retrying" >&2
    return 1
  fi
  git tag -a "$tag" -m "Release $tag" HEAD
}
```

Annotated tags carry the same metadata as the end-marker (operators can `git show $tag` to read the release notes).

## 5. Fast-forward the linien-branch

```bash
release_ff_branch() {
  # linie from the named global (TODO #6).
  # The linien-branch must be strictly behind HEAD on main.
  # (DESIGN §2: linien-branches are FF-only.)
  local branch_sha main_sha
  branch_sha=$(git rev-parse "refs/heads/$LINIE" 2>/dev/null)
  main_sha=$(git rev-parse HEAD)
  if [ "$branch_sha" = "$main_sha" ]; then
    echo "release: $LINIE already at HEAD (no FF needed)" >&2
    return 0
  fi
  if ! git merge-base --is-ancestor "$branch_sha" "$main_sha"; then
    echo "release: $LINIE ($branch_sha) is NOT an ancestor of HEAD ($main_sha) — refusing non-FF update" >&2
    return 1
  fi
  git branch -f "$LINIE" "$main_sha"
}
```

We **never** check out the linien-branch — it's just a pointer ref. Working tree stays on `main`.

## 6. Worklist mark-done

```bash
release_mark_done() {
  # idx/rev from the named globals (TODO #6).
  worklist_mark_status "$INDEX" done nixpkgs-rev="$NIXPKGS_REV"
}
```

If `nixpkgs-rev` was already cached by `pin-nixpkgs`, this overwrites it with the identical value — idempotent and harmless.

## Rotation variant

For `type=rotation` iterations (DESIGN §5), the iteration has no `update.py` run, no patch apply, no build-loop. The phases are just `clear-<linie>` + `copy-from-<source_linie>` + this `release` skill. The end-marker body is shorter:

```
<linie>: end <X.Y.Z>+<linie> (rotation from <source_linie>)

Rotated: <source_linie> → <linie>
Code-content: byte-identical to tag <X.Y.Z>+<source_linie>
Tag: <X.Y.Z>+<linie>

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>
```

Tag and FF work the same way. The double-tag from DESIGN §2 — same content stand under two tag names — is the natural result.

## Push policy (DESIGN §13)

The release skill **never pushes**. Pushing is human-only. After the iteration completes, the operator runs `summarize-pending-push` (a separate skill) for a pre-push review and then `git push origin main <linie> --tags` themselves.

The bootstrap-phase rule (DESIGN §13): no push until all three linien-branches have at least one release tag. The release skill doesn't enforce this — it just emits tags and FFs locally; the operator gates the eventual push.

## Invariants

- Exactly one new commit (the `end`-marker) per iteration close-out. Microcommits inside the iteration are not re-bundled.
- Tag format `<X.Y.Z>+<linie>` literally. Never use other separators.
- Linien-branches are FF-only; non-FF would lose tags or commits already published. Refuse the FF and surface the conflict.
- `Co-Authored-By` trailer lives only on `begin` and `end` markers.
- Every FOD whose hash we pin is re-realised clean-room before the tag; a mismatch stops the release. The FOD set is discovered from `data.json` + the `rubyEnv` closure, never hardcoded.
- Never `git push`.

## Failure modes

- `nix flake check` fails → hypothesis-repair (§11), do **not** tag. The end-marker is the publicly visible "this is a release" signal.
- FOD gate (`release_fod_check`) fails → a pinned hash does not match what is built. Do **not** tag. Re-run the offending fetcher to obtain the true hash, correct it in `data.json` / `package.nix` (or, if a local-lock workaround was reintroduced, make `update.py` hash the file `package.nix` actually feeds `fetchYarnDeps`), then retry. If the gate errors *"not valid"* on a cold path, the fallback fresh-build already covers it; a persistent error there points at a missing substituter, not a mismatch.
- Tag already exists locally → investigate (catastrophic-recovery left it behind, or a different iteration already tagged this stand).
- FF refused (branch diverged) → unusual; would mean a manual side-commit landed on the linien-branch. Operator decision required.
- `worklist_mark_status` fails → the iteration *is* done from git's POV (commit, tag, FF all landed); the worklist row is just stale. Re-run mark-status by hand.
