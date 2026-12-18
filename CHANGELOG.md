# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.36.0] - 2026-12-18

Includes the 0.35.1 changes, which were never published.

### Added
- Shared hover and press feedback for rows and icon buttons in the settings and agent menus, attention center, prompt navigation, Git review, file preview, pane controls and notch pill actions.
- Command palette message when no commands are saved or none match the search.
- Git review colors changes by status (added, modified, deleted); quota bars turn amber from 70 percent and red from 90 percent.
- Esc and Cmd+W close the session history viewer.
- Tooltips with shortcuts on the terminal search buttons.

### Changed
- Settings popover scrolls within the screen height, uses one toggle style and lays out the hotkey permission hint across the full width.
- Status bar menu marks the active session and no longer shows doubled or dangling separators; the tab context menu hides an empty divider.
- With Reduce Motion on, shared animations become a short fade, the bot face stops wandering and blinking, and the notch pill expands without overshoot.
- Simplified notch quick actions: keep agent attention, open project and new terminal, removing global cancel and copy result shortcuts.
- Show the task queue only when a managed agent, existing tasks or recovery information makes it useful.

### Fixed
- Split left and split up tooltips named the wrong action.
- Missing symbol on the quota center row and truncated help text in the agent menu.
- Settings popover text was unreadable on a light system appearance.
- Icon-only buttons (font size, checkpoint close, preview zoom and actions) now have accessible names; tabs and command palette rows are exposed as buttons; search bar labels follow the chosen language.
- Hide the prompt composer when the queue cannot accept tasks; keep history and recovery information accessible.
- Localize all queue controls and labels in English and Spanish.
- Contextual cancellation targets the exact running queue task and verifies its process identity.

## [0.35.0] - 2026-12-05

### Added
- Multi-agent launch and process identity for seven providers, project agent preference, supported model and effort options.
- Explicit local conversation discovery and exact-ID resumption for Claude, Codex, OpenCode and Hermes; closed tab layout recovery and bounded previous output.
- Attention center, pane-specific review notifications, internal task progress and navigation to previous prompts.
- Opt-in quota sources and bounded local usage statistics.
- Shell suggestion navigation, improved terminal links and previews, native image paste for compatible agents and on-device dictation.
- On-demand read-only Git changes and skill/plugin inventory.

### Fixed
- More conservative provider status classification and confirmation before destroying running terminals.
- Mail address validation independent of Foundation URL normalization in macOS CI.

### Security
- Distribution requires Ticketero LLC Developer ID signatures, hardened runtime, secure timestamps and accepted notarization for the app and DMG.
- Review actions do not submit prompts. Conversation, quota and resource reads are explicit, limited and scoped; microphone capture is opt-in.

## [0.33.1] - 2026-08-05

### Performance
- Terminal status detection no longer reads the buffer cell by cell: it goes through the buffer lines directly and skips each row's blank tail. This ran over 40 rows every 150 ms for every pane producing output.
- Command autocomplete no longer runs on the main thread. Scoring called into the command store's serial queue — which also does the JSON load/save and the zsh-history import — so typing stalled for as long as that I/O took, and then ranked up to 500 commands per keystroke on the main thread.
- Checkpoint lookups (`git for-each-ref`, blocking) moved off the main thread. They fired on every tab's first render, on every tab hover, on every tab switch and on every panel open.
- While the panel is the key window the terminal no longer forces a full-view repaint on every 30 ms of output; AppKit flushes the partial invalidations there on its own. The forced repaint stays for the non-key panel, where it fixes text staying invisible until a click.
- Session history writes dropped two syscalls per flush (a chmod and a stat, once per 250 ms per streaming pane): permissions are enforced when the file handle is opened, and the rotation size check runs once per megabyte written.
- Aggregate tab status is computed in a single pass with no intermediate array, the split-pane view no longer walks the pane tree to ask whether a tab is split, and checkpoint date formatting reuses one formatter instead of building one per read.
- The notch face stops its blink loop while nothing can see it (display asleep or the app fully occluded), and the pane controls only mount their live blur while hovered.

### Fixed
- Hardened the terminal buffer reader against an out-of-range column: the cursor can legitimately sit one past the last column while a line wrap is pending.

## [0.33.0] - 2026-07-16

### Added
- Adjustable panel transparency (settings → Transparency, 0–50%): the whole panel — chrome, terminal area, and file preview — lets the desktop show through, with the theme tint preserved. Persists across launches.
- Adjustable background blur (settings → Blur, 0–100%): frosted-glass blur of whatever is behind the panel while transparency is active, so bleed-through text reads as texture instead of noise. The material follows the theme's appearance (dark themes get the dark material even in light mode).

### Fixed
- Typed text could stay invisible until you clicked the terminal: SwiftTerm's partial invalidations can be deferred indefinitely by AppKit inside a non-activating panel that is rarely the key window (only a mouse click forces a full redraw). The terminal now repaints when re-attached on tab switch, when first revealed, and coalesces an explicit full repaint (~30 fps cap) while output streams in.
- Text sharpness: glyphs were rasterized against a transparent context (noisy, fringed edges — SwiftTerm force-enables font smoothing per glyph) and line baselines landed on fractional pixel coordinates. Cell backgrounds now paint in the same context as the text (translucency is split across the tint and cell-fill layers so the composite still matches the slider), and the terminal frame pixel-snaps. At 0% transparency the background is fully opaque again — maximum crispness.

### Changed
- Removed the pin button from the top bar (its auto-hide behavior is unchanged; the control was unused).

## [0.32.0] - 2026-07-16

### Added
- ⌘-click in the terminal now opens more than plain URLs: schemeless links ("www.example.com", "localhost:3000", "127.0.0.1:8080") open in the browser with the right scheme, existing file paths — including compiler-style "path:line" and "path:line:col" references — open in an inline viewer, and directories open in Finder. Unrecognized tokens keep suppressing the bogus-link Finder error popup as before, and `vscode://` / `cursor://` links now count as real URLs.
- Inline file preview: ⌘-clicking a file path opens a read-only viewer inside the panel, with the standard find bar (⌘F), jump-to-line highlighting for `path:line` references, native image rendering, and Reveal in Finder / open-in-default-app actions. Binaries and files over 5 MB open in the default external app instead. Close with Esc, the close button, or a click outside.

### Performance
- Heavy terminal output no longer forces a copy-on-write of the accumulated session-history buffer on every chunk (previously quadratic work up to the 32 KB flush threshold).
- Resolving which session owns a pane no longer walks every session's split tree on each output/status event; a self-healing pane→session index answers it directly.
- Command autocomplete storage no longer rewrites its full JSON file on every Enter: writes are debounced by 1 s and still flushed synchronously on quit/deactivate.
- The notification-text sanitizer no longer recompiles its two regexes on every call, and autocomplete scoring no longer reads the clock once per stored command per keystroke.
- The notch pill computes its aggregate status and attention count in a single pass over sessions per render (previously ~20 scans), and the terminal's status-check timer is rescheduled instead of recreated on every output chunk.
- The hover proximity poll now allows 50 ms of timer tolerance so the system can coalesce its wakeups.

## [0.31.1] - 2026-07-02

### Changed
- Updates are no longer installed silently: Sparkle now notifies when a new version is available and waits for the user to approve it (`SUAllowsAutomaticUpdates` disabled), as a defense-in-depth measure against unexpected updates.
- Update checks now run every 3 hours instead of once a day.

## [0.31.0] - 2026-07-02

### Fixed
- The system could be prevented from sleeping indefinitely: the activity assertion that blocks idle sleep while a session is working was only released when a tab was put to sleep — not when a working tab was closed, restarted, or had its focused pane closed. Those paths now re-evaluate sleep prevention, so a leftover working tab no longer keeps the Mac awake.
- Hover auto-hide could get permanently stuck: if the cursor briefly re-entered the notch/panel during the hide delay, the one-shot timer's reference was never cleared, blocking every future auto-hide until the app restarted. The panel now reliably hides when the cursor leaves.
- Autocomplete defaults and zsh history only ever populated the first project directory opened in a session; every other directory silently had an empty suggestion store and took a synchronous disk read on the main thread the first time you typed there. Each directory is now seeded independently, and the zsh history file is read at most once.
- The floating panel could open partly off-screen when the menu bar icon was near the right edge of the display. Its horizontal position is now clamped to the visible screen so the tabs and side buttons stay reachable.
- Acting on a notification now clears the other stacked notifications for the same session instead of leaving stale duplicates in Notification Center.

### Security
- File and folder names are stripped of control bytes (newline, carriage return, escape) before their paths are sent to the terminal — a crafted name in a cloned repo or unzipped archive can no longer inject keystrokes or terminal escape sequences via drag-and-drop.
- `.notchy.json` project configs can no longer set `ZDOTDIR`, `BASH_ENV`, or `ENV`, which a login shell reads before any command runs and which could otherwise turn a project's env config into pre-execution of arbitrary code. The trust dialog now shows full env key=value pairs (and truncates over-long fields) instead of just key names, so a hidden value can't slip past.
- Project (folder) names are sanitized of bidi-override and zero-width characters before appearing in notifications, tabs, and menus, closing a Trojan-Source-style UI spoofing vector.

### Performance
- The tab strip no longer does an O(n) index lookup per tab on every render (previously O(n²), re-run on each status update); it builds the lookup once.
- Resolving the built-in (notch) display is now cached and only refreshed on a screen-configuration change, instead of being recomputed on every mouse move and every 10 Hz proximity tick.

## [0.30.0] - 2026-07-01

### Removed
- Telegram control (introduced in 0.29.0): removed entirely. The notifications lacked context about what Claude actually wanted to do, making remote approval too blind to be useful in practice.

## [0.29.1] - 2026-07-01

### Fixed
- "Detectar chat ID" in Telegram settings now reliably finds your first message to the bot: previously, enabling the toggle started the live polling loop as soon as a token was saved, which immediately consumed (and discarded) any pending message before the detect button ever got to read it. Polling now waits until a chat id is actually configured before it starts.

## [0.29.0] - 2026-07-01

### Added
- Optional Telegram control, off by default: enable it from the gear popover or the menu bar icon ("Telegram…") to get a Telegram message with Approve/Interrupt buttons when a session needs input or finishes, and act on it from your phone. An opt-in free-text mode lets replies get typed straight into the pane, and Deny/Always-allow buttons can be configured with custom keystrokes. The bot token lives in Keychain; only the configured chat id can act on anything.

## [0.28.3] - 2026-06-25

### Changed
- Autocomplete (ghost text) now only runs for the terminal pane that has keyboard focus instead of every open session, so background tabs streaming output no longer schedule debounce timers or scan their buffers for suggestions nobody sees — noticeably less CPU work with many tabs open.

## [0.28.2] - 2026-06-25

### Changed
- The notch pill's working (expanded) state is narrower: the extra width while a session is active dropped from +80px to +50px, so the busy pill (~150px) stays closer to the idle size.

## [0.28.1] - 2026-06-25

### Changed
- The notch pill is narrower on displays without a physical notch: instead of a wide fixed bar with an empty middle, it now hugs its content (~100px) so the status face and indicators sit together. Macs with a real notch are unchanged — the pill still matches the notch exactly.

## [0.28.0] - 2026-06-23

### Added
- The menu bar icon now shows how many sessions are actively working: a count appears next to the icon while one or more Claude sessions are running and clears once everything goes idle, so you can tell at a glance whether work is still in progress without opening the panel.
- Approve a permission prompt straight from the notification: the "needs input" notification now has a **Continue** button that sends Enter to the waiting session — accepting Claude's highlighted choice — without bringing the app forward.

## [0.27.0] - 2026-06-19

### Added
- Run a tab in an isolated git worktree: right-click a project tab and pick "Open in Worktree" to spin up a separate working copy of the repo on a fresh `notchly/…` branch, opened as its own tab. Several Claude sessions can now work the same project in parallel without fighting over one working tree. The tab shows a branch badge, and closing it asks whether to discard the worktree (and its branch) or keep it on disk.

## [0.26.1] - 2026-06-19

### Fixed
- Tabs no longer paint over the side controls when they outgrow the strip: once the tabs would run wider than the available space they scroll horizontally instead of overlapping the pin/settings buttons on the left and the Claude/new-tab buttons on the right. With few tabs they stay centered as before.

## [0.26.0] - 2026-06-17

### Added
- Open a folder by dragging it onto the panel: drop a folder (or a file, which resolves to its enclosing folder) anywhere on the panel to open a new terminal tab rooted there. A highlighted drop zone appears while you drag. If the folder has a CLAUDE.md, Claude launches automatically — same as opening a project.
- Duplicate a tab with its full split layout: a new "Duplicate Tab" item in the tab context menu recreates the entire pane tree, so a tab with three terminals duplicates into another tab with three terminals at the same directories. Each pane gets a fresh terminal (live terminal state is not copied).
- Mute notifications per tab: each tab's context menu can silence its "task done" / "needs input" notifications. The setting persists across restarts.

## [0.25.0] - 2026-06-17

### Removed
- Tab groups: the grouping/filter feature from 0.24.0 is gone. Tabs are a single flat list again — create, sleep, wake and close them freely without any group bookkeeping. It added complexity without earning its keep.

### Added
- Confirmation before "Sleep Other Tabs": this closes every other tab's terminal and loses their running work, so it now asks first and shows how many tabs would be affected.
- Confirmation before closing a busy tab: a tab that is working or waiting for input asks before closing; idle tabs still close instantly so the common case stays friction-free.
- Update check on every launch: Notchly now checks for updates at startup and notifies you when one is available, letting you choose when to install. It never installs silently or closes the app out from under a running session.

### Changed
- Sleeping tabs shown in the strip are dimmed so they read as asleep at a glance.

## [0.24.0] - 2026-06-02

### Added
- Tab groups: assign tabs to named groups and filter the strip by the active group. A dropdown in the chrome switches between "All" and each group (create / rename / delete), and each tab's context menu has "Move to Group". Group membership is exclusive and persists across restarts; a new tab joins the active group so the strip never loses your focus.
- Unread-output badge: a tab that is not active shows an accent dot when new output arrives on it, so background work is visible at a glance. Cleared when you open the tab.
- Attention counter in the notch pill: when more than one session is active (working, waiting for input, or just completed) the pill shows the count next to the status icon.
- "View" action on notifications: tapping a "task done" / "needs input" notification (or its View button) brings Notchly forward and opens the session that fired it.

### Fixed
- Tab drag-to-reorder stopped working: the tab's tap gestures (select / double-click rename) outranked the reorder drag, so the drag never started. The reorder gesture is now high-priority, so dragging reorders while a plain click still selects.

## [0.23.2] - 2026-05-29

### Security
- Notification text now strips C1 control characters (U+0080–U+009F, including NEL and CSI) in addition to C0/DEL, closing a notification-spoofing vector from hostile terminal output.

### Fixed
- Session history viewer always showed "No history". History is written per pane, but the viewer read a log keyed by the session id (a file that never exists). It now reads and concatenates every pane's log in the session's split tree.
- Claimed warm-pool terminals briefly flashed the previous shell's `$HOME` prompt because the reveal counter wasn't reset. A claimed terminal now stays hidden until its own `cd && clear` completes.
- A warm terminal whose shell had already exited could be handed to a new tab. The pool now verifies the process is alive before handoff and falls back to a fresh spawn.
- A terminal whose shell exited (`exit`, crash, failing login script) left the tab/notch showing a frozen status and leaked the dead terminal. `processTerminated` now clears it and resets status (a later reselect respawns a fresh shell).
- Restoring a checkpoint no longer fails silently — the error is logged instead of being swallowed by `try?`.
- "Task completed" notifications were suppressed for many real tasks: the trivial-task filter measured wall time including the 3-second confirmation delay. It now measures actual working duration.

### Changed
- Sparkle appcast now advertises the correct minimum macOS (26.0). It previously defaulted to 14.0, offering the update to systems that cannot run the app.
- Internal cleanup: removed dead code and de-duplicated the terminal buffer-reading and launch-command paths (no behavior change).

## [0.23.1] - 2026-05-28

### Changed
- Terminal output is now buffered to session history as raw bytes and handed straight to the writer queue, dropping the per-chunk `String` decode + re-encode that ran on the main thread during heavy output.

### Fixed
- Opening the session history viewer no longer freezes the app on a large log. The flush, the up-to-5 MB file read, and the ANSI-stripping regex passes now run off the main thread and fill the window asynchronously instead of blocking the UI on `queue.sync` + a synchronous read.
- Session history no longer silently drops output whose UTF-8 split across a read boundary — chunks were decoded with `String(bytes:encoding:)`, which returns nil (and discarded the whole chunk) when a multi-byte sequence straddled two reads.
- Opening a tab no longer stalls the UI while it checks for `CLAUDE.md`. The probe ran as a synchronous `fileExists` on the main thread on every spawn; it now runs off-main, so a working directory on a slow or unresponsive volume (asleep external drive, wedged network mount) can't freeze tab open.
- Per-directory autocomplete commands are no longer lost on restart. Saved files were written with ISO-8601 dates but read back with the default `JSONDecoder`, so every cold load threw and returned an empty list — the in-memory cache masked it until the next launch.

## [0.23.0] - 2026-05-27

### Added
- Sleep tabs: dorms a tab's shell processes to free RAM/CPU while preserving the split layout and working directories. Right-click any tab → "Dormir pestaña". Selecting a sleeping tab wakes it instantly and respawns the shell in the same directory.
- "Dormir las demás" / "Despertar todas" context menu shortcuts to bulk-sleep every other tab or wake every sleeping one at once.
- "Ocultar dormidas" toggle that hides sleeping tabs from the strip and replaces them with a compact "💤 N dormidas" pill at the end of the tab bar.
- Pre-warmed terminal pool: one idle shell sits ready in `$HOME` so the next `+`-tab open skips the ~100–500 ms fork + exec + shell-startup cost. Pool re-arms after every claim. The warm path is skipped for projects with a custom `shell` or `env` in `.notchy.json` so user config is honored.
- Workspace trust prompt for `.notchy.json`: untrusted projects can no longer auto-execute a `command` or `shell` override when opened. Three-button dialog (Trust & Apply / Open Without Config / Don't Ask Again) per directory, persisted.

### Changed
- `.notchy.json` shell paths are now restricted to `/bin/`, `/usr/bin/`, `/usr/local/bin/`, `/opt/homebrew/bin/` and must point to an executable file. Anything else is silently rejected.
- `.notchy.json` env vars are filtered before merging: `PATH`, `SHELL`, `HOME`, `USER`, `LOGNAME`, `TMPDIR`, `IFS`, and any `DYLD_*` / `LD_*` keys are dropped so a malicious config cannot pivot the loader.
- Session persistence is now debounced (1.5 s) so tab reorders, working-directory updates, and status changes coalesce into one UserDefaults write instead of one per mutation.
- Terminal history writes are batched per session (250 ms debounce or 32 KB backpressure) so heavy output (compiles, `npm install`, `git log`) no longer issues a seek + write + chmod per chunk. History still flushes on quit, deletion, and read.
- Status detection scans only the last 40 rows of the terminal buffer instead of the whole screen, cutting per-tick work during bursts.
- Autocomplete keeps a per-command lowercased cache so the suggestion loop no longer re-lowercases hundreds of strings on every keystroke.
- Split-pane divider is now an AppKit-native hit zone with `NSTrackingArea`-driven cursor updates. Every divider in a nested split tree is draggable, the cursor swaps to `resizeLeftRight` / `resizeUpDown` immediately on hover, and the drag math anchors at mouse-down instead of compounding through SwiftUI re-evaluations.
- Git checkpoint binary resolution now honors `$PATH` first (so asdf / mise / brew shims work), and writes the temp index under a freshly-created `0o700` directory so a hostile symlink at the predicted path cannot redirect the write.

### Fixed
- Terminal no longer goes "deaf" after resizing the panel or a split pane. The view reclaims `firstResponder` and forces a redraw on `viewDidEndLiveResize`, on `NSWindow.didEndLiveResizeNotification`, and after the divider gesture releases, so typed characters appear immediately without an extra click.
- Session History context-menu label rendered as `Historial de sesi��n` because the source file held replacement characters; the string is now `Historial de sesión`.
- `destroyTerminal` now calls `removeFromSuperview` so the PTY actually closes when a session is restarted or put to sleep; previously the shell process kept running until the SwiftUI host released the view.
- OSC 7 directory updates from terminal output now require a valid `file://` URL, reject NUL/CR/LF, are canonicalized through `standardizedFileURL`, and must resolve to an existing directory before being applied — a hostile script can no longer pivot the working directory.
- Project name is sanitized before being embedded in a Git ref so spaces, `..`, `~`, `.lock` suffixes, and other invalid characters can't break `update-ref` or the snapshot listing glob.
- `CVDisplayLinkWrapper.stop()` now releases its retained reference even when the callback never fires (display sleep, external stop), fixing a small leak per notch expand/collapse animation.
- Status timer / autocomplete timer are invalidated in `ClickThroughTerminalView.deinit` so a torn-down pane doesn't fire callbacks against a freed view.

## [0.20.0] - 2026-04-23

### Fixed
- Commands are now scoped to the session project root, not whichever directory the shell is currently in, so the palette and autocomplete see the same entries you recorded even after `cd`-ing into subfolders.
- Command history import no longer overwrites commands recorded while zsh history was being read in the background — the merge now happens against a fresh snapshot, so recent entries survive app restarts.
- Ghost text autocomplete now aligns exactly with the terminal grid. Cell width is computed using the same glyph advancement + pixel-snap formula SwiftTerm uses internally, fixing the drift that grew as the cursor moved right.
- Keyboard focus now returns to the active terminal pane after the panel regains key status and after clicks on SwiftUI chrome (tabs, buttons), so typing no longer silently disappears until the user clicks back inside the terminal.

## [0.19.0] - 2026-04-13

### Fixed
- Option+key combinations now produce the Latin character the keyboard layout generates (e.g. Option+2 → `@` on Spanish ISO) instead of being swallowed. SwiftTerm's `optionAsMetaKey=false` wasn't enough on all layouts, so we now forward `event.characters` directly when Option is held without Command/Control.

## [0.18.0] - 2026-04-13

### Changed
- Terminal scrollback buffer increased from 500 to 10,000 lines so full session history stays visible when scrolling up

## [0.17.0] - 2026-04-09

### Added
- Full Disk Access detection and first-run prompt with deep link to System Settings
- Full Disk Access menu entry in settings to re-open the permission panel anytime

### Fixed
- Option key now produces Latin characters (`@`, `#`, `{`, `}`, `[`, `]`) instead of sending Meta sequences
- Command palette commands now persist across sessions (SHA256 hash for per-directory storage instead of colliding short hash)
- Scroll monitor cleanup on terminal view deallocation to prevent memory leak

## [0.16.0] - 2026-04-06

### Added
- Scroll support inside TUI apps (Claude Code, vim, etc.) — scroll events are forwarded as arrow keys when mouse mode is active

### Fixed
- Links no longer auto-open on hover — only Cmd+click opens URLs, like standard terminals

## [0.14.0] - 2026-04-05

### Added
- Full app theming — changing terminal theme now applies to tabs, header, controls, and all chrome
- Theme-derived colors for backgrounds, foregrounds, dividers, and accents

## [0.13.0] - 2026-04-05

### Added
- "Check for Updates" button in settings panel
- Bilingual README (English + Spanish)
- CHANGELOG.md following Keep a Changelog format
- Release script (`scripts/release.sh`) with CHANGELOG validation
- Sparkle language syncs with app language setting

### Fixed
- "Reset" button in font size settings no longer wraps to 2 lines

## [0.12.0] - 2026-04-05

### Added
- Terminal search (Cmd+F) with match navigation using SwiftTerm's built-in search
- Command palette (Cmd+P) with per-directory command history and fuzzy search
- Settings panel (gear icon) with theme selector, font size controls, and language switch
- Smart notifications — detect success/error in task output, show summary in notification body
- Bilingual UI — English and Spanish with in-app language switch
- Localization system (`L10n`) for all user-facing strings

### Changed
- Moved theme selector from Claude menu to dedicated settings panel
- Font size buttons now have visible backgrounds for easier clicking

## [0.11.0] - 2026-04-05

### Added
- Sparkle auto-update framework with EdDSA signing
- "Check for Updates" menu item in status bar menu
- Automatic update checks every 24 hours
- GitHub Actions workflow signs DMG and updates `appcast.xml` automatically
- Setup script (`scripts/setup-sparkle.sh`) for one-command key generation

### Fixed
- Re-sign embedded frameworks to fix launch crash on ad-hoc signed builds
- Deferred Sparkle initialization to prevent crash when code signature validation fails

## [0.10.0] - 2026-04-02

### Added
- Terminal themes — 10 built-in themes (Default, Dracula, One Dark, Solarized Dark/Light, Nord, Monokai, Tokyo Night, Gruvbox Dark, Catppuccin Mocha)
- Session history manager — logs terminal output for later review
- Smart file drag-and-drop into terminal

## [0.9.1] - 2026-04-02

### Fixed
- Prevent SwiftTerm from auto-opening URLs in the browser
- Copy-on-select — selecting text automatically copies to clipboard
- Task completion checkmark persists until user selects the tab

## [0.9.0] - 2026-04-01

### Added
- Right-click "Copy Output" on command blocks (Warp-style)
- Right-click "Copy Command" to copy the command that produced the output
- Context menu with "Paste" option

### Fixed
- Task completion indicator now persists until user interacts with the tab

## [0.8.1] - 2026-03-31

### Fixed
- Task completed indicator persists until tab is selected instead of auto-clearing after 3 seconds

## [0.8.0] - 2026-03-31

### Added
- Inline ghost text autocomplete for shell commands
- Command store with per-directory history, zsh history import, and ~450 default commands
- Autocomplete engine with prefix and fuzzy matching ranked by frequency and recency
- Enhanced checkpoint menu with save/restore per session
- Checkpoint restore confirmation dialog

## [0.7.0] - 2026-03-30

### Added
- Claude launcher button with New Session, Continue, and Resume modes
- Close button on tabs
- Chrome and Skip Permissions toggles for Claude launch

## [0.6.0] - 2026-03-29

### Changed
- Renamed app from Notchy to Notchly

## [0.5.0] - 2026-03-28

### Added
- Adjustable terminal font size (Cmd+/Cmd-/Cmd+0)

## [0.4.1] - 2026-03-27

### Fixed
- MainActor isolation errors in Release build
- Strict concurrency disabled in release configuration
- CI runner updated to macos-16 for macOS 26 SDK support

## [0.4.0] - 2026-03-26

### Added
- Draggable split dividers for resizing panes
- Per-project configuration via `.notchy.json` (custom shell, env vars, launch command)

### Fixed
- Split pane resize behavior

## [0.3.0] - 2026-03-25

### Added
- Inline tab rename (double-click to edit)
- Tab reorder via context menu (Move Left/Right)
- Terminal fade-in animation on session start
- Animated BotFace with state-based expressions

## [0.2.0] - 2026-03-24

### Added
- Release automation with DMG packaging via GitHub Actions
- Tab reordering via drag gesture
- Keyboard navigation (Cmd+1-9, Cmd+Shift+Arrow)
- Git checkpoints UI (save/restore)
- Native macOS notifications when Claude finishes or needs input
- Split panes (horizontal and vertical)
- Centered panel resize (grows from both sides)
- Working directory persistence across restarts

## [0.1.0] - 2026-03-23

### Added
- Initial release
- Menu bar app with floating terminal panel anchored to MacBook notch
- Notch hover detection to reveal panel
- Multi-session tabs
- Global backtick hotkey to toggle panel
- Pin panel open option

[Unreleased]: https://github.com/javierpr0/notchly/compare/v0.36.0...HEAD
[0.36.0]: https://github.com/javierpr0/notchly/compare/v0.35.0...v0.36.0
[0.35.0]: https://github.com/javierpr0/notchly/compare/v0.34.0...v0.35.0
[0.33.1]: https://github.com/javierpr0/notchly/compare/v0.33.0...v0.33.1
[0.33.0]: https://github.com/javierpr0/notchly/compare/v0.32.0...v0.33.0
[0.32.0]: https://github.com/javierpr0/notchly/compare/v0.31.1...v0.32.0
[0.31.1]: https://github.com/javierpr0/notchly/compare/v0.31.0...v0.31.1
[0.31.0]: https://github.com/javierpr0/notchly/compare/v0.30.0...v0.31.0
[0.30.0]: https://github.com/javierpr0/notchly/compare/v0.29.1...v0.30.0
[0.29.1]: https://github.com/javierpr0/notchly/compare/v0.29.0...v0.29.1
[0.29.0]: https://github.com/javierpr0/notchly/compare/v0.28.3...v0.29.0
[0.28.3]: https://github.com/javierpr0/notchly/compare/v0.28.2...v0.28.3
[0.28.2]: https://github.com/javierpr0/notchly/compare/v0.28.1...v0.28.2
[0.28.1]: https://github.com/javierpr0/notchly/compare/v0.28.0...v0.28.1
[0.28.0]: https://github.com/javierpr0/notchly/compare/v0.27.0...v0.28.0
[0.27.0]: https://github.com/javierpr0/notchly/compare/v0.26.1...v0.27.0
[0.26.1]: https://github.com/javierpr0/notchly/compare/v0.26.0...v0.26.1
[0.26.0]: https://github.com/javierpr0/notchly/compare/v0.25.0...v0.26.0
[0.25.0]: https://github.com/javierpr0/notchly/compare/v0.24.0...v0.25.0
[0.24.0]: https://github.com/javierpr0/notchly/compare/v0.23.2...v0.24.0
[0.23.2]: https://github.com/javierpr0/notchly/compare/v0.23.1...v0.23.2
[0.23.1]: https://github.com/javierpr0/notchly/compare/v0.23.0...v0.23.1
[0.23.0]: https://github.com/javierpr0/notchly/compare/v0.22.5...v0.23.0
[0.20.0]: https://github.com/javierpr0/notchly/compare/v0.19.0...v0.20.0
[0.19.0]: https://github.com/javierpr0/notchly/compare/v0.18.0...v0.19.0
[0.18.0]: https://github.com/javierpr0/notchly/compare/v0.17.0...v0.18.0
[0.17.0]: https://github.com/javierpr0/notchly/compare/v0.16.0...v0.17.0
[0.16.0]: https://github.com/javierpr0/notchly/compare/v0.15.0...v0.16.0
[0.15.0]: https://github.com/javierpr0/notchly/compare/v0.14.0...v0.15.0
[0.14.0]: https://github.com/javierpr0/notchly/compare/v0.13.0...v0.14.0
[0.13.0]: https://github.com/javierpr0/notchly/compare/v0.12.0...v0.13.0
[0.12.0]: https://github.com/javierpr0/notchly/compare/v0.11.0...v0.12.0
[0.11.0]: https://github.com/javierpr0/notchly/compare/v0.10.0...v0.11.0
[0.10.0]: https://github.com/javierpr0/notchly/compare/v0.9.1...v0.10.0
[0.9.1]: https://github.com/javierpr0/notchly/compare/v0.9.0...v0.9.1
[0.9.0]: https://github.com/javierpr0/notchly/compare/v0.8.1...v0.9.0
[0.8.1]: https://github.com/javierpr0/notchly/compare/v0.8.0...v0.8.1
[0.8.0]: https://github.com/javierpr0/notchly/compare/v0.7.0...v0.8.0
[0.7.0]: https://github.com/javierpr0/notchly/compare/v0.6.0...v0.7.0
[0.6.0]: https://github.com/javierpr0/notchly/compare/v0.5.0...v0.6.0
[0.5.0]: https://github.com/javierpr0/notchly/compare/v0.4.1...v0.5.0
[0.4.1]: https://github.com/javierpr0/notchly/compare/v0.4.0...v0.4.1
[0.4.0]: https://github.com/javierpr0/notchly/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/javierpr0/notchly/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/javierpr0/notchly/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/javierpr0/notchly/releases/tag/v0.2.0
