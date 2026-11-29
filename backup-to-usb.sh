#!/usr/bin/env bash
# Backup Mac settings + secrets to a USB drive for fast disaster recovery.
#
# Each run creates a timestamped snapshot and keeps the 3 most recent:
#   <USB>/mac-backup/
#   ├── RESTORE.md                       rebuild guide (plaintext)
#   ├── latest -> snapshots/<newest>     convenience symlink
#   └── snapshots/
#       └── <YYYY-MM-DD-HHMMSS>/
#           ├── repo/                    plaintext copy of mac-stuff
#           └── secrets.sparseimage      AES-256 encrypted keys/creds
#
# Retention: after writing the new snapshot, the oldest is pruned so exactly
# 3 generations remain (the two previous + the one just made).
#
# Idempotent. Refreshes Brewfile / npm globals / public key from the live
# machine each run. Requires the terminal app to have Full Disk Access (or
# Removable Volumes) in System Settings -> Privacy & Security.

set -euo pipefail

# =============================================================================
# Config
# =============================================================================
USB_VOL="/Volumes/CL256GB"
DEST="$USB_VOL/mac-backup"
SNAP_ROOT="$DEST/snapshots"
# Fixed path, not dirname "$0": a copy run from the USB root once resolved
# REPO to the whole drive and tried to mirror mac-backup/ into itself.
REPO="$HOME/Dev/mac-stuff"
VOLNAME="mac-secrets"
SIZE="2g"                 # sparse: grows on demand up to this cap
KEEP=3                    # snapshots to retain

STAMP="$(date +%Y-%m-%d-%H%M%S)"   # Oslo local time; sorts chronologically
SNAP="$SNAP_ROOT/$STAMP"
SPARSE="$SNAP/secrets.sparseimage"

# =============================================================================
# Preflight
# =============================================================================
echo "=== Mac backup to USB ($STAMP) ==="

if [ ! -d "$USB_VOL" ]; then
  echo "ERROR: $USB_VOL not mounted. Plug in the drive and retry." >&2
  exit 1
fi

if ! touch "$USB_VOL/.cl-write-test" 2>/dev/null; then
  echo "ERROR: cannot write to $USB_VOL." >&2
  echo "  1. Grant your terminal Full Disk Access (System Settings ->" >&2
  echo "     Privacy & Security -> Full Disk Access), then QUIT & reopen it." >&2
  echo "  2. If still failing, the volume is owned by root. Run once:" >&2
  echo "       sudo chown \"\$(whoami)\" \"$USB_VOL\"" >&2
  echo "     or Finder -> Get Info -> uncheck 'Ignore ownership on this volume'." >&2
  exit 1
fi
rm -f "$USB_VOL/.cl-write-test"

command -v rsync >/dev/null || { echo "ERROR: rsync not found." >&2; exit 1; }
[ -f "$REPO/RESTORE.md" ] || { echo "ERROR: $REPO is not the mac-stuff repo (no RESTORE.md)." >&2; exit 1; }

# Newest snapshot that actually holds a secrets image (the one we clone from).
# Skips half-written snapshots, which would otherwise force a brand-new image.
PREV="$(ls -1 "$SNAP_ROOT"/*/secrets.sparseimage 2>/dev/null | sort | tail -1 || true)"
PREV="${PREV%/secrets.sparseimage}"

# Ask for the passphrase up front, so the long brew step can run unattended.
read -r -s -p "Passphrase for encrypted secrets image: " PASS; echo
if [ -n "$PREV" ]; then
  printf '%s' "$PASS" | hdiutil imageinfo -stdinpass "$PREV/secrets.sparseimage" >/dev/null 2>&1 \
    || { echo "ERROR: wrong passphrase for $PREV/secrets.sparseimage." >&2; exit 1; }
else
  read -r -s -p "Confirm passphrase (first image): " PASS2; echo
  [ "$PASS" = "$PASS2" ] || { echo "ERROR: passphrases differ." >&2; exit 1; }
fi

# From here on, any failure removes the half-written snapshot.
MNT=""
DONE=0
detach() {
  [ -n "$MNT" ] || return 0
  sync
  hdiutil detach "$MNT" >/dev/null 2>&1 || hdiutil detach -force "$MNT" >/dev/null 2>&1 || true
  rmdir "$MNT" 2>/dev/null || true
  MNT=""
}
on_exit() {
  detach
  if [ "$DONE" -eq 0 ] && [ -d "$SNAP" ]; then
    rm -rf "$SNAP"
    echo "Backup failed: removed incomplete snapshot $STAMP." >&2
  fi
}
trap on_exit EXIT
mkdir -p "$SNAP"

# =============================================================================
# Refresh volatile repo content from the live machine
# =============================================================================
echo "Upgrading Homebrew packages..."
brew update
brew upgrade || echo "WARNING: brew upgrade failed; continuing with backup." >&2

echo "Refreshing Brewfile..."
brew bundle dump --force --file="$REPO/Brewfile"

echo "Refreshing npm globals list..."
npm ls -g --depth=0 --parseable 2>/dev/null \
  | tail -n +2 | sed 's#.*/node_modules/##' | sort -u > "$REPO/npm-globals.txt"

# uv and pipx tools both land in uv-tools.txt; install.sh installs them all with uv.
echo "Refreshing uv/pipx tools list..."
{ uv tool list 2>/dev/null || true; pipx list --short 2>/dev/null || true; } \
  | grep -v '^-' | cut -d' ' -f1 | sort -u > "$REPO/uv-tools.txt"

echo "Refreshing public SSH keys..."
mkdir -p "$REPO/ssh"
cp "$HOME"/.ssh/*.pub "$REPO/ssh/" 2>/dev/null || echo "  - no public keys in ~/.ssh"

# Dotfiles in dotfiles/ are the symlink source for ~/, so they are already
# current — no copy-back needed (that would be circular).

# =============================================================================
# Mirror repo into the new snapshot (plaintext, browsable)
# =============================================================================
echo "Syncing repo -> $SNAP/repo/ ..."
rsync -a --delete --exclude='.DS_Store' "$REPO/" "$SNAP/repo/"

# =============================================================================
# Encrypted secrets image (clone prior, else create)
# =============================================================================
if [ -n "$PREV" ]; then
  echo "Cloning previous secrets image (APFS copy-on-write)..."
  cp -c "$PREV/secrets.sparseimage" "$SPARSE"
else
  echo "Creating encrypted image ($SIZE cap, AES-256)..."
  printf '%s' "$PASS" | hdiutil create -size "$SIZE" -type SPARSE -fs APFS \
    -encryption AES-256 -stdinpass -volname "$VOLNAME" \
    "${SPARSE%.sparseimage}" >/dev/null
fi

MNT="$(mktemp -d /tmp/mac-secrets.XXXXXX)"

echo "Mounting secrets image..."
printf '%s' "$PASS" | hdiutil attach "$SPARSE" -stdinpass -nobrowse -mountpoint "$MNT" >/dev/null

# Copy a directory's contents into <image>/<sub>/ if the source exists.
# Extra args go to rsync (e.g. --exclude=cache/); excluded paths are also
# removed from the image so caches copied by older runs don't eat the cap.
secure_dir() {  # <source-dir-relative-to-home> <dest-sub> [rsync-args...]
  local rel="$1" sub="$2"; shift 2; local src="$HOME/$rel"
  if [ -d "$src" ]; then
    mkdir -p "$MNT/$sub"
    rsync -a --delete --delete-excluded "$@" "$src/" "$MNT/$sub/"
    echo "  + $sub/  (from ~/$rel)"
  else
    echo "  - skip (absent): ~/$rel"
  fi
}
# Copy a single file into <image>/<sub>/ if it exists.
secure_file() {  # <source-file-relative-to-home> <dest-sub>
  local src="$HOME/$1" sub="$2"
  if [ -f "$src" ]; then
    mkdir -p "$MNT/$sub"
    rsync -a "$src" "$MNT/$sub/"
    echo "  + $sub/$(basename "$1")"
  else
    echo "  - skip (absent): ~/$1"
  fi
}
# Copy every file matching a glob into <image>/<sub>/ (handles spaces in names).
# Searches a few likely homes for a 1Password-style Emergency Kit PDF.
secure_glob() {  # <dest-sub> <abs-glob> [<abs-glob> ...]
  local sub="$1"; shift
  local found=0 f
  for f in "$@"; do
    [ -e "$f" ] || continue
    mkdir -p "$MNT/$sub"
    rsync -a "$f" "$MNT/$sub/"
    echo "  + $sub/$(basename "$f")"
    found=1
  done
  [ "$found" -eq 1 ] || echo "  - skip (no match): $sub"
}

echo "Copying secrets into encrypted image..."
# --- SSH ---
secure_dir  ".ssh" "ssh" --exclude=agent/   # agent sockets cannot be copied
# --- Git + shell identity / token-bearing rc files ---
secure_file ".gitconfig" "git"
secure_file ".netrc"     "git"
secure_file ".npmrc"     "git"
# --- Cloud CLI credentials ---
secure_dir  ".aws"               "cloud/aws"
secure_dir  ".azure"             "cloud/azure" \
  --exclude=bin/ --exclude=cliextensions/ --exclude=logs/ --exclude=telemetry/ --exclude=commands/
secure_dir  ".config/gh"         "cloud/gh"
secure_file ".docker/config.json" "cloud/docker"
# --- AI tooling auth (may be stale on restore; re-auth expected) ---
secure_file ".claude.json" "ai"
secure_dir  ".mcp-auth"    "ai/mcp-auth"
# .codex is ~1.7 GB, almost all reinstallable packages/plugins/caches.
secure_dir  ".codex"       "ai/codex" \
  --exclude=packages/ --exclude=plugins/ --exclude=cache/ --exclude=computer-use/ \
  --exclude=vendor_imports/ --exclude=node_repl/ --exclude=tmp/ --exclude=shell_snapshots/ \
  --exclude='logs_*.sqlite*'
secure_dir  ".gemini"      "ai/gemini"
secure_dir  ".hscli"       "ai/hscli"
# Claude Code memory: only the per-project memory/ dirs, not the transcripts.
if [ -d "$HOME/.claude/projects" ]; then
  mkdir -p "$MNT/ai/claude-projects"
  rsync -a --delete --prune-empty-dirs --include='*/' --include='memory/***' --exclude='*' \
    "$HOME/.claude/projects/" "$MNT/ai/claude-projects/"
  echo "  + ai/claude-projects/*/memory/"
fi
# --- Placepoint keys and tokens ---
secure_dir  ".config/placepoint"     "config/placepoint"
secure_dir  ".config/placepoint-mcp" "config/placepoint-mcp"
# --- Obsidian vault (personal notes, plaintext markdown) ---
secure_dir  "CL" "obsidian/CL"
# --- 1Password Emergency Kit (the Secret Key; the ONLY thing that restores
#     1Password on a fresh Mac). App data itself is cloud-synced + useless to
#     copy. Save your Emergency Kit PDF in one of these spots once. ---
shopt -s nullglob
secure_glob "1password" \
  "$HOME/Documents/"*"Emergency Kit"*.pdf \
  "$HOME/Downloads/"*"Emergency Kit"*.pdf \
  "$HOME/Documents/1Password/"*.pdf
shopt -u nullglob

detach
DONE=1
echo "Secrets image unmounted. Compacting..."
printf '%s' "$PASS" | hdiutil compact "$SPARSE" -stdinpass >/dev/null 2>&1 || echo "  (compact skipped)"

# =============================================================================
# RESTORE.md + latest symlink
# =============================================================================
echo "Writing RESTORE.md and latest -> $STAMP ..."
cp "$REPO/RESTORE.md" "$DEST/RESTORE.md"
ln -sfn "snapshots/$STAMP" "$DEST/latest"

# =============================================================================
# Prune: keep the KEEP newest snapshots, delete older
# =============================================================================
n=$(ls -1d "$SNAP_ROOT"/*/ 2>/dev/null | wc -l | tr -d ' ')
if [ "$n" -gt "$KEEP" ]; then
  echo "Pruning $((n - KEEP)) old snapshot(s) (keeping $KEEP)..."
  ls -1d "$SNAP_ROOT"/*/ | sort | head -n "$((n - KEEP))" | while IFS= read -r d; do
    rm -rf "$d"
    echo "  pruned $(basename "${d%/}")"
  done
fi

# =============================================================================
# Summary
# =============================================================================
echo ""
echo "=== Done ==="
echo "New snapshot : $SNAP"
echo "  repo       : $(du -sh "$SNAP/repo" 2>/dev/null | cut -f1)"
echo "  secrets    : $(du -sh "$SPARSE" 2>/dev/null | cut -f1)"
echo "Retained     :"
ls -1d "$SNAP_ROOT"/*/ 2>/dev/null | sort | while IFS= read -r d; do echo "  $(basename "${d%/}")"; done
echo ""
echo "WARNING: tokens hard-coded in ~/.zshrc are NOT in the encrypted image —"
echo "  .zshrc is a tracked dotfile and lives plaintext in repo/. Keep real"
echo "  secrets out of .zshrc; use .npmrc/.netrc (encrypted) or 1Password."
