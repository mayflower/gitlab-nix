---
name: recovery
description: Detect catastrophic mid-iteration aborts at release-pipeline restart and write .claude/RECOVERY.md with a state snapshot. Marks the orphaned worklist item failed and exits fail-fast so a human can decide whether to revert, continue, or skip.
---

# recovery — Catastrophic Restart Handler

DESIGN §12. Runs once at every release-pipeline start, **before** `loop-lock acquire`. If a previous run crashed mid-iteration, the worklist still has an `in_progress` item but no live process owns it. This skill detects that state, freezes the situation in `RECOVERY.md`, marks the item `failed`, and fails the loop so the human can intervene.

## Trigger

```bash
. .claude/skills/recovery/lib.sh
recovery_check || exit 1   # fails the loop if catastrophic state detected
```

Invoked as `recovery check` (DESIGN §15). The single arg `check` is a literal
selector and is never referenced as a variable, so no top-level `$1` binding is
needed. The only per-call helper input (`ips_json`) is passed via a **named env
var** — no bare `$1`/`$2`/`$N` survives to be clobbered by the Skill
arg-injection (TODO #6).

Call order in `release-pipeline`:

1. `recovery_check` (this skill) — may exit non-zero.
2. `loop_lock_acquire` — only if recovery passed.
3. iteration body.

## Detection algorithm

Count `in_progress` items in `WORKLIST.toml` (DESIGN §12):

- `0` → normal startup, return 0.
- `1` → catastrophic recovery, write RECOVERY.md, mark item `failed`, return 1.
- `>1` → bug (the loop is supposed to allow only one concurrent iteration). Treat as catastrophic and dump all of them.

```bash
set -o pipefail
WORKLIST=.claude/WORKLIST.toml
RECOVERY=.claude/RECOVERY.md

recovery_check() {
  # 1) Refuse if an unresolved RECOVERY.md from a prior abort is still present.
  if [ -f "$RECOVERY" ]; then
    printf 'recovery: %s exists — resolve and delete it before re-running the loop.\n' "$RECOVERY" >&2
    return 1
  fi
  # 2) Nothing to recover if the worklist itself is missing.
  [ -f "$WORKLIST" ] || return 0
  # 3) Look for orphaned in_progress items.
  local ips_json n
  ips_json=$(dasel -i toml -o json < "$WORKLIST" \
             | jq -c '[.items | to_entries[] | select(.value.status == "in_progress") | {idx: .key, item: .value}]')
  n=$(printf '%s' "$ips_json" | jq 'length')
  case "$n" in
    0) return 0 ;;
    1) ips_json="$ips_json" recovery_write; ips_json="$ips_json" recovery_mark_failed; return 1 ;;
    *) printf 'recovery: WARN %s in_progress items (should be ≤1) — dumping all\n' "$n" >&2
       ips_json="$ips_json" recovery_write; ips_json="$ips_json" recovery_mark_failed; return 1 ;;
  esac
}
```

## RECOVERY.md content

Snapshot for the human (DESIGN §12 R1):

- Header with timestamp + the orphaned item(s) (linie, version, type).
- Last microcommit subject (`git log -1 --pretty=%s`).
- Branch + HEAD SHA.
- Working-tree status (`git status --short`).
- Recent microcommits since the iteration anchor (`<linie>: begin <X.Y.Z>`).
- Linien-branch tips + most recent tags.
- Recommended actions (revert / continue / skip).

```bash
recovery_write() {
  # ips_json is a per-call input via named env var (TODO #6).
  local ts; ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  local linie version anchor_grep
  linie=$(printf '%s' "$ips_json" | jq -r '.[0].item.linie')
  version=$(printf '%s' "$ips_json" | jq -r '.[0].item.version')
  anchor_grep="^${linie}: begin ${version}\$"

  {
    printf '# Catastrophic Recovery — %s\n\n' "$ts"
    printf '## Orphaned worklist items\n\n```json\n'
    printf '%s\n' "$ips_json" | jq .
    printf '```\n\n'

    printf '## Last microcommit\n\n'
    git log -1 --pretty='format:%h %s%n%n%b' 2>/dev/null || echo "(no commits)"
    printf '\n\n'

    printf '## Branch / HEAD\n\n```\n'
    printf 'branch: %s\n' "$(git rev-parse --abbrev-ref HEAD 2>/dev/null)"
    printf 'HEAD:   %s\n' "$(git rev-parse HEAD 2>/dev/null)"
    printf '```\n\n'

    printf '## Working tree\n\n```\n'
    git status --short 2>/dev/null
    printf '```\n\n'

    printf '## Microcommits since iteration anchor\n\n'
    local anchor anchor_range
    anchor=$(git log --grep="$anchor_grep" --pretty=%H -n1 2>/dev/null)
    if [ -n "$anchor" ]; then
      printf '_anchor:_ `%s` (`%s: begin %s`)\n\n' "$anchor" "$linie" "$version"
      # If the anchor is the root commit it has no parent — fall back to anchor..HEAD + the anchor itself.
      if git rev-parse "$anchor^" >/dev/null 2>&1; then
        anchor_range="$anchor^..HEAD"
      else
        anchor_range="$anchor..HEAD"
      fi
      printf '```\n'
      git log "$anchor_range" --oneline 2>/dev/null
      [ "$anchor_range" = "$anchor..HEAD" ] && git log -1 --oneline "$anchor"
      printf '```\n\n'
    else
      printf '_anchor `%s: begin %s` not found in history._\n\n' "$linie" "$version"
    fi

    printf '## Linien-branches\n\n```\n'
    for b in legacy stable latest; do
      git rev-parse --verify "$b" >/dev/null 2>&1 \
        && printf '%-7s %s %s\n' "$b" "$(git rev-parse --short "$b")" "$(git log -1 --pretty=%s "$b")"
    done
    printf '```\n\n'

    printf '## Recent tags\n\n```\n'
    git tag --list '*+*' --sort=-creatordate | head -10
    printf '```\n\n'

    cat <<'EOF'
## Recommended actions

Pick exactly one path:

- **revert** — abandon the half-iteration:
  ```sh
  git reset --hard $ANCHOR   # SHA from "Microcommits since iteration anchor" above
  ```
  Then re-flip status to `pending` in WORKLIST.toml and re-run the loop.

- **continue manually** — finish the iteration by hand, then mark the item
  `done` and delete this file:
  ```sh
  # … fix the breakage, complete the remaining phases, tag, FF the linien-branch …
  .claude/skills/worklist/...  mark-status <idx> done
  rm .claude/RECOVERY.md
  ```

- **skip** — drop the version and move on (rare; only if upstream pulled it):
  ```sh
  .claude/skills/worklist/...  mark-status <idx> skipped
  rm .claude/RECOVERY.md
  ```

The loop refuses to start until `.claude/RECOVERY.md` is removed.
EOF
  } > "$RECOVERY"
  printf 'recovery: wrote %s\n' "$RECOVERY" >&2
}
```

## Marking the worklist item failed

Reuses `worklist_mark_status` from the `worklist` skill. Recovery sets `status=failed` and appends a `notes` line that points the operator at `RECOVERY.md`.

```bash
recovery_mark_failed() {
  # ips_json is a per-call input via named env var (TODO #6).
  local idx
  while read -r idx; do
    worklist_mark_status "$idx" failed \
      notes="catastrophic mid-iteration $(date -u +%Y-%m-%dT%H:%M:%SZ) — see .claude/RECOVERY.md"
  done < <(printf '%s' "$ips_json" | jq -r '.[].idx')
}
```

## Invariants

- `RECOVERY.md` is gitignored. The operator either acts on it and deletes it, or commits a renamed/archived copy by hand if they want a post-mortem in git.
- This skill never mutates the working tree (no checkout, no reset). Only `WORKLIST.toml` is modified.
- This skill never `git push`. Push policy (DESIGN §13) stays human-only.
- Iteration anchor is `<linie>: begin <X.Y.Z>` exactly (DESIGN §14). The grep is anchored to start-of-subject.
