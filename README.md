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
| Ctrl+B, F7 | anywhere | `zig build` |
| Ctrl+R, Ctrl+F7 | anywhere | `zig build run`; a running command is stopped first |
| Ctrl+T | anywhere | `zig build test` |
| F8 | anywhere | stop the running command (LiteIDE has no default key for Stop) |
| F4 / Shift+F4 | anywhere | jump to the next / previous error or warning |
| Ctrl+S | anywhere | save |
| Ctrl+Q | anywhere | quit (press twice if there are unsaved changes) |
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
- **Layout:** as in LiteIDE, the file tree takes the full height on the left
  and the output panel sits under the editor.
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
- [ ] Multiple open files (tabs)
- [x] Undo / redo
- [x] Selection, copy, cut, paste
- [x] Syntax highlighting (Zig, C, C++)
- [ ] Search in file and in project
- [ ] ZLS: diagnostics, completion, go to definition, outline
- [ ] Refresh the file tree; detect files changed on disk
- [ ] Save As / new file
