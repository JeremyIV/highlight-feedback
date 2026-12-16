#!/bin/sh
# Installs Highlight Feedback for the current user, or updates it. Doesn't need sudo. uninstall.sh reverses it.
#   ./install.sh                 the Quick Actions, the helper app and the Copy Highlights for Claude app
#   ./install.sh --claude-code   also a Claude Code skill, /highlight-feedback
set -e
cd "$(dirname "$0")"

SUPPORT="$HOME/Library/Application Support/Highlight Feedback"
APP="$HOME/Applications/Highlight Feedback.app"
COPY_APP="$HOME/Applications/Copy Highlights for Claude.app"
BIN="$APP/Contents/MacOS/helper"
LABEL="local.highlight-feedback"
AGENT="$HOME/Library/LaunchAgents/$LABEL.plist"

SKILL=""
case "${1:-}" in
  "") ;;
  --claude-code) SKILL=1 ;;
  *) echo "usage: ./install.sh [--claude-code]" >&2; exit 2 ;;
esac

if [ "$(uname)" != Darwin ]; then echo "This only works on a Mac." >&2; exit 1; fi
if ! xcode-select -p >/dev/null 2>&1; then
  xcode-select --install >/dev/null 2>&1 || true
  echo "Apple's Command Line Tools are needed first. Click Install in the window that just opened, wait for it to" >&2
  echo "finish, then run this again. (No window? Run: xcode-select --install)" >&2
  exit 1
fi

mkdir -p "$SUPPORT" "$HOME/Library/Services" "$HOME/Library/LaunchAgents" "$APP/Contents/MacOS"

# The helper app. macOS grants Accessibility to one exact build, so it is rebuilt only when its source changes.
SOURCE="$(cat helper.swift helper-Info.plist | shasum)"
if [ "$SOURCE" != "$(cat "$SUPPORT/helper.sha" 2>/dev/null)" ] || ! codesign --verify "$APP" 2>/dev/null; then
  echo "Building the helper app..."
  swiftc -O -target "$(uname -m)-apple-macos13" helper.swift -o "$SUPPORT/helper.new"
  mv "$SUPPORT/helper.new" "$BIN"
  cp helper-Info.plist "$APP/Contents/Info.plist"
  codesign --force --sign - "$APP" 2>/dev/null
  # Drops the grant for the previous build, which System Settings would otherwise keep showing as on.
  tccutil reset Accessibility "$LABEL" >/dev/null 2>&1 || true
  echo "$SOURCE" > "$SUPPORT/helper.sha"
fi

cp ratings.py "$SUPPORT/ratings.py"
if [ -n "$HIGHLIGHT_FEEDBACK_HOME" ]; then
  mkdir -p "$HIGHLIGHT_FEEDBACK_HOME"
  (cd "$HIGHLIGHT_FEEDBACK_HOME" && pwd) > "$SUPPORT/data-folder"
fi

# The two Quick Actions, with ⌃⌥⌘↑ and ⌃⌥⌘↓ as their shortcuts. helper.swift presses the same keys.
service() {   # name, rating, key
  contents="$HOME/Library/Services/$1.workflow/Contents"
  mkdir -p "$contents"
  sed "s/@NAME@/$1/" services/Info.plist > "$contents/Info.plist"
  sed "s/@RATING@/$2/" services/document.wflow > "$contents/document.wflow"
  defaults write pbs NSServicesStatus -dict-add "\"(null) - $1 - runWorkflowAsService\"" \
    "{key_equivalent = \"@^~\\$3\"; enabled_context_menu = 1; enabled_services_menu = 1; presentation_modes = {ContextMenu = 1; ServicesMenu = 1;};}"
}
service "Rate 👍" up UF700
service "Rate 👎" down UF701
/System/Library/CoreServices/pbs -flush >/dev/null 2>&1 || true
/System/Library/CoreServices/pbs -update >/dev/null 2>&1 || true

rm -rf "$COPY_APP"
osacompile -o "$COPY_APP" -e 'do shell script "/usr/bin/python3 \"$HOME/Library/Application Support/Highlight Feedback/ratings.py\" copy"' 2>/dev/null ||
  { echo "Couldn't create $COPY_APP" >&2; exit 1; }

if [ -n "$SKILL" ]; then
  mkdir -p "$HOME/.claude/skills/highlight-feedback"
  cp claude-code/highlight-feedback/SKILL.md "$HOME/.claude/skills/highlight-feedback/SKILL.md"
fi

# Starts the helper now and at every login.
cat > "$AGENT" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LABEL</string>
	<key>ProgramArguments</key>
	<array>
		<string>$BIN</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<true/>
	<key>ProcessType</key>
	<string>Interactive</string>
</dict>
</plist>
EOF
launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
: > "$SUPPORT/helper.log"
# Right after a bootout, bootstrap can fail until launchd has let go of the old helper.
launchctl bootstrap "gui/$(id -u)" "$AGENT" 2>/dev/null || { sleep 3; launchctl bootstrap "gui/$(id -u)" "$AGENT"; }

started() { grep -q " started$" "$SUPPORT/helper.log"; }
sleep 2
if ! started; then
  cat <<'EOF'

One step left. macOS is asking to let "Highlight Feedback" control this computer. It needs that to show
👍 👎 next to the right-click menu in the Claude app:

  1. Click "Open System Settings" in the macOS message.
     (No message? Open System Settings > Privacy & Security > Accessibility.)
  2. Turn on "Highlight Feedback".

EOF
  if [ -t 1 ]; then
    echo "Waiting for you to turn it on (press Control-C to do it later)..."
    while ! started; do sleep 1; done
  else
    echo "The helper starts working a few seconds after it is turned on."
    exit 0
  fi
fi
echo "Installed. Select some text in Claude, right-click it, and click 👍 or 👎."
