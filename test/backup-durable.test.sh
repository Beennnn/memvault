#!/usr/bin/env bash
# Runs backup-durable.sh in a throwaway HOME: colliding projects must all be kept, and a second
# run must not touch any file (each needless write is an upload or a trashed copy in the cloud).
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export HOME="$T/home"; K="$HOME/.claude/projects/${HOME//\//-}"; V="$HOME/vault"
mkdir -p "$V" "$HOME/dev/perso"
put() { mkdir -p "$K-$1/memory"; echo "$1 $2" > "$K-$1/memory/$2"; }
for k in dev dev-ha dev-ha-git-deployer dev-ha-family dev-iris perso Library-x; do put $k MEMORY.md; put $k note.md; done
put dev-ha big.md; echo a > "$HOME/.claude/CLAUDE.md"; echo b > "$HOME/dev/CLAUDE.md"; echo c > "$HOME/dev/perso/README.md"
cat > "$T/config.sh" <<C
CLAUDE_DIR="$HOME/.claude"; DEV_ROOT="$HOME/dev"; VAULT_DIR="$V"
DEV_ANCHOR_DIRS="perso"; PROJECT_NESTING="iris:pro"
C
run() { CLAUDE_VAULT_CONFIG="$T/config.sh" bash "$here/bin/backup-durable.sh"; }
snap() { find "$V" -type f -exec stat -f '%i %Fm %Fc %N' {} + | sort; }
fail() { echo "FAIL: $1"; exit 1; }
run | grep -q "coverage OK" || fail "coverage"
[ "$(cat "$V/projects/ha/memory/note.md")" = "dev-ha note.md" ] || fail "main project"
[ -f "$V/projects/ha/memory/big.md" ] || fail "main project wiped"
[ "$(cat "$V/projects/ha/memory-sub/dev-ha-git-deployer/note.md")" = "dev-ha-git-deployer note.md" ] || fail "sub project"
[ -f "$V/projects/_general/memory/note.md" ] && [ -f "$V/projects/pro/iris/memory/note.md" ] || fail "general / nested"
[ -f "$V/projects/perso/memory-sub/perso/note.md" ] || fail "non-dev key"
snap > "$T/1"; sleep 1; run >/dev/null; snap > "$T/2"; diff "$T/1" "$T/2" || fail "second run wrote files"
rm "$K-dev-ha/memory/big.md"; echo new > "$K-dev-ha/memory/note.md"; run >/dev/null
[ ! -e "$V/projects/ha/memory/big.md" ] || fail "deletion not mirrored"
[ "$(cat "$V/projects/ha/memory/note.md")" = new ] || fail "update not mirrored"
echo "OK"
