# Highlight Feedback

Highlight something Claude wrote, right-click, and click 👍 or 👎. Later, hand your highlights to Claude and it writes you a set of rules for how you like things written.

Works on a Mac (macOS 13 or later), in the Claude app and almost anywhere else you can select text.

## Install

1. Open Terminal and paste this:

   ```bash
   git clone https://github.com/JeremyIV/highlight-feedback.git ~/highlight-feedback && ~/highlight-feedback/install.sh
   ```

   If your Mac offers to install the Command Line Tools, click Install, wait for it to finish, then paste the line again.

2. macOS asks to let "Highlight Feedback" control your computer. Click **Open System Settings** and turn on **Highlight Feedback**.

   If you missed the message, go to System Settings > Privacy & Security > Accessibility.

That's it. It starts by itself when you log in.

## Rate something

Select some text and right-click it.

- **In the Claude app**, 👍 👎 appear next to the menu. Slack, VS Code and other Electron apps work the same way.
- **In most other apps**, such as Safari, Chrome, Mail and Notes, pick **Rate 👍** or **Rate 👎** from the menu. They may be under **Services**.
- **With the keyboard**, press ⌃⌥⌘↑ for 👍 or ⌃⌥⌘↓ for 👎.

A notification confirms each one. The first time you rate something in a browser, macOS asks whether it can read the page's address. If you say no, the highlight is saved without it.

## Use your highlights in the Claude app

Once you have ten or so:

1. Open **Copy Highlights for Claude** from Spotlight (⌘Space). This copies your highlights, along with a prompt.
2. Paste into a new Claude chat and send it. Claude writes the rules and tells you which ones it's unsure about.
3. Copy the rules into Claude's settings: click your initials, then **Settings > Your Claude > Instructions**. In older versions it's **Settings > Account > Instructions for Claude**. They apply to every new chat. To use them in just one project, put them in that project's instructions instead.

Do it again whenever you've added more highlights. Claude can see the rules already in your instructions, so it revises them.

## Use your highlights in Claude Code

Install the skill:

```bash
~/highlight-feedback/install.sh --claude-code
```

Then run `/highlight-feedback` in Claude Code. It shows you the rules, and adds them to `~/.claude/CLAUDE.md` if you agree.

## Privacy

Your highlights stay on your Mac, in `~/.highlight-feedback/ratings.jsonl`, until you paste them into Claude or run the Claude Code skill. Each one has:

- the text you selected
- up to 600 characters on either side of it, when the app makes them available
- the app's name, and in a browser the page's title and address

It's a plain text file with one highlight per line. To remove a highlight, delete its line.

The helper app uses the Accessibility permission to notice right-clicks, read the selected text and press the keyboard shortcut for you. It doesn't record what you type. The code is in [`helper.swift`](helper.swift).

## If something doesn't work

- **No 👍 👎 in the Claude app:** check that Highlight Feedback is on in System Settings > Privacy & Security > Accessibility. If it's already on, turn it off and on again.
- **No Rate 👍 in other apps, or 👍 👎 show up but nothing is saved:** log out and back in.
- **No notification:** allow notifications for Script Editor in System Settings > Notifications. The highlight is saved either way.

## Update or uninstall

```bash
cd ~/highlight-feedback && git pull && ./install.sh
```

```bash
~/highlight-feedback/uninstall.sh
```

Uninstalling leaves your highlights in `~/.highlight-feedback`.

## Other options

To keep the highlights in another folder, set it when you install:

```bash
HIGHLIGHT_FEEDBACK_HOME=~/Documents/highlights ~/highlight-feedback/install.sh
```

To see the highlights or the prompt in Terminal, run `python3 ~/highlight-feedback/ratings.py list` or `prompt`. Add `--last 50` to use only the newest 50.

To run the tests, use `python3 -m unittest discover tests`. They install into a temporary folder and leave your own setup alone.
