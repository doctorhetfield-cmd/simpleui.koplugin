# Contributing to SimpleUI

Thank you for your interest in contributing! There are several ways to help — fixing bugs, improving the code, adding a translation, or improving the documentation. All contributions are welcome.

---

## Ways to contribute

| Type | What it involves |
|---|---|
| 🐛 Bug report | Open an Issue describing what went wrong |
| 💡 Feature request | Open an Issue with your idea |
| 🌍 Translation | Add or improve a `.po` file in `locale/` |
| 🔧 Code | Fork, branch, change, and open a Pull Request |
| 📝 Documentation | Improve the README or add inline comments |

---

## Reporting a bug

Open an **Issue** and include:

- A clear description of what happened and what you expected
- Your **KOReader version** (visible in Menu → Help → About)
- Your **device model** (e.g. Kobo Libra 2, Kindle Paperwhite 5)
- The steps to reproduce the problem, if you can

If the bug causes a crash, the KOReader log (`crash.log` or `reader.log` in the KOReader folder) is very helpful.

---

## Suggesting a feature

Open an **Issue** describing the feature and why it would be useful. Screenshots or mockups are welcome if they help explain the idea.

---

## Contributing a translation

Translations live in the `locale/` folder as standard `.po` files. No programming knowledge is needed.

### Adding a new language

1. Copy `locale/simpleui.pot` to `locale/<lang>.po`, using the standard locale code for your language — for example `de.po`, `fr.po`, `es.po`, `it.po`, `zh_CN.po`, `ja.po`
2. Open the file in any text editor or a dedicated PO editor such as [Poedit](https://poedit.net/)
3. Fill in the header fields at the top of the file:

```po
"Language-Team: German\n"
"Language: de\n"
"Plural-Forms: nplurals=2; plural=(n != 1);\n"
```

4. For each entry, fill in the `msgstr` field with your translation:

```po
msgid "Currently Reading"
msgstr "Aktuell gelesen"

msgid "%d%% Read"
msgstr "%d%% gelesen"
```

5. Submit your file as a Pull Request (see below)

### Improving an existing translation

Open the existing `.po` file for your language, correct or complete the `msgstr` values, and submit a Pull Request.

### Translation guidelines

- **Never modify the `msgid`** — only edit `msgstr`
- **Keep placeholders intact**: `%d`, `%s`, `%%`, and `\n` must appear in `msgstr` exactly as they do in `msgid`. You may reorder them if your language requires it, but do not remove them
- **Leave `msgstr` empty** (`""`) for any string you are unsure about — the English original will be shown as a fallback
- If your language has different plural forms (e.g. Russian, Polish), set `Plural-Forms` in the header accordingly

---

## Contributing code

By submitting a contribution you agree that it is licensed under the project's license, GPL-3.0-or-later (see [LICENSE](LICENSE)).

### Setup

SimpleUI is a standard KOReader plugin written in Lua. No build system or compilation step is required. The plugin runs directly from the source files.

To test changes:

1. Copy the plugin folder to the `plugins/` directory on your device or the KOReader emulator
2. Restart KOReader to reload the plugin

The [KOReader emulator](https://github.com/koreader/koreader/blob/master/doc/Building.md) is the fastest way to iterate without a physical device.

### Making a change

1. **Fork** this repository (click the Fork button at the top right of the GitHub page)
2. Create a new branch for your change:

```
git checkout -b fix/my-bug-description
```

3. Make your changes
4. If you added any new visible text (strings shown in the UI), wrap them with `_()`:

```lua
-- correct
UIManager:show(InfoMessage:new{ text = _("Something went wrong.") })

-- incorrect — not translatable
UIManager:show(InfoMessage:new{ text = "Something went wrong." })
```

5. If your change introduces new strings, add them to the translation template:
   - Run the extraction command below, or manually add entries to `locale/simpleui.pot`
   - Add the English text as `msgid` and leave `msgstr` as `""`
   - Update any existing `.po` files you are able to translate

6. Commit with a clear message that describes what changed and why:

```
git commit -m "Fix progress bar not updating after resume"
```

7. Push your branch and open a **Pull Request** against `main`

### Extracting translatable strings

If you have Python 3 available, you can regenerate `simpleui.pot` from the source files by running the extraction script:

```bash
python3 scripts/extract_strings.py
```

This script extracts both regular strings (`_()` and `_lc()`) and plural strings (`N_()` and `N_lc()`) with proper POT file formatting including file locations.

### Updating translation files

After regenerating `simpleui.pot`, add the new strings to each existing `.po` file as new entries, in alphabetical order, and leave the existing entries where they are. Do not run `msgmerge` on the `.po` files: it rewrites them in template order, which buries the new entries in a diff of thousands of lines.

Check each file afterwards:

```bash
msgfmt --statistics -c -o /dev/null locale/<lang>.po
```

### Code style

- Follow the style of the surrounding code — indentation, spacing, and naming conventions are consistent throughout the plugin
- Keep functions focused; avoid adding logic to build/render functions that belongs in helpers
- Prefer `local` variables; avoid polluting the module-level scope
- If a string is shown to the user, it must be wrapped in `_()`
- Add a short comment when the reason for a decision is not obvious from the code
- All settings keys written to `G_reader_settings` must use either the `simpleui_` or `navbar_` prefix — never bare unprefixed keys
- Settings rows keep a static label; the current choice is shown only as the right-side value (`value_func`) — never concatenated into the label (`"Sort: Title"`). Use `Config.makeRadioSubmenuItem` for N-way choices (`Config.appendRadioItems` when the radio entries belong in an existing list); the convention is described in `engines/sui_window.lua`

### Patching KOReader classes

KOReader creates a plugin instance for each host UI (file manager and reader)
and recreates them whenever a book is opened or closed. Each instance runs
`Patches.installAll`; KOReader never unloads a plugin without a restart, so
nothing runs when an instance is dropped. Patches must be safe against
repeated installs, otherwise wrappers stack up and their effect grows with
every book opened (for example, layout insets applied once per wrapper).

Each patch lives in its own file that exports an idempotent `install(plugin)`,
and `uninstall(plugin)` only when the patch can be turned off at runtime:
next to its feature when it serves only one, or in `infra/patches/` when it
is part of the navigation core. Core patches are listed in `PATCHES` in
`infra/sui_patches.lua`, which installs them in that order; the library
features, the file chooser hooks of the first layout and the wallpaper are
layered on top, and `Patches.relayerLibrary` takes those layers down and puts
them back when a library feature is turned on or off. A patch file never
requires `infra/sui_patches`.

Use the shared hook helpers in `infra/sui_hook_state.lua`:

| Helper | Purpose |
|---|---|
| `acquire(target, key)` | Returns a state to fill when hooks must be installed, `nil` when they already exist. |
| `add(state, target, key, wrapped)` | Replaces `target[key]` and records the original. Returns the original. |
| `track(state, entries)` | Records functions already assigned in place, as `{ target, key, orig }`. |
| `release(target, key)` | Restores the originals and clears the state (used by `uninstall`). |

Rules:

1. Never assign to a class function without `acquire`. A plain
   `Class.fn = function ... end` runs once per instance.
2. Store hook state on the patched class, not on the plugin instance;
   instances are recreated, classes are not.
3. Release in `uninstall`, when the patch has one, in the reverse order of
   installation. A wrapper is restored only while it is still the outermost one.
4. Inside wrappers, resolve the plugin through `NavState.live_plugin`
   (`infra/patches/sui_nav_state.lua`); the instance captured at install time may
   be stale.
5. Wrappers that change a temporary field must restore it, including on error
   (`pcall`, then restore, then re-raise).
6. Do not clear a shared guard flag from an instance that did not set it.

Checklist before merging a patch:

- Open and close a book several times: layout, margins and widgets must stay
  identical between cycles.
- Turn a library feature off and on (folder covers, author/series browser):
  the list must look and behave as before, with no wrapper stacked.
- Rotate the screen with the file manager and with the homescreen on top.

### User data directories

SimpleUI stores user-customisable files **outside the plugin folder** so they survive plugin updates. Do not place user files inside the plugin directory.

| Purpose | Path on device |
|---|---|
| Custom icons and icon packs | `<KOReader settings dir>/simpleui/sui_icons/` |
| Custom quote files | `<KOReader settings dir>/simpleui/sui_quotes/` |
| Wallpapers | `<KOReader settings dir>/simpleui/sui_wallpapers/` |
| Presets (export/import) | `<KOReader settings dir>/simpleui/sui_presets/` |
| Tiny Critter images and phrases | `<KOReader settings dir>/simpleui/sui_critters/` |
| Backups | `<KOReader settings dir>/simpleui/backups/` |

`<KOReader settings dir>` is the KOReader settings directory returned by `DataStorage:getSettingsDir()` — typically `/mnt/onboard/.adds/koreader/settings` on Kobo or `/mnt/us/koreader/settings` on Kindle.

On first run (and after each update) the plugin automatically creates these directories (except `sui_critters/`, which the user creates) and migrates any files that were previously stored inside the plugin folder.

If you are adding a new feature that requires user-supplied files, always resolve the path via `DataStorage:getSettingsDir() .. "/simpleui/<your_subfolder>"` and add the directory to the list of user-data folders created at startup in `main.lua`.

### Building a release ZIP

Run `make build` from the `scripts/` folder (`cd scripts && make build`). This produces `simpleui.koplugin.zip` inside the plugin folder, which must be named `simpleui.koplugin`.

The Makefile automatically excludes development-only files (`scripts/`, `docs/`, README, CONTRIBUTING, `.git`, etc.). User files live outside the plugin folder (see above), so an update never overwrites them.

### File structure

```
simpleui.koplugin/
├── main.lua                  — plugin entry point, lifecycle and user-data migration
├── _meta.lua                 — plugin metadata
├── infra/                    — shared foundation
│   ├── sui_core.lua          — shared layout infrastructure and on-screen notices
│   ├── sui_config.lua        — constants, action catalogue, settings helpers
│   ├── sui_store.lua         — settings store for all SimpleUI preferences
│   ├── sui_i18n.lua          — translation loader
│   ├── sui_patches.lua       — installs and tears down the KOReader patches in order
│   ├── sui_updater.lua       — OTA update checker and installer
│   ├── …                     — caches, layout grids, fonts, migrations
│   ├── stats/                — statistics sources (daily ledger, provider, finished books, per-book stats, heatmap, streaks)
│   └── patches/              — core navigation patches (file manager, menus, reader return, window steps)
├── engines/                  — reusable widgets and renderers, no business logic
├── features/                 — features and their menus (style, presets, backup, quick actions, wallpaper, …)
│   ├── dialogs/              — SimpleUI dialogs (sui_dialogs.lua) and the replacements of native dialogs
│   └── library/              — file browser features (folder covers, browsing, series grouping, collections, …)
│       └── cover_editor/     — book cover window and online cover search
├── modules/                  — Home Screen modules
│   ├── sui_moduleregistry.lua — module registry and ordering (module contract at the top)
│   ├── moduleregistry.lua    — public path shim for third-party plugins
│   ├── sui_module_*.lua      — one file per module (clock, quote, currently reading, recent, …)
│   ├── sui_module_books_shared.lua — shared helpers for book modules
│   ├── sui_quotes.lua        — built-in quote database
│   ├── critter/              — Tiny Critter module
│   └── reading_stats/        — Reading Stats module
├── screens/                  — screens and windows (home screen, bars, quick settings, settings window, stats)
│   ├── sui_topbar_registry.lua — top bar items of third-party plugins (public path, contract at the top)
│   ├── settings/             — one file per settings section, loaded when it opens, and the redraws they share
│   ├── insights/             — Reading Insights and Streak windows, their data and frames
│   └── stats/                — finished books and book statistics windows
├── icons/                    — built-in SVG icons
├── fonts/                    — bundled fonts and their licences
├── locale/
│   ├── simpleui.pot          — translation template
│   └── *.po                  — one file per language
└── scripts/                  — Makefile (release ZIP), extract_strings.py, check_globals.lua, tests/
```

---

## Pull Request checklist

Before submitting, please check:

- [ ] The change works on a real device or the KOReader emulator
- [ ] Any new UI strings are wrapped in `_()`
- [ ] New strings are added to `locale/simpleui.pot`
- [ ] New `G_reader_settings` keys use the `simpleui_` or `navbar_` prefix
- [ ] Any new user files are stored in `DataStorage/simpleui/` (not inside the plugin folder)
- [ ] The commit message clearly describes the change
- [ ] No debug logging or commented-out code is left in

---

Thank you for helping make SimpleUI better!
