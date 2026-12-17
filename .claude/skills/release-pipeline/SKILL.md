---
name: release-pipeline
description: Entry-point for the Ralph-Loop that processes one worklist iteration end-to-end. Orchestrates recovery, loop-lock, worklist pick-next, the begin/end iteration markers, dispatch between versionsupdate and rotation, the phase skills, and finally release + mark-done. Stops fail-fast on errors or when the worklist is empty (DESIGN §6).
---

# release-pipeline — One worklist iteration, top to bottom

DESIGN §6, §15 (entry-point). This is the prompt the Ralph-Loop runs. It picks **one** pending worklist item, executes the matching iteration, and exits. The loop driver re-invokes it for each next iteration; this skill is intentionally single-shot.

## Preconditions

Run this from the repo root (`/ws/admin/gitlab-nix`). Wrap **every** bash step (here and in the phase skills) in `nix develop -c bash -c '…'` rather than trusting the ambient PATH — the non-interactive shell has intermittently lacked even coreutils (`ls`/`sha256sum`/`awk` → `command not found`), which silently produced empty hashes and false validation failures (TODO #3). The lazy-`packages` fix (`packages = pkgs.gitlab-nix;` in `flake.nix`) is **verified**: a broken package attr fails `nix build .#<pkg>` while `nix develop` stays green, so a separate `devShells.tools` is unnecessary.

Inside that dev shell `dasel`, `jq`, `git`, `nix`, `rg` are on PATH. The repo must already have:

- `.claude/WORKLIST.toml` with at least one `pending` item.
- `./nixpkgs` (gitignored clone) — the discovery + pin-resolution skills need it.
- A clean working tree on `main`, fast-forwarded to `origin/main` (`git pull --ff-only`; no uncommitted changes, no `RECOVERY.md`). Every line upgrade starts on `main` — never on a line branch or tag (DESIGN §2).

If any precondition is missing the loop refuses to start (the relevant skill returns non-zero, and the early-exit cascade below stops the run).

## The loop body — Skill-Tool invocations per DESIGN §6/§15

**Invocation contract**: every phase below runs as a `Skill(skill=<name>, args="…")` call. No bash-sourcing of phase skills, no inline-paste of their bodies. The args-format per skill is documented in DESIGN §15 (Invocation-Vertrag). If any Skill returns non-zero, stop the cascade immediately — the orphaned `in_progress` row will be picked up by `recovery` on the next loop start (DESIGN §12).

Skills that return data (`worklist pick-next`, `worklist get`) print shell-assignments to stdout. Capture that output via Bash and `eval` it to set `LINIE`, `VERSION`, `TYPE`, `SOURCE_LINIE`, `FRESH_MINOR`, `NIXPKGS_REV`, `INDEX`, `NOTES` into the orchestrator's shell environment for the next steps.

### Step-by-step

1. **Recovery check** — `Skill(skill="recovery", args="check")`. Non-zero exit → abort the iteration (RECOVERY.md already written by the skill).

2. **Loop-lock acquire** — `Skill(skill="loop-lock", args="acquire")`. Non-zero → another loop is alive; abort.

3. **Pick next worklist item** — `Skill(skill="worklist", args="pick-next")`. The skill prints shell-assignments; `eval` them. If output is empty (`WORKLIST_EMPTY`), release the lock and exit 0.

4. **branch.nix flip + begin-marker** (inline Bash, NOT a skill — too trivial for a Skill-Tool boundary):
   ```bash
   echo "\"$LINIE\"" > branch.nix
   git add branch.nix
   if git diff --cached --quiet; then
     git commit --allow-empty \
       -m "$LINIE: begin $VERSION" \
       -m "Iteration-Anker (DESIGN §12, §14). branch.nix bereits auf \"$LINIE\"." \
       -m "" \
       -m "Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
   else
     git commit \
       -m "$LINIE: begin $VERSION" \
       -m "Iteration-Anker (DESIGN §12, §14). branch.nix flip auf \"$LINIE\"." \
       -m "" \
       -m "Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
   fi
   ```

5. **Dispatch on `$TYPE`**:
   - **`versionsupdate`**:
     - If `FRESH_MINOR=true`: inline `rm -rf $LINIE && mkdir $LINIE` (no skill — see `clear_linie` section below; not committed).
     - `Skill(skill="pin-nixpkgs", args="$LINIE $VERSION $INDEX $(bootstrap_base_ref)")` — caches the resolved rev into the worklist row. `bootstrap_base_ref` emits a plain branch name (pin-nixpkgs resolves the remote itself).
     - `Skill(skill="worklist", args="get $INDEX")` — re-read the row to pick up the cached `NIXPKGS_REV`; `eval` the output.
     - `Skill(skill="import-pkgs", args="$LINIE $NIXPKGS_REV")`.
     - `Skill(skill="update-pkgs", args="$LINIE $VERSION $NIXPKGS_REV")`.
     - `Skill(skill="import-modules-tests", args="$LINIE $NIXPKGS_REV")`.
   - **`rotation`**:
     - `Skill(skill="rotate-linie", args="$LINIE $SOURCE_LINIE")`. (⏳ skill not yet implemented per DESIGN §15 — first rotation iteration will require writing it.)
   - **else**:
     - `Skill(skill="worklist", args="mark-status $INDEX failed notes=\"unknown iteration type\"")` and abort.

6. **Release** — `Skill(skill="release", args="$LINIE $VERSION $NIXPKGS_REV $INDEX")`. Runs `nix flake check`, writes the `end`-marker microcommit with release-summary body, tags `X.Y.Z+<linie>`, FFs the linien-branch, flips the worklist row to `done`.

7. **Loop-lock release** — `Skill(skill="loop-lock", args="release")`.

### Error propagation

Each Skill-Tool invocation has a hard contract: either it succeeds (zero exit, expected stdout schema) or the iteration aborts. There is no in-band retry inside the orchestrator — retries are the responsibility of the individual phase skill (e.g. `update-pkgs` has its bounded hypothesis-repair loop). If the orchestrator's Bash process itself crashes between phases (e.g. host reboot), the worklist row stays `in_progress` and the next `recovery` Skill call writes RECOVERY.md per DESIGN §12.

## Channel decision (bootstrap vs. steady state)

Returns a **plain branch name** (pin-nixpkgs resolves the canonical remote itself). The stable branch is derived dynamically — never hardcoded to a calendar value that silently drifts each NixOS release (TODO #2). `$N`-free per the injection convention (no positional args).

```bash
bootstrap_base_ref() {
  # DESIGN §7 backfill-override: bootstrap-window uses the current NixOS stable release
  # branch instead of nixos-unstable. Proxy for "still bootstrapping": no `*+latest`
  # tag exists yet (steady state hasn't started for the latest line).
  if [ -n "$(git tag --list '*+latest')" ]; then
    echo "nixos-unstable"
    return
  fi
  # Highest nixos-XX.YY on the canonical nixos/nixpkgs remote — authoritative via
  # ls-remote (does not depend on which branches were fetched locally). `origin` is
  # the mayflower fork in this clone, so resolve the remote by URL (TODO #1/#2).
  local remote
  remote=$(git -C ./nixpkgs remote -v \
    | grep -iE 'github(\.com)?[:/]nixos/nixpkgs(\.git)?[[:space:]]+\(fetch\)$' \
    | head -1 | cut -f1)
  git -C ./nixpkgs ls-remote --heads "$remote" 'refs/heads/nixos-[0-9]*' \
    | sed -nE 's#.*refs/heads/(nixos-[0-9]+\.[0-9]+)$#\1#p' \
    | sort -t- -k2 -V | tail -1
}
```

Override this rule per-iteration via the worklist `notes` field if necessary; the operator can also set `BASE_REF` in the environment before invoking the loop. (Caveat: `sort … | tail -1` picks the numerically highest `nixos-XX.YY` — correct once a release branch exists on the remote. If nixpkgs cuts the next stable branch *before* it is released, pin the branch explicitly via the worklist `notes` for that window.)

## Worklist interaction

All worklist operations go through `Skill(skill="worklist", args="<subcmd> …")`. The subcommands (`pick-next`, `get <idx>`, `mark-status <idx> <status>`, `add-item <toml>`) are documented in `.claude/skills/worklist/SKILL.md` and listed in the DESIGN §15 invocation-vertrag table.

**Do not** `source` the worklist skill or paste its bash functions into the orchestrator — the Skill-Tool boundary is the contract.

## `clear_linie` (for `fresh_minor = true`)

Reads the `LINIE` global set by `worklist pick-next` (no positional arg, so the injection convention holds — TODO #6):

```bash
clear_linie() {
  rm -rf "$LINIE"
  mkdir "$LINIE"
  # `release-pipeline` does not commit this clear — `import-pkgs` and `import-modules-tests`
  # rebuild the contents and their own microcommits absorb the net change.
}
```

`fresh_minor = true` only fires on the *latest* sub-item of a rotation (DESIGN §5 step 3) — the legacy/stable rotation sub-items use `type=rotation` instead.

## `rotate_linie`

For `type=rotation` items. Implementation lives in its own skill (`rotate-linie`, DESIGN §15 #7 — to be written in a later sprint; this prompt only invokes it). Sketch:

```
1. rm -rf <linie>
2. cp -a <source_linie>/. <linie>/   (preserve mode + content byte-identical)
3. git add <linie>
4. git commit -m "<linie>: rotation: copy <source_linie>@<tag>"
```

The rest (end-marker, tag, FF) is handled by `release` — rotation iterations share the same close-out flow.

## Loop driver expectations

A Ralph-Loop iteration of this prompt is **one** worklist row. When the iteration completes:

- `done` → re-invoke for the next row.
- `failed` (anywhere in the cascade) → stop the driver. The operator inspects `.claude/RECOVERY.md` (if catastrophic) or the worklist `notes` (if the failure was orderly).
- Empty stdout from `Skill(skill="worklist", args="pick-next")` → stop the driver; nothing more to do.

The driver itself is outside this skill (Ralph-Loop is the user-facing slash command). This prompt's contract is only: "run one iteration to completion or first-failure, then exit".

## Memory invariants

The agent loads these as durable instructions for every iteration:

- **No worktree.** Microcommits go on `main`. Do not `EnterWorktree`, even if a session-default suggests it (memory: `feedback_no_worktree_in_this_project`).
- **Skill tooling Bash + Linux CLI only.** No Python, no Node.js (memory: `feedback_skill_tooling_bash_only`).
- **nixpkgs pin via `--override-input`.** Never hand-edit `flake.nix` (memory: `feedback_nixpkgs_pin_via_override_input`).
- **update.py runs via flake app.** `nix run .#gitlab-nix-update -- …`, not manual `cd` (memory: `feedback_run_update_py_via_flake_app`).
- **Sequential build-loop.** One `nix build` per package, never `--keep-going` parallel (memory: `feedback_sequential_build_loop`).
- **Test failures: probe runtime first.** Don't reach for skip/patch/pin until you've reasoned about what the test asserts at runtime (memory: `feedback_test_failures_runtime_impact`).
- **No bg-tasks piped through `tail`.** Full stream lands in the log file (memory: `feedback_bg_task_no_tail`).
- **bg-task wrappers mirror the real exit code.** Never end a bg wrapper on `echo "=== EXIT=$? ==="` — the `echo` succeeds and masks a non-zero command. Use `cmd; rc=$?; echo "…EXIT=$rc…"; exit $rc` so the completion notification reflects the true result (TODO #4).
- **No push.** The agent never `git push`; only the human pushes (DESIGN §13).
- **Co-Authored-By only on begin/end markers.** Internal microcommits stay solo-authored (DESIGN §14).
- **Microcommit subject form.** `<linie>: [<scope>:] <imperative verb> <object>` (DESIGN §14).
- **Pre-commit guard inside hypothesis loops.** Reject staged diffs containing `skip|xfail|meta.broken|pendingTest|mock|TODO(skip)` (DESIGN §11).

## Stop conditions (DESIGN §6)

- Worklist empty → exit 0 (loop driver stops).
- Item moved to `failed` → exit 1; loop driver stops; operator intervenes.
- Catastrophic mid-iteration crash (loop process died, leaving `in_progress`) → next run's `Skill(skill="recovery", args="check")` writes `RECOVERY.md` and exits non-zero *before* picking the next item.

## What this skill does NOT do

- It does not generate or refresh `WORKLIST.toml`. Use `generate-worklist` (initial seeding) or `detect-new-releases` (steady-state append) for that.
- It does not push or open PRs. Use `summarize-pending-push` followed by a manual `git push`.
- It does not review agent-extension patches. Use `list-agent-patches`.

## Quick sanity test

A dry run that exercises the infrastructure skills via the Skill-Tool boundary:

1. `Skill(skill="recovery", args="check")` — expect zero exit, no RECOVERY.md created.
2. `Skill(skill="worklist", args="pick-next")` — expect shell-assignments on stdout.
3. `Skill(skill="loop-lock", args="acquire")` followed immediately by `Skill(skill="loop-lock", args="release")` — expect zero exit on both, `.claude/loop.pid` removed afterwards.

If all three succeed, the loop-infrastructure boundary is wired up correctly. Do not proceed to actual phase skills in a dry run — they mutate the working tree.
