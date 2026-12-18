//! Reference form (`<path> § <number> <title>`), and the lines that name a
//! section in it: references, which say a test verifies the section, and
//! citations, which only name it. Both are found by a plain line scan, the
//! way `rg` finds them.

const std = @import("std");

/// The section sign, U+00A7, as UTF-8.
pub const section_sign = "§";

/// A section address: the part of reference form after the path.
pub const Address = struct {
    /// The section sign as written: `§` or `%`.
    sign: []const u8,
    number: []const u8,
    title: []const u8,
    /// True when `%` stood in for `§`.
    alt_sign: bool,
};

/// A parsed section address, or why it does not parse.
pub const AddressResult = union(enum) {
    err: []const u8,
    ok: Address,
};

/// A section in reference form: a spec file's path, then the section's
/// number and title.
pub const Form = struct {
    path: []const u8,
    /// The section sign as written: `§` or `%`.
    sign: []const u8,
    number: []const u8,
    title: []const u8,
    alt_sign: bool,
};

/// A parsed reference form, or why it does not parse.
pub const FormResult = union(enum) {
    err: []const u8,
    ok: Form,
};

/// Whether a section address must include a title.
pub const TitleRule = enum {
    /// The title may be left out, as in `specrail context <path> § 1.2`.
    optional,
    /// The title must be present, as in references and dependency entries.
    required,
};

const blanks = " \t";

/// One or more positive decimal integers without leading zeros, joined by `.`.
pub fn isValidNumber(s: []const u8) bool {
    if (s.len == 0) return false;
    var it = std.mem.splitScalar(u8, s, '.');
    while (it.next()) |part| {
        if (part.len == 0 or part[0] == '0') return false;
        for (part) |c| if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

/// Number of components in a section number.
pub fn depth(number: []const u8) usize {
    return std.mem.count(u8, number, ".") + 1;
}

/// True when `text` starts with a section sign: `§`, or `%` followed by a
/// space and a digit.
pub fn startsWithSign(text: []const u8) bool {
    if (std.mem.startsWith(u8, text, section_sign)) return true;
    if (text.len < 2 or text[0] != '%') return false;
    const rest = std.mem.trimStart(u8, text[1..], blanks);
    return rest.len < text.len - 1 and rest.len > 0 and std.ascii.isDigit(rest[0]);
}

/// Parses `§ <number> <title>`. `%` may stand in for `§`.
pub fn parseAddress(text: []const u8, title_rule: TitleRule) AddressResult {
    var rest = std.mem.trimStart(u8, text, blanks);
    const sign: []const u8 = if (std.mem.startsWith(u8, rest, section_sign))
        rest[0..section_sign.len]
    else if (std.mem.startsWith(u8, rest, "%"))
        rest[0..1]
    else
        return .{ .err = "expected '§' (or '%') and a section number" };
    const alt = sign.len == 1;
    rest = rest[sign.len..];
    if (rest.len == 0 or (rest[0] != ' ' and rest[0] != '\t')) {
        return .{ .err = "expected a space and a section number after the section sign" };
    }
    rest = std.mem.trimStart(u8, rest, blanks);
    const end = std.mem.findAny(u8, rest, blanks) orelse rest.len;
    const number = rest[0..end];
    if (!isValidNumber(number)) {
        return .{
            .err = "expected a section number made of positive integers joined by '.', such as 1.2",
        };
    }
    // A carriage return left at either end, as between the blanks that end
    // a line, would join the line ending once the title is written.
    const title = std.mem.trim(u8, rest[end..], blanks ++ "\r");
    if (title.len == 0 and title_rule == .required) return .{
        .err = "expected a section title after the number",
    };
    return .{ .ok = .{ .sign = sign, .number = number, .title = title, .alt_sign = alt } };
}

/// What a line that names a section says about it, by the word after the
/// marker.
pub const Kind = enum {
    /// `see`: the line names the section, and claims nothing.
    citation,
    /// `verifies`: the test next to the line verifies the section.
    reference,

    /// The word that makes a line this kind.
    pub fn word(k: Kind) []const u8 {
        return switch (k) {
            .citation => "see",
            .reference => "verifies",
        };
    }

    /// The kind, as diagnostics name it.
    pub fn name(k: Kind) []const u8 {
        return @tagName(k);
    }

    /// The kind `token` makes a line; null for anything but the two words.
    pub fn of(token: []const u8) ?Kind {
        if (std.mem.eql(u8, token, "see")) return .citation;
        if (std.mem.eql(u8, token, "verifies")) return .reference;
        return null;
    }
};

/// `text` without a leading `see` or `verifies` and the blanks after it, so
/// that what follows the marker on any line can be pasted into a command.
pub fn withoutWord(text: []const u8) []const u8 {
    const t = std.mem.trimStart(u8, text, blanks);
    const end = std.mem.findAny(u8, t, blanks) orelse return text;
    if (Kind.of(t[0..end]) == null) return text;
    return std.mem.trimStart(u8, t[end..], blanks);
}

/// Whether `written`, a path with at least one `\`, is `path` once `/`
/// replaces each `\` in it: a path written the Windows way.
pub fn namesWithSlashes(written: []const u8, path: []const u8) bool {
    if (written.len != path.len or std.mem.findScalar(u8, written, '\\') == null) return false;
    for (written, path) |w, p| {
        const want: u8 = if (w == '\\') '/' else w;
        if (p != want) return false;
    }
    return true;
}

/// Parses a section given to a command: reference form, after an optional
/// `see` or `verifies`.
pub fn parseArgument(text: []const u8, title_rule: TitleRule) FormResult {
    return parseForm(withoutWord(text), title_rule);
}

/// Where the path ends in `t`, reference form without blanks at either end:
/// at the blanks before the first section sign that follows a blank, so
/// that a path may hold blanks. Without such a sign, it ends at its first
/// blank, and what follows is not a section address.
fn pathEnd(t: []const u8) usize {
    for (1..t.len) |i| {
        if (std.mem.findScalar(u8, blanks, t[i - 1]) == null) continue;
        if (startsWithSign(t[i..])) return std.mem.trimEnd(u8, t[0..i], blanks).len;
    }
    return std.mem.findAny(u8, t, blanks) orelse t.len;
}

/// Parses reference form, `<path> § <number> <title>`.
pub fn parseForm(text: []const u8, title_rule: TitleRule) FormResult {
    const t = std.mem.trim(u8, text, blanks);
    if (t.len == 0) return .{ .err = "expected a spec file path" };
    const end = pathEnd(t);
    return switch (parseAddress(t[end..], title_rule)) {
        .err => |e| .{ .err = e },
        .ok => |a| .{
            .ok = .{
                .path = t[0..end],
                .sign = a.sign,
                .number = a.number,
                .title = a.title,
                .alt_sign = a.alt_sign,
            },
        },
    };
}

/// The text that starts a reference or a citation.
pub const marker = "specrail:";
const prefix_chars = " \t/*#-;%!<({";

/// A block comment's opener, and the closer that ends it.
const Delimiters = struct { opener: []const u8, closer: []const u8 };
const block_comments = [_]Delimiters{
    .{ .opener = "/*", .closer = "*/" },
    .{ .opener = "<!--", .closer = "-->" },
    .{ .opener = "(*", .closer = "*)" },
    .{ .opener = "{-", .closer = "-}" },
};

/// The closer of a block comment that `prefix`, the text before the marker
/// on a line, opens, and that `title` ends in: a title the line would cut
/// short, unless the closer is written once more after it.
pub fn closerEnding(prefix: []const u8, title: []const u8) ?[]const u8 {
    for (block_comments) |c| {
        const opened = std.mem.find(u8, prefix, c.opener) != null;
        if (opened and std.mem.endsWith(u8, title, c.closer)) return c.closer;
    }
    return null;
}

/// A line that names a section, found in a file; it may still be malformed.
pub const LineRef = struct {
    /// 1-based column of the marker.
    column: u32,
    /// What its word makes it. A line without either word is a malformed
    /// reference.
    kind: Kind,
    result: FormResult,
};

/// Recognizes a reference or a citation. Returns null for lines that are
/// neither, such as lines where the marker follows code or a string.
pub fn scanLine(raw: []const u8) ?LineRef {
    const line = std.mem.trimEnd(u8, raw, "\r");
    const idx = std.mem.find(u8, line, marker) orelse return null;
    for (line[0..idx]) |c| {
        if (std.mem.findScalar(u8, prefix_chars, c) == null) return null;
    }
    const col: u32 = @intCast(idx + 1);
    var rest = std.mem.trimEnd(u8, line[idx + marker.len ..], blanks);
    // A closer ends the comment only on the line that opened it.
    for (block_comments) |c| {
        const opened = std.mem.find(u8, line[0..idx], c.opener) != null;
        if (opened and std.mem.endsWith(u8, rest, c.closer)) {
            rest = std.mem.trimEnd(u8, rest[0 .. rest.len - c.closer.len], blanks);
            break;
        }
    }
    const no_word = "expected 'verifies' or 'see' after 'specrail: ', to say whether a test " ++
        "verifies the section or the line only names it";
    if (rest.len == 0 or (rest[0] != ' ' and rest[0] != '\t')) {
        return .{ .column = col, .kind = .reference, .result = .{ .err = no_word } };
    }
    const after = std.mem.trimStart(u8, rest, blanks);
    const end = std.mem.findAny(u8, after, blanks) orelse after.len;
    const kind = Kind.of(after[0..end]) orelse {
        return .{ .column = col, .kind = .reference, .result = .{ .err = no_word } };
    };
    return .{ .column = col, .kind = kind, .result = parseForm(after[end..], .required) };
}

/// A reference or citation, and the 1-based number of the line it is on.
pub const Found = struct {
    line: u32,
    ref: LineRef,
};

/// Scans a whole file for references and citations.
pub fn scanText(
    arena: std.mem.Allocator,
    content: []const u8,
) std.mem.Allocator.Error![]const Found {
    if (std.mem.find(u8, content, marker) == null) return &.{};
    var out: std.ArrayList(Found) = .empty;
    errdefer out.deinit(arena);
    var it = std.mem.splitScalar(u8, content, '\n');
    var n: u32 = 0;
    while (it.next()) |line| {
        n += 1;
        if (scanLine(line)) |r| try out.append(arena, .{ .line = n, .ref = r });
    }
    return out.toOwnedSlice(arena);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const sandbox = @import("../testing/sandbox.zig");

fn expectRef(line: []const u8, path: []const u8, number: []const u8, title: []const u8) !void {
    const r = scanLine(line) orelse return error.TestUnexpectedResult;
    switch (r.result) {
        .err => |e| {
            std.debug.print("unexpected error for '{s}': {s}\n", .{ line, e });
            return error.TestUnexpectedResult;
        },
        .ok => |f| {
            try testing.expectEqualStrings(path, f.path);
            try testing.expectEqualStrings(number, f.number);
            try testing.expectEqualStrings(title, f.title);
        },
    }
}

// specrail: verifies specs/format/references.spec.md § 1.1 Reference line
test "a reference line names a spec file and a section" {
    try expectRef(
        "// specrail: verifies specs/auth/login.spec.md § 1.1.2 Accept password login",
        "specs/auth/login.spec.md",
        "1.1.2",
        "Accept password login",
    );
    try expectRef(
        "specrail: verifies specs/a.spec.md § 3 Title with  inner  spaces ",
        "specs/a.spec.md",
        "3",
        "Title with  inner  spaces",
    );
    const found = scanLine("// specrail: verifies specs/a.spec.md § 1 T").?;
    try testing.expectEqual(@as(u32, 4), found.column);
    try testing.expectEqual(Kind.reference, found.kind);
    // The path runs to the first section sign after a blank, blanks and all.
    try expectRef(
        "// specrail: verifies specs/my specs/a\tb.spec.md  § 2 T",
        "specs/my specs/a\tb.spec.md",
        "2",
        "T",
    );
    try expectRef(
        "# specrail: see specs/100 % done§.spec.md % 3 T",
        "specs/100 % done§.spec.md",
        "3",
        "T",
    );
}

// specrail: verifies specs/format/references.spec.md § 1.1 Reference line
test "a line that lacks a part of the form, or has one wrong, is no reference" {
    const malformed = [_][]const u8{
        "// specrail: specs/a.spec.md § 1 T",
        "// specrail: verifies § 1 T",
        "// specrail: verifies specs/a.spec.md 1 T",
        "// specrail: verifies specs/a.spec.md § T",
        "// specrail: verifies specs/a.spec.md § 1",
        "// specrail: verifies specs/a.spec.md §1 T",
        // Section headings take none of these numbers either.
        "// specrail: verifies specs/a.spec.md § 0 T",
        "// specrail: verifies specs/a.spec.md § 1.02 T",
        "// specrail: verifies specs/a.spec.md § 1. T",
        "// specrail: verifies specs/a.spec.md § 1.b T",
    };
    for (malformed) |line| {
        errdefer std.debug.print("line: {s}\n", .{line});
        try testing.expect(scanLine(line).?.result == .err);
    }
    // Without the marker, a line is not even a malformed one.
    const unmarked = [_][]const u8{
        "// verifies specs/a.spec.md § 1 T",
        "// specrail verifies specs/a.spec.md § 1 T",
        "// Specrail: verifies specs/a.spec.md § 1 T",
    };
    for (unmarked) |line| try testing.expectEqual(@as(?LineRef, null), scanLine(line));
}

// specrail: verifies specs/format/references.spec.md § 1.1 Reference line
test "a reference names a spec file by its path from the project root, with / in it" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/auth/log in.spec.md", "# § 1 One\n\nIt MUST work.\n");
    try s.write("src/auth/a_test.zig", "// specrail: verifies specs/auth/log in.spec.md § 1 One\n");
    const covered = try s.runAtRoot(&.{"check"});
    try testing.expectEqual(@as(u8, 0), covered.code);
    const others = [_][]const u8{
        "auth/log in.spec.md",
        "../../specs/auth/log in.spec.md",
        "./specs/auth/log in.spec.md",
        "/specs/auth/log in.spec.md",
        "specs\\auth\\log in.spec.md",
    };
    for (others) |path| {
        errdefer std.debug.print("path: {s}\n", .{path});
        const line = try s.arena_state.allocator().print(
            "// specrail: verifies {s} § 1 One\n",
            .{path},
        );
        try s.write("src/auth/a_test.zig", line);
        const o = try s.runAtRoot(&.{"check"});
        try testing.expectEqual(@as(u8, 1), o.code);
        try sandbox.expectContains(o.stdout, "src/auth/a_test.zig:1:4: error: dangling reference");
        try sandbox.expectContains(o.stdout, "error: § 1 One is not covered");
    }
}

// specrail: verifies specs/format/references.spec.md § 1.2 Line words
test "the word after the marker says whether a line is a reference or a citation" {
    const reference = scanLine("// specrail: verifies specs/a.spec.md § 1 T").?;
    try testing.expectEqual(Kind.reference, reference.kind);
    const citation = scanLine("// specrail:  see\tspecs/a.spec.md § 1 T").?;
    try testing.expectEqual(Kind.citation, citation.kind);
    try testing.expectEqualStrings("specs/a.spec.md", citation.result.ok.path);
    try expectRef("# specrail: see specs/a.spec.md § 2 see", "specs/a.spec.md", "2", "see");
    // Another word, either word not in lowercase, or one with no whitespace
    // after it, makes the line neither: it is malformed.
    const rejected = [_][]const u8{
        "// specrail: tests specs/a.spec.md § 1 T",
        "// specrail: Verifies specs/a.spec.md § 1 T",
        "// specrail: SEE specs/a.spec.md § 1 T",
        "// specrail: verifiesspecs/a.spec.md § 1 T",
    };
    for (rejected) |line| {
        errdefer std.debug.print("line: {s}\n", .{line});
        try testing.expect(scanLine(line).?.result == .err);
    }
}

// specrail: verifies specs/format/references.spec.md § 1.3 Comment prefix
test "only comment markers may come before the marker" {
    try expectRef("    # specrail: verifies specs/a.spec.md § 1 T", "specs/a.spec.md", "1", "T");
    try expectRef("-- specrail: verifies specs/a.spec.md § 1 T", "specs/a.spec.md", "1", "T");
    try expectRef(";; specrail: verifies specs/a.spec.md § 1 T", "specs/a.spec.md", "1", "T");
    try expectRef("% specrail: verifies specs/a.spec.md § 1 T", "specs/a.spec.md", "1", "T");
    try expectRef("<!-- specrail: see specs/a.spec.md § 1 T", "specs/a.spec.md", "1", "T");
    try expectRef("(* specrail: verifies specs/a.spec.md § 1 T", "specs/a.spec.md", "1", "T");
    try expectRef("{- specrail: verifies specs/a.spec.md § 1 T", "specs/a.spec.md", "1", "T");
    try expectRef("- specrail: see specs/a.spec.md § 1 T", "specs/a.spec.md", "1", "T");
    const quoted = "const s = \"// specrail: verifies specs/a.spec.md § 1 T\";";
    try testing.expect(scanLine(quoted) == null);
    try testing.expect(scanLine("    \\\\// specrail: verifies specs/a.spec.md § 1 T") == null);
    try testing.expect(scanLine("x // specrail: verifies specs/a.spec.md § 1 T") == null);
    try testing.expect(scanLine("See `specrail: see specs/a.spec.md § 1 T`.") == null);
}

// specrail: verifies specs/format/references.spec.md § 1.4 Block comment closers
test "a block comment's closer is no part of a title on the line that opened it" {
    const opened = [_][]const u8{
        "/* specrail: verifies specs/a.spec.md § 1 Title */",
        "<!-- specrail: see specs/a.spec.md § 1 Title -->",
        "(* specrail: verifies specs/a.spec.md § 1 Title *)",
        "{- specrail: see specs/a.spec.md § 1 Title -}",
    };
    for (opened) |line| try expectRef(line, "specs/a.spec.md", "1", "Title");
    // Anywhere else, and after another kind of opener, it is the title's end.
    const path = "specs/a.spec.md";
    try expectRef("// specrail: verifies specs/a.spec.md § 1 x -->", path, "1", "x -->");
    try expectRef("specrail: see specs/a.spec.md § 1 __ﾛ(,_,*)", path, "1", "__ﾛ(,_,*)");
    try expectRef("/* specrail: see specs/a.spec.md § 1 x -} */", path, "1", "x -}");
    // A title that ends in its line's closer is written with the closer twice.
    try expectRef("<!-- specrail: see specs/a.spec.md § 1 x --> -->", path, "1", "x -->");
}

// specrail: verifies specs/format/references.spec.md § 1.4 Block comment closers
test "a closer goes from a reference's title and a citation's, with the blanks before it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const pairs = [_][2][]const u8{
        .{ "/*", "*/" }, .{ "<!--", "-->" }, .{ "(*", "*)" }, .{ "{-", "-}" },
    };
    for (pairs) |pair| {
        const opener, const closer = pair;
        for ([_]Kind{ .reference, .citation }) |kind| {
            for ([_][]const u8{ "", " ", "  ", " \t " }) |gap| {
                const line = try arena_state.allocator().print(
                    "{s} specrail: {s} specs/a.spec.md § 1 A title{s}{s}",
                    .{ opener, kind.word(), gap, closer },
                );
                errdefer std.debug.print("line: {s}\n", .{line});
                try testing.expectEqual(kind, scanLine(line).?.kind);
                try expectRef(line, "specs/a.spec.md", "1", "A title");
            }
        }
    }
}

// specrail: verifies specs/format/references.spec.md § 1.4 Block comment closers
test "check matches the title that is left without its line's closer" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/a.spec.md",
        \\# § 1 C
        \\It MUST work.
        \\# § 2 HTML
        \\It MUST work.
        \\# § 3 OCaml
        \\It MUST work.
        \\# § 4 Haskell
        \\It MUST work.
        \\# § 5 An arrow -->
        \\It MUST work.
        \\
    );
    // The last line opens no comment, so the arrow is its title's.
    try s.write("src/tests.txt",
        \\/* specrail: verifies specs/a.spec.md § 1 C */
        \\<!-- specrail: verifies specs/a.spec.md § 2 HTML -->
        \\(* specrail: verifies specs/a.spec.md § 3 OCaml *)
        \\{- specrail: verifies specs/a.spec.md § 4 Haskell -}
        \\// specrail: verifies specs/a.spec.md § 5 An arrow -->
        \\
        \\<!-- specrail: see specs/a.spec.md § 1 C -->
        \\/* specrail: see specs/a.spec.md § 2 HTML */
        \\
    );
    const o = try s.runAtRoot(&.{"check"});
    try testing.expectEqualStrings("check: 0 errors, 0 warnings; 5/5 done leaves covered; " ++
        "0 planned, 0 in progress, 0 unverified\n", o.stdout);
    try testing.expectEqual(@as(u8, 0), o.code);
}

// specrail: verifies specs/format/references.spec.md § 1.5 Malformed references
test "a marker after a valid prefix that does not parse is malformed" {
    for ([_][]const u8{
        "// specrail:",
        "// specrail:verifies specs/a.spec.md § 1 T",
        "// specrail: verifies",
        "// specrail: verifies specs/a.spec.md",
        "// specrail: verifies specs/a.spec.md 1 T",
        "// specrail: verifies specs/a.spec.md § 01 T",
        "// specrail: verifies specs/a.spec.md § 1.",
        "// specrail: see specs/a.spec.md § 1",
    }) |line| {
        const r = scanLine(line) orelse return error.TestUnexpectedResult;
        try testing.expect(r.result == .err);
    }
}

// specrail: verifies specs/format/references.spec.md § 1.5 Malformed references
test "a line without verifies or see is a malformed reference that names both" {
    for ([_][]const u8{
        "// specrail: specs/a.spec.md § 1 T",
        "// specrail: See specs/a.spec.md § 1 T",
        "// specrail: sees specs/a.spec.md § 1 T",
        "// specrail: verify specs/a.spec.md § 1 T",
        "// specrail: VERIFIES specs/a.spec.md § 1 T",
        "// specrail: verifies:specs/a.spec.md § 1 T",
    }) |line| {
        const r = scanLine(line) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(Kind.reference, r.kind);
        const msg = r.result.err;
        try testing.expect(std.mem.find(u8, msg, "'verifies'") != null);
        try testing.expect(std.mem.find(u8, msg, "'see'") != null);
    }
}

// specrail: verifies specs/format/references.spec.md § 2.3 Line endings
test "CRLF line endings do not leak into titles" {
    try expectRef(
        "// specrail: verifies specs/a.spec.md § 1 Title\r",
        "specs/a.spec.md",
        "1",
        "Title",
    );
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const found = try scanText(
        arena_state.allocator(),
        "x\r\n// specrail: verifies specs/a.spec.md § 2 Two\r\n",
    );
    try testing.expectEqual(@as(usize, 1), found.len);
    try testing.expectEqual(@as(u32, 2), found[0].line);
    try testing.expectEqualStrings("Two", found[0].ref.result.ok.title);
    // A carriage return between blanks at the end is no part of the title.
    try expectRef(
        "// specrail: verifies specs/a.spec.md § 3 Three \r\t\r",
        "specs/a.spec.md",
        "3",
        "Three",
    );
    const heading = parseAddress("§ 4\tA title\t\r\t", .required).ok;
    try testing.expectEqualStrings("A title", heading.title);
}

// specrail: verifies specs/format/references.spec.md § 2.3 Line endings
test "check reads a project with either line ending, or both, alike" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    const spec = "Context.{0s}{1s}---{0s}{1s}# § 1 One{1s}{0s}It MUST work.{1s}{1s}" ++
        "# § 2 Two{0s}```toml{1s}status = \"planned\"{0s}```{1s}It MUST work.{1s}";
    const tests = "// specrail: verifies specs/a.spec.md § 1 One{1s}{0s}" ++
        "/* specrail: see specs/a.spec.md § 2 Two */{0s}" ++
        "// specrail: see specs/a.spec.md § 3 Three{1s}";
    // Only `\n`, only `\r\n`, and the two mixed in each file.
    const endings = [_][2][]const u8{
        .{ "\n", "\n" }, .{ "\r\n", "\r\n" }, .{ "\n", "\r\n" }, .{ "\r\n", "\n" },
    };
    for (endings) |e| {
        errdefer std.debug.print("endings: {f}\n", .{std.json.fmt(e, .{})});
        try s.write("specs/a.spec.md", try arena.print(spec, .{ e[0], e[1] }));
        try s.write("src/a_test.zig", try arena.print(tests, .{ e[0], e[1] }));
        const o = try s.runAtRoot(&.{"check"});
        // § 1 is covered, § 2 is planned, and only the citation of § 3 is wrong.
        try testing.expectEqualStrings("specs/a.spec.md:9:1: note: § 2 Two is planned\n" ++
            "src/a_test.zig:4:4: error: dangling citation to § 3 Three: specs/a.spec.md has no " ++
            "§ 3 and no top-level section titled 'Three' [dangling-citation]\n" ++
            "check: 1 error, 0 warnings; 1/1 done leaves covered; 1 planned, 0 in progress, " ++
            "0 unverified\n", o.stdout);
        try testing.expectEqual(@as(u8, 1), o.code);
    }
}

// specrail: verifies specs/format/spec-files.spec.md § 6.1 Alternate section sign
test "percent stands in for the section sign in reference form" {
    const line = "// specrail: verifies specs/a.spec.md % 1.2 Title";
    try expectRef(line, "specs/a.spec.md", "1.2", "Title");
    try testing.expect(scanLine(line).?.result.ok.alt_sign);
    const form = parseForm("specs/a.spec.md % 3 Three", .required).ok;
    try testing.expectEqualStrings("3", form.number);
}

// specrail: verifies specs/format/spec-files.spec.md § 6.1 Alternate section sign
test "check reads % as § in headings, references, citations, links and dependencies" {
    const signs = [_][]const u8{ "§", "%" };
    for (signs) |sign| {
        errdefer std.debug.print("sign: {s}\n", .{sign});
        var s = try sandbox.Sandbox.init();
        defer s.deinit();
        const arena = s.arena_state.allocator();
        try s.write("specrail.toml", "spec_root = \"specs\"\n");
        try s.write("specs/a.spec.md", try std.mem.replaceOwned(u8, arena,
            \\- specrail: see specs/b.spec.md % 1 Bee
            \\
            \\See [% 1 One](#-1-one) and [specs/b.spec.md % 1 Bee](b.spec.md#-1-bee).
            \\
            \\---
            \\
            \\# % 1 One
            \\```toml
            \\dependencies = ["specs/b.spec.md % 1 Bee"]
            \\```
            \\It MUST work.
            \\
        , "%", sign));
        try s.write("specs/b.spec.md", try std.mem.replaceOwned(u8, arena,
            \\# % 1 Bee
            \\It MUST buzz.
            \\
        , "%", sign));
        try s.write("src/a_test.zig", try std.mem.replaceOwned(u8, arena,
            \\// specrail: verifies specs/a.spec.md % 1 One
            \\
            \\// specrail: verifies specs/b.spec.md % 1 Bee
            \\
            \\// specrail: see specs/a.spec.md % 1 One
            \\
        , "%", sign));
        const o = try s.runAtRoot(&.{"check"});
        try testing.expectEqualStrings("check: 0 errors, 0 warnings; 2/2 done leaves covered; " ++
            "0 planned, 0 in progress, 0 unverified\n", o.stdout);
        try testing.expectEqual(@as(u8, 0), o.code);
    }
}

// specrail: verifies specs/format/spec-files.spec.md § 6.1 Alternate section sign
test "mv, swap and rm do with % in their arguments what they do with §" {
    const One = struct { command: []const []const u8, want: []const u8 };
    const commands = [_]One{
        .{
            .command = &.{ "mv", "specs/a.spec.md % 1 One", "specs/a.spec.md % 1 Uno" },
            .want = "# § 1 Uno\n\nIt MUST be 1.\n\n# § 2 Two\n\nIt MUST be 2.\n",
        },
        .{
            .command = &.{ "swap", "specs/a.spec.md % 1 One", "specs/a.spec.md % 2 Two" },
            .want = "# § 1 Two\n\nIt MUST be 2.\n\n# § 2 One\n\nIt MUST be 1.\n",
        },
        .{
            .command = &.{ "rm", "specs/a.spec.md % 1 One" },
            .want = "# § 1 Two\n\nIt MUST be 2.\n",
        },
    };
    for (commands) |c| for ([_][]const u8{ "%", "§" }) |sign| {
        errdefer std.debug.print("{s} with {s}\n", .{ c.command[0], sign });
        var s = try sandbox.Sandbox.init();
        defer s.deinit();
        const arena = s.arena_state.allocator();
        try s.write("specrail.toml", "spec_root = \"specs\"\n");
        try s.write("specs/a.spec.md",
            \\# § 1 One
            \\
            \\It MUST be 1.
            \\
            \\# § 2 Two
            \\
            \\It MUST be 2.
            \\
        );
        const args = try arena.dupe([]const u8, c.command);
        for (args) |*arg| arg.* = try std.mem.replaceOwned(u8, arena, arg.*, "%", sign);
        const o = try s.runAtRoot(args);
        try testing.expectEqual(@as(u8, 0), o.code);
        try testing.expectEqualStrings(c.want, try s.read("specs/a.spec.md"));
    };
}

// specrail: verifies specs/format/spec-files.spec.md § 6.2 Only in the marker position
test "percent elsewhere is text" {
    try expectRef(
        "// specrail: verifies specs/a.spec.md § 2.1 Cap at 50% CPU",
        "specs/a.spec.md",
        "2.1",
        "Cap at 50% CPU",
    );
    try testing.expect(startsWithSign("% 1 Section"));
    try testing.expect(!startsWithSign("%1 of users"));
    try testing.expect(!startsWithSign("% of users"));
    try testing.expect(startsWithSign("§1 typo"));
}

// specrail: verifies specs/format/spec-files.spec.md § 6.2 Only in the marker position
test "fmt turns % into § right after a heading's hashes or a path, and nowhere else" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/a.spec.md",
        \\% 1 of this, 5% 1 time and specs/b.spec.md % 1 are prose.
        \\
        \\## 50% 1 time, and % 1 again
        \\
        \\---
        \\
        \\# % 1 Cap at 50% or % 2 of it
        \\
        \\It MUST hold for % 2 of it.
        \\
    );
    try s.write("src/a_test.zig",
        \\% specrail: verifies specs/a.spec.md % 1 Cap at 50% or % 2 of it
        \\% 1 of this is code.
        \\
    );
    const o = try s.runAtRoot(&.{"fmt"});
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings(
        \\% 1 of this, 5% 1 time and specs/b.spec.md % 1 are prose.
        \\
        \\## 50% 1 time, and % 1 again
        \\
        \\---
        \\
        \\# § 1 Cap at 50% or % 2 of it
        \\
        \\It MUST hold for % 2 of it.
        \\
    , try s.read("specs/a.spec.md"));
    try testing.expectEqualStrings(
        \\% specrail: verifies specs/a.spec.md § 1 Cap at 50% or % 2 of it
        \\% 1 of this is code.
        \\
    , try s.read("src/a_test.zig"));
    const checked = try s.runAtRoot(&.{"check"});
    try testing.expectEqual(@as(u8, 0), checked.code);
}

// specrail: verifies specs/cli.spec.md § 1.4 Sections pasted from a line
test "a section given to a command may start with verifies or see" {
    const cases = [_][]const u8{
        "specs/a.spec.md § 1 T",
        "verifies specs/a.spec.md § 1 T",
        "  see\tspecs/a.spec.md § 1 T",
    };
    for (cases) |arg| {
        try testing.expectEqualStrings("specs/a.spec.md", parseArgument(arg, .required).ok.path);
    }
    try testing.expectEqualStrings("specs/a.spec.md", withoutWord("see specs/a.spec.md"));
    try testing.expectEqualStrings("seen specs/a.spec.md", withoutWord("seen specs/a.spec.md"));
    try testing.expectEqualStrings("see", withoutWord("see"));
    // Another word stays, as the start of a path no spec file has.
    const kept = parseArgument("See specs/a.spec.md § 1 T", .required).ok.path;
    try testing.expectEqualStrings("See specs/a.spec.md", kept);
}

// ---------------------------------------------------------------- fuzz tests

const fuzzing = @import("../testing/fuzzing.zig");

/// A line that is often a reference or a citation: a comment marker, the
/// marker, a word, a section in reference form or any bytes, and maybe a
/// closer.
fn madeUpLine(smith: *testing.Smith, arena: std.mem.Allocator) ![]const u8 {
    var buf: [40]u8 = undefined;
    if (smith.boolWeighted(3, 1)) return fuzzing.bytes(smith, &buf);
    const starts = [_][]const u8{ "// ", "# ", "-- ", "<!-- ", "/* ", "  * ", ";; ", "x = \"", "" };
    const gaps = [_][]const u8{ " ", "  ", "\t", "" };
    const ends = [_][]const u8{ "", "", " */", " -->", "*)", " -} -}", "\r" };
    const middle = if (smith.boolWeighted(4, 1))
        fuzzing.bytes(smith, &buf)
    else
        try fuzzing.form(smith, arena);
    const start = fuzzing.pick(smith, &starts);
    const gap = fuzzing.pick(smith, &gaps);
    const word = fuzzing.pick(smith, &fuzzing.words);
    const parts = .{ start, marker, gap, word, middle, fuzzing.pick(smith, &ends) };
    return arena.print("{s}{s}{s}{s}{s}{s}", parts);
}

/// A form read from any line reads the same, and of the same kind, from the
/// line that check's rewriting would write for it, closed as a block comment
/// so that a title ending in a closer keeps it.
fn formsRoundTrip(_: void, smith: *testing.Smith) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const line = try madeUpLine(smith, arena);
    const found = scanLine(line) orelse return;
    try testing.expect(found.column >= 1);
    try testing.expect(found.column <= line.len);
    const form = switch (found.result) {
        .ok => |f| f,
        .err => return,
    };
    const parts = .{ marker, found.kind.word(), form.path, form.sign, form.number, form.title };
    const rebuilt = try arena.print("/* {s} {s} {s} {s} {s} {s} */", parts);
    const again = scanLine(rebuilt) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(found.kind, again.kind);
    const form_again = switch (again.result) {
        .ok => |f| f,
        .err => return error.TestUnexpectedResult,
    };
    try testing.expectEqualStrings(form.path, form_again.path);
    try testing.expectEqualStrings(form.number, form_again.number);
    try testing.expectEqualStrings(form.title, form_again.title);
}

// specrail: see specs/format/references.spec.md § 1.1 Reference line
// specrail: see specs/format/references.spec.md § 1.2 Line words
// specrail: see specs/format/references.spec.md § 1.4 Block comment closers
test "fuzz: a reference form reads the same once written back" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const corpus = try fuzzing.seeds(arena_state.allocator(), &.{});
    try testing.fuzz({}, formsRoundTrip, .{ .corpus = corpus });
}
