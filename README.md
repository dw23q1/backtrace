# Backtrace

Find anything you made or discussed with an AI agent on your Mac. Press **⌥N**, type the half-sentence you remember, and get the file or the conversation back.

![Searching for “that Kyoto web page from last week” finds the file, a preview of it, and the conversation it came from](docs/search.png)

Backtrace searches the local history of four agents at once: **Claude Code, Codex, OpenCode and Hermes**. It runs entirely on your Mac. It makes no network requests and calls no AI model.

The people and files in these screenshots are made up.

## What it does

- **Searches the way you remember.** “That Kyoto web page from last week” works: filler words are dropped, and dates and file types become filters. English and Chinese both work.
- **Copes with misheard words.** Dictation turns Orats into ORETS. Backtrace matches words that sound or look alike.
- **Searches inside files.** Many files have names like `final.md`. Backtrace also looks at the text of Markdown, web pages, PDF, Word, Excel, PowerPoint, CSV and plain text files that your agents made, and shows the passage that matched.
- **Knows which day a report is about.** “The 30 November report” finds `2026-11-30.pdf`, or a file in a `2026-11-30` folder, even if it was made the next day.
- **Finds files that have moved.** If a file is no longer where the agent saved it, Backtrace asks Spotlight for its name.
- **Finds any file as you type.** The Files view covers every file and folder name on your Mac, not just what agents made. Results appear with each letter, and new, renamed or deleted files are picked up right away. In All, they share one list with files found by what is in them, and each file appears once.
- **Shows what is running.** The Running view lists the conversations your agents have open, whether each one is working or idle, and for how long. In All, conversations an agent is working on now always come first, then other conversations, then files.
- **Tells Claude accounts apart.** If you use more than one Claude account on the same Mac, each conversation shows which one it ran on, including OpenCode conversations that run through Claude.
- **Shows what is waiting for you.** With an empty search it lists conversations that stopped on a question to you.
- **Keeps what you opened at hand.** Documents you opened in the last 30 days, in any app, appear in All by the time you opened them, even if no agent made them.
- **Hands work to another agent.** ⌘C copies a conversation as a short Markdown brief: what you asked for, the latest conclusions, the files, and the command to resume it.

![The AI Artifacts view lists every file the agents made, grouped by date](docs/artifacts.png)

<picture><source media="(prefers-color-scheme: dark)" srcset="docs/home-dark.png"><img src="docs/home.png" alt="The first view: conversations waiting for a reply, recent conversations, then recent files"></picture>

## Install

You need macOS 14 or later.

```bash
brew install dw23q1/tap/backtrace
backtrace
```

The first command builds the app on your Mac, which takes about a minute. The second opens it. After that, press ⌥N in any app.

<details><summary>Without Homebrew</summary>

You need Apple’s command line tools (`xcode-select --install`). Xcode is not required.

```bash
git clone https://github.com/dw23q1/backtrace.git
cd backtrace
./build.sh
open ~/Applications/Backtrace.app
alias backtrace=~/Applications/Backtrace.app/Contents/MacOS/backtrace   # for the command line
```

</details>

The first launch reads your existing history. After that it updates in the background, with no icon in the Dock or menu bar. If the shortcut does not work, open the app again to show the window. macOS may ask for access to Desktop, Documents, Downloads and iCloud Drive, which Backtrace needs to find files and to show previews.

## Keys

| Key | Action |
|---|---|
| ⌥N | Show or hide. You can change it in Settings |
| Tab, or ⌘1 to ⌘5 | Switch between All, AI Artifacts, Conversations, Running and Files. ⇧Tab goes from All straight to Files |
| ↩ | Open the file or resume the conversation |
| ⌘↩ | Go to the conversation a file came from |
| ⌘C | Copy the file path, or the handoff brief |
| ⌘R | Show in Finder |
| ⌘⌫ | Clear the search field. When it is already empty, dismiss a conversation that is waiting |
| ⌘D | Dismiss, or restore a dismissed conversation (listed under Conversations) |
| ⌘Z | Undo a dismissal, while the search field is empty |
| ⌘, | Settings: shortcut, open at login, quit |

## Command line

Agents can use the same index, so they can look for earlier work before redoing it.

```bash
backtrace "kyoto web page last week"
backtrace --artifacts "rental"     # files only; leave out the words to list recent ones
backtrace --handoff "kyoto"        # brief for the top match
backtrace --find "tax receipt"     # any file or folder on this Mac, by name
backtrace --waiting                # conversations waiting for you
backtrace --running                # conversations the agents have open now
```

## Privacy

Backtrace only reads the agents’ histories and never changes them. To search inside files, it reads documents your agents made or mentioned and keeps their text in its index. For documents you only opened yourself, it takes the path and time that macOS already keeps in Spotlight, not the contents. The command line lists those file names too, so an agent that runs it can see them. Its index is in `~/Library/Application Support/Backtrace/`, readable only by you. Delete that folder and it is rebuilt; you lose only your dismissals and settings.

The Files view keeps names in memory only and never writes them to disk. It does not open the files; selecting one shows its preview.

To tell accounts apart, Backtrace reads the plan and organisation from Claude Code’s settings file. It does not read sign-in tokens.

Passwords and API keys in common formats are removed before anything is stored. This works by pattern matching, so it can miss some.

If you delete a conversation in its own app, Backtrace forgets it the next time it updates. The files it made stay listed. Claude Code also clears old conversations by itself (after 30 days, unless you changed `cleanupPeriodDays`); a Claude conversation older than that limit is kept even if you deleted it yourself.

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
- `movedFolders`: where old paths live now, for example after changing computers.
- `ignoreFoldersContaining`: skip conversations started in matching folders.
- `backgroundFolders`: rank automated conversations lower and keep them out of the first view. OpenCode only.
- `claudeAccounts`: your own names for Claude accounts, by settings folder. Without this, a team account shows its organisation and a personal one shows “Personal”.
- `keepDeleted`: set to `true` to keep finding conversations you deleted in their own app.
- `searchInsideFiles`: set to `false` to stop reading documents and remove the text already read.
- `filesSkip`: folders the Files view leaves out, along with everything in them.

## Limits

- It does not cover ChatGPT or Claude on the web, and it cannot read scanned pages or files that are only in iCloud. For very long documents it reads the first 110,000 characters or so, and for CSV files only the start.
- The Files view covers your home folder, iCloud Drive and Applications, not external drives. It lists hidden folders, `node_modules`, `~/Library` and packages such as photo libraries, but not what is in them. It matches names, not contents. Folders whose contents are only in iCloud appear without them.
- The Running view covers Claude Code, Codex and OpenCode, not Hermes. OpenCode conversations appear only while they are working, and disappear if nothing has been written for an hour. Second Claude accounts are found in folders named `~/.claude-…`.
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
| `Disk.swift` | Every file name on the Mac, for the Files view |
| `Running.swift` | What is running now, and Claude accounts |
| `Search.swift` | Ranking and handoff briefs |
| `Store.swift` | SQLite index and settings |
| `App.swift` | Interface |

## License

[MIT](LICENSE)
