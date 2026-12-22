<p align="center"><img src="design/icon-1024.png" width="128" alt="Neatly icon"></p>

<h1 align="center">Neatly</h1>

<p align="center"><b>The free, open-source file organizer any AI agent can drive.</b><br>
It sorts your Mac by itself with <b>Apple Intelligence</b>, right on your Mac, and every rule is yours to change: from the app, in plain words, from the CLI, or from Claude, Cursor or any MCP agent. On-device. Never deletes. Undo anything.</p>

<p align="center"><a href="../../releases/latest"><b>Download for Mac</b></a> · free · open source (MIT) · uses Apple Intelligence · macOS 26 · Apple silicon</p>

<p align="center"><img src="design/illustration.svg" width="900" alt="A messy Downloads folder on the left; on the right the same files renamed and filed into Taxes, Receipts, Personal and School folders"></p>

<p align="center"><a href="design/neatly-launch.mp4"><img src="design/launch.gif" width="800" alt="Neatly in 35 seconds: a messy Downloads folder, one rule told to Claude, then Apple Intelligence names and files everything while you work"></a></p>
<p align="center"><a href="design/neatly-launch.mp4"><b>▶ Watch with sound (35 s)</b></a><br><sub>Music: <a href="https://www.scottbuckley.com.au/library/the-illusionist/">“The Illusionist” by Scott Buckley</a>, released under <a href="https://creativecommons.org/licenses/by/4.0/">CC BY 4.0</a>, edited</sub></p>

<p align="center"><picture><source media="(prefers-color-scheme: dark)" srcset="design/app/activity-dark.png"><img src="design/app/activity.png" width="800" alt="Neatly’s Activity page: document (12).pdf became Residential Lease Agreement.pdf, fw9.pdf became Form W-9.pdf; each line says whether Claude, Neatly or you did it, with Undo"></picture></p>

## What it does

- **Uses Apple Intelligence.** Neatly reads, names and files each document with Apple's on-device model (the Foundation Models framework built into macOS 26). No API key, no cloud, no cost, nothing leaves your Mac. Without Apple Intelligence it still works, with simpler rules.
- **Plug and play with any agent.** Claude, Cursor or any MCP client gets 36 tools: plan, rename, move, undo, add rules, edit presets, change settings. Anything the app can do, your agent can do.
- **Change the rules, all of them.** Where things go, how names look, how deep folders get, when it acts alone. Use plain words ("Receipts go in Finance"), editable JSON presets, the app or the CLI.
- **Smart by default.** Out of the box it reads each file with Apple's on-device model and files it into the folders you already have. `fw9.pdf` becomes `Taxes/Form W-9.pdf`. No rules needed to start.
- **Folders only when they're real.** The third chemistry handout makes `Chemistry/`. One file never does.
- **Ask where.** "Where's my W-9?" in the Tell Neatly box (or from your agent) answers with the file, one click to reveal it.
- **Measurable.** `neatly eval` tests placement on your real folders, so you can see whether a rule change helped.

## Make it yours

Everyone files differently, so Neatly's defaults are only a starting point. If it puts something in the wrong place, don't live with it: let a stronger AI tune it to you.

1. Connect your agent: **Connect AI** in the app (one click for Claude Code, a snippet for Claude Desktop, Cursor and VS Code), or point it at `/Applications/Neatly.app/Contents/Helpers/neatly mcp`.
2. Say: **"Use Neatly's tune tool and fine-tune it to my folders."**

The `tune` tool hands the agent a playbook. It looks through your folders, measures how often Neatly would file things where *you* would (`eval`), then writes your words (course codes, clients, projects), your rules and your own preset. It cleans up what's loose, shows you the list first, and measures again. You see every rule in the app, every move in Activity under the agent's name, and Undo reverses any of it.

<p align="center"><img src="design/carousel/2-tune.png" width="800" alt="Claude fine-tuning Neatly: reads the playbook, learns your folders, measures, adds words and rules, saves your preset, tidies with your yes, measures again"></p>

A real run on a student's Mac: 3 rules (school records → `School/Documents`, purchase orders → the business's PO folder…), new course words, 38 files tidied, nothing deleted.

<p align="center"><picture><source media="(prefers-color-scheme: dark)" srcset="design/app/rules-dark.png"><img src="design/app/rules.png" width="800" alt="Neatly’s Rules page: your rules on top, each showing whether you or Claude wrote it"></picture></p>

## Why you can trust it

- **Never deletes or overwrites.** It only moves and renames. Every action, by you, Neatly or an agent, is logged and has Undo.
- **Acts alone only when sure.** Everything else waits in Suggestions. Undo once and it asks first next time.
- **Private.** Runs on Apple Intelligence, on-device. No account, no server, nothing leaves your Mac.
- **Hands off.** Never touches code projects, hidden files, iCloud placeholders or anything tagged `neatly-ignore`.

## Install

1. Download `Neatly-<version>.dmg` from [Releases](../../releases/latest) and drag Neatly to Applications.
2. First open only: **System Settings → Privacy & Security → Open Anyway** (it's a free app without Apple's paid signing). If macOS ever offers *Move to Trash* for Neatly, choose **Done** instead, then run `xattr -dr com.apple.quarantine /Applications/Neatly.app` in Terminal.
3. When macOS asks whether Neatly may use Downloads, Desktop or Documents, choose **Allow**.
4. Turn on Apple Intelligence for the smart part. Without it Neatly still works, with simpler rules.

Needs macOS 26 on Apple silicon.

## Build it yourself

Needs Xcode 26 and `brew install xcodegen`.

```sh
git clone https://github.com/chheangg/neatly && cd neatly
scripts/app.sh release     # build/Build/Products/Release/Neatly.app
scripts/check.sh           # build + tests
```

A build from source opens without any warning.

## For agents

Neatly is also a CLI and an MCP server: every capability is one tool. The app carries the command-line tool inside it:

```sh
ln -s /Applications/Neatly.app/Contents/Helpers/neatly /usr/local/bin/neatly   # optional: put it on your PATH
neatly help        # every tool
neatly mcp         # stdio MCP server (Claude, Cursor, Copilot…)
```

Agents can plan, preview, apply, undo, add rules and edit presets. Start with `tune`: it gives an agent the whole fine-tuning playbook. See [AGENTS.md](AGENTS.md) for how it decides.

## License

MIT © 2026 Evan Ly
