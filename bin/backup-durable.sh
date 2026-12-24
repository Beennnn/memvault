#!/usr/bin/env bash
# memvault — "on-the-fly" backup of durable local state to the cloud vault.
#
# Wired to the Claude Code `Stop` hook → runs after EVERY assistant response, INSIDE the
# Claude Code process, which already holds Full Disk Access. That is the whole trick: a
# launchd/cron job CANNOT write to a cloud folder on macOS (TCC → "Operation not permitted"),
# but a hook inherits Claude Code's FDA and can. Fast + idempotent (rsync copies only diffs).
set -euo pipefail
source "${CLAUDE_VAULT_CONFIG:-$HOME/.config/memvault/config.sh}"

# Map a Claude Code project key (cwd path with '/'→'-', e.g. -Users-benoitbesson-dev-ha) to a
# SHORT, human vault name. Deterministic, no hand-maintained table:
#   -<home>-dev-ha              → ha       (first segment after 'dev-')
#   -<home>-dev-iris-iris-ui    → iris     (sub-repos roll up to their group)
#   -<home>-perso               → perso
#   -<home>-dev                 → _general (the catch-all, drained over time)
vault_name() {
  local key="$1" home_prefix rel name pair
  home_prefix="${HOME//\//-}"          # /Users/benoitbesson → -Users-benoitbesson
  rel="${key#"$home_prefix"}"; rel="${rel#-}"
  case "$rel" in
    dev)   name="_general" ;;
    dev-*) rel="${rel#dev-}"; name="${rel%%-*}" ;;
    "")    name="_home" ;;
    *)     name="${rel%%-*}" ;;
  esac
  # Declared nesting (PROJECT_NESTING="child:parent …"): a child project's vault dir nests under
  # its parent → projects/<parent>/<child>/. Lets a general project (e.g. 'pro') contain an active
  # sub-project (e.g. 'iris') while iris stays its own Claude project on disk.
  for pair in ${PROJECT_NESTING:-}; do
    [ "${pair%%:*}" = "$name" ] && { echo "${pair#*:}/$name"; return; }
  done
  echo "$name"
}

# Vault dir of ONE project key's memories — unique per key, because it is synced with --delete.
# Several keys share a vault name (dev-ha, dev-ha-git-deployer → ha). Pointing them at the same
# dir made each one wipe the previous one's files, on every response: 398,656 trashed copies of
# 159 files, and a cloud client too busy deleting to upload anything (2026-12-24).
#   -<home>-dev-ha              → projects/ha/memory
#   -<home>-dev-ha-git-deployer → projects/ha/memory-sub/dev-ha-git-deployer
memory_dir() {
  local key="$1" home_prefix rel name
  home_prefix="${HOME//\//-}"
  rel="${key#"$home_prefix"}"; rel="${rel#-}"
  name="$(vault_name "$key")"
  if [ "$rel" = "dev" ] || [ "$rel" = "dev-${name##*/}" ]; then
    echo "$VAULT_DIR/projects/$name/memory"
  else
    echo "$VAULT_DIR/projects/$name/memory-sub/${rel:-home}"
  fi
}

# cp only when the content differs: a blind cp re-uploads the file after every response.
copy_if_changed() { cmp -s "$1" "$2" || cp "$1" "$2" 2>/dev/null || true; }

# Memories: ~/.claude/projects/<key>/memory  →  its own mirror, see memory_dir
for mem in "$CLAUDE_DIR"/projects/*/memory; do
  [ -d "$mem" ] || continue
  vault_mem="$(memory_dir "$(basename "$(dirname "$mem")")")"
  has_real="$(find "$mem" -maxdepth 1 -name '*.md' ! -name MEMORY.md 2>/dev/null | head -1)"
  # Tombstone source (only MEMORY.md, e.g. a frozen/migrated project or one fully drained of its
  # memories): don't CREATE a vault dir for a project that never had any — but if a vault dir
  # ALREADY exists (the project was drained after the fact), still sync so --delete drains the
  # now-stale copies from the vault too. Skip only when there's nothing real AND no vault dir yet.
  [ -n "$has_real" ] || [ -d "$vault_mem" ] || continue
  mkdir -p "$vault_mem" 2>/dev/null || true
  # --delete: the vault memory dir is a PURE MIRROR of the source, so a memory the user
  # deletes/moves (or drains entirely) must disappear from the vault too. Without it, rsync is
  # additive-only and stale copies pile up forever. Safe: nothing but the source's own .md is
  # ever expected under vault/.../memory/.
  # diff first: macOS openrsync re-stamps identical files on every run, which wakes the cloud client.
  # --inplace: update the file itself; the default (new file + rename) trashes the old copy.
  diff -rq -x .DS_Store "$mem" "$vault_mem" >/dev/null 2>&1 \
    || rsync -ac --delete --inplace --exclude '.DS_Store' "$mem/" "$vault_mem/" 2>/dev/null || true
done

# Global instructions
[ -f "$CLAUDE_DIR/CLAUDE.md" ] && copy_if_changed "$CLAUDE_DIR/CLAUDE.md" "$VAULT_DIR/CLAUDE.md"

# ~/dev governance anchors the relocator intentionally leaves in place (the DEV_ROOT/CLAUDE.md
# structure doc + declared DEV_ANCHOR_DIRS like perso/pro): they're exempt from quarantine AND
# not caught by the memory loop above → they'd fall through the cracks and never reach the vault.
# Back them up explicitly so a disk failure can't lose the one local copy.
[ -f "$DEV_ROOT/CLAUDE.md" ] && copy_if_changed "$DEV_ROOT/CLAUDE.md" "$VAULT_DIR/dev-CLAUDE.md"
for a in ${DEV_ANCHOR_DIRS:-}; do
  [ -d "$DEV_ROOT/$a" ] || continue
  name="$(vault_name "${DEV_ROOT//\//-}-$a")"     # perso → projects/perso, pro → projects/pro
  mkdir -p "$VAULT_DIR/projects/$name" 2>/dev/null || true
  # anchors are non-code by declaration → mirror their top-level loose files; nested git repos
  # (e.g. a symlink to a real repo) back themselves up and are skipped by -type f.
  while IFS= read -r f; do copy_if_changed "$f" "$VAULT_DIR/projects/$name/$(basename "$f")"; done \
    < <(find "$DEV_ROOT/$a" -maxdepth 1 -type f ! -name '.DS_Store' 2>/dev/null)
done

# ── Coverage self-check — the systematic guard against "falls through the cracks" holes ───────
# Every cp/rsync above is best-effort (|| true) so a cloud-folder hiccup or TCC denial never
# blocks an assistant response. The flip side: a failure is SILENT. This block re-asserts that
# every durable we own actually reached the vault, printing a ⚠ UNBACKED line for any miss. That
# output is captured by relocate.sh into memvault.log, so a gap surfaces at the next SessionStart
# instead of being discovered only after a disk failure. The invariant it enforces: anything the
# relocator leaves in DEV_ROOT (its exemptions: DEV_ROOT/CLAUDE.md + DEV_ANCHOR_DIRS) is backed up.
missing=0
_assert() {                       # <local-src> <vault-dst that must exist>
  [ -e "$1" ] || return 0         # nothing to back up → not a gap
  [ -e "$2" ] && return 0
  echo "  ⚠ UNBACKED: ${1/#$HOME/\~} (expected ${2/#$HOME/\~})"; missing=1
}
_assert "$DEV_ROOT/CLAUDE.md" "$VAULT_DIR/dev-CLAUDE.md"
for a in ${DEV_ANCHOR_DIRS:-}; do
  [ -d "$DEV_ROOT/$a" ] || continue
  name="$(vault_name "${DEV_ROOT//\//-}-$a")"
  while IFS= read -r f; do _assert "$f" "$VAULT_DIR/projects/$name/$(basename "$f")"; done \
    < <(find "$DEV_ROOT/$a" -maxdepth 1 -type f ! -name '.DS_Store' 2>/dev/null)
done
# Memories: EVERY source file must be in its mirror. Checking only "the mirror is not empty" said
# OK for months while the collision above left most of the memories out.
for mem in "$CLAUDE_DIR"/projects/*/memory; do
  [ -d "$mem" ] || continue
  [ "$(find "$mem" -maxdepth 1 -name '*.md' ! -name MEMORY.md 2>/dev/null | head -1)" ] || continue
  vault_mem="$(memory_dir "$(basename "$(dirname "$mem")")")"
  while IFS= read -r f; do _assert "$f" "$vault_mem/$(basename "$f")"; done \
    < <(find "$mem" -maxdepth 1 -type f ! -name '.DS_Store' 2>/dev/null)
done
[ "$missing" -eq 0 ] && echo "  [backup] coverage OK — all durables mirrored to vault" || true

exit 0
