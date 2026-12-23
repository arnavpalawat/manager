# Manager

A native, lightweight macOS terminal workspace. A file explorer and editor sit on the
left, and the right side holds terminal tiles that you can split as many times as you
like, each with a live summary of what it's doing, plus a git status tile and a
dashboard. It is built for running several coding agents side by side: it shows each
Claude Code session's subagents, and gives agents working in the same repo a shared
channel so they don't edit the same files.

It is built with Swift and AppKit, with no WebView and no Electron, so it uses
very little CPU, GPU and memory.

```
┌──────────────────┬──────────────────────────┬──────────────┐
│ ▸ Sources        │ ~/project $ claude       │ ⎇ main ↑1    │
│ ▸ Tests          │                ⑂ 3 running│ M README.md  │
│   Makefile       │ ~/project       ⎇ main   │ ?? notes.txt │
│   Package.swift  ├──────────────────────────┤              │
│──────────────────│ ~/project $ swift test   │ e04479e Merge│
│ ● .env.local     │                          │ be6f442 Merge│
│ API_URL=…        │ ~/project       ⎇ main   │ …            │
└──────────────────┴──────────────────────────┴──────────────┘
 explorer + editor        terminal tiles          git tile (⌘G)
```

---

## Features

### Tiled terminals
- Each tile is a full terminal emulator ([SwiftTerm](https://github.com/migueldeicaza/SwiftTerm))
  running **your login shell** (`$SHELL`, falling back to `/bin/zsh`), so your `PATH`, aliases
  and prompt load the same way they do in Terminal.app.
- Split any tile right or down as many times as you like, and drag the dividers to resize.
- Move focus between tiles with the keyboard, swap tiles, or jump straight to tile 1 to 9.
- **Tabs (⌘T)**: each tab has its own split layout. Switch with ⇧⌘] / ⇧⌘[ or by clicking the
  tab bar, which appears once there are two tabs and names each tab after its folder. Shells
  in background tabs keep running. Closing a tab's last pane closes the tab.
- **Edit the command you're typing like a text field** (zsh, see
  [Shell integration](#shell-integration-zsh)): ⌘A selects exactly the command, Delete
  removes a selection inside it, typing or pasting replaces the selection, ⌘X cuts it and
  ⌘⌫ deletes to its start. ⌘← / ⌘→ jump to the start / end of the line. Selecting output
  and pressing ⌘X only copies, since output can't be edited.
- **Drag tiles with ⌃⌥ (Control-Option) + drag** anywhere in a tile. Drop it on another tile's
  center to swap them, on its edge to split it and land on that side, or on the window edge to
  dock full height or width. A highlight shows exactly where it will land; Esc cancels. Plain
  drags (select), ⌥-drags (block select) and ⌘-clicks (links) still go to the terminal. Apps
  using terminal mouse reporting never receive ⌃⌥-clicks, and a global tool that already uses
  ⌃⌥-drag (such as a window manager) takes the gesture first.
- A status line under each tile shows its current directory and git branch. It follows
  `cd` within about a second, read straight from the kernel, with no shell integration needed.
- The status line also shows a **live summary** of what the terminal is doing, such as
  `npm run dev · serving :3000`, `swift test · 151 passed`, `pytest failed in 12s` with the
  first error, or `needs input`. It comes from local, table-driven rules over the foreground
  command and the last few dozen lines of output, re-evaluated only when output settles. No
  network and no model are involved.
- **Dashboard (⇧⌘O)**: a tile with one card per terminal (summary, folder, branch). Click a
  card to focus that terminal.
- Supports 256 colours and truecolor (`TERM=xterm-256color`, `COLORTERM=truecolor`,
  `TERM_PROGRAM=Manager`).
- Scrollback is capped at 5,000 lines per tile to keep memory use bounded.
- When a tile closes or the app quits, its shell is terminated, so no shells are left running.
- An idle app does no polling at all: the activity timer only runs while a terminal is
  producing output.

### Shell integration (zsh)
Text-field editing needs to know exactly what you've typed, which a terminal can't see on
its own. When your shell is zsh, Manager starts it with `ZDOTDIR` pointing at a small shim
folder (`~/Library/Application Support/Manager/shell/zsh`). The shim:
- sources **your own** `.zshenv`, `.zprofile`, `.zshrc` and `.zlogin` (from your `ZDOTDIR`,
  or `$HOME`) unchanged;
- adds three line-editor hooks that report the command text and cursor to Manager over a
  private escape sequence, plus one widget that deletes an exact character range on request;
- restores `ZDOTDIR` before the first prompt, so shells you start inside the terminal are
  untouched.

Manager never acts on a report without first checking that the reported text is really on
screen at the cursor, so program output can't fake one. Other shells, running commands and
full-screen programs (vim, less, htop) keep plain terminal behaviour. To turn it off, launch
Manager with `MANAGER_SHELL_INTEGRATION=0`.

### File explorer
- A file tree in the style of VS Code that loads lazily: it only reads a folder when you
  expand it, and does so off the main thread.
- Folders come first, then files, sorted naturally (`file2` comes before `file10`).
- Files matched by `.gitignore` are shown **dimmed**. Matching uses `git check-ignore`, so
  nested ignore files and global excludes behave exactly as they do in git.
- `.git` and `.DS_Store` are hidden. Symlinked folders can be browsed.
- **Go to File (⌘P)**: fuzzy-find any file in the folder. In a repo it searches tracked and
  untracked files and skips ignored ones.
- **Open Folder (⌘O)** switches workspace: it saves the current folder's layout, then
  restores the chosen folder's last layout (or opens one terminal there).
- The explorer panel can be collapsed (⌘B).

### Workspaces, templates and config
- **Launcher**: at startup a sheet lists recent workspaces, with **Open Folder…** and
  **Skip** (your home folder). No shell starts until you choose.
- **Workspaces**: each folder remembers its tiles (terminals with their folders, git tile,
  dashboard). Layouts are saved when you switch folders and when you quit. Saved commands
  run again only if they're marked `autostart`. **File ▸ Open Recent** lists the last 20.
- **Templates**: **File ▸ Save Layout as Template…** (⌥⌘S) records the tiles, folders
  relative to the workspace (`${root}/api`) and the command each terminal is running
  (for example `npm run dev`). **File ▸ New Workspace from Template**, or the launcher's
  template picker, lays out any folder from it and starts those commands.
- **Global config**: **Manager ▸ Edit Config…** (⌘,) opens `config.json`. Its `env`
  variables go to every new terminal, in every workspace and repo. Edits are picked up when
  you switch back to Manager. A typo keeps the last good settings and shows an error in the
  window's subtitle.

### Notifications
- macOS notifications when a terminal **needs your input**, hits **an error**, or a
  command that ran **10 s or longer finishes**.
- Only for terminals you aren't looking at, meaning Manager isn't frontmost or that terminal
  isn't focused. Each terminal gets at most one notification of each kind per 30 s.
- Click a notification to jump to that terminal. macOS asks for permission the first time
  one is sent.

### AI summaries (optional, off by default)
- Set `"haikuSummaries": true` in `config.json` to add a one-line **Claude Haiku**
  summary (marked ✦) to each terminal's status bar and dashboard card.
- It runs **your own logged-in `claude` CLI**, so it counts against your Claude
  subscription, not API credits. `ANTHROPIC_API_KEY` and `ANTHROPIC_AUTH_TOKEN` are
  removed from its environment, because the CLI would otherwise bill the API.
- Cost control:
  - only terminals whose status changed are sent
  - each terminal is sent at most once a minute
  - all pending terminals go in one batched call, with only one call running at a time
  - failures (for example, logged out) pause it for 5 minutes
- **Privacy:** the last ~40 lines of a terminal's output are sent to Anthropic. Common
  secrets (API keys, tokens, `PASSWORD=…`, private keys, `user:pass@` in URLs) are
  redacted first, but this is best-effort. Use **Pane ▸ Mute AI Summary for This
  Terminal** for anything sensitive.
- This is for personal use with your own login. Don't distribute a build that uses
  subscription credentials on someone else's behalf.

### Editor
- Click a file in the tree (or pick it with ⌘P) to open it below the explorer, and edit it
  in place. **⌘S saves.** A `●` before the file name means there are unsaved changes.
- If you open another file, close the window or quit with unsaved changes, Manager asks
  whether to Save, Don't Save or Cancel.
- Saving writes into the existing file, so its permissions (a `.env` at `0600` stays `0600`),
  owner and symlinks are kept, and so is its text encoding. If another program changed the
  file since you opened it, you're asked before it is overwritten.
- Smart quotes, dash substitution and autocorrect are off, so values like `KEY="x"` are
  never rewritten. Each file has its own undo history (⌘Z / ⇧⌘Z).
- Syntax highlighting is done with a fast single-pass scanner that recognises comments,
  strings, numbers, keywords and types. Supported languages include Swift, JS/TS (plus JSX,
  TSX, Vue and Svelte), Rust, Go, the C family (C, C++, Objective-C, Java, Kotlin, C#, Scala,
  Dart, Zig, GLSL, Metal), Python, Ruby, shell, YAML/TOML/INI, `.env` and `.env.*`, JSON,
  CSS/SCSS/Less, HTML/XML/plist and SQL.
- **Open in VS Code** opens the current file (or the folder) in VS Code, VS Code Insiders
  or VSCodium, if one is installed.
- Safety limits:
  - Binary files are detected (a NUL byte in the first 8 KB) and not displayed.
  - Files larger than 2 MB are not opened.

### Git tile
- **⌘G** adds a tile showing the branch, ahead/behind counts, changed files and recent commits.
- It follows the repo of whichever terminal has focus. **⌥⌘G** pins it to the current repo instead.
- It updates live from file-system events. Each repo has one watcher and one `git status`
  run, however many tiles and status lines show it, and writes inside build folders don't
  trigger a refresh.

### Claude Code agent tree
- When a tile runs a [Claude Code](https://claude.com/claude-code) session that has started
  subagents, a small pill appears in the tile's corner (`⑂ 3 running`).
- Click it for the session's agent tree: who spawned whom, which agents are still running,
  and, with **Show closed**, the ones that have finished. Selecting an agent shows its
  lineage, how it ended, its timing and its report.
- From the panel you can interrupt the session (Esc), or ask it to stop or message a
  subagent. Every control is shown to you first and only sent once you confirm, and it is
  never typed into a terminal whose `claude` has already exited.
- Clicking the orchestrator focuses the terminal it runs in.

### Claude models and usage
- **Model dropdowns:** one in the toolbar for all terminals, and one per terminal that
  overrides it. Each offers plain models (Fable, Opus, Sonnet, Haiku) and your profiles.
  `claude` typed in a Manager terminal starts with that terminal's choice; flags you pass
  yourself win.
- **Profiles** (**Edit Profiles…** in any dropdown) set the main model, the subagent model,
  whether to force it on every subagent, and a fallback chain. Subagent and fallback
  settings apply from the next launch.
  - **Force warning:** with *Force for all subagents* on, Claude Code also runs its
    built-in Explore and Plan agents on the subagent model. When that is pricier than the
    main model would use, the editor says so under the checkbox.
  - **Lean preset (opt-in):** **+ Lean** adds a profile with your default main model and
    general-purpose subagents on Sonnet, force off, so Explore and Plan keep following the
    main model. It is never added or selected for you. Moving subagents to a cheaper
    model can change their results, so try it on work where that's acceptable.
- **Live switches:** changing the model of a terminal whose `claude` is running types
  `/model …` into it once its prompt box is idle. The prompt cache belongs to one model, so
  the next request re-reads the whole context. When that is 50K tokens or more and the cache
  is warm, the terminal asks first: **Switch now (re-reads ~N k tokens)** or **On next
  launch**. Smaller or cold-cache switches are typed as before.
- **Usage in the toolbar:** plan limits (`5h 54% · 7d 28%`) and today's estimated spend
  and tokens across sessions started in Manager. Tokens are counted per API request
  (input, cache reads and writes, and output). When the status line skips requests,
  the missed ones are estimated, and the tooltip shows how many tokens that covers.
- **Per terminal:** Claude Code's status line in each terminal shows its profile, the plan
  limits, and how full the context is and how much of it came from the cache
  (`ctx 62% · cache 91%`). Each part appears once Claude has reported it.
- These numbers come from Claude Code's status line, which Manager adds only to `claude`
  started in its own terminals (your settings and hooks still apply). Costs are Claude
  Code's list-price estimates and may differ from your bill.

### Accounts and routes
Claude Code stays the harness, but its requests can be spread over several Claude, ChatGPT
(Codex) and Gemini accounts, so one account reaching its limit doesn't stop work. Manager
runs a small local gateway and starts `claude` in its terminals with `ANTHROPIC_BASE_URL`
pointing at it. Claude accounts get Claude Code's requests as sent, with only the credential
swapped. For OpenAI and Gemini accounts the request is translated and the streamed reply is
converted back into Anthropic's format.

- **Accounts:** there are six kinds, added in the Accounts window. Subscriptions sign in once
  in a small terminal, through the vendor's own CLI; API keys are pasted.
  - **Claude subscription:** Manager runs `claude setup-token` once. You sign in in the
    browser, and the token it prints is saved for that account.
  - **Claude API key**, **OpenAI API key** and **Gemini API key:** paste the key.
  - **ChatGPT subscription:** Manager runs `codex login` with its own folder for that
    account, so several ChatGPT logins stay apart. Only one Codex login can run at a time.
    Manager finds `codex` on your `PATH`, in the usual install folders, or inside the
    ChatGPT desktop app.
  - **Gemini Google login:** Manager runs the Gemini CLI with its own folder for that
    account. Press Enter, then sign in in the browser. Install the CLI first with
    `npm install -g @google/gemini-cli`, and set up the OAuth client file (below). Paid and
    Workspace logins can name a Google Cloud project; free logins leave it empty.
- **Routes** are ordered failover chains. Each step is an account and a model:
  - **As requested** keeps the model Claude Code asked for, so subagents and background
    calls keep theirs. It only works for Claude accounts.
  - OpenAI and Gemini steps need a named model (for example `gpt-5`), and can name an
    optional small model for Claude Code's background requests (titles, summaries).
  - Disabled accounts are skipped. A route with no usable account answers with an error
    that says so.
- **Default and per-terminal choice:** a Route popup in the toolbar sets the default for
  every terminal, and one in each terminal's status bar overrides it. **Direct** means no
  gateway: `claude` talks to Anthropic with this Mac's own login, as it always did. An
  `ANTHROPIC_BASE_URL` you export yourself always wins over Manager's.
- **What applies live:** a change of route, an edit to a route, and failover all apply to a
  running session's next request. Moving a terminal between Direct and a route applies the
  next time `claude` starts there. Until then, a session that was started on a route and
  moved to Direct still passes through the gateway, but is sent with this Mac's own login
  and no failover.
- **Failover:** when an account answers that its plan or quota is used up, the same
  request moves to the next account in the chain, and that account rests until the reset
  time the vendor gave (5 minutes when it gave none). A rejected login rests until you sign
  in again. Throttling and server errors that say nothing about the account are passed to
  Claude Code, which retries them itself. When every account is resting, Claude Code shows
  an error saying when the first one resets. **Skip to Next Account** rests the account
  serving a terminal for 30 minutes. Rests are kept in memory only, so a relaunch starts
  with every account available.
- **Status:** Claude Code's status line in each routed terminal shows the account and model
  that answered its latest request (`Work · gpt-5`). Each account shows its usage windows,
  or that it is at its limit, skipped, not signed in or missing its key.
- **Usage** comes from the rate-limit headers on each reply: Claude subscriptions report
  their 5-hour and 7-day windows, and ChatGPT subscriptions report their plan windows.
  OpenAI API keys and Gemini report none, so those accounts show only whether they are
  ready.
- **Security:** the gateway listens on loopback (`127.0.0.1`) only, on a port the OS
  assigns. Every request must carry a secret made fresh at each launch in its URL path, a
  `Host` naming that port, and no `Origin` (so browser pages are refused). It only talks to
  a fixed list of vendor hosts over HTTPS and never follows redirects.

#### Gemini OAuth client
Gemini Google logins need the Gemini CLI's OAuth client id and secret, because Google only
refreshes a login for the client that made it. They are published in the CLI's source
(`packages/core/src/code_assist/oauth2.ts`, `OAUTH_CLIENT_ID` and `OAUTH_CLIENT_SECRET`) but
are deliberately not in this repository. Copy them once into
`~/Library/Application Support/Manager/accounts/gemini-oauth-client.json`:

```json
{ "client_id": "<OAUTH_CLIENT_ID from oauth2.ts>", "client_secret": "<OAUTH_CLIENT_SECRET from oauth2.ts>" }
```

Gemini API-key accounts don't need it.

#### Caveats
Read these before routing anything:

- Anthropic documents gateways for Claude logins, but does not support routing Claude Code
  to non-Claude models. OpenAI and Gemini routing is unofficial, and tool behaviour can
  differ from Claude's.
- ChatGPT-subscription and Gemini-Google-login routing reuse those CLIs' login tokens
  against endpoints meant for those CLIs. That may be against those services' terms, and it
  can stop working without notice.
- Using several subscription accounts to get past plan limits may put those accounts at
  risk. Requests routed to another Claude account still carry this Mac's own account id in
  the request body.
- Claude Code turns off Remote Control when a gateway base URL is set. Some of its own
  traffic (telemetry, the connector list, startup checks) goes straight to Anthropic as this
  Mac's own login, not through the gateway.
- A conversation that fails over to another vendor loses its prompt cache, and the previous
  vendor's reasoning blocks are dropped.
- Only zsh terminals are integrated; `claude` in other shells always runs Direct.
- Nothing here was verified against Google's servers, the OpenAI API-key path was not
  exercised live, and the ChatGPT path was probed with one model only.

### Agent channel (`mgr`)
A shared channel for everyone (agents and people) working in the same git repo, so that
several agents can work on one project without overwriting each other.

```sh
mgr post "taking the parser; will touch Sources/Parser"
mgr claim Sources/Parser -m "parser rewrite"   # reserve files or folders
mgr who                                        # current claims
mgr read                                       # recent messages and claims
mgr release                                    # give back all your claims
```

- One channel per repo, shared by all of its worktrees. It lives in the repo's `.git`
  folder (`manager/channel.jsonl`), so it is never committed and never shows in the explorer.
- Run **`mgr install`** in a repo (once per worktree) to turn on two Claude Code hooks in its
  `.claude/settings.local.json`:
  - **No overlap:** an agent's Edit/Write on a file or folder that another agent has claimed
    is blocked, and the agent is told who holds it.
  - **Running line:** after each tool call, an agent is shown channel messages it hasn't seen
    yet, once each, marked as coming from other agents rather than from you. To keep the
    agent's context small, a claim that the same agent releases or re-claims within one
    batch is folded away, which leaves the claims the agent believes in unchanged. Posts are
    never shortened. Past 20 events, posts are kept ahead of claim changes, and the rest are
    counted with a pointer to `mgr read`.
- Claims end automatically when the agent that made them exits, so a crashed agent can't
  lock files.
- `mgr uninstall` removes the hooks again. Nothing is installed until you run `mgr install`.
- Limits: the hooks see the edit tools, not shell commands. An agent running `git checkout`
  or `sed -i` is not blocked, so agents should post before switching branches.
- `mgr` is on `PATH` in Manager's terminals (added at the end, so it never shadows your own
  commands). Elsewhere, use `Manager.app/Contents/MacOS/mgr`.

---

## Requirements

| | |
|---|---|
| OS | macOS 14 (Sonoma) or newer |
| Toolchain | Xcode 16+ or the Xcode Command Line Tools with **Swift 6** |
| Optional | `git`, for gitignore dimming, ⌘P in repos, the git tile and the agent channel |
| Optional | [Claude Code](https://claude.com/claude-code), for the agent tree and `mgr`'s hooks |

Check your Swift version:

```sh
swift --version   # should report Swift 6.x
```

If Swift isn't installed, install the Command Line Tools:

```sh
xcode-select --install
```

---

## Download & install

There are no prebuilt releases yet, so you build Manager from source. The build takes
about a minute.

### 1. Get the code

```sh
git clone https://github.com/arnavpalawat/manager.git
cd manager
```

Or download the ZIP from the GitHub page (**Code → Download ZIP**), unzip it, and
`cd` into the folder.

### 2. Build and launch

```sh
make run
```

This runs a release build, puts the app bundle together at `build/Manager.app` (with
`mgr` inside it), ad-hoc signs it, and opens it. Swift Package Manager downloads
SwiftTerm automatically the first time you build.

### 3. (Optional) Install to Applications

```sh
cp -R build/Manager.app /Applications/
```

After that you can start Manager from Spotlight or Launchpad like any other app.

> **Note:** The app is ad-hoc signed, not signed with a Developer ID. A copy you built
> yourself opens without any prompt. If you copy the `.app` to another Mac, Gatekeeper
> may block it. If that happens, right-click the app → **Open**, or run
> `xattr -dr com.apple.quarantine /Applications/Manager.app`.

### Updating

```sh
git pull
make run
```

If you moved the app after running `mgr install` somewhere, run `mgr install` there
again so the hooks point at the new location.

### Uninstalling

```sh
mgr uninstall                       # in each repo where you ran `mgr install`
rm -rf /Applications/Manager.app
```

Manager also stores:
- its settings, workspaces and templates, your custom shortcuts (`keybindings.json`) and the
  zsh integration shim (`shell/`) in `~/Library/Application Support/Manager/`
  (`rm -rf` that folder to reset them);
- the saved window position (`ManagerMainWindow`) in its user defaults domain,
  `dev.local.manager`;
- in repos where the channel was used, the `manager/` folder inside the repo's `.git`
  folder.

---

## Keyboard shortcuts

Every shortcut below can be changed in **Manager ▸ Keyboard Shortcuts… (⌘,)**: click a
shortcut and press the new keys. Conflicts are shown with an offer to replace, ⌥/⇧ + letter
and plain keys are refused (they would stop you typing), and **Reset All** restores these
defaults. Custom shortcuts are saved in
`~/Library/Application Support/Manager/keybindings.json` (only what differs from the defaults).

| Action | Shortcut |
|---|---|
| New tab / Close tab | ⌘T / ⇧⌘W |
| Next / previous tab | ⇧⌘] / ⇧⌘[ |
| Split right | ⌘D |
| Split down | ⇧⌘D |
| Close pane (closes the tab with its last pane) | ⌘W |
| Focus pane left / right / up / down | ⌥ ← → ↑ ↓ |
| Move (swap) pane left / right / up / down | ⇧⌘ ← → ↑ ↓ |
| Focus pane 1–9 | ⌘1 … ⌘9 |
| Start / end of the command line | ⌘← / ⌘→ |
| Delete to the start of the command | ⌘⌫ |
| Select the command (in a terminal) / select all | ⌘A |
| Cut / Copy / Paste | ⌘X / ⌘C / ⌘V |
| Undo / Redo (editor) | ⌘Z / ⇧⌘Z |
| Open folder (switch workspace) | ⌘O |
| Save file | ⌘S |
| Go to file | ⌘P |
| Toggle explorer | ⌘B |
| Toggle git tile | ⌘G |
| Pin git tile to the current repo | ⌥⌘G |
| New changes tile | ⇧⌘G |
| Toggle dashboard | ⇧⌘O |
| Keyboard shortcuts | ⌘, |
| Minimize / Hide / Quit | ⌘M / ⌘H / ⌘Q |

Not in the shortcuts window (fixed): **Save layout as template** ⌥⌘S; **drag a tile** to swap,
split beside or dock it: ⌃⌥ + drag (Esc cancels). **Manager ▸ Edit
Config…** has no shortcut, since ⌘, opens Keyboard Shortcuts.

With a terminal focused, ⌥← / ⌥→ move between panes rather than jumping a word. Rebind
Focus Left / Right if you prefer word jumps. Ctrl keys (⌃A, ⌃E, ⌃U, ⌃X…) are never
intercepted; they always reach the shell or program.

New terminals start in the workspace folder you chose in the launcher or with ⌘O.

### Files in `~/Library/Application Support/Manager/`

| File | What it holds |
|---|---|
| `config.json` | `env` (variables for every terminal), `scrollbackLines` (default 5000, 100–100000), `haikuSummaries` (default `false`) |
| `workspaces.json` | Recent folders and their last layouts. Written by the app. |
| `templates/<name>.json` | One template per file. You can edit these by hand. |
| `accounts.json` | Account kinds, labels, on/off and Gemini project ids. No secrets. Written by the app. |
| `routing.json` | Routes and the default route. No secrets. Written by the app; hand edits are fine. |
| `accounts/` | One owner-only folder per account: a `secret` file for API keys and Claude tokens, and `codex/` or `gemini/` holding that CLI's own login files. Also `gemini-oauth-client.json`. |

If `accounts.json` or `routing.json` can't be read, Manager ignores it and saves nothing over
it until you fix it. Secrets are stored as owner-only files (folders `0700`, files `0600`)
rather than in the Keychain: the app is ad-hoc signed, so each rebuild would lose access to
its Keychain items. Removing an account deletes its folder, including its CLI login.

Example `config.json`:

```json
{
  "env": { "EDITOR": "code -w", "NODE_OPTIONS": "--max-old-space-size=4096" },
  "scrollbackLines": 5000
}
```

Example template, `templates/web.json`. A terminal with a `command` gets `autostart`
by default:

```json
{
  "name": "web",
  "layout": {
    "tree": { "split": { "axis": "horizontal", "ratio": 0.5,
      "first":  { "leaf": { "_0": "A0000000-0000-0000-0000-000000000001" } },
      "second": { "leaf": { "_0": "A0000000-0000-0000-0000-000000000002" } } } },
    "panes": {
      "A0000000-0000-0000-0000-000000000001": { "kind": "terminal", "cwd": "${root}", "command": "npm run dev" },
      "A0000000-0000-0000-0000-000000000002": { "kind": "git" }
    }
  }
}
```

Example `routing.json`: two Claude accounts on **As requested** (`""`), then a ChatGPT
account on `gpt-5` with a small model for background requests, used as the default route.
Account ids are the ones in `accounts.json`:

```json
{
  "routes": [
    {
      "id": "B0000000-0000-0000-0000-000000000001",
      "name": "Spread",
      "chain": [
        { "accountID": "C0000000-0000-0000-0000-000000000001", "model": "" },
        { "accountID": "C0000000-0000-0000-0000-000000000002", "model": "" },
        { "accountID": "C0000000-0000-0000-0000-000000000003", "model": "gpt-5",
          "smallModel": "gpt-5-mini" }
      ]
    }
  ],
  "defaultSelection": "route:B0000000-0000-0000-0000-000000000001"
}
```

`defaultSelection` is `"direct"` or `"route:<id>"`. Chain steps whose account no longer
exists are dropped when the file is loaded.

---

## Development

```sh
make test       # unit tests for ManagerKit (swift test)
make debug      # debug build → .build/debug/Manager and .build/debug/mgr
make build      # release build → .build/release/
make bundle     # release build + assemble build/Manager.app
make run        # bundle + open
make selftest   # in-process UI smoke test against a live window
make bench      # resource benchmark against the release bundle
make eval       # token-usage eval against ground truth → build/eval/$(LABEL)/
make clean      # remove .build/ and build/
```

`make selftest` starts the app with `--selftest`. The app then drives its own window:
it splits, closes, focuses and swaps panes, checks the explorer, ⌘P, the editor (edit,
undo, save), the git tile and terminal summaries, follows a terminal through `cd`, and exercises the agent
tree against a fake Claude session. It prints `PASS`/`FAIL` lines and exits with a
non-zero status if anything fails. It runs inside the app, so it doesn't need
Accessibility permissions. Run it from the repo root, because it opens files from this
repo, including this README. A few checks are timing-based and can fail on a heavily
loaded machine; rerun before treating one as a real failure.

`make bench` launches the release app with `--bench` and prints `BENCH <metric> <value>`
lines (memory footprint, idle CPU and wakeups, terminal flood throughput, explorer and
viewer timings). Compare them with [`bench/BASELINE.md`](bench/BASELINE.md).

`make eval LABEL=<name>` runs the eval suites (`Tests/ManagerKitTests/Eval`). They measure
how Manager's Claude features compare with ground truth: usage accuracy, costly model
switches, the size and completeness of channel injections, and profile guardrails. They
write one JSON file per suite. Run it before and after a change, then load both folders
into [`bench/eval/index.html`](bench/eval/README.md) to compare. The suites assert only what
must hold on both sides, so a baseline run passes too.

### Project layout

```
Sources/
  ManagerKit/          Pure logic, no AppKit. Unit-tested.
    Layout/            LayoutTree: split tree with neighbour lookup; TabSet: tabs
    Keys/              Keymap and chords (rebindable shortcuts), InputEditPlanner
    Shell/             PromptReport: the zsh integration's report channel
    Env/               EnvBuilder: environment passed to each terminal
    Files/             DirectoryLister, FileLoader, FileSaver, FuzzyMatcher (⌘P)
    Syntax/            SyntaxHighlighter: single-pass lexical scanner
    Git/               git status / log parsing, repo event filtering
    Agents/            Claude session files, transcripts, agent graph, agent controls
    Model/             Model choices and profiles, launch config, status-line usage, switch planner
    Summary/           Terminal summary rules, process command-line parsing
    Channel/           Agent channel: log, claims, identity, hooks, installer
    Process/           ProcessRunner: small subprocess helper (used for git)
    Gateway/           Account gateway: loopback server, router, Claude/OpenAI/Gemini adapters, logins
  Manager/             AppKit application shell
    App/               AppDelegate, MainMenu, MainSplitViewController, Theme, SelfTest, Bench
    Keys/              KeyDispatcher (the one key path), KeymapStore, EditRouter
    Settings/          Keyboard Shortcuts window
    Layout/            TilesViewController, TabBarView, TileContainerView, TilePane
    Terminal/          TermPane (SwiftTerm view + PTY lifecycle), prompt editing, zsh
                       integration, status bar, activity poller
    Explorer/          File tree, editor, quick open, Open in VS Code
    Git/               Git tile, shared repo monitor, repo resolver
    Agents/            Agent tree monitor, pill and panel
    Model/             Model dropdowns, profile editor, usage monitor, live switches
    Dashboard/         Dashboard tile: one card per terminal
    Gateway/           GatewayController: accounts, routes and the running gateway
    Accounts/          Accounts window, sign-in sheet, route editor and route menus
  mgr/                 The agent channel CLI
Tests/ManagerKitTests/ Unit tests for ManagerKit
Resources/Info.plist   App bundle metadata
bench/BASELINE.md      Benchmark baseline
bench/eval/            Token-usage eval guide and before/after viewer
```

The main design rule is that anything you can test without a window goes in
`ManagerKit`. The `Manager` target only connects that logic to AppKit views.

---

## Roadmap

These are planned and **not implemented yet**:

- A channel tile in the app, to read and post to a repo's agent channel without a terminal
