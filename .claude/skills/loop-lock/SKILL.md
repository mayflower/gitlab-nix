---
name: loop-lock
description: PID-based mutex on .claude/loop.pid to serialise release-pipeline runs. Refuses concurrent loops; reclaims stale locks from crashed processes. Used at the top and bottom of every release-pipeline iteration.
---

# loop-lock — Single-Writer Mutex for the release-pipeline

DESIGN §12. Goal: only one release-pipeline runs at a time. Detect prior crashes via PID-liveness, never silently steal a live lock.

## Lockfile layout

`.claude/loop.pid` (gitignored). Two whitespace-separated fields on a single line:

```
<pid> <iso-timestamp>
```

- `pid` — POSIX process ID of the lock owner.
- `iso-timestamp` — `date -u +%Y-%m-%dT%H:%M:%SZ` at the moment of acquire.

## Operations

### acquire

Returns 0 on success, non-zero on conflict. Writes `.claude/loop.pid` with own PID + timestamp on success. The caller is responsible for invoking `release` on normal exit and trapping signals to call it on abort.

```bash
set -o pipefail
LOCKFILE=.claude/loop.pid

loop_lock_acquire() {
  if [ -e "$LOCKFILE" ]; then
    local owner_pid owner_ts
    read -r owner_pid owner_ts < "$LOCKFILE" || true
    if [ -n "$owner_pid" ] && kill -0 "$owner_pid" 2>/dev/null; then
      printf 'loop-lock: LOCKED by PID %s since %s\n' "$owner_pid" "$owner_ts" >&2
      return 1
    fi
    printf 'loop-lock: stale lock from PID %s (since %s) — claiming\n' "${owner_pid:-?}" "${owner_ts:-?}" >&2
  fi
  printf '%s %s\n' "$$" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$LOCKFILE"
}
```

There is an intentional TOCTOU window between `kill -0` and the `printf > $LOCKFILE`. In practice the loop is invoked by a single human operator; we are not defending against concurrent invocations, only against accidental double-starts and post-crash restart. A flock(1)-based variant is overkill here.

### release

Idempotent. Removes the lockfile if it belongs to the current PID. Silent if missing or owned by another PID (don't kill someone else's lock during shutdown).

```bash
loop_lock_release() {
  [ -e "$LOCKFILE" ] || return 0
  local owner_pid
  read -r owner_pid _ < "$LOCKFILE" || true
  if [ "$owner_pid" = "$$" ]; then
    rm -f "$LOCKFILE"
  else
    printf 'loop-lock: release skipped — lock owned by PID %s (not us, %s)\n' "${owner_pid:-?}" "$$" >&2
  fi
}
```

### status

Diagnostic helper. Prints `unlocked`, `held PID …`, or `stale PID …`.

```bash
loop_lock_status() {
  if [ ! -e "$LOCKFILE" ]; then
    echo "unlocked"
    return 0
  fi
  local owner_pid owner_ts
  read -r owner_pid owner_ts < "$LOCKFILE" || true
  if kill -0 "$owner_pid" 2>/dev/null; then
    printf 'held PID %s since %s\n' "$owner_pid" "$owner_ts"
  else
    printf 'stale PID %s since %s\n' "$owner_pid" "$owner_ts"
  fi
}
```

## Integration pattern (release-pipeline)

```bash
. .claude/skills/loop-lock/lib.sh   # if extracted to lib; otherwise paste the three functions inline

trap 'loop_lock_release' EXIT INT TERM

if ! loop_lock_acquire; then
  exit 1
fi

# ... pick-next, dispatch, microcommits, release ...
```

The `EXIT` trap covers normal completion *and* most abort paths (Ctrl-C, SIGTERM, errexit). `SIGKILL` and power loss leave a stale lock — the next `acquire` will detect a dead PID and reclaim. Catastrophic recovery (the `in_progress` worklist item left behind) is handled by the `recovery` skill, which runs *before* `acquire` releases.

## Invariants

- The lockfile is gitignored. Never `git add` it.
- `acquire` writes a single line. Multi-line writes are a bug and would break `read -r`.
- `release` is a no-op if not the owner. This is deliberate: a second process should never delete the first's lock.
- The timestamp is informational; reclaiming is decided by PID liveness, not age.
