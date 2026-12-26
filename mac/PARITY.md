# Keys for Mac (native): parity checklist

The reference is `web/src`, as shown by the Tauri app that was in `mac/` before this one replaced it. A row is ticked only after both apps
were compared or the behaviour was exercised in the native app; the evidence column says how.

`[ ]` open · `[x]` checked · `[~]` works, with a difference or an untested part (explained)

"Side by side" means the same clicks and keys ran in both apps on copies of one sample vault, and the
screenshots were compared pixel by pixel. Light 1180×780, dark 1180×780, light 1440×900 and light
780×700. What's left after that is under 1.8% of pixels, nearly all of it text edges, except for the
differences below.

## Differences on purpose

- **No title bar.** Asked for by the user. The traffic lights sit in the sidebar, so the sidebar starts
  lower, and in narrow windows the command palette does too.
- **Base UI is the behaviour spec, not the code.** It is a React library. States, focus, keys and
  dismissal were rebuilt natively after its source.
- **Extension's "open Keys"** shows a small page that brings the app forward, since no page can hold the
  interface any more.
- **System panels** for choosing and saving files.
- **Updates**: no admin prompt when the app's folder can't be written.
- **macOS 14 or later** (the Tauri app runs on 12).
- **Icon menu in the editor**: the original's dialog jumps up when it opens. This one stays put.
- **Settings has an "Updates" section**, as in the Tauri app; the browser reference used here doesn't.

## Not tested

Full screen, dragging the window, VoiceOver, the About panel and the extension running in Chrome itself were
not tried by hand. Rows marked `[~]` say what else is open. Motion was matched by using the
original's durations and curves and by watching it, not by measuring frames of both apps.

## A. Window, menus, app shell

| # | What | State | Evidence |
|---|---|---|---|
| A1 | Window: title Keys, 1180×780, min 760×520, closing it quits | [~] | Packaged app opened at 1180×780 and closed cleanly; narrow layouts checked at 780×700. The title bar is gone on request (see Differences). The minimum size is set in code, not dragged. |
| A2 | Port 5174 held before anything else starts; retry 5 s; "Keys can’t start" alerts | [~] | Port is taken before the window opens (packaged run). The "port in use" alert was read in code, not triggered. |
| A3 | KEYS_PORT and HOME honoured (scratch vaults for development) | [x] | Every test run used a scratch HOME and its own port; `lsof` showed the scratch database. |
| A4 | Menu bar: Keys / File / Edit / View / Window / Help as in Tauri's default menu | [~] | Same menus and shortcuts, compared in code with Tauri's defaults. Not clicked one by one. |
| A5 | App icon, bundle id of its own, About panel | [~] | Same icon file, own id `app.keys.native`. About panel not opened. |
| A6 | Server: extension pairing, fill and save on 127.0.0.1:5174 | [x] | A scripted extension client paired, read logins, filled and saved; wrong site 403, bad key 401, locked 401. Not tried from Chrome itself. |
| A7 | Extension opens Keys at #connect-browser | [~] | The page the extension opens now shows "Open Keys" and brings the app forward with the Connect dialog; tested, but it is one more step than the original. |
| A8 | Updater: first check 4 s after launch, then every 6 h; signed; installs on quit | [x] | Packaged apps updated from a local feed: by Restart and on quit. A changed download was refused and the app left as it was. Not yet run against GitHub itself. |
| A9 | Update toast: Skip / Later / Restart, "Ready to install." / "Restarting…" | [x] | Ready, installing and Later states shown on screen with a pretend update. |
| A10 | Data changed on another device: sync poll every 8 s and refresh | [x] | Two copies of the app on one file: the change arrived within 8 s with its message. |
| A11 | Database unavailable screen (retry, default, connect) | [x] | Side by side: within 0.5 px. Try again, choose a file and built-in database used. |
| A12 | Crash/failure screen (ErrorScreen) | [~] | Same card as A11 with its own text; never triggered, since nothing crashed. |

## B. Design tokens and shared parts

| # | What | State | Evidence |
|---|---|---|---|
| B1 | Light colours | [x] | Swift test compares every colour with `styles.css`. |
| B2 | Dark colours | [x] | Same test for dark; dark screens side by side. |
| B3 | Appearance system / light / dark, live switching | [x] | Switched to dark and back to system in Settings; whole window follows. |
| B4 | Increased contrast | [~] | Border colours tested against `styles.css` (light only, as the original). Not viewed with the system setting on. |
| B5 | Reduced motion | [x] | With reduced motion, drawer, audit, toast and lock are complete in the first frames. |
| B6 | Inter Variable with cv11, ss01; Geist Mono Variable | [x] | Same font files, loaded in a test; text lines up in every shot. |
| B7 | Lucide icons (same outlines, 2 px stroke scaling) | [x] | Test checks every icon used exists; same outlines, compared in shots. |
| B8 | Logo and brand mark | [x] | Side by side: the "Keys" word mark in the narrow top bar. The original shows no other logo inside the window. |
| B9 | Button: primary, secondary, outline, ghost, danger, link, sm, lg, loading, disabled, press scale | [x] | Side by side in all dialogs, light and dark; press and hover from the CSS values. |
| B10 | Icon button with tooltip, press scale | [x] | Side by side; a stray fade on switched-off icon buttons was found and removed. |
| B11 | Tooltip: 450 ms delay, side, 8 px offset, collision | [x] | Side by side. The 450 ms delay comes from the source. |
| B12 | Kbd | [x] | Side by side |
| B13 | Copy button: check for 1.5 s | [x] | Copy used on a private clipboard; the check shows and goes. |
| B14 | Field: label, hint, error, Input, textarea, focus ring | [x] | Side by side. The caret is slightly thicker than in the original. |
| B15 | Switch | [x] | Side by side and toggled. |
| B16 | Segmented control with sliding pill | [x] | Side by side and by keyboard. |
| B17 | Select: popup, keyboard, typeahead, check mark | [x] | Mouse, arrows, Return and typeahead; side by side. |
| B18 | Menu and context menu: keyboard, typeahead, dismissal, collision | [x] | Mouse, arrows, Esc, press-drag-release; focus goes back to the trigger. |
| B19 | Popover: colour swatches | [x] | Side by side and used on categories. |
| B20 | Dialog: overlay, focus trap, initial focus, Esc, outside click, focus return | [x] | Focus start, Tab loop, Esc, outside click and focus return tested. Tab used to skip fields scrolled under the footer; fixed. |
| B21 | Radio group, Toggle, Autocomplete | [x] | Used in export, settings and the palette. |
| B22 | PIN field: grouped digits, caret, spring, shake, paste, delete | [x] | Typing, delete, wrong PIN shake, submit on Return and when full. Spring uses the original's numbers. |
| B23 | Strength meter (140 ms debounce) | [x] | Side by side while typing and when set. |
| B24 | Secret text colours (digits, symbols) | [x] | Side by side (generator, revealed password). |
| B25 | Monogram / item icon / folder icon | [x] | Side by side |
| B26 | Empty state, spinner, skeletons | [x] | Side by side (no matches, empty). Skeletons flash by too fast to compare. |
| B27 | Toasts: 3 at most, 3/6/8 s, pause on hover, action, slide | [x] | Three at most; 3, 6 and 8 s; held by pointer, keyboard (F6) or another app in front; swipe right or down; Esc. |
| B28 | Confirm dialog | [x] | Side by side; Cancel has the focus. |
| B29 | Focus ring only after keyboard use | [x] | Seen after Tab, not after a click. |

## C. Lock screen and setup

| # | What | State | Evidence |
|---|---|---|---|
| C1 | Unlock with master password: reveal, Caps Lock hint, error shake | [~] | Unlock, wrong password message and reveal tested; side by side. Caps Lock hint not triggered. |
| C2 | Unlock with PIN: auto submit, attempts left, switch to password | [x] | Right and wrong PIN, attempts, password instead. |
| C3 | Vault without a credential: Unlock button | [x] | Vault without a password set up and opened. |
| C4 | Auto unlock on first open only; button when it's on | [x] | Turned on, locked, reopened with the button. |
| C5 | Lockout countdown | [x] | Five wrong tries: "Too many attempts. Try again in 3s." counts down. |
| C6 | Dial: ticks, knurls, entrance, key turn, busy, success, error | [~] | Side by side at rest and while typing. Turn and success use the original's timings; watched, not measured frame by frame. |
| C7 | Success: 750 ms, then crossfade into the vault | [x] | Clicks work in the vault from the first moment of the fade. |
| C8 | Setup step 1–3 with stage dial and choice of password / PIN / none | [x] | Side by side in light, dark and narrow; all three choices used. Title wrapping, focus ring and spacing were off and are fixed. |
| C9 | Setup: live checklist, strength, confirm, storage choice | [x] | Set up with a password, a PIN and nothing. |
| C10 | Storage chip and dialog on the lock screen | [x] | Used from setup and from the unavailable screen. |

## D. Vault shell and sidebar

| # | What | State | Evidence |
|---|---|---|---|
| D1 | Sidebar: brand, search, new item, filters, types, counts | [x] | Side by side at four sizes. New item is in the list header, as in the original. |
| D2 | Categories: list, colours, add, rename, delete, menu, drop | [x] | Added, renamed, recoloured, deleted. The original has no drop on categories. |
| D3 | Sidebar foot: audit, trash, settings, lock | [x] | Side by side |
| D4 | Layout ≤1180 px and ≤860 px (drawer, single pane) | [x] | Side by side at 1180, 1440 and 780 wide. |
| D5 | ⌘K palette, ⌘, settings, ⌘⇧L lock, / filter, n new, e edit, ↑ ↓, Esc | [x] | Each shortcut used in the test scripts. |
| D6 | Session ping, idle auto lock, lock when hidden | [x] | Locked after 1 min idle, and after 10 s hidden but not after 6 s. |
| D7 | Lock: clears clipboard, dialogs, menus, toasts at once | [x] | Clipboard, dialogs and messages gone at once. |
| D8 | View transitions between list, audit, trash | [~] | Same fade and length as the CSS; not measured frame by frame. |

## E. Item list

| # | What | State | Evidence |
|---|---|---|---|
| E1 | Rows: icon, title, subtitle, favourite, selection, hover actions | [x] | Side by side |
| E2 | Letter groups with sticky headings; sort menu | [x] | Side by side; sort by mouse and keyboard. |
| E3 | Filter field and clear; no results | [x] | Side by side. "No matches" wrapped one word later and "Select items" was faded; both fixed. |
| E4 | Virtual list above 300 rows; speed with a large vault | [x] | 2,013 items: scrolling at most 1 frame over 20 ms, filter and lock around 100 ms. |
| E5 | Selecting many: ⌘ click, Shift click, bar, move, favourite, delete | [x] | ⌘ click and Shift click picked 4 rows; bulk bar shown and used. |
| E6 | Row context menu | [x] | Side by side and by keyboard. |
| E7 | Empty states per filter | [x] | Empty vault, side by side at two sizes. Its two buttons now stack when the list is narrow, as in the original. |
| E8 | New item menu | [x] | Each type opened. |

## F. Item detail

| # | What | State | Evidence |
|---|---|---|---|
| F1 | Header: icon, title, category, favourite, edit, more menu | [x] | Side by side |
| F2 | Login: username, password (reveal, copy, strength), website, open | [x] | Side by side; copy, reveal and open. |
| F3 | API key, recovery codes (copy one, mark), secure note | [x] | Side by side. |
| F4 | Custom fields, hidden fields | [x] | Added a visible and a hidden field, saved, seen in the detail. |
| F5 | Notes, tags for issues, breach notice | [x] | Side by side. |
| F6 | Password history: reveal, copy | [x] | Side by side (open, revealed). |
| F7 | Created / updated line | [x] | Side by side. |
| F8 | Move to Trash with Undo | [x] | Deleted and undone. |

## G. Item editor

| # | What | State | Evidence |
|---|---|---|---|
| G1 | Type choice, fields per type | [x] | Side by side for all four types. |
| G2 | Icon picker: letter, website, 301 icons, colours, upload | [~] | Side by side; picked and uploaded an icon. "Website icon" uses the core's download, not tried online here. |
| G3 | Category select with create | [x] | Picked by keyboard and saved. |
| G4 | Inline generator; strength | [x] | Side by side |
| G5 | Custom fields: add, hide, remove, reorder | [x] | Add, hide, remove. The original can't reorder them. |
| G6 | Recovery code blocks | [x] | Typed, Return for the next, pasted several. |
| G7 | Validation errors, conflict, unsaved changes prompt, ⌘↵ | [x] | Two copies editing one item: the second gets the "changed elsewhere" message, at the end of the form as in the original. Discard prompt and ⌘↵ used. |

## H. Generator, palette

| # | What | State | Evidence |
|---|---|---|---|
| H1 | Generator: random, passphrase, PIN; sliders; toggles; separator; refresh; copy; entropy | [x] | Side by side; slider dragged. |
| H2 | Generator popover/dialog from the sidebar | [x] | Opened from the editor and as a page. |
| H3 | Command palette: scoring, recents, commands, highlight, keyboard | [x] | Side by side; same scoring, opened an item by keyboard. |

## I. Security audit

| # | What | State | Evidence |
|---|---|---|---|
| I1 | Gauge with count-up; health bar; totals | [x] | Side by side |
| I2 | Issue filters and rows | [x] | Side by side |
| I3 | Reused groups | [x] | Side by side |
| I4 | Duplicates dialog | [x] | Side by side |
| I5 | Breach check: opt in, progress, results | [x] | Turned on and run on the sample passwords: 4 found in breaches, score updated. |
| I6 | Empty / loading states | [x] | Audit of an empty vault side by side. Loading passes too fast to compare. |

## J. Trash

| # | What | State | Evidence |
|---|---|---|---|
| J1 | List, restore, delete for ever, empty | [x] | Restored one and all, deleted one, emptied. |
| J2 | Purge dialog asks for the credential | [x] | Wrong password refused, right one works. Typing after a wrong password did nothing at first; fixed. |
| J3 | Selection and summary | [x] | Side by side |

## K. Settings

| # | What | State | Evidence |
|---|---|---|---|
| K1 | Drawer: slide, search, sections, jump | [x] | Side by side; search and jump to a section. |
| K2 | Appearance | [x] | See B3. |
| K3 | Item icons | [x] | Side by side and toggled. |
| K4 | Credential: change password / PIN / none | [x] | Changed to a PIN and unlocked with it; dialog within 0.5 px in all three states. |
| K5 | Auto lock, lock when hidden, clipboard clear | [x] | See D6; clipboard cleared after 30 s. |
| K6 | Quick unlock PIN: set, change, remove | [x] | Set up, changed (old PIN refused, new one works), turned off. |
| K7 | Auto unlock on this Mac | [x] | On and off. |
| K8 | Audit: outdated age, breach lookups | [x] | Both used. |
| K9 | Browser extension: list, connect, disconnect | [x] | Connected through the dialog, listed, disconnected. |
| K10 | Database: path, move, connect, create, default, reveal, wipe | [x] | Moved, created, erased, connected through a location file, back to built-in. Browse uses the Mac's own panels. |
| K11 | Sharing: other devices, conflicts, merge | [x] | Other computer shown, conflicting copy merged and archived. |
| K12 | Backup: export encrypted / JSON / CSV, import with every format | [x] | Exported encrypted, JSON and CSV; imported encrypted, CSV and Bitwarden. Dropping a file onto the box not tried. |
| K13 | Updates row | [x] | Every state shown; a check says it couldn't reach the feed. |
| K14 | Categories: enable, manage dialog | [x] | Side by side and used. |

## L. Added in both apps

| # | What | State | Evidence |
|---|---|---|---|
| L1 | Two-factor codes: live, copy, fill | [x] | Copied in the app, filled in Chromium, also into six separate boxes. |
| L2 | Cards and identities | [x] | Made, edited, and filled in Chromium; a hidden field stayed empty. |
| L3 | Several websites per login, attached files | [x] | Extra website saved; a file saved back out byte for byte. |
| L4 | Emergency kit | [~] | Made, then opened a vault with its key. The Mac's print panel was not opened. |
| L5 | Automatic backups | [x] | Made and restored. |
| L6 | Imports: 1Password, LastPass, KeePass, Bitwarden cards and identities | [x] | Server tests for each; KeePass also through the dialog. |
| L7 | Passkeys | [x] | Chromium made one, signed in with it, and the signature verified, against both servers. Not tried on a public site. |
| L8 | Extension: shortcut, right-click menu, embedded forms | [~] | All run in Chromium; the shortcut and menu were triggered by script, not by hand. |

## M. Only in the Mac app

| # | What | State | Evidence |
|---|---|---|---|
| M1 | Touch ID on the lock screen, with Apple's own mark inside the dial | [x] | Shown in light, dark and after Lock. Apple's mark ends its request if anything scales it, so nothing around it does. The owner tried it in the built app and confirmed it looks right. |
| M2 | Locks when the Mac sleeps or its screen locks | [~] | Tested by sending the same notice, not by sleeping the Mac. |
| M3 | Menu bar, search shortcut, open at login | [~] | Menu and shortcut used; open at login needs the installed app. |
| M4 | Notarization, and AutoFill in Safari and other apps | [ ] | Ready but needs a paid Apple Developer account; see README.md. The AutoFill part's connection to Keys was tested (pair, list, fill, wrong site, wrong key, locked). |
