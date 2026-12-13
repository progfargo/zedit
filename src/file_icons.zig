//! Nerd Font icons for the folder view, by file name and extension. The
//! code points are those of Nerd Fonts 3 (the Seti, custom and Devicons
//! sets); without such a font the terminal shows its replacement glyph.

const std = @import("std");

pub const folder = "\u{e5ff}"; // custom-folder
pub const folder_open = "\u{e5fe}"; // custom-folder_open
pub const file = "\u{e612}"; // custom-default

const Entry = struct { []const u8, []const u8 };

/// Whole names, compared exactly.
const names = std.StaticStringMap([]const u8).initComptime([_]Entry{
    .{ "Makefile", "\u{e673}" }, // seti-makefile
    .{ "makefile", "\u{e673}" },
    .{ "GNUmakefile", "\u{e673}" },
    .{ "Dockerfile", "\u{e650}" }, // seti-docker
    .{ "LICENSE", "\u{e60a}" }, // seti-license
    .{ "LICENSE.md", "\u{e60a}" },
    .{ "LICENSE.txt", "\u{e60a}" },
    .{ "COPYING", "\u{e60a}" },
    .{ ".gitignore", "\u{e65d}" }, // seti-git_ignore
    .{ ".gitattributes", "\u{e65d}" },
    .{ "CMakeLists.txt", "\u{e794}" }, // dev-cmake
});

/// Extensions after the last '.', compared ignoring ASCII case.
const extensions = std.StaticStringMap([]const u8).initComptime([_]Entry{
    .{ "zig", "\u{e6a9}" }, // seti-zig
    .{ "zon", "\u{e6a9}" },
    .{ "c", "\u{e61e}" }, // custom-c
    .{ "h", "\u{e61e}" },
    .{ "cpp", "\u{e61d}" }, // custom-cpp
    .{ "cc", "\u{e61d}" },
    .{ "cxx", "\u{e61d}" },
    .{ "c++", "\u{e61d}" },
    .{ "hpp", "\u{e61d}" },
    .{ "hh", "\u{e61d}" },
    .{ "hxx", "\u{e61d}" },
    .{ "s", "\u{e6ab}" }, // custom-asm
    .{ "asm", "\u{e6ab}" },
    .{ "go", "\u{e627}" }, // seti-go
    .{ "rs", "\u{e68b}" }, // seti-rust
    .{ "py", "\u{e606}" }, // seti-python
    .{ "js", "\u{e60c}" }, // seti-javascript
    .{ "mjs", "\u{e60c}" },
    .{ "cjs", "\u{e60c}" },
    .{ "ts", "\u{e628}" }, // seti-typescript
    .{ "html", "\u{e60e}" }, // seti-html
    .{ "htm", "\u{e60e}" },
    .{ "css", "\u{e614}" }, // seti-css
    .{ "json", "\u{e60b}" }, // Seti's braces, also its Less icon
    .{ "md", "\u{e609}" }, // seti-markdown
    .{ "markdown", "\u{e609}" },
    .{ "txt", "\u{e64e}" }, // seti-text
    .{ "toml", "\u{e6b2}" }, // custom-toml
    .{ "yml", "\u{e6a8}" }, // seti-yml
    .{ "yaml", "\u{e6a8}" },
    .{ "xml", "\u{e619}" }, // seti-xml
    .{ "ini", "\u{e615}" }, // seti-config
    .{ "cfg", "\u{e615}" },
    .{ "conf", "\u{e615}" },
    .{ "sh", "\u{e691}" }, // seti-shell
    .{ "bash", "\u{e691}" },
    .{ "zsh", "\u{e691}" },
    .{ "fish", "\u{e691}" },
    .{ "ps1", "\u{e683}" }, // seti-powershell
    .{ "mk", "\u{e673}" }, // seti-makefile
    .{ "lua", "\u{e620}" }, // seti-lua
    .{ "java", "\u{e66d}" }, // seti-java
    .{ "kt", "\u{e634}" }, // seti-kotlin
    .{ "kts", "\u{e634}" },
    .{ "cs", "\u{e648}" }, // seti-c_sharp
    .{ "fs", "\u{e65a}" }, // seti-f_sharp
    .{ "fsx", "\u{e65a}" },
    .{ "swift", "\u{e699}" }, // seti-swift
    .{ "rb", "\u{e605}" }, // seti-ruby
    .{ "php", "\u{e608}" }, // seti-php
    .{ "hs", "\u{e61f}" }, // seti-haskell
    .{ "ml", "\u{e67a}" }, // seti-ocaml
    .{ "mli", "\u{e67a}" },
    .{ "clj", "\u{e642}" }, // seti-clojure
    .{ "cljs", "\u{e642}" },
    .{ "ex", "\u{e62d}" }, // seti-elixir
    .{ "exs", "\u{e62d}" },
    .{ "elm", "\u{e62c}" }, // seti-elm
    .{ "cr", "\u{e62f}" }, // seti-crystal
    .{ "nim", "\u{e677}" }, // seti-nim
    .{ "d", "\u{e651}" }, // seti-d
    .{ "dart", "\u{e64c}" }, // seti-dart
    .{ "scala", "\u{e68e}" }, // seti-scala
    .{ "jl", "\u{e624}" }, // seti-julia
    .{ "pl", "\u{e67e}" }, // seti-perl
    .{ "pm", "\u{e67e}" },
    .{ "r", "\u{e68a}" }, // seti-r
    .{ "tex", "\u{e69b}" }, // seti-tex
    .{ "vim", "\u{e62b}" }, // custom-vim
    .{ "el", "\u{e632}" }, // custom-emacs
    .{ "svelte", "\u{e697}" }, // seti-svelte
    .{ "vue", "\u{e6a0}" }, // seti-vue
    .{ "tf", "\u{e69a}" }, // seti-terraform
    .{ "gradle", "\u{e660}" }, // seti-gradle
    .{ "wasm", "\u{e6a1}" }, // seti-wasm
    .{ "wat", "\u{e6a2}" }, // seti-wat
    .{ "csv", "\u{e64a}" }, // seti-csv
    .{ "db", "\u{e64d}" }, // seti-db
    .{ "sqlite", "\u{e64d}" },
    .{ "lock", "\u{e672}" }, // seti-lock
    .{ "pdf", "\u{e67d}" }, // seti-pdf
    .{ "svg", "\u{e698}" }, // seti-svg
    .{ "png", "\u{e60d}" }, // seti-image
    .{ "jpg", "\u{e60d}" },
    .{ "jpeg", "\u{e60d}" },
    .{ "gif", "\u{e60d}" },
    .{ "bmp", "\u{e60d}" },
    .{ "webp", "\u{e60d}" },
    .{ "ico", "\u{e623}" }, // seti-favicon
    .{ "ttf", "\u{e659}" }, // seti-font
    .{ "otf", "\u{e659}" },
    .{ "woff", "\u{e659}" },
    .{ "woff2", "\u{e659}" },
    .{ "mp3", "\u{e638}" }, // seti-audio
    .{ "wav", "\u{e638}" },
    .{ "flac", "\u{e638}" },
    .{ "ogg", "\u{e638}" },
    .{ "mp4", "\u{e69f}" }, // seti-video
    .{ "mkv", "\u{e69f}" },
    .{ "webm", "\u{e69f}" },
    .{ "mov", "\u{e69f}" },
    .{ "zip", "\u{e6aa}" }, // seti-zip
    .{ "tar", "\u{e6aa}" },
    .{ "gz", "\u{e6aa}" },
    .{ "tgz", "\u{e6aa}" },
    .{ "xz", "\u{e6aa}" },
    .{ "bz2", "\u{e6aa}" },
    .{ "zst", "\u{e6aa}" },
    .{ "7z", "\u{e6aa}" },
});

/// The icon of a file named `name`.
pub fn forFile(name: []const u8) []const u8 {
    if (names.get(name)) |icon| return icon;
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return file;
    // ".profile" has no extension.
    if (dot == 0) return file;
    const extension = name[dot + 1 ..];
    var lower: [16]u8 = undefined;
    if (extension.len == 0 or extension.len > lower.len) return file;
    return extensions.get(std.ascii.lowerString(&lower, extension)) orelse file;
}

test forFile {
    const testing = std.testing;
    try testing.expectEqualStrings("\u{e6a9}", forFile("build.zig"));
    try testing.expectEqualStrings("\u{e6a9}", forFile("build.zig.zon"));
    try testing.expectEqualStrings("\u{e61e}", forFile("MAIN.C"));
    try testing.expectEqualStrings("\u{e673}", forFile("Makefile"));
    try testing.expectEqualStrings("\u{e65d}", forFile(".gitignore"));
    try testing.expectEqualStrings(file, forFile(".profile"));
    try testing.expectEqualStrings(file, forFile("notes."));
    try testing.expectEqualStrings(file, forFile("README"));
    try testing.expectEqualStrings(file, forFile("x.averyveryverylongextension"));
}
