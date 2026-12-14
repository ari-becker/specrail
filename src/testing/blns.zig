//! The Big List of Naughty Strings: strings that tend to break programs that
//! take text from people, and specrail takes text from people in titles,
//! prose, metadata values, comments and paths.
//!
//! `blns/` holds the list as upstream has it, at commit db33ec7 of
//! https://github.com/minimaxir/big-list-of-naughty-strings, under its MIT
//! license, in all three of its forms. None of them holds every string, for
//! reasons the strings themselves give:
//!
//! - `blns.txt` has the strings added last, and its XSS strings numbered, but
//!   an editor normalized it: U+2000 became U+2002, and two Arabic marks
//!   swapped places. A line of it cannot be empty, and a tool dropped the
//!   invisible U+202A from its Ogham strings.
//! - `blns.json` keeps the empty string and the U+202A, but not the strings
//!   added after 2020.
//! - `blns.base64.txt` keeps the strings as they were first written, out of
//!   reach of tools that read text, and one with a line feed in it, but not
//!   the strings added after 2020.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// The strings of `blns.txt`, as it lists them, two of them twice. They are
/// split out at compile time, for the fuzz tests to pick among on every
/// input. Decoding the other forms at compile time would add seconds to
/// every build of the tests, so only `all` reads them.
pub const text_form: []const []const u8 = &text_strings;

const text = @embedFile("blns/blns.txt");
const text_strings = splitText();

/// Whether a line of `blns.txt` or `blns.base64.txt` holds a string, rather
/// than a comment or nothing.
fn holdsString(line: []const u8) bool {
    return line.len > 0 and line[0] != '#';
}

fn countText() usize {
    @setEvalBranchQuota(1_000_000);
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| n += @intFromBool(holdsString(line));
    return n;
}

fn splitText() [countText()][]const u8 {
    @setEvalBranchQuota(1_000_000);
    var out: [countText()][]const u8 = undefined;
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!holdsString(line)) continue;
        out[n] = line;
        n += 1;
    }
    return out;
}

/// What reading the list can fail with; the forms in `blns/` read whole.
pub const Error = Allocator.Error || std.json.ParseError(std.json.Scanner) || std.base64.Error;

/// Every string in every form of the list, each once: those of `blns.txt` in
/// its order, then those only `blns.json` has, then those only
/// `blns.base64.txt` has.
pub fn all(arena: Allocator) Error![]const []const u8 {
    const json_text = @embedFile("blns/blns.json");
    const json_form = try std.json.parseFromSliceLeaky([]const []const u8, arena, json_text, .{});
    const forms = [_][]const []const u8{ text_form, json_form, try base64Form(arena) };
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    errdefer seen.deinit(arena);
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(arena);
    for (forms) |form| {
        strings: for (form) |s| {
            if ((try seen.getOrPut(arena, s)).found_existing) continue :strings;
            try out.append(arena, s);
        }
    }
    return out.toOwnedSlice(arena);
}

/// The strings of `blns.base64.txt`, which has each in base64, among
/// comments and blank lines as in `blns.txt`. A string's base64 runs over
/// lines of 76 characters, and a line that is shorter, or ends in `=`, ends
/// it. A string of exactly 57 bytes, or a multiple of them, ends on a full
/// line and so runs into the next: the two make a naughty string of their
/// own, and both are in the other forms. A line of seven `=`, a merge
/// conflict's marker left in the file, is not base64, and ends a string too.
fn base64Form(arena: Allocator) (Allocator.Error || std.base64.Error)![]const []const u8 {
    const decoder = std.base64.standard.Decoder;
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(arena);
    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(arena);
    var lines = std.mem.splitScalar(u8, @embedFile("blns/blns.base64.txt"), '\n');
    while (lines.next()) |line| {
        const other = !holdsString(line) or std.mem.eql(u8, line, "=======");
        if (!other) try pending.appendSlice(arena, line);
        const ends = other or line.len < 76 or line[line.len - 1] == '=';
        if (!ends or pending.items.len == 0) continue;
        const decoded = try arena.alloc(u8, try decoder.calcSizeForSlice(pending.items));
        try decoder.decode(decoded, pending.items);
        try out.append(arena, decoded);
        pending.clearRetainingCapacity();
    }
    return out.toOwnedSlice(arena);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn expectListed(list: []const []const u8, s: []const u8) !void {
    for (list) |listed| {
        if (std.mem.eql(u8, listed, s)) return;
    }
    std.debug.print("not listed: \"{f}\"\n", .{std.zig.fmtString(s)});
    return error.TestUnexpectedResult;
}

test "every form of the list reads whole" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(@as(usize, 516), text_form.len);
    const list = try all(arena);
    try testing.expectEqual(@as(usize, 747), list.len);
    for (list) |s| try testing.expect(std.unicode.utf8ValidateSlice(s));
}

test "the list holds the strings that only one of its forms has" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const list = try all(arena_state.allocator());
    // blns.txt alone has the strings added last, and the XSS strings numbered.
    try expectListed(list, "constructor");
    try expectListed(list, "<script>alert(0)</script>");
    // blns.json alone has the empty string, and the Ogham strings with U+202A.
    // Seventeen Ogham space marks lie between the Ogham feather marks.
    const marks = "\u{1680}\u{1680}\u{1680}\u{1680}\u{1680}\u{1680}\u{1680}\u{1680}";
    const ogham = "\u{169b}" ++ marks ++ marks ++ "\u{1680}\u{169c}";
    try expectListed(list, "");
    try expectListed(list, "\u{202a}\u{202a}" ++ ogham ++ "\u{202a}");
    // blns.base64.txt alone has U+2000 and U+2001, which a normalizing
    // editor turned into U+2002 and U+2003 in the other forms, and a line
    // feed inside a string.
    try expectListed(list, ogham ++ "\n");
    for (list) |s| {
        if (std.mem.find(u8, s, "\u{2000}\u{2001}") != null) break;
    } else return error.TestUnexpectedResult;
    // The forms escape and encode the strings: these come from every one.
    try expectListed(list, "\\");
    try expectListed(list, "<IMG \"\"\"><SCRIPT>alert(\"XSS\")</SCRIPT>\">");
    try expectListed(list, "Roses are \x1b[0;31mred\x1b[0m, violets are \x1b[0;34mblue. " ++
        "Hope you enjoy terminal hue");
}
