#!/bin/zsh
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
"$root/scripts/build-app.sh"

# The installed app reads its key and settings from Application Support, never
# from the git checkout. Copy the local .env there with private permissions.
support="$HOME/Library/Application Support/OpenCodeBillingWidget"
mkdir -p "$support"
if [[ -f "$root/.env" ]]; then
  cp "$root/.env" "$support/.env"
  chmod 600 "$support/.env"
fi
if [[ ! -f "$support/.env" ]]; then
  echo "warning: no .env found; copy .env.example to .env, fill it in, and re-run install.sh" >&2
fi

pkill -x OpenCodeBillingWidget 2>/dev/null || true
rm -rf /Applications/OpenCodeBillingWidget.app
cp -R "$root/.build/OpenCodeBillingWidget.app" /Applications/OpenCodeBillingWidget.app
open /Applications/OpenCodeBillingWidget.app
echo "installed /Applications/OpenCodeBillingWidget.app"
