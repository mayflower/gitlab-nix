---
name: worklist
description: Read and mutate .claude/WORKLIST.toml — pick the next pending item, update item status, append new items. Used inside release-pipeline to advance through the bootstrap and steady-state queues.
---

# worklist — Scheduler-State I/O

Manage `.claude/WORKLIST.toml` (DESIGN §3). Status lifecycle: `pending → in_progress → done|failed|skipped`.

## Item schema

Each `[[items]]` block carries (DESIGN §3):

| field          | type    | required             | note                                                    |
|----------------|---------|----------------------|---------------------------------------------------------|
| `type`         | string  | yes                  | `versionsupdate` or `rotation`                          |
| `linie`        | string  | yes                  | `latest`, `stable`, or `legacy`                         |
| `version`      | string  | yes                  | `X.Y.Z`                                                 |
| `status`       | string  | yes                  | lifecycle value                                         |
| `nixpkgs-rev`  | string  | cached after pin     | filled by `pin-nixpkgs` skill                           |
| `source_linie` | string  | rotation only        | source line for code-copy                               |
| `fresh_minor`  | bool    | versionsupdate only  | true = wipe `<linie>/` before import                    |
| `notes`        | string  | optional             | free text                                               |

## Tooling

- `dasel` for TOML↔JSON conversion (one-way reads via TOML→JSON; round-trip for writes).
- `jq` for all queries and mutations on the JSON form.
- Both expected in `devShells.default`.

Header is preserved across writes: the canonical comment block at the top of `WORKLIST.toml` is restored on every write. Item ordering follows insertion order — `dasel json→toml` sorts keys alphabetically within each item, which is acceptable.

## Operations

All recipes assume `WORKLIST=.claude/WORKLIST.toml` and run from repo root.

### read (no mutation)

```bash
WORKLIST=.claude/WORKLIST.toml
dasel -i toml -o json < "$WORKLIST"
```

### pick-next

Selects the first `pending` item, marks it `in_progress` atomically, and prints its fields as `KEY=value` shell assignments (suitable for `eval`).

```bash
set -o pipefail
WORKLIST=.claude/WORKLIST.toml
worklist_pick_next() {
  local json idx item
  json=$(dasel -i toml -o json < "$WORKLIST") || return 1
  idx=$(printf '%s' "$json" | jq '[.items[] | .status] | index("pending") // -1')
  if [ "$idx" -lt 0 ]; then
    echo "WORKLIST_EMPTY" >&2
    return 1
  fi
  # Transition to in_progress
  if ! (printf '%s' "$json" | jq --argjson i "$idx" '.items[$i].status = "in_progress"' \
        | dasel -i json -o toml \
        | worklist_with_header > "$WORKLIST.tmp"); then
    rm -f "$WORKLIST.tmp"; return 1
  fi
  mv "$WORKLIST.tmp" "$WORKLIST"
  # Emit fields
  item=$(dasel -i toml -o json < "$WORKLIST" | jq -c --argjson i "$idx" '.items[$i]')
  echo "INDEX=$idx"
  printf '%s' "$item" | jq -r '
    to_entries[]
    | "\(.key | gsub("-"; "_") | ascii_upcase)=\(.value | tojson)"
  '
}
```

### mark-status

Update `status` on the item at `INDEX`. Optional `key=value` pairs set additional fields (e.g. `nixpkgs-rev=abc123def`, `notes="reason"`).

`worklist_mark_status` is a positional helper: it is called as `worklist_mark_status <idx> <status> [key=value…]` both as the skill's own `mark-status` subcommand and from other phase skills' recipes (`pin-nixpkgs`, `recovery`, `release`). It therefore keeps its positional signature but reads `idx`/`status` via the **braced** forms `${1}`/`${2}`, which the Skill arg-injection leaves untouched (only bare `$1`/`$2`/`$N` are substituted textually) — so a `worklist <subcmd> …` invocation can never clobber the function's own parameters (TODO #6).

```bash
set -o pipefail
worklist_mark_status() {
  local idx=${1} status=${2}
  shift 2
  local jq_filter='.items[$i].status = $s'
  local -a jq_args=(--argjson i "$idx" --arg s "$status")
  local kv k v varname
  for kv in "$@"; do
    k=${kv%%=*}
    v=${kv#*=}
    varname=v_$(printf '%s' "$k" | tr '-' '_')   # jq vars can't contain '-'
    jq_filter+=" | .items[\$i][\"$k\"] = \$$varname"
    jq_args+=(--arg "$varname" "$v")
  done
  if ! (dasel -i toml -o json < "$WORKLIST" \
        | jq "${jq_args[@]}" "$jq_filter" \
        | dasel -i json -o toml \
        | worklist_with_header > "$WORKLIST.tmp"); then
    rm -f "$WORKLIST.tmp"; return 1
  fi
  mv "$WORKLIST.tmp" "$WORKLIST"
}
```

### add-item

Append a new item. Pass `key=value` pairs; values starting with `bool:` or `int:` are typed accordingly.

```bash
set -o pipefail
worklist_add_item() {
  local jq_filter='.items += [$new]'
  local new='{}'
  local kv k v jqv
  for kv in "$@"; do
    k=${kv%%=*}
    v=${kv#*=}
    case $v in
      bool:true)  jqv=true ;;
      bool:false) jqv=false ;;
      int:*)      jqv=${v#int:} ;;
      *)          jqv=$(jq -cn --arg v "$v" '$v') ;;
    esac
    new=$(jq -c --argjson n "$new" --arg k "$k" --argjson v "$jqv" '$n + {($k): $v}' <<<'null')
  done
  if ! (dasel -i toml -o json < "$WORKLIST" \
        | jq --argjson new "$new" "$jq_filter" \
        | dasel -i json -o toml \
        | worklist_with_header > "$WORKLIST.tmp"); then
    rm -f "$WORKLIST.tmp"; return 1
  fi
  mv "$WORKLIST.tmp" "$WORKLIST"
}
```

### in-progress detection (used by recovery)

```bash
dasel -i toml -o json < "$WORKLIST" \
  | jq '[.items | to_entries[] | select(.value.status == "in_progress") | .key]'
```

Returns array of indices. `0 entries = normal, 1 = catastrophic recovery, >1 = bug` (DESIGN §12).

## Header preservation

`dasel json→toml` emits only the data. The canonical header lives in `worklist_with_header`:

```bash
worklist_with_header() {
  cat <<'EOF'
# gitlab-nix — Worklist (Scheduler-State)
#
# DESIGN §3. Deterministisch regenerierbar aus `git tag --list '*+*'` + endoflife.date +
# docs.gitlab.com/releases + Pflicht-Stops. Status: pending | in_progress | done | failed | skipped.
#
# Bootstrap-Stops (DESIGN §3): die drei verordneten Upgrade-Stops auf legacy. Nach 18.8.9+legacy
# folgt chronologisches Aufzählen aller Patches mit Linien-Klassifikation per Atom-Feed (§4).

EOF
  cat
}
```

## Invariants

- `WORKLIST.toml` is **gitignored** (DESIGN §17). Never `git add` or `git add -f`.
- Mutations are append-only on `[[items]]`; never reorder existing items (FF-order, DESIGN §3).
- `pick-next` is the only legitimate transition from `pending → in_progress`.
- A `pending` item must never have `nixpkgs-rev` set (that comes from `pin-nixpkgs` after pick).

## Failure modes

- `dasel` or `jq` missing on PATH → operator forgot to enter `nix develop`. Fail-fast with a message.
- `WORKLIST.toml` missing → bootstrap not initialised; `generate-worklist` skill should seed it.
- Concurrent writes are not protected here — `loop-lock` serialises the loop, so only one writer exists at a time.
