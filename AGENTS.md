# Neatly: agent guide

Neatly sorts files on a Mac: it renames meaningless names, files things where similar files
already live, and only makes folders for real clusters. It runs on-device (Apple Foundation
Models, heuristics as fallback). The owner does not read this code: agents build and maintain it.
Keep it easy for the next agent.

## Commands

```sh
scripts/check.sh                 # build + all tests. Run before you say you're done.
scripts/swift.sh build           # build (uses full Xcode; CLT lacks the FoundationModels macros)
scripts/swift.sh test            # tests only
.build/debug/neatly help         # every tool, generated from the registry
.build/debug/neatly tools        # same as MCP tools/list, as JSON
NEATLY_HOME=/tmp/x .build/debug/neatly status   # isolated state; never test on the real home
scripts/eval.sh [--save]         # placement self-test on this Mac's real folders vs saved baseline; run after placement changes
scripts/release.sh               # dist/Neatly-<v>.dmg: Developer ID + notarized if available (NOTARY_PROFILE), else ad hoc. FRIENDS.md is the tester guide
scripts/app.sh [release|run]     # Xcode app (xcodegen project.yml → build/Build/Products/*/Neatly.app)
scripts/capture/shot.sh          # README screenshots from a sample home (design/app, light + dark); redo after UI changes
neatly install | uninstall       # LaunchAgent app.neatly.watch runs `neatly watch` at login
scripts/watcher.sh               # build + sign + (re)install the login watcher. Use this, not bare `neatly install`
scripts/sign.sh <path> [id]      # stable signature (Developer ID > Apple Development > ad hoc) so macOS keeps folder permissions across rebuilds
```

The app bundles the CLI at `Neatly.app/Contents/Helpers/neatly` (not MacOS/: `neatly` and `Neatly`
collide on a case-insensitive disk). The app never moves files itself: it calls the same `Engine`.

Never call bare `swift`: `~/.swiftly` shims a broken toolchain. Use `scripts/swift.sh`.

## Map (Sources/NeatlyCore)

| File | Owns |
|---|---|
| `Engine.swift` | Single entry point `engine.call(tool, args, actor)`. `Tool`, `ToolParam`, `tilde`, `expand`, `canonical` |
| `Tools.swift` | **Every capability.** Add a `Tool` here and it appears in CLI + MCP automatically. Output structs at the bottom |
| `MCPServer.swift` | stdio JSON-RPC MCP server, generated from `engine.tools` |
| `Planner.swift` | files → `Plan` (judge → existing home → clusters → items). `PlanStore`, `Trust` |
| `Placement.swift` | `FolderMap`: learns the person's hierarchy, scores folders by closeness / service / type, generalizes to parent |
| `Brain.swift` | `Judgment` per file: rules → on-device model → heuristic. Model prompt + `@Generable` schema |
| `Executor.swift` | The ONLY code that moves files. apply / move / undo, all journaled |
| `Safety.swift` | `SafetyPolicy`: what may never be touched. `freeURL` (no overwrite) |
| `Journal.swift` | SQLite log of actions + per-kind trust counters |
| `Rules.swift` | Deterministic rules (free, run before the model) |
| `FileCard.swift` | Per-file summary: metadata, download source (`kMDItemWhereFroms`), text snippet |
| `NameQuality.swift` | Is a name meaningless? `sanitize` for titles |
| `Insights.swift` | Read-only: `space`, `tree`, `search` (Spotlight) |
| `Watcher.swift` | Polls watched folders; tidies rested new files with `auto` items only |
| `Presets.swift` | Built-in defaults as data (screenshots by month, money by year, parked installers / duplicates / unzipped archives, course codes). `PresetStore`: presets are JSON files in `<home>/presets/`; a file named like a built-in = edited (reset deletes it). Tools: presets, preset, save_preset, import_preset, export_preset, reset_preset. Always pass `dir:` (engine.presetsDir); the global `Preset.userDir` is only the app's convenience |
| `ContentReader.swift` | What a file says: PDF (+OCR), Word/RTF, Excel/PowerPoint, CSV, image OCR + Vision labels |
| `Misfits.swift` | Files that don't fit their folder; regrouping top-level folders under a parent (folder moves, never auto) |
| `JudgmentCache.swift` | Judgments per file version in SQLite (LRU, vanished files pruned), so re-planning and sibling clustering are free |
| `Corrections.swift` | Learns from the person: bookmarks follow placed files; moves/renames after Neatly → corrections → learned homes + suggested rules |
| `Eval.swift` | `neatly eval`: leave-one-out placement test on the person's real folders (read-only). Run it after any placement change; precision (when it acts, how often right) is the number to protect |
| `Owner.swift` | Whose record is it: NLTagger person names vs the account name (other people's resumes are not Personal) |
| `Vocabulary.swift` | All word lists (stopwords, carriers, synonyms, abbreviations, subjects, group names, version words). General only; the person's own words merge from `vocabulary.json` (live reload) |
| `Chat.swift` | The app's Tell Neatly box: `ChatIntent.of` sorts a sentence into rule / find / why / undo / tidy / leave alone; `engine.chat` answers with at most one button and changes nothing. Tools `chat`, `leave_alone` (neatly-ignore tag; protects everything inside a folder) |
| `Tell.swift` | "Tell Neatly": a sentence → a rule draft (on-device model + sentence parser), folder resolved against the person's folders; `Planner.tidy(for:)` = what a rule moves now (folders too). Tool `tell`. "Everything in X goes into Y" makes a `fromFolder` rule (moves the folder's contents) |
| `Leftovers.swift` | With `sortOld` on: a folder for loose pictures, videos and archives that fit nowhere |
| `Service.swift` | `WatchService`: install/uninstall the login LaunchAgent |
| `Settings.swift` | `Settings`, `FolderStyle`, `PlanOptions`, `TrustLevel`, `AppPaths` (`NEATLY_HOME`) |

`App/Neatly` is the SwiftUI app (Store = state, Views, Sheets). `Sources/neatly/main.swift` is a thin CLI over the engine. `Tests/NeatlyCoreTests` uses a `Sandbox`
(temp home + heuristic brain): copy an existing test to add one.

## Invariants (tests guard them; do not weaken)

1. Never delete or overwrite a user file. Moves only; collisions get " 2", " 3"…
2. Never touch anything outside `Settings.allowedRoots`, in a project/repo, hidden, partial, iCloud placeholder, symlink, or tagged `neatly-ignore`.
3. Every file operation goes through `Executor` and is journaled → undoable.
4. Compare paths only after `canonical()` (macOS /var ↔ /private/var).
5. Nothing is hard-coded about *where* things go: placement comes from the person's folders (`FolderMap`), rules, or per-plan options. Categories are just one signal.
6. Agents decide: `plan` options (`style`, `into`, `max_depth`, `group_threshold`, `rename`), `revise_plan`, and `add_rule` must stay able to override anything Neatly would do by itself.
7. Tool output stays compact (`tilde` paths, ids, counts). Agents pay per token.

Judgments are checked against the file (`Brain.adjust`): a money category (Invoices/Receipts/Taxes/Finance)
needs money in the name or text (`Vocabulary.moneyPattern`), else coursework becomes School and the rest
Other; a model topic must come from the file (synonyms count). Coursework groups by course code, and courses
too small for a folder gather by subject (Math 183 + Calculus → Math); 2+ new course/subject folders with no
School folder yet start one (`newParent`). An empty Documents is not a "flat" preference.

Watched folders are the person's list (app sidebar: Add Folder…, right-click Stop Watching; `set watch=`;
`Settings.watchRefusal` keeps out home, Library, hidden). The preset only suggests folders and how long new
files rest in each (`Preset.restMinutes`: Desktop 60 min); the person's own wait is the minimum.

Lessons from real use (each has a test): a shared download server (LinkedIn/Canvas CDN) never places a
file alone; a folder where the file would be a misfit is never its home; different course codes never
share a folder; the model's category word doesn't count as a folder-name match ("Finance" folder ≠ home
for anything called finance); synonyms ("Math"/"Mathematics") reuse one folder; the watcher only takes
files, never folders.

From the pre-release audit (each has a test in the Audit* suites): keywords match whole words only
("irs" is not in "first"); Personal needs real evidence (ID words, the owner's name, a record word in the
name); months, years, FY and COVID are not course codes; heuristic titles never quote file text; undo only
removes a folder that is still an empty folder (`Executor.removeEmptyFolder`, rmdir(2)); a move whose
journal row can't be written is moved back; new folders are checked on their real (symlink-resolved) path
before anything is made; neatly-ignore on a watched root protects the whole root; tool arguments are
checked against each tool's declared params in `Engine.checked` (unknown names, wrong types, bad numbers
are errors); user regexes go through `Rule.safePattern`.

From the 2026-12-21 review (ReviewFixTests): "Finance" is the model's catch-all, so what a paper calls itself in its
first lines wins (`Vocabulary.documentKinds`); a file with no sure home goes to the folder named for its kind before
loose in Documents (`Planner.kindFolder`, always a suggestion); a file the model sorted but forgot to name is asked
about once more (`Decider.title`). In the app one verb means one thing: "Tidy" = scan and show the list, "Auto Tidy" =
the scheduled look, "Review" = pending. Trust words live in `TrustLevel.label`, shared by onboarding and Settings.
Search works on every page; approving while searching only touches the listed items.

Names that collide (ReceiptNameTests): two different papers with one title are told apart by the date printed on them
(`PaperDate`, money papers only: other dates can be birth dates), then by a number; `SafetyPolicy.freeURL(_:reserved:)` is
the only place that numbers names ("X 2" → "X 3", never "X 2 2"). When the model declines to sort a file it is still asked
for a name. Trust goes by the last 20 times a kind of action was done (`Journal.recentUndos`), not every undo ever, so
one bad batch fades. The sidebar's Auto Tidy row ticks by itself and says what the last look did.

Old files (`settings.sortOld`, off on a new Mac; Settings → "Sort old files without asking"; `set sort_old=`): files from
before `watchSince` are done when sure instead of only suggested; loose files at the top of Documents that are a week
unused get a steady-mode turn (10 a day); pictures, videos and archives that fit nowhere for a day join their kind
(`Leftovers.swift`: by type, name kept). Papers with no home are still left alone, and folder moves are still never
automatic. A file whose move was undone is never moved alone again (`Journal.wasUndone`), with this on or off.

## How Neatly decides: five signals (read this before adding a rule)

1. **The person said so**: their rules, plan options, and learned homes from their corrections. Always win.
2. **Precedent**: their existing folders (`FolderMap`): folder-name words, similar files inside, same
   source site, same kind of file. Specific folders beat generic category folders.
3. **What the file is**: name + content (PDF/Office/OCR/Vision) → `Brain` (rules → on-device model →
   heuristic), cached per file version.
4. **Groups**: 3+ related files form or fill a folder (clusters, splits, version chains), and only when
   they share something real (`groupAgrees`). Structure also shrinks: fold, merge.
5. **Safety and trust**: never delete/overwrite; act alone only on earned trust; everything else is a
   proposal; old files and Documents are automatic only with `sortOld` on; folder moves never are.

Word knowledge is data in `Vocabulary.swift` (general) and `<home>/vocabulary.json` (the person's own,
`vocabulary` tool). Before adding a special case in code, ask whether it is a new word (vocabulary), a
new default (preset), or one of the five signals above. Then run `scripts/eval.sh`.

## How decisions flow

`plan` → for each file: `FileCard` → `Brain.judge` (rule? model? heuristic) → `FolderMap.best`
(existing home, respecting `style` / `max_depth`) → clusters ≥ `groupThreshold` get a new folder under
the Mac's natural base (Pictures for photos, Documents for documents…) → `PlanItem.auto` from `Trust`
(confidence vs earned trust; new kinds of folders are proposed first unless Bold; `ask` = never by itself, rules included). `apply` executes;
`undo` reverses and lowers trust for that kind.

Patterns grow over time: loose files already next to a new file join clustering (cached judgments,
plus a small budget of fresh ones), so the 3rd chemistry file creates `Chemistry/` and proposes moving
the first two. Existing parents are precedent (`Planner.parentNames`: School/Schoolwork/Classes…).
Personal records (resume, transcript, ID) aggregate into one folder. `misfits` proposes taking out
files that don't belong and tucking sibling subject folders under one parent. Old files and folder
moves are only ever proposed, never automatic (old files too, unless the person turned `sortOld` on).

Memory lives on disk, not in the model (which is stateless per call): the folders themselves
(`FolderMap` rescans), `judgments` (cache), `trust` counters, `rules`, and `placements`/`corrections`.
Every placed file gets a bookmark; the watcher's upkeep resolves them (bookmarks follow a file by
identity across moves on APFS; FSEvents rename flags are not reliable to pair). A file the person moved
after Neatly placed it is a correction: trust for that kind drops, 2 to the same folder become a learned
home (`Corrections.learnedHome`, used before FolderMap), and 2 from the same source become a suggested
rule (`learned` tool, app Rules → Suggested). Undo never reverses a correction. Upkeep also warms the
cache (~6 files/min, skipped in Low Power Mode) so patterns across Downloads, Desktop and the top of
Documents are seen without bursts of model calls.

Scheduled look (`settings.lookHours`, default 3, 0 = off; the person picks it in Settings; `look` tool): the
watcher re-plans every rested loose file in the watched folders, so new rules and earned trust apply to files
it passed over. Writes `look.json`; the app turns a look that did something into one notification.
Battery: with `lookOnlyCharging` (default off; Settings "Only while charging") a due look waits until the Mac
is plugged in (`Power.onCharger`); while a look runs, `Power.stayAwake` holds an idle-sleep assertion so it
isn't cut off, released when it ends. Nothing runs while the Mac sleeps, and Neatly never wakes it.
When full (`settings.whenFull`, none by default; app Rules → "When a folder fills up"; `when_full` tool): the
person's trigger "when Downloads has more than N new files (any, a kind, or extensions), sort them". Once more
than N new (added since `watchSince`, unchanged for a minute) matching files sit loose in that watched folder,
`Watcher.whenFullStep` plans just those files and applies every item, sure or not, because the person asked
(actor `when-full`: journaled, undoable, skips what they unchecked, never earns trust). It fires again only
when a new file arrives.
Shared presets are someone else's file (`PresetStore.decode`): folders must start with a token and contain
only plain names (no "..", hidden or absolute), rest times 0–10080 min, watch/rest keys are tokens, the summary
is cut to one 200-character line (agents read it), and import never replaces a preset you have ("name 2").
Unless `sortOld` is on, files that were already there before `watchSince` are only ever proposed by look and steady mode
(`Watcher.holdingOldFiles`); new arrivals are done when sure.

Steady mode (`settings.steady`, default on; no schedules, the owner turned overnight off): each idle
tick the watcher takes ONE older loose file that has rested (its folder's rest time since it was added
and last modified) from the watched folders (newest first), plans it, applies
what trust allows, and puts the rest in the pending plan (`plans/pending.json`, `pending` tool,
`apply plan_id=pending`). The app's "Review N" opens pending; "Tidy" does a full scan and shows the list.
Documents misfits and folder regrouping are never done in the background.

A round also shapes structure (Misfits.swift, in this order, each skipping files already moving): merge
same-meaning sibling folders (Math/Mathematics, CS 21/CSE 21), fold folders Neatly made that ended up with
1–2 files or a single subfolder (never the person's own; emptied folders get a journaled `rmdir`), split
crowded folders (10+ files, groups of 3+ by course code / model topic / name word like resume → Resumes,
I-20/passport → IDs & Visas), and park older versions in "Older versions" (newest by mtime stays; numbers
count as versions only for revised kinds like resume/report; "name 2" is a copy only if "name" exists).
Category-only clusters must agree (`Planner.groupAgrees`). Every action stores `why` (Activity shows it).

Rounds (`reorganize` tool; app "Tidy"): one round = file loose top-level Documents files,
take out misfits, tuck subject folders under School/Personal (never companies/projects). All proposed.
After the person applies a round, the app looks again (round+1, max 5) because the new structure enables
more; it stops when a round finds nothing. Unchecked items are remembered (`dismissed`, `Plan.skipKey`)
and never proposed again, so rounds converge. Offloaded iCloud files can move within iCloud only and
never seed new groups (nothing to read). A correction only counts if no Neatly action put the file there
(`Journal.neatlyPut`).

## Product shape (owner's framing)

Neatly is a harness (safety, journal/undo, trust, memory, eval) running a default policy (the preset)
with the on-device model. Anyone can change the policy (presets, rules, plan options) from the app, the
CLI or any MCP agent (`tune` gives a capable agent the fine-tuning playbook: learn, eval, write vocabulary/rules/preset, plan, eval again); `eval` measures whether a change helped. Neatly acts by itself only when sure;
everything else is a suggestion (`pending`, app Suggestions with "Review N" in the toolbar). There is no
blind "do it all" button.

## Roadmap

- v0.1 (done): core, CLI, MCP, watcher, journal, rules, tests
- v0.2 (done): presets, content reading + OCR, login watcher, SwiftUI app (Activity grid/list, Space, Rules, Recent, Connect AI, Tidy preview, onboarding, menu bar, settings)
- next: Groups view, event subscriptions for agents, notarized release build (no overnight/scheduled mode: owner turned it off; steady mode covers it)
- parked: Review queue (owner may want it later)
