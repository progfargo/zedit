# zedit

A terminal IDE for Zig: a menu bar, a folder view, an editor and an output
panel in one terminal window.

zedit is modeled on [LiteIDE](https://github.com/visualfc/liteide). Its
keys and behavior are LiteIDE's wherever a terminal allows; the places
where zedit differs are listed under
[Differences from LiteIDE](#differences-from-liteide).

## Building

Requires **Zig 0.17.1**.

```sh
zig build              # builds zig-out/bin/zedit
zig build run          # starts with no folder open
zig build run -- paths # folders go to the folder view, files are opened
zig build test         # runs the unit tests
```

The only dependency, [libvaxis](https://github.com/rockorager/libvaxis), is
downloaded by `zig build`.

### Language servers

Highlighting, code completion, diagnostics, go to definition, the symbol
list and signature help come from language servers, looked up on `PATH`:

- [ZLS](https://github.com/zigtools/zls) (`zls`) for Zig; its version must
  match Zig's (ZLS 0.17 for Zig 0.17).
- [clangd](https://clangd.llvm.org) (`clangd`) for C and C++.

Install the ones for the languages you work in; without its server, a
language is shown without colors and these features.

## Keys

These are the default keys. The keys of every menu command (and of the
tab, panel and error commands) can be changed in View > Options >
Keyboard.

| Key | Where | Action |
|---|---|---|
| F10 | anywhere | select the menu bar |
| Alt+F, E, I, V, T, B, K, H | anywhere | open the File, Edit, Find, View, Tools, Build, Backup or Help menu (a panel's own Alt keys come first) |
| ← → | menu bar | previous / next menu |
| ↑ ↓ Home End, a letter | menu | choose an item; a letter selects the next item starting with it |
| Enter, → / ← | menu | run the item or open its submenu / close the submenu |
| Escape | menu | close the submenu, or leave the menus |
| Tab / Shift+Tab | Options | move between the pages, the options and the buttons |
| ↑ ↓ PgUp PgDn Home End | Options | choose a page, an option or a command |
| Space, Enter / Enter | Options | toggle a check box / edit a number or a command's keys (Enter keeps, Escape drops) |
| Escape | Options | close without applying (Cancel) |
| ↑ ↓ PgUp PgDn / Enter | path popup | choose an entry of the folder / go into the folder, or take the file; with no entry chosen, accept the path |
| F6 | anywhere | move the focus to the next panel |
| Alt+0 | anywhere | hide / show the folder view |
| Ctrl+B, F7 | anywhere | `zig build` |
| Ctrl+R, Ctrl+F7 | anywhere | `zig build run`; a running command is stopped first |
| Ctrl+T | anywhere | `zig build test` |
| F8 | anywhere | stop the running command |
| F4 / Shift+F4 | anywhere | jump to the next / previous error or warning |
| Ctrl+S | anywhere | save (asks for a name if the file has none) |
| Ctrl+Shift+S | anywhere | save as (needs a terminal that tells it from Ctrl+S) |
| Ctrl+N | anywhere | new file |
| Ctrl+O | anywhere | open a file |
| Ctrl+Q | anywhere | quit; asks about each file with unsaved changes (press twice while a build runs) |
| Alt+← / Alt+→ | anywhere | navigate backward / forward through the navigation history |
| Ctrl+W | anywhere | close the current file; asks first if it has unsaved changes |
| Ctrl+Tab, Alt+. / Ctrl+Shift+Tab, Alt+, | anywhere | next / previous tab (Ctrl+Tab needs a terminal that can send it) |
| Ctrl+P | anywhere | go to file (Quick Open; ↑ ↓ choose, Enter opens, Escape closes) |
| Ctrl+L | anywhere | go to line (Quick Open with `:`; Enter goes, Escape closes) |
| Ctrl+Shift+O | anywhere | go to a symbol of the file (Quick Open with `@`; ↑ ↓ choose and go, Enter goes or folds, Escape closes) |
| F2, Ctrl+Shift+J | anywhere | go to the definition of the name under the cursor (Alt+← comes back) |
| Ctrl+F | anywhere | open the find panel with the selection or the word under the cursor |
| Ctrl+H | anywhere | open the find panel in replace mode (needs a terminal that tells Ctrl+H from Backspace) |
| F3, Ctrl+G / Shift+F3, Ctrl+Shift+G | anywhere | find next / previous |
| Escape | anywhere | close the find panel |
| Ctrl+Shift+F | anywhere | File Search form (needs a terminal that tells it from Ctrl+F; otherwise Alt+2, then Alt+N) |
| Alt+1 / Alt+2 | anywhere | show the Output / Search Result panel at the bottom |
| ↑ ↓ PgUp PgDn Home End | folder view | move the selection |
| Enter | folder view | open a file, or expand/collapse a folder |
| → ← | folder view | expand / collapse; ← on a file selects its folder |
| arrows, End, PgUp, PgDn | editor | move the cursor; with Shift, select |
| Home | editor | first non-blank character, then column 0; with Shift, select |
| Ctrl+← / Ctrl+→ | editor | previous / next word; with Shift, select |
| Ctrl+Home / Ctrl+End | editor | start / end of the file; with Shift, select |
| Ctrl+A | editor | select all |
| Ctrl+Z | editor | undo |
| Ctrl+Y, Ctrl+Shift+Z | editor | redo |
| Ctrl+C / Ctrl+X | editor | copy / cut the selection |
| Ctrl+V, Shift+Ins | editor | paste |
| Ctrl+Ins / Shift+Del | editor | copy / cut the selection, or the whole line |
| Ctrl+Backspace / Ctrl+Delete | editor | delete to the previous / next word |
| Ctrl+↑ / Ctrl+↓, Ctrl+PgUp / Ctrl+PgDn | editor | scroll without moving the cursor |
| Enter, Shift+Enter | editor | new line with indentation (see Behavior) |
| Ctrl+Enter / Ctrl+Shift+Enter | editor | insert a line after / before the current one |
| Tab / Shift+Tab | editor | indent / unindent at the cursor, or the selected lines |
| Backspace | editor | after a space: unindent; between an empty pair: delete both; otherwise delete one character |
| Insert | editor | toggle overwrite mode (`[Over]` in the status bar, block cursor instead of the thin line) |
| Ctrl+Shift+K | editor | delete the selection, or the line |
| Ctrl+Shift+D | editor | duplicate the selection, or the line |
| Ctrl+Shift+↑ / ↓ | editor | move the selected lines up / down |
| Ctrl+Alt+↑ / ↓ | editor | copy the selected lines up / down |
| Ctrl+J | editor | join lines |
| Ctrl+/ | editor | toggle comments on the selected lines |
| Ctrl+E | editor | go to the matching bracket |
| Ctrl+Space | editor | code completion (legacy terminals send it as Ctrl+@, which works too) |
| ↑ ↓ PgUp PgDn, Ctrl+N / Ctrl+P | completion popup | choose an item (↑ ↓ and Ctrl+N/P wrap around) |
| Enter, Tab / Escape, Shift+Tab | completion popup | insert the item / close the popup |
| ↑ ↓ PgUp PgDn Home End | output | select a line |
| ↑ ↓ PgUp PgDn Home End, Enter | build popup | choose a step, run it |
| Tab / Shift+Tab | build popup | next / previous field (steps, build arguments, run arguments) |
| Enter / Escape | build popup fields | keep the arguments / restore them and close |
| Enter | output | open the selected error location, or send the input line |
| typing, Ctrl+D | output | input for a running program; Ctrl+D closes its stdin |
| Enter | find panel | find next (find field) / replace and select the next match (replace field) |
| Alt+Enter | find panel | replace all |
| Tab | find panel | switch between the find and replace fields |
| Alt+W / Alt+C / Alt+R / Alt+A | find panel | toggle whole word / match case / regular expression / wrap around |
| Alt+H | find panel | show or hide the replace field |
| Enter | search form | search (search and directory fields) |
| Tab, ↑ ↓ | search form | next field; pick from the field's history |
| Alt+W / Alt+C / Alt+R / Alt+S / Alt+U | search form | toggle whole word / match case / regular expression / subdirectories / auto switch |
| Alt+D | search form | directory of the open file |
| ↑ ↓ PgUp PgDn Home End, ← → | search results | move; collapse / expand a file |
| Enter | search results | open the result (or collapse/expand a file) |
| Escape / Alt+N | search results | cancel the running search / new search |

## Behavior

- **Text storage:** a balanced rope; edits cost O(log n) regardless of file size.
- **Unicode:** the cursor moves by grapheme cluster; wide characters and emoji
  are measured with the same method libvaxis uses to draw them. Control
  characters are shown as `^M`, invalid UTF-8 bytes as `<FF>`, and the file's
  bytes are kept unchanged.
- **Line endings:** LF and CRLF files are detected and preserved; new lines use
  the file's style.
- **Indentation:** tabs or 4-space units, detected from the file (Makefiles
  always use tabs). Tab inserts one unit wherever the cursor is; Enter keeps
  the indentation before the cursor rounded down to whole units, adds one
  after a line ending in `{` or `(`, and Enter between `{}` or `()` puts the
  closing bracket on its own line.
- **Code completion:** the items come from the language server. The popup
  opens as a word (of at least the prefix length set in the options) or a
  `.` is typed outside strings and comments, and
  closes on a character that ends a word, on keys without text and on
  Ctrl with a letter; Ctrl+Space opens it by hand. Items are filtered as
  the word grows (asking the server again when it said its list was
  incomplete): with fuzzy completion, each typed character must follow in
  order, separated only by letters, digits and `_`, case ignored; at the
  start of the item, or anywhere after a `.`. Without it, the item must
  start with the word, where each later character may also start a later
  part of a camelCase or snake_case name; case sensitive completion makes
  the case count there. Items that continue the word come first, then
  alphabetical order with numbers compared by value. The first item
  starting with the word is selected; the popup closes when it equals the
  word. A function is inserted with `()`, the cursor between them unless
  it takes no parameters, or by name alone before a `(`. Other items use
  the server's text: a snippet is inserted with its first placeholder
  selected, and edits the server adds elsewhere (such as an `#include`)
  are made in the same undo step.
- **Brackets and quotes:** typing `(`, `[`, `{`, `"` or `'` adds the closing
  character after the cursor, except inside strings and comments, before a
  letter or digit, after a backslash in a string, and when the typed bracket
  balances a stray closing one. The closing character typed right after is
  stepped over, as is a closing bracket or quote already in front of the
  cursor when it matches. Backspace between an empty pair deletes both.
  Brackets are counted outside strings and comments: parentheses within the
  enclosing `{}`/`[]` block, other brackets in the whole file (in the line
  for files of 5000 lines or more). Plain text files treat only `"` as a
  string delimiter.
- **Overwrite mode:** Insert toggles it; typed text replaces the character
  under the cursor, but not the line break, and the cursor is a block.
- **Selection and clipboard:** typing, Enter, paste, Backspace and Delete
  replace the selection; Left/Right on a selection go to its start/end;
  words are delimited as in Qt. Copies are kept in zedit and also sent to the
  terminal's clipboard with OSC 52, so they can be pasted in other programs
  where the terminal allows it. Text copied elsewhere is pasted with the
  terminal's own paste key (bracketed paste), verbatim (no auto-indent).
- **Undo:** follows QTextDocument. Every command is one step and undo returns
  the cursor to where the command started. Consecutive typing, Backspace or
  Delete merge into one step while they stay contiguous; a new line, another
  kind of edit, or saving starts a new step. Undoing back to the saved state
  clears the modified mark.
- **Line commands and brackets:** Ctrl+E ignores brackets in strings and
  comments. Ctrl+/ puts Zig comments after the indentation with a space and
  C/C++ comments at column 0.
- **Saving:** atomic (temporary file, sync, rename) with the original
  permissions and owner. Symlinks are followed and the target is written.
  Files with several hard links, files whose owner cannot be reproduced, and
  files in read-only directories are overwritten in place instead. Ctrl+S on
  an unmodified file does nothing.
- **Menus:** the bar on the top row has File, Edit, Find, View, Tools, Build
  and Help, with each item's key on its right. Items that cannot run are
  shown dimmed and skipped: Undo and Redo without history, Navigate
  Backward and Forward at the ends of the history, the folder items with
  no folder open, the build items for an untitled file and Stop Action
  while nothing runs. Hide SideBar and the shown output window are checked.
  Running an editing item works as its key does in the editor.
- **Options:** View > Options has these pages. General: reload or close
  files without unsaved changes when another program changes or deletes
  them, without asking, and file type icons in the folder view (off by
  default; they need a Nerd Font in the terminal, which zedit cannot
  detect). Editor: which of `{}`, `()`, `[]`, `''` and `""`
  are paired automatically, automatic indentation (off, Enter inserts a
  plain line break), fuzzy and case sensitive code completion, the
  completion prefix length, and line numbers. Color Style: the color
  scheme (see Color schemes). Build: whether the output is
  cleared before each command. Language Servers: whether diagnostics are
  shown. Keyboard: every command with its keys,
  written as `Ctrl+Shift+B` and separated by `;` (up to four); changed keys
  are bold, a key another command has is reported, Reset restores the
  selected command's keys and Reset All all of them. OK and Apply take
  effect at once; Cancel and Escape drop the changes.
- **Remembered settings:** the options, the find panel's and File
  Search's check boxes and each project's build and run arguments and
  optimize mode (by the folder of its `build.zig`) are kept in `$XDG_CONFIG_HOME/zedit/
  settings.json` (else `~/.config/zedit/settings.json`), written when the
  options are applied and when zedit quits. A file that cannot be read is
  reported and the defaults used.
- **Folders:** zedit starts with no folder open. File > Open Folder adds a
  folder through a popup, starting in the home folder and then in the
  parent of the folder added last; a folder already open is not added
  again. Each folder is a top row, expanded when added. Close Folder closes
  the folder of the selected row; Close All Folders closes all of them.
  Folders given on the command line are added and files opened.
- **Folder view:** shows hidden files; symlinks to folders behave as
  folders; names are escaped before they reach the terminal. Opened folders
  are watched, so files created, deleted or renamed by other programs show
  up; expanded folders and the selection are kept.
- **Files changed on disk:** open files are watched. When another program
  changes one, zedit asks "This file has been modified on the drive. Do you
  want to reload the file from disk?" with Yes, Yes to All (also Enter) and
  No; a change that leaves the contents as zedit last loaded or saved them
  (such as zedit's own save) is not asked about. Reloading edits only what
  differs, as one undo step, and keeps the cursor and scroll position. When
  an open file is deleted, zedit asks "Do you want to close the editor?" with
  Yes, Yes to All and No (also Enter); closing a file with unsaved changes
  still asks about saving them.
- **Layout:** the menu bar is on top; the folder view takes the rest of the
  height on the left; the find panel (while open) and the output panel sit
  under the editor.
- **Tabs:** opening a file that is already open switches to its tab; other
  files open in a new tab at the end. A tab shows the file name with ` *`
  while it has unsaved changes; tabs that do not fit scroll, marked with `<`
  and `>`. Closing a file with unsaved changes, or quitting, asks "Save
  changes to ...?" with Save (S, Y or Enter), No (N) and Cancel (C or
  Escape). Closing a tab selects the one to its right, or else the one to its
  left.
- **Navigation history:** positions (file, cursor and scroll) are added when
  switching or closing tabs, before Ctrl+L jumps to another line, and as the
  cursor moves: the position at one cursor change is added at the next change
  that lands on a different line, so ordinary moves are recorded too. The same
  position twice in a row is kept once, and the history keeps under 100
  positions. Going back or forward reopens closed files; a position whose
  file can no longer be opened is dropped when going back. Positions are
  clamped if the file got shorter.
- **Go to line:** Ctrl+L opens Quick Open with `:` and a line number after
  it; Enter puts the cursor at the start of that line and centers it (the
  last line stays at the bottom of the view), and an invalid number leaves
  the popup open.
- **Go to file:** Ctrl+P opens Quick Open with the file filter. It lists the
  open files (marked `*`, sorted), then the files found in the open file's
  folder and then the open folders (marked `f`): in each folder entries go by
  name ignoring case, folders are entered as they come, hidden entries are
  skipped, and only files with known suffixes are listed, up to 100000. The
  input is matched anywhere in the path, ignoring case; under three
  characters only the open files are searched. The first row whose name
  starts with the input is selected, else the first row; ↑ and ↓ wrap. A
  path to an existing file that matches nothing becomes a row. Typing `:`
  first switches to go to line, and removing it switches back.
- **Quick Open Symbol:** Ctrl+Shift+O (Tools > Quick Open Symbol) opens
  Quick Open with `@`, listing the open file's symbols from the language
  server as a tree, unfolded. A row is shown if its name contains the
  input, ignoring case, and its parent row is shown. As the input changes,
  the first top-level row whose name starts with it is selected and the
  editor goes there; otherwise the first row is selected and the cursor
  stays. ↑ and ↓ wrap and take the editor along. Enter on a row with
  visible children folds or unfolds it, on any other row goes there and
  closes; Escape closes and leaves the cursor where it is. Without a
  language server the list says "not found symbol".
- **Go to definition:** F2 or Ctrl+Shift+J (Edit > Go to Definition) asks
  the language server where the name under the cursor is defined and opens
  the first place it gives, centered; the jump is added to the navigation
  history, so Alt+← comes back.
- **Signature help:** when an edit leaves `(` or `,` before the cursor, the
  language server is asked for the signature; the first signature and its
  documentation (up to ten lines) show under the cursor until the next key.
- **Diagnostics:** off by default; View > Options > Language Servers >
  "Show diagnostics from language servers" turns them on. Each line the
  server reports gets a `●` next to its number, colored as an error or a
  warning (an error wins on a line with both), and with the cursor on that
  line its message shows in the status bar. The marks move with inserted
  and deleted lines until the server sends new ones; turning the option
  off removes them. ZLS reports syntax errors; clangd reports errors and
  warnings as the compiler would.
- **Path popups** (Open File, Open Folder, New File, Save As): under the
  path, the popup lists the entries of the folder it is in whose names
  start with what follows the last `/`: `..` first, then folders, then
  files (folders only for Open Folder), sorted ignoring case; hidden
  entries show once a `.` is typed. ↑ ↓ PgUp PgDn choose an entry (↑ from
  the first returns to the path); Enter on a folder goes into it, on a
  file takes its path and accepts; Enter with no entry chosen accepts the
  path as typed.
- **Open File:** a popup asks for the path, starting where the last opened
  file was, or else as Open Folder does.
- **New File and Save As:** a popup asks for the path. New File starts in the
  open file's folder (else the first open folder, else the home folder),
  creates missing folders, creates the empty file and opens it. Save As starts with the file's path and needs an existing folder;
  saving under the same name does nothing. Replacing an existing file asks
  first (New File: Yes, No, Abort; Save As: Yes, No). A file open in another
  tab cannot be the target.
- **Find and replace:** whole word, match case and wrap around are on by
  default, regular expression off. Matches stay within a line and are
  underlined while the panel is open. Find Next searches from the end of the
  selection and Find Previous from its start. Replace replaces the match at
  the selection and selects the next one. Replace All wraps around to where it
  started and is undone in one step. Without match case, Unicode case folding
  is used. With whole word, a match must not have a letter or digit right next
  to it; the underlining also counts `_` as part of a word. Regular
  expressions use PCRE2 syntax as in Qt (`\d`, `\w`, `\b` are ASCII; groups,
  lookaround, backreferences and `\1`..`\99` in the replacement work).
- **File Search:** whole word, match case and regular expression are off by
  default, subdirectories and auto switch on; the directory starts at the
  home folder and auto switch moves it to the open file's folder. All open
  files are saved before searching. The search runs in the background: in
  each folder the files matching the filter come first, then the subfolders,
  sorted by name; hidden entries, links to files and files that look binary
  are skipped. Results are grouped by file; Enter opens one at the match,
  centered. Plain-text whole word uses the find panel's rule; a regular
  expression with whole word becomes `\b...\b`.
- **Building:** the output is cleared before each command. Build and Test
  refuse to start while a command runs; Build and Run stops it first.
  `zig build` runs in the open file's folder (it finds `build.zig` there
  or in a folder above), without blocking the editor; an untitled file has
  no build. The open file is saved first. stdout and stderr share one pipe, so
  their order is kept; ANSI escape sequences are removed and carriage returns
  behave as in a terminal. Compiler locations (`file:line:col: error:`) can be
  opened from the output. A running program can read typed input. Stopping
  sends SIGINT, then SIGTERM after 200 ms, then SIGKILL after another 100 ms,
  to the whole process group so programs started by `zig build run` stop too.
- **Build steps and arguments:** Build > Build Configuration lists the
  steps of the project's build (`zig build -l`, with the build arguments) with their descriptions;
  the default step, or the step run last, is selected. Enter runs the step
  like the build keys do, except that it does not stop a running command.
  Build arguments (such as `-Dtarget=x86_64-windows`) are added to every
  `zig build`; run arguments are passed to the program after `--` when the
  step is `run`, including Ctrl+R. Arguments are split at spaces, double
  quotes group, and three double quotes in a row stand for one.
- **Optimize mode:** Build > Optimize picks Debug, Release Safe, Release
  Fast or Release Small for the current file's project; a release mode
  adds `-Doptimize=safe`, `fast` or `small` to every `zig build`. Debug
  adds nothing, so a `build.zig` without `standardOptimizeOption` still
  builds.
- **Backups:** Backup > Take Backup writes the project folder (the open
  folder holding the current file, or else the one selected in the folder
  view) to `~/backups/<yyyy-MM-dd_hh-mm>/<folder>.tar.gz`, in local time,
  without asking; a second backup in the same minute gets `-2`, `-3` and
  so on. It runs in the background and the output reports the archive's
  path, what went in and what was left out; files that cannot be read are
  listed and left out. Links are stored as links, and the backups folder
  is never put into its own archive. What to leave out is listed in
  `.backupignore` in the project folder, one pattern per line as in
  `.gitignore`: `#` starts a comment, a trailing `/` matches folders, a
  pattern with a `/` at its start or inside is matched from the project
  folder and any other against names at every depth, and `*`, `?` and
  `**` are wildcards (`!` is not supported). Backup > Backup Options opens
  the file, writing it first when there is none with suggestions found in
  the folder: what a build or a tool makes again, such as `.zig-cache/`,
  `zig-out/` and `zig-pkg/`, `node_modules/`, Cargo's `target/`, Python
  caches and environments, object files and editors' swap files. `.git` is
  kept. Without the file, Take Backup leaves out the same suggestions.
- **Dialogs and message boxes** open in the middle of the screen.
- **Syntax highlighting:** from the language server's semantic tokens. A
  server starts when the first file of its language is opened, in the open
  folder that holds that file or else in the file's folder; open files are kept in sync with it as they are
  edited, saved and closed. Until new tokens arrive, the colors move along
  with the edits. A server that is missing or exits is reported in the
  output, and its files are shown without colors. What gets colored is what
  the server reports: ZLS colors keywords, types, builtins, numbers,
  strings and comments; clangd colors names (types, functions, macros) and
  code disabled by the preprocessor.
- **Colors:** truecolor, 16-color or none (`NO_COLOR`), chosen from what the
  terminal reports.
- **Color schemes:** with 24-bit color, the editor's colors come from a
  color scheme, picked in View > Options > Color Style: zedit's
  `terminal` (the default: the default scheme's hues as mid-tones, on the
  terminal's own background) or one of the 23 schemes that come with the
  original IDE, as JSON with the same style names (`Text`, `Extra` for the
  line numbers, `Selection`, `Keyword`, `DataType`, `Function`,
  `FuncDecl`, `BuiltinFunc`, `Predeclared`, `Decimal`, `String`,
  `Comment`, `Symbol` and the rest), each with `foreground`,
  `background`, `bold` and `italic`. Colors are written `#RRGGBB` (also
  `#RGB`, `#AARRGGBB` or an SVG color name). A style without colors takes
  the text's; a missing style gets the default colors. Selected text is
  drawn in the selection's colors (white text without a `foreground`).
  Edit, on the same page, opens the picked scheme's file in the editor:
  a built-in scheme is first copied to `$XDG_CONFIG_HOME/zedit/themes/`
  (else `~/.config/zedit/themes/`), and that copy is used from then on.
  Saving the file applies it at once; a file that cannot be read is
  reported in the output and the colors stay as they were. Other JSON
  files in that folder are listed as schemes too. Without 24-bit color the
  terminal's palette is used and the page says so.
- **Terminal keys:** keys with Ctrl+Shift+letter, Ctrl+Tab and Ctrl+H need a
  terminal with the kitty keyboard protocol; other terminals send them as
  Ctrl+letter, Tab and Backspace.
- **Mouse:** a press on a panel focuses it and acts at once. In the
  editor a click places the cursor (Shift+click extends the selection),
  a double click selects a word and a triple click the line with its line
  ending; dragging extends by characters, words or lines, and a press on
  the line numbers selects lines. Ctrl+click goes to the definition and
  the wheel scrolls three lines (Alt+wheel scrolls sideways). Tabs switch
  on a click and close on a middle click. Dragging a panel's border
  resizes it. Menus, popups, dialogs, check boxes and lists take clicks;
  a popup closes on a press outside it. To select text with the
  terminal's own selection, hold Shift.
- **Context menus:** the right button, Shift+F10 or the Menu key opens one
  in the folder view (open, new file or folder, rename, move to the trash
  or delete, copy, paste, copy path, reload and close a folder), in the
  editor (cut, copy, paste, the Advanced and Goto submenus, comment, go to
  definition) and on a tab (close this, others, left, right, all, the
  same or other folders' files, copy the path). Delete and Move To Trash
  ask first; Move To Trash appears when there is a trash folder.

## Differences from LiteIDE

- **Keys:** F8 stops the running command (there is no default key for Stop
  there). Alt+. and Alt+, also switch tabs, Alt+1 and Alt+2 switch the bottom
  panel, and Alt+2 then Alt+N reaches the File Search form, for terminals
  that cannot send Ctrl+Tab or Ctrl+Shift+F.
- **Editing:** Ctrl+Shift+Enter on the first line inserts an empty line above
  instead of below.
- **Menus:** there are no Recent and Debug menus, and no items for windows,
  projects, printing, folding, case conversion, tab conversion, the Edit >
  Settings submenu, Quick Open's other modes, references, rename,
  formatting or imports. Close Folder is also in the File menu. A letter selects items by
  their first letter instead of an underlined one. Escape in a menu
  leaves the menu bar instead of keeping its title selected.
- **Folders:** zedit starts empty instead of restoring the last session's
  folders and files.
- **Untitled files:** zedit starts with an empty untitled tab, which the first
  opened file replaces. Ctrl+S on an untitled file, and "Save" for one while
  closing or quitting, asks for a name.
- **Dialogs:** New File, Open File, Open Folder and Save As ask for a path
  in a popup with a list of the folder's entries instead of a file dialog;
  Open File opens one file at a time. With no file open, New File starts in the first open folder
  instead of the home folder. There are no file templates.
- **Options:** only the options above are there; fonts, tab widths
  per file type, sessions and the other plugins' pages are not. The
  Keyboard page has no import, export or "hide standard commands", and the
  keys of panel-local actions (such as the find panel's Alt keys) cannot be
  changed.
- **Building:** the build popup takes the place of the Build Configuration
  dialog and lists the steps from the project's `build.zig` instead of a
  build definition file; only the build and run arguments and the
  optimize mode can be configured.
- **Find and replace:** a regular expression's empty matches are skipped
  instead of keeping Find Next in place and making Replace All run forever.
- **File Search:** the filter list starts with `*.zig;*.zon` instead of
  `*.go`. Invalid expressions are reported instead of finding nothing. To
  avoid hangs, folders reached again through links are not searched twice,
  empty matches are skipped and the search stops after 200000 results.
- **Quick Open:** the filter applies as you type, without a 300 ms delay. The
  file filter also lists `.zig` and `.zon` files and leaves out database
  files; folders reached again through links are not listed twice; a row
  added for an existing path is selected. The `~`, `>` and `?` filters are
  not there. The symbol filter's list comes from the language server's
  document symbols, for any language with a server, instead of Go's AST.
- **Navigation history:** code folding state is not kept (zedit has no
  folding).
- **Brackets and quotes:** the closing character a pair inserted is stepped
  over only by the very next key, instead of also after Enter, Tab,
  Backspace or paste (where a `)` typed later could skip an unrelated
  character). Zig files get the same rules as C and C++.
- **Overwrite mode:** each key typed in overwrite mode is one undo step
  instead of two (the removed character and the typed one).
- **Language server features:** F2 and Ctrl+Shift+J go to the language
  server's definition (they are Go's Jump to Declaration keys; the gopls
  item has no keys). Diagnostic marks are drawn next to the line numbers
  and their message in the status bar, instead of a navigation strip
  beside the scroll bar with tooltips. The signature tip stays until the
  next key, without a time limit, and is shown only in the editor that
  asked for it. There is no hover information.
- **Code completion:** items come from the language server instead of the
  word and API lists; whether a function takes parameters comes from the
  server's item.
- **Syntax highlighting:** colors come from language servers instead of
  Kate syntax definitions, so a language has no colors without its server.
  Function and method names where they are used get the `Function` style.
- **Color schemes:** the schemes are JSON instead of XML, edited copies
  live in the user's configuration folder instead of the program's, and a
  saved scheme applies at once. `terminal` is the default instead of
  `default`. Edit also applies the other changes made in the dialog and
  closes it. `CurrentLine`, `MatchBrackets`, `IndentLine`,
  `VisualWhitespace`, `RegionMarker` and `Error` are kept but not used,
  as zedit draws none of those; a missing `Extra` background is the
  text's instead of the window's.
- **Mouse:** selected text cannot be dragged to move it, the middle button
  does not paste the primary selection, Ctrl+wheel does not zoom, and
  dragging past the editor's edge scrolls as the mouse moves rather than
  on a timer. Ctrl does not underline the word under the pointer.
- **Folder view:** there are no Open in New Window, file wizard, Open
  With, Explore, Shell or Terminal items. Copy and Paste use zedit's own
  file clipboard instead of the system's, so they do not reach other
  programs.
- **Watching files:** paths are checked every half second rather than
  reported by the system.
- **Backup menu:** an addition; it has no counterpart.

## Roadmap

- [x] `zig build` / `run` / `test` from the editor, with jump-to-error
- [x] Choosing other build steps (`zig build -l`) and build options
- [x] Multiple open files (tabs)
- [x] Undo / redo
- [x] Selection, copy, cut, paste
- [x] Find and replace in the file
- [x] Search in files
- [x] Highlighting from language servers (ZLS, clangd)
- [x] Code completion from language servers
- [x] Language servers: diagnostics, go to definition, symbols, signature help
- [x] Refresh the folder view; detect files changed on disk
- [x] Save As / new file
- [x] Menu bar; opening several folders
- [x] Settings and keys in View > Options (no configuration files to edit)
- [x] Color schemes, editable in the editor
