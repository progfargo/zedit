# zedit

A terminal IDE for Zig, modeled on [LiteIDE](https://github.com/visualfc/liteide):
a file tree, an editor and an output panel in one terminal window.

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
| Ctrl+B / Ctrl+R / Ctrl+T | anywhere | `zig build` / `zig build run` / `zig build test` |
| F8 | anywhere | stop the running build (press again to kill) |
| F4 / Shift+F4 | anywhere | jump to the next / previous error or warning |
| Ctrl+S | anywhere | save |
| Ctrl+Q | anywhere | quit (press twice if there are unsaved changes) |
| ↑ ↓ PgUp PgDn Home End | file tree | move the selection |
| Enter | file tree | open a file, or expand/collapse a folder |
| → ← | file tree | expand / collapse; ← on a file selects its folder |
| arrows, Home, End, PgUp, PgDn | editor | move the cursor |
| Enter | editor | new line, keeping the indentation |
| Tab | editor | indent (tab or spaces, matching the file) |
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
- **Indentation:** Tab inserts a tab or spaces to the next tab stop, detected
  from the file. Makefiles always use tabs.
- **Paste:** bracketed paste inserts text verbatim (no auto-indent).
- **Saving:** atomic (temporary file, sync, rename) with the original
  permissions and owner. Symlinks are followed and the target is written.
  Files with several hard links, files whose owner cannot be reproduced, and
  files in read-only directories are overwritten in place instead.
- **File tree:** shows hidden files; symlinks to folders behave as folders;
  names are escaped before they reach the terminal.
- **Building:** `zig build` runs in the folder zedit was opened on, without
  blocking the editor. The open file is saved first. stdout and stderr share
  one pipe, so their order is kept; ANSI escape sequences are removed and
  carriage returns behave like in a terminal. Compiler locations
  (`file:line:col: error:`) can be opened from the output. A running program
  can read typed input. Stopping signals the whole process group, so programs
  started by `zig build run` stop too.
- **Colors:** truecolor, 16-color or none (`NO_COLOR`), chosen from what the
  terminal reports.

## Roadmap

- [x] `zig build` / `run` / `test` from the editor, with jump-to-error
- [ ] Choosing other build steps (`zig build -l`) and build options
- [ ] Multiple open files (tabs)
- [ ] Undo / redo
- [ ] Selection, copy, cut
- [ ] Syntax highlighting
- [ ] Search in file and in project
- [ ] ZLS: diagnostics, completion, go to definition, outline
- [ ] Refresh the file tree; detect files changed on disk
- [ ] Save As / new file
