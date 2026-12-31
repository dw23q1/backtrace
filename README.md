# Backtrace

Find anything you made or discussed with an AI agent on your Mac. Press **⌥N**, type the half-sentence you remember, and get the file or the conversation back.

![Searching for “that coffee order web page from last week” finds the file, a preview of it, and the conversation it came from](docs/search.png)

Backtrace searches the local history of four agents at once: **Claude Code, Codex, OpenCode and Hermes**. It runs entirely on your Mac. It makes no network requests and calls no AI model.


## Example: hand a café order page from Claude Code to Codex

Claude Code designs a café ordering page and saves `coffee-order.html` and `prices.csv` in `~/Projects/coffee-order/`. The menu layout is ready. The cart still needs quantities and a running total.

1. Open Backtrace with **⌥N** and search for **coffee order**.
2. Select **Design coffee order page** and press **⌘C** to copy the handoff. In the version with drag support, you can drag the conversation into Codex’s input box.
3. In Codex, add your next request: “Open the files listed in the handoff. Keep the layout and wire up the cart and order confirmation.” The handoff carries the original request, the latest conclusions, and the local file paths so Codex can open the files directly.

The screenshots use a fictional café and a local demo project. [Watch the English demo](https://github.com/dw23q1/backtrace/releases/tag/v2.7).

## What it does

- **Searches the way you remember.** “That coffee order web page from last week” works: filler words are dropped, and dates and file types become filters. English and Chinese both work.
- **Copes with misheard words.** Dictation turns Orats into ORETS. Backtrace matches words that sound or look alike.
- **Searches inside files.** Many files have names like `final.md`. Backtrace also looks at the text of Markdown, web pages, PDF, Word, Excel, PowerPoint, CSV and plain text files that your agents made, and shows the passage that matched.
- **Knows which day a report is about.** “The 30 November report” finds `2026-11-30.pdf`, or a file in a `2026-11-30` folder, even if it was made the next day.
- **Finds files that have moved.** If a file is no longer where the agent saved it, Backtrace asks Spotlight for its name.
- **Finds any file as you type.** The Files view covers every file and folder name on your Mac, not just what agents made. Results appear with each letter, and new, renamed or deleted files are picked up right away. Folders come first, and selecting one shows what is in it. For folders only, end with a slash or add the word: `research/`, `research folder` or `研究文件夹`. To search inside a folder, type its name, a slash and part of the file name: `research/budget`. If the name is not quite what you typed, it also finds names that mean the same (Australia and 澳洲), have a typo or a wrong character that sounds right, or have only some of the words. Below those come files that mention the words, using the text macOS has already indexed. In All, they share one list with files found by what is in them, and each file appears once.
- **Shows what is running.** The Running view lists the conversations your agents have open, whether each one is working or idle, and for how long. In All, conversations an agent is working on now always come first, then other conversations, then files.
- **Tells Claude accounts apart.** If you use more than one Claude account on the same Mac, each conversation shows which one it ran on, including OpenCode conversations that run through Claude.
- **Shows what is waiting for you.** With an empty search it lists conversations that stopped on a question to you.
- **Keeps what you opened at hand.** Documents you opened in the last 30 days, in any app, appear in All by the time you opened them, even if no agent made them.
- **Takes you back to the conversation.** Return opens it in the Claude, ChatGPT (Codex) or OpenCode app, at that conversation. Without the app, and for Hermes, it resumes in the terminal.
- **Hands work to another agent.** ⌘C copies a conversation as a short Markdown brief: what you asked for, the latest conclusions, the files, and the command to resume it.

![The AI Artifacts view lists every file the agents made, grouped by date](docs/artifacts.png)

<picture><source media="(prefers-color-scheme: dark)" srcset="docs/home-dark.png"><img src="docs/home.png" alt="The first view: conversations waiting for a reply, recent conversations, then recent files"></picture>

## Install

Backtrace requires macOS 14 or later.

**[Download Backtrace 2.7 for macOS (.dmg)](https://github.com/dw23q1/backtrace/releases/download/v2.7/Backtrace-2.7.dmg)**

The disk image includes a prebuilt app for Apple silicon and Intel. Open the DMG, drag Backtrace into Applications, then open Backtrace from Applications. The app has no Apple notarization ticket, so macOS may require first-launch approval. [Apple’s instructions for opening an unnotarized app](https://support.apple.com/en-us/102445).

### Homebrew

The commands below require [Homebrew](https://brew.sh/) and build Backtrace locally with Apple’s Command Line Tools.

```bash
brew install dw23q1/tap/backtrace
backtrace
```

The second command opens Backtrace. After that, press ⌥N in any app. If you already installed Backtrace with Homebrew, run `brew update && brew upgrade dw23q1/tap/backtrace` to get the latest version.

<details><summary>Build from source</summary>

You need Apple’s command line tools (`xcode-select --install`). Xcode is not required.

```bash
git clone https://github.com/dw23q1/backtrace.git
cd backtrace
git checkout v2.7
./build.sh
open ~/Applications/Backtrace.app
alias backtrace=~/Applications/Backtrace.app/Contents/MacOS/backtrace   # for the command line
```

</details>

The first launch reads your existing history. After that it updates in the background, with no icon in the Dock or menu bar. If the shortcut does not work, open the app again to show the window. macOS may ask for access to Desktop, Documents, Downloads and iCloud Drive, which Backtrace needs to find files and to show previews.

## Keys

| Key | Action |
|---|---|
| ⌥N | Show or hide. To use your own shortcut, choose Record Shortcut in Settings and press it |
| Tab, or ⌘1 to ⌘5 | Switch between All, AI Artifacts, Conversations, Running and Files. ⇧Tab goes back. Drag a tab to rearrange them, or right-click to hide one; the numbers follow |
| ↩ | Open the file, or the conversation in its own app |
| ⌥↩ | Resume the conversation in the terminal instead |
| ⌘↩ | Go to the conversation a file came from |
| ⌘C | Copy the file path, or the handoff brief |
| Drag a row | Drop it in a chat. A conversation becomes its handoff brief, a folder its path, and a file is attached. Hold ⌥ before you drag to get a file's path, or the folder itself. The card at the pointer names what you are holding and what will be dropped |
| ⌘R | Show in Finder |
| ⌘⌫ | Clear the search field. When it is already empty, remove the selected conversation or file from the list. Nothing is deleted from your Mac, and searches still find it |
| ⌘D | Remove, or restore a removed conversation (listed under Conversations) |
| ⌘Z | Undo a removal, while the search field is empty |
| ⌘, | Settings: shortcut, tabs, the tab the window opens on, open at login, quit |

## Command line

Agents can use the same index, so they can look for earlier work before redoing it.

```bash
backtrace "coffee order web page last week"
backtrace --artifacts "rental"     # files only; leave out the words to list recent ones
backtrace --handoff "design coffee order page"        # brief for the top match
backtrace --find "tax receipt"     # any file or folder on this Mac, by name
backtrace --waiting                # conversations waiting for you
backtrace --running                # conversations the agents have open now
```

## Privacy

Backtrace only reads the agents’ histories and never changes them. To search inside files, it reads documents your agents made or mentioned and keeps their text in its index. For documents you only opened yourself, it takes the path and time that macOS already keeps in Spotlight, not the contents. The command line lists those file names too, so an agent that runs it can see them. Its index is in `~/Library/Application Support/Backtrace/`, readable only by you. Delete that folder and it is rebuilt; you lose only what you removed from lists and your settings.

The Files view keeps names in memory only and never writes them to disk. It does not open the files; selecting one shows its preview. To find files that mention your words it asks Spotlight on your Mac, and keeps nothing.

To tell accounts apart, Backtrace reads the plan and organisation from Claude Code’s settings file. It does not read sign-in tokens.

Passwords and API keys in common formats are removed before anything is stored. This works by pattern matching, so it can miss some.

If you delete a conversation in its own app, Backtrace forgets it the next time it updates. The files it made stay listed. Claude Code also clears old conversations by itself (after 30 days, unless you changed `cleanupPeriodDays`); a Claude conversation older than that limit is kept even if you deleted it yourself.

## Language

The window is in Chinese when your Mac is set to Chinese, and in English otherwise. To choose one yourself, open Settings (⌘,) and pick Language. The command line and handoff briefs are always in English.

## Settings (optional)

Create `config.json` in the folder above. Every key is optional.

```json
{
  "deliveryFolder": "~/Downloads/Finished",
  "movedFolders": { "/Users/oldname/": "~/" },
  "ignoreFoldersContaining": ["-evals-"],
  "backgroundFolders": ["~/agents/nightly"],
  "claudeAccounts": { "~/.claude-work": "Work" },
  "keepDeleted": false,
  "searchInsideFiles": true,
  "filesSkip": ["~/Private"]
}
```

- `deliveryFolder`: files here always count as AI artifacts.
- `movedFolders`: where old paths live now, for example after changing computers. One move can lead to the next.
- `ignoreFoldersContaining`: skip conversations started in matching folders.
- `backgroundFolders`: rank automated conversations lower and keep them out of the first view. OpenCode only.
- `claudeAccounts`: your own names for Claude accounts, by settings folder. Without this, a team account shows its organisation and a personal one shows “Personal”.
- `keepDeleted`: set to `true` to keep finding conversations you deleted in their own app.
- `searchInsideFiles`: set to `false` to stop reading documents, remove the text already read, and search files by name only.
- `filesSkip`: folders the Files view leaves out, along with everything in them.

## Limits

- It does not cover ChatGPT or Claude on the web, and it cannot read scanned pages or files that are only in iCloud. For very long documents it reads the first 110,000 characters or so, and for CSV files only the start.
- The Files view covers your home folder, iCloud Drive and Applications, not external drives. It lists hidden folders, `node_modules`, `~/Library` and packages such as photo libraries, but not what is in them. Files that mention your words come from Spotlight, so folders you excluded from Spotlight are matched by name only. Folders whose contents are only in iCloud appear without them.
- The Running view covers Claude Code, Codex and OpenCode, not Hermes. OpenCode conversations appear only while they are working, and disappear if nothing has been written for an hour. Second Claude accounts are found in folders named `~/.claude-…`.
- Codex compresses its older conversations. Reading those needs `zstd` (`brew install zstd`); without it, only the ones Backtrace read before they were compressed can be found.
- It reads the agents’ own storage formats, which are undocumented. An update to one of them can break its reader.

## Development

```bash
python3 -B -m unittest discover -s tests   # fake home folder; never touches your data
python3 scripts/demo.py                    # rebuild the screenshots from made-up data
```

The window test is skipped by default, because it opens and closes the real window and takes the keyboard. Set `BACKTRACE_WINDOW_TEST=1` to run it when nobody is using the Mac.

| File | Job |
|---|---|
| `Lex.swift` | Tokens, sound-alikes, redaction |
| `Words.swift` | Matches Chinese and English words for the same thing |
| `Ingest.swift` | Reads each agent’s history |
| `Body.swift` | Reads the text in documents, and dates in file names |
| `Similar.swift` | Names that are close to what was typed, and files that mention it |
| `Disk.swift` | Every file name on the Mac, for the Files view |
| `Running.swift` | What is running now, and Claude accounts |
| `Search.swift` | Ranking and handoff briefs |
| `Store.swift` | SQLite index and settings |
| `App.swift` | Interface |
| `Shortcut.swift` | The shortcut that opens the window |
| `Drag.swift` | Clicking, right-clicking and dragging rows |
| `Lang.swift` | English and Chinese |
| `Tabs.swift` | Tabs you can drag into a different order |

## License

[MIT](LICENSE)
