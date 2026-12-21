#!/usr/bin/env bash
# install.sh - install, upgrade, repair or remove llama_term.
# Re-running it rebuilds the venv, so it is also the repair tool.
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: ./install.sh [MODE] [--uninstall]

  --user     (default) ~/.local/share/llama-term/app, command in ~/.local/bin
  --system   /opt/llama-term, command in /usr/local/bin (uses sudo)
  --dev      only create .venv and .env inside this checkout

Re-run the same mode to upgrade or repair. --uninstall removes the program
but keeps your settings, tools and logs.
USAGE
}

die() { echo "Error: $*" >&2; exit 1; }

NAME=llama-shell
TAG="# llama-term launcher"
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODE=user
UNINSTALL=0
for arg in "$@"; do
  case "$arg" in
    --user) MODE=user ;;
    --system) MODE=system ;;
    --dev) MODE=dev ;;
    --uninstall) UNINSTALL=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown option: $arg" ;;
  esac
done

# Fail early, before asking for a password or touching anything.
# A fixed PATH for system installs avoids picking up a pyenv/conda python
# that lives in one user's home.
if [ "$MODE" = system ]; then
  export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
fi
if [ "$UNINSTALL" = 0 ]; then
  command -v python3 >/dev/null 2>&1 || die "python3 not found. Install Python 3.10+ first."
  python3 -c 'import sys; sys.exit(sys.version_info < (3, 10))' \
    || die "Python 3.10+ required, found $(python3 -V)."
  python3 -c 'import venv, ensurepip' 2>/dev/null \
    || die "venv support missing. On Debian/Parrot/Ubuntu: sudo apt install python3-venv"
fi

if [ "$MODE" = system ] && [ "$(id -u)" -ne 0 ]; then
  command -v sudo >/dev/null 2>&1 || die "--system needs root and sudo is not installed."
  echo "System install needs root; sudo may ask for your password."
  exec sudo -- "$BASH" "$SRC/install.sh" "$@"
fi
if [ "$MODE" = user ] && [ "$(id -u)" -eq 0 ]; then
  die "don't run a --user install as root; use --system."
fi

if [ "$MODE" = dev ]; then
  [ "$UNINSTALL" = 0 ] || die "--dev has nothing to uninstall; just delete $SRC/.venv"
  python3 -m venv --clear "$SRC/.venv"
  "$SRC/.venv/bin/python" -m pip install --quiet -r "$SRC/requirements.txt"
  [ -f "$SRC/.env" ] || install -m 600 "$SRC/.env.example" "$SRC/.env"
  echo "Done. Run: $SRC/.venv/bin/python $SRC/llama_shell.py"
  exit 0
fi

if [ "$MODE" = system ]; then
  umask 022
  APP=/opt/llama-term
  BIN=/usr/local/bin
else
  APP="${XDG_DATA_HOME:-$HOME/.local/share}/llama-term/app"
  BIN="$HOME/.local/bin"
fi
LAUNCHER="$BIN/$NAME"

# Never replace or delete a directory this script did not create.
if [ -e "$APP" ] && [ ! -f "$APP/.installed" ]; then
  die "$APP exists but was not created by this installer. Move it away first."
fi
ours() { [ -f "$LAUNCHER" ] && grep -qF "$TAG" "$LAUNCHER"; }

if [ "$UNINSTALL" = 1 ]; then
  if ours; then rm -f "$LAUNCHER"; fi
  rm -rf "$APP"
  echo "Removed $APP. Settings in ~/.config/llama-term and data in ~/.local/share/llama-term/data were kept."
  exit 0
fi

# A venv cannot be moved, so build in place and keep the old copy until success.
OLD="$APP.old"
[ ! -e "$OLD" ] || die "$OLD is left over from an interrupted install. Check it, then remove it."
restore() {
  echo "Install failed; restoring the previous version." >&2
  rm -rf "$APP"
  if [ -e "$OLD" ]; then mv "$OLD" "$APP"; fi
}
mkdir -p "$(dirname "$APP")" "$BIN"
if [ -e "$APP" ]; then mv "$APP" "$OLD"; fi
trap restore EXIT

echo "Installing to $APP ..."
mkdir "$APP"
touch "$APP/.installed"
# Explicit list: .env, logs and caches from the checkout are never copied.
cp "$SRC"/*.py "$SRC/requirements.txt" "$SRC/.env.example" "$APP/"
cp -R "$SRC/markdowns" "$SRC/scripts" "$APP/"
find "$APP" -name __pycache__ -type d -prune -exec rm -rf {} +

echo "Creating the virtual environment and installing dependencies ..."
python3 -m venv "$APP/.venv"
"$APP/.venv/bin/python" -m pip install --quiet -r "$APP/requirements.txt"
# Precompile: non-root users cannot write bytecode into /opt at run time.
"$APP/.venv/bin/python" -m compileall -q "$APP"/*.py "$APP/scripts"
"$APP/.venv/bin/python" -c 'import rich, prompt_toolkit, requests, dotenv'

# Keep a copy of any hand-made command with the same name.
if [ -e "$LAUNCHER" ] && ! ours; then
  mv "$LAUNCHER" "$LAUNCHER.bak"
  echo "Existing $LAUNCHER saved as $LAUNCHER.bak"
fi
rm -f "$LAUNCHER"
# The venv python is called directly, so your shell's own python is untouched.
{
  echo '#!/usr/bin/env bash'
  echo "$TAG"
  printf 'exec %q %q "$@"\n' "$APP/.venv/bin/python" "$APP/llama_shell.py"
} > "$LAUNCHER"
chmod 755 "$LAUNCHER"

trap - EXIT
rm -rf "$OLD"

echo
echo "Installed. Command: $NAME"
echo "Settings (created on first run): ~/.config/llama-term/.env"
case ":$PATH:" in
  *":$BIN:"*) ;;
  *) echo "Note: $BIN is not in your PATH. Add to ~/.bashrc:  export PATH=\"$BIN:\$PATH\"" ;;
esac
found="$(command -v "$NAME" || true)"
if [ -n "$found" ] && [ "$found" != "$LAUNCHER" ]; then
  echo "Note: $found comes first in your PATH and will run instead of $LAUNCHER."
fi
