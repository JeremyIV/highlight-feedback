#!/bin/sh
# Removes everything install.sh added, except the saved highlights.
SUPPORT="$HOME/Library/Application Support/Highlight Feedback"
LABEL="local.highlight-feedback"
DATA="${HIGHLIGHT_FEEDBACK_HOME:-$(cat "$SUPPORT/data-folder" 2>/dev/null)}"
DATA="${DATA:-$HOME/.highlight-feedback}"

launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1
tccutil reset Accessibility "$LABEL" >/dev/null 2>&1
rm -rf "$HOME/Library/LaunchAgents/$LABEL.plist" \
       "$HOME/Applications/Highlight Feedback.app" \
       "$HOME/Applications/Copy Highlights for Claude.app" \
       "$HOME/Library/Services/Rate 👍.workflow" \
       "$HOME/Library/Services/Rate 👎.workflow" \
       "$HOME/.claude/skills/highlight-feedback" \
       "$SUPPORT"
/System/Library/CoreServices/pbs -flush >/dev/null 2>&1
/System/Library/CoreServices/pbs -update >/dev/null 2>&1

echo "Uninstalled."
if [ -d "$DATA" ]; then echo "Your highlights are still in $DATA. Delete that folder if you don't want them."; fi
