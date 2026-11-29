#!/usr/bin/env bash
# Symlinks dotfiles from this repo into ~/
# Safe to re-run — skips if symlink already exists.

# Absolute path: a relative dirname ("." under `bash install.sh`) made links
# like ~/.zshrc -> ./dotfiles/.zshrc, which resolve against ~ and break.
REPO="$(cd "$(dirname "$0")" && pwd)"
CLAUDE_STUFF="$HOME/Dev/claude-stuff"

backup_and_link() {  # <src> <dst>
  local src="$1" dst="$2"
  [ -e "$src" ] || { echo "  - skip (absent): $src"; return 0; }
  if [ -e "$dst" ] && [ ! -L "$dst" ]; then
    echo "  Backing up existing $dst → $dst.bak"
    mv "$dst" "$dst.bak"
  fi
  ln -sfn "$src" "$dst"
  echo "  Linked $dst"
}
link() { backup_and_link "$REPO/dotfiles/$1" "$HOME/$1"; }

echo "Symlinking dotfiles..."
link .zshrc
link .zshenv
link .emacs

# Claude Code config lives in the claude-stuff repo (cloned by clone-repos.sh).
echo "Symlinking Claude Code config from $CLAUDE_STUFF..."
if [ -d "$CLAUDE_STUFF" ]; then
  mkdir -p ~/.claude/hooks
  for f in CLAUDE.md settings.json models.json machines-and-sync.md agents commands skills; do
    [ -e "$CLAUDE_STUFF/$f" ] && backup_and_link "$CLAUDE_STUFF/$f" "$HOME/.claude/$f"
  done
  # settings.json calls hooks by ~/.claude/hooks/<name>.sh
  for f in "$CLAUDE_STUFF"/hooks/*.sh; do
    ln -sf "$f" ~/.claude/hooks/
  done
  echo "  Linked ~/.claude/hooks/*.sh"
else
  echo "  WARNING: $CLAUDE_STUFF not found (clone failed?). Re-run symlink.sh after cloning."
fi

echo "Copying SSH public keys..."
mkdir -p ~/.ssh
chmod 700 ~/.ssh
cp "$REPO"/ssh/*.pub ~/.ssh/
chmod 644 ~/.ssh/*.pub
echo "  Note: private keys come from the encrypted USB image, never this repo."

echo "Done."
