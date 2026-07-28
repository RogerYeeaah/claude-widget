#!/bin/bash
set -e

cd "$(dirname "$0")"

# 1. Ensure xcodegen is installed
if ! command -v xcodegen &>/dev/null; then
  echo "Installing xcodegen..."
  brew install xcodegen
fi

# 2. Generate Xcode project
echo "Generating Xcode project..."
if [ ! -f "App/MouseLab.swift" ]; then
  echo "Creating MouseLabStub.swift..."
  echo -e "import SwiftUI\n\nstruct MouseLabView: View {\n    static let isAvailable = false\n    static func initializeOnStartup() {}\n    var body: some View {\n        Text(\"MouseLab is not installed\")\n    }\n}" > App/MouseLabStub.swift
else
  rm -f App/MouseLabStub.swift
fi

# Detect and handle MouseLabConfig personal overrides
if [ ! -f "App/MouseLabConfig.swift" ]; then
  echo "Creating default MouseLabConfig.swift..."
  echo -e "import Foundation\n\nstruct MouseLabConfig {\n    static let isEnabled = false\n}" > App/MouseLabConfig.swift
fi

xcodegen generate --quiet

# 3. Build Release
echo "Building..."
if ! xcodebuild -scheme ClaudeWidget -configuration Release -quiet 2>/dev/null; then
  echo ""
  echo "Build failed. If this is your first time, open Xcode and sign in with your Apple ID:"
  echo "  Xcode → Settings → Accounts → Add Apple ID"
  echo "Then run this script again."
  open ClaudeWidget.xcodeproj
  exit 1
fi

# 4. Find built app
# Ask xcodebuild where it put the product instead of searching DerivedData. The DerivedData
# directory name is keyed on the project's absolute path, so moving or renaming the repo
# leaves a stale sibling directory behind — a `find | head -1` would then silently install
# the previous build with no error at all.
BUILT_DIR=$(xcodebuild -scheme ClaudeWidget -configuration Release -showBuildSettings 2>/dev/null \
  | awk -F' = ' '/^[[:space:]]+BUILT_PRODUCTS_DIR = /{print $2; exit}')
DERIVED="$BUILT_DIR/ClaudeWidget.app"
if [ -z "$BUILT_DIR" ] || [ ! -d "$DERIVED" ]; then
  echo "Error: Release build not found at ${DERIVED:-<unknown>}."
  exit 1
fi

# 5. Install + enable
echo "Installing to /Applications..."
pkill -x ClaudeWidget || true
sleep 1
rm -rf /Applications/ClaudeWidget.app
cp -R "$DERIVED" /Applications/ClaudeWidget.app
open /Applications/ClaudeWidget.app
sleep 3
pluginkit -e use -i com.local.ClaudeWidget.extension
echo "Done! Right-click desktop → Edit Widgets to add Claude."

# 6. Install cache refresh hook + save repo path
echo "Installing usage cache refresh hook..."
echo "$(cd "$(dirname "$0")" && pwd)" > "$HOME/.claude/widget-repo-path"
SCRIPT_SRC="$(dirname "$0")/refresh-usage-cache.sh"
SCRIPT_DST="$HOME/.claude/refresh-usage-cache.sh"

cp "$SCRIPT_SRC" "$SCRIPT_DST"
chmod +x "$SCRIPT_DST"

# Merge Stop hook into ~/.claude/settings.json without clobbering existing config
python3 - <<'PYEOF'
import json, os, shutil, sys, tempfile

settings_path = os.path.expanduser("~/.claude/settings.json")
hook_cmd = "bash ~/.claude/refresh-usage-cache.sh"

try:
    with open(settings_path) as f:
        settings = json.load(f)
except (FileNotFoundError, json.JSONDecodeError):
    settings = {}

hooks = settings.setdefault("hooks", {})
stop_hooks = hooks.setdefault("Stop", [])

# Check if hook already registered
already = any(
    h.get("command") == hook_cmd
    for group in stop_hooks
    for h in group.get("hooks", [])
)
if already:
    print("  Hook already registered, skipping.")
    sys.exit(0)

stop_hooks.append({"hooks": [{"type": "command", "command": hook_cmd}]})

# This is the user's global Claude Code config, not our own data — never truncate it in
# place. open(path, "w") empties the file before writing, so an interruption there would
# take out every hook, permission and env var they have. Back up, then swap in atomically.
if os.path.exists(settings_path):
    shutil.copy2(settings_path, settings_path + ".bak")
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(settings_path))
with os.fdopen(fd, "w") as f:
    json.dump(settings, f, indent=2)
os.replace(tmp, settings_path)
print("  Hook registered in ~/.claude/settings.json (backup: settings.json.bak)")
PYEOF
