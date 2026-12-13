# zedit

A terminal IDE for Zig, modeled on [LiteIDE](https://github.com/visualfc/liteide):
a file tree, an editor and an output panel in one terminal window. Keys and
behavior follow LiteIDE's defaults wherever a terminal allows.

## Building

Requires **Zig 0.17.1**.

```sh
zig build              # builds zig-out/bin/zedit
zig build run          # opens the current folder
zig build run -- path  # opens another folder
zig build test         # runs the unit tests
```

The only dependency, [libvaxis](https://github.com/rockorager/libvaxis), is
downloaded by `zig build`.

## Keys

| Key | Where | Action |
|---|---|---|
| F6 | anywhere | move the focus to the next panel |
| Alt+0 | anywhere | hide / show the file tree (LiteIDE's Hide SideBar) |
| Ctrl+B, F7 | anywhere | `zig build` |
| Ctrl+R, Ctrl+F7 | anywhere | `zig build run`; a running command is stopped first |
| Ctrl+T | anywhere | `zig build test` |
| F8 | anywhere | stop the running command (LiteIDE has no default key for Stop) |
| F4 / Shift+F4 | anywhere | jump to the next / previous error or warning |
| Ctrl+S | anywhere | save (asks for a name if the file has none) |
| Ctrl+Shift+S | anywhere | save as (needs a terminal that tells it from Ctrl+S) |
| Ctrl+N | anywhere | new file |
| Ctrl+Q | anywhere | quit; asks about each file with unsaved changes (press twice while a build runs) |
| Alt+← / Alt+→ | anywhere | navigate backward / forward through the navigation history |
| Ctrl+W | anywhere | close the current file; asks first if it has unsaved changes |
| Ctrl+Tab, Alt+. / Ctrl+Shift+Tab, Alt+, | anywhere | next / previous tab (Ctrl+Tab needs a terminal that can send it) |
| Ctrl+L | anywhere | go to line (Quick Open with `:`; Enter goes, Escape closes) |
| Ctrl+F | anywhere | open the find panel with the selection or the word under the cursor |
| Ctrl+H | anywhere | open the find panel in replace mode (needs a terminal that tells Ctrl+H from Backspace) |
| F3, Ctrl+G / Shift+F3, Ctrl+Shift+G | anywhere | find next / previous |
| Escape | anywhere | close the find panel |
| Ctrl+Shift+F | anywhere | File Search form (needs a terminal that tells it from Ctrl+F; otherwise Alt+2, then Alt+N) |
| Alt+1 / Alt+2 | anywhere | show the Output / Search Result panel at the bottom |
| ↑ ↓ PgUp PgDn Home End | file tree | move the selection |
| Enter | file tree | open a file, or expand/collapse a folder |
| → ← | file tree | expand / collapse; ← on a file selects its folder |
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
| Backspace | editor | after a space: unindent; otherwise delete one character |
| Ctrl+Shift+K | editor | delete the selection, or the line |
| Ctrl+Shift+D | editor | duplicate the selection, or the line |
| Ctrl+Shift+↑ / ↓ | editor | move the selected lines up / down |
| Ctrl+Alt+↑ / ↓ | editor | copy the selected lines up / down |
| Ctrl+J | editor | join lines |
| Ctrl+/ | editor | toggle comments on the selected lines |
| Ctrl+E | editor | go to the matching bracket |
| ↑ ↓ PgUp PgDn Home End | output | select a line |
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
  always use tabs). As in LiteIDE, Tab inserts one unit wherever the cursor
  is; Enter keeps the indentation before the cursor rounded down to whole
  units, adds one after a line ending in `{` or `(`, and Enter between `{}`
  or `()` puts the closing bracket on its own line.
- **Selection and clipboard:** as in LiteIDE (Qt): typing, Enter, paste,
  Backspace and Delete replace the selection; Left/Right on a selection go to
  its start/end; words are delimited like in Qt. Copies are kept in zedit
  and also sent to the terminal's clipboard with OSC 52, so they can be
  pasted in other programs where the terminal allows it. Text copied
  elsewhere is pasted with the terminal's own paste key (bracketed paste).
- **Undo:** follows QTextDocument, which LiteIDE uses. Every command is one
  step and undo returns the cursor to where the command started. Consecutive
  typing, Backspace or Delete merge into one step while they stay contiguous;
  a new line, another kind of edit, or saving starts a new step. Undoing back
  to the saved state clears the modified mark.
- **Line commands and brackets:** follow LiteIDE's editor actions. Ctrl+E
  ignores brackets in strings and comments. Ctrl+/ puts Zig comments after
  the indentation with a space (as LiteIDE does for Go) and C/C++ comments at
  column 0. Ctrl+Shift+Enter on the first line inserts an empty line above
  (LiteIDE inserts below there). Keys with Ctrl+Shift+letter need a terminal
  with the kitty keyboard protocol; other terminals send them as Ctrl+letter.
- **Paste:** bracketed paste inserts text verbatim (no auto-indent).
- **Saving:** atomic (temporary file, sync, rename) with the original
  permissions and owner. Symlinks are followed and the target is written.
  Files with several hard links, files whose owner cannot be reproduced, and
  files in read-only directories are overwritten in place instead.
- **File tree:** shows hidden files; symlinks to folders behave as folders;
  names are escaped before they reach the terminal.
- **Layout:** as in LiteIDE, the file tree takes the full height on the left;
  the find panel (while open) and the output panel sit under the editor.
- **Go to line:** as in LiteIDE, Ctrl+L opens Quick Open with `:` and a
  line number after it; Enter puts the cursor at the start of that line and
  centers it (the last line stays at the bottom of the view), and an invalid
  number leaves the popup open. LiteIDE's other Quick Open filters (files,
  symbols) and its navigation history are not there yet.
- **Tabs:** follow LiteIDE's editor manager. Opening a file that is already
  open switches to its tab; other files open in a new tab at the end. A tab
  shows the file name with ` *` while it has unsaved changes; tabs that do
  not fit scroll, marked with `<` and `>`. Closing a file with unsaved
  changes, or quitting, asks "Save changes to ...?" with Save (S, Y or
  Enter), No (N) and Cancel (C or Escape). Closing a tab selects the one to
  its right, or else the one to its left. zedit starts with an empty
  untitled tab, which the first opened file replaces.
- **Navigation history:** follows LiteIDE's EditorManager. Positions (file,
  cursor and scroll) are added when switching or closing tabs, before Ctrl+L
  jumps to another line, and as the cursor moves: LiteIDE's editor
  remembers the position at one cursor change and adds it at the next one
  that lands on a different line, so ordinary moves are recorded too. The
  same position twice in a row is kept once, and the history keeps under
  100 positions. Going back or forward reopens closed files; a position
  whose file can no longer be opened is dropped when going back. Positions
  are clamped if the file got shorter.
- **New File and Save As:** a popup asks for the path where LiteIDE shows
  a dialog. New File starts in the open file's folder (LiteIDE: the home
  folder when no file is open; zedit uses the tree's folder), creates
  missing folders, creates the empty file and opens it. Save As starts with
  the file's path and needs an existing folder; saving under the same name
  does nothing, as in LiteIDE. Replacing an existing file asks first (New
  File: Yes, No, Abort; Save As: Yes, No). A file open in another tab
  cannot be the target. Ctrl+S on an unmodified file does nothing, as in
  LiteIDE; on an untitled file, and when "Save" is chosen for one while
  closing or quitting, it asks for a name. The file tree is read again
  after a file is created.
- **File Search:** follows LiteIDE's File Search in its Search Result
  window. The form's defaults are LiteIDE's (whole word, match case and
  regular expression off; subdirectories and auto switch on; the directory
  starts at the home folder and auto switch moves it to the open file's
  folder), except that the filter list starts with `*.zig;*.zon` instead of
  `*.go`. The open file is saved before searching, as LiteIDE saves all
  editors. The search runs in the background: in each folder the files
  matching the filter come first, then the subfolders, sorted by name;
  hidden entries, links to files and files that look binary are skipped.
  Results are grouped by file; Enter opens one at the match, centered.
  Plain-text whole word uses the find panel's rule; a regular expression
  with whole word becomes `\b...\b`. To avoid hangs, folders reached again
  through links are not searched twice, empty matches are skipped and the
  search stops after 200000 results. Invalid expressions are reported
  (LiteIDE silently finds nothing).
- **Find and replace:** follows LiteIDE's find panel. The options default to
  LiteIDE's: whole word, match case and wrap around on, regular expression
  off; they last for the session (LiteIDE saves them). Matches stay within a
  line and are underlined while the panel is open. Find Next searches from
  the end of the selection and Find Previous from its start. Replace replaces
  the match at the selection and selects the next one. Replace All wraps
  around to where it started and is undone in one step. Without match case,
  Unicode case folding is used. With whole word, a match must not have a
  letter or digit right next to it; the underlining also counts `_` as part
  of a word, as LiteIDE's does. Regular expressions use PCRE2 syntax as in
  Qt (`\d`, `\w`, `\b` are ASCII; groups, lookaround, backreferences and
  `\1`..`\99` in the replacement work). Unlike LiteIDE, a regular
  expression's empty matches are skipped (in LiteIDE they keep Find Next in
  place and make Replace All run forever).
- **Building:** the output is cleared before each command, as in LiteIDE.
  Build and Test refuse to start while a command runs; Build and Run stops it
  first. `zig build` runs in the folder zedit was opened on, without
  blocking the editor. The open file is saved first. stdout and stderr share
  one pipe, so their order is kept; ANSI escape sequences are removed and
  carriage returns behave like in a terminal. Compiler locations
  (`file:line:col: error:`) can be opened from the output. A running program
  can read typed input. Stopping follows LiteIDE: SIGINT, then SIGTERM after
  200 ms, then SIGKILL after another 100 ms, sent to the whole process group
  so programs started by `zig build run` stop too.
- **Syntax highlighting:** Zig, C and C++, with the categories and word lists
  of LiteIDE's Kate definitions (keywords, types, builtins, numbers, strings
  with escapes and format placeholders, comments with TODO/FIXME marks).
  C block comments spanning lines are tracked incrementally.
- **Colors:** truecolor, 16-color or none (`NO_COLOR`), chosen from what the
  terminal reports.

## Roadmap

- [x] `zig build` / `run` / `test` from the editor, with jump-to-error
- [ ] Choosing other build steps (`zig build -l`) and build options
- [x] Multiple open files (tabs)
- [x] Undo / redo
- [x] Selection, copy, cut, paste
- [x] Syntax highlighting (Zig, C, C++)
- [x] Find and replace in the file
- [x] Search in files (LiteIDE File Search)
- [ ] ZLS: diagnostics, completion, go to definition, outline
- [ ] Refresh the file tree; detect files changed on disk
- [x] Save As / new file
