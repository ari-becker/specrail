//! Generates `src/markdown/ucd.zig` and `src/markdown/entities.zig`, the
//! Unicode and HTML tables that the Markdown flavors use to render headings
//! and make their anchors, from the files that `tools/unicode-tables.sh`
//! downloads. Run that script, which checks what it downloads, rather than
//! this program.
//!
//!     zig run tools/unicode/generate.zig -- <download dir> <src dir>

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// A run of code points, first and last included.
const Range = [2]u21;

/// The Unicode version the downloaded files must be of, which `src/markdown/ucd.zig`
/// records.
const unicode_version = "17.0.0";

/// Writes both tables from the files in the download directory.
pub fn main(init: std.process.Init) anyerror!void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) {
        std.debug.print("usage: generate <download dir> <src dir>\n", .{});
        return error.Usage;
    }
    const files: Files = .{ .arena = arena, .dir = args[1], .io = io };
    var ucd: Io.Writer.Allocating = .init(arena);
    try writeUcd(&ucd.writer, files);
    try writeOut(io, arena, .{ .data = ucd.written(), .dir = args[2], .name = "ucd.zig" });
    var entities: Io.Writer.Allocating = .init(arena);
    try writeEntities(&entities.writer, try files.read("entities.json"), arena);
    const entities_out: Out = .{
        .data = entities.written(),
        .dir = args[2],
        .name = "entities.zig",
    };
    try writeOut(io, arena, entities_out);
}

/// The downloaded files.
const Files = struct {
    arena: Allocator,
    dir: []const u8,
    io: Io,

    /// The whole of the file `name`, which must start with a line naming the
    /// Unicode version when it is one of Unicode's.
    fn read(f: Files, name: []const u8) ![]const u8 {
        const path = try std.Io.Dir.path.join(f.arena, &.{ f.dir, name });
        return Io.Dir.cwd().readFileAlloc(f.io, path, f.arena, .unlimited);
    }

    /// The file `name` of the Unicode Character Database, after checking that
    /// its first line names the version these tables are for.
    fn readUcd(f: Files, name: []const u8) ![]const u8 {
        const text = try f.read(name);
        if (std.mem.eql(u8, name, "UnicodeData.txt")) return text;
        const stem = name[0 .. name.len - ".txt".len];
        const first = std.mem.sliceTo(text, '\n');
        const header = "# {s}-{s}.txt";
        const want = try f.arena.print(header, .{ stem, unicode_version });
        if (!std.mem.eql(u8, std.mem.trimEnd(u8, first, "\r"), want)) {
            std.debug.print("{s} is not of Unicode {s}\n", .{ name, unicode_version });
            return error.WrongVersion;
        }
        return text;
    }
};

/// Where `writeOut` writes, and what.
const Out = struct {
    data: []const u8,
    dir: []const u8,
    name: []const u8,
};

fn writeOut(io: Io, arena: Allocator, out: Out) !void {
    const path = try std.Io.Dir.path.join(arena, &.{ out.dir, out.name });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.data });
}

/// The general categories that a table gathers, by their two-letter names.
const Categories = struct {
    connector_punctuation: std.ArrayList(Range) = .empty,
    decimal_number: std.ArrayList(Range) = .empty,
    letter: std.ArrayList(Range) = .empty,
    mark: std.ArrayList(Range) = .empty,
    number: std.ArrayList(Range) = .empty,
    punctuation: std.ArrayList(Range) = .empty,
    space_separator: std.ArrayList(Range) = .empty,
    symbol: std.ArrayList(Range) = .empty,

    /// Files the range under each table its category `gc` belongs to.
    fn add(c: *Categories, arena: Allocator, gc: []const u8, r: Range) !void {
        switch (gc[0]) {
            'L' => try c.letter.append(arena, r),
            'M' => try c.mark.append(arena, r),
            'N' => try c.number.append(arena, r),
            'P' => try c.punctuation.append(arena, r),
            'S' => try c.symbol.append(arena, r),
            else => {},
        }
        if (std.mem.eql(u8, gc, "Nd")) try c.decimal_number.append(arena, r);
        if (std.mem.eql(u8, gc, "Pc")) try c.connector_punctuation.append(arena, r);
        if (std.mem.eql(u8, gc, "Zs")) try c.space_separator.append(arena, r);
    }
};

/// What `UnicodeData.txt` gives the tables.
const UnicodeData = struct {
    categories: Categories = .{},
    lower: std.ArrayList([2]u21) = .empty,
    simple_lower: std.AutoHashMapUnmanaged(u21, u21) = .empty,
};

fn parseUnicodeData(arena: Allocator, text: []const u8) !UnicodeData {
    var data: UnicodeData = .{};
    var first: ?u21 = null;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var fields: [15][]const u8 = undefined;
        var it = std.mem.splitScalar(u8, line, ';');
        for (&fields) |*f| f.* = it.next() orelse return error.BadUnicodeData;
        const cp = try std.fmt.parseInt(u21, fields[0], 16);
        if (std.mem.endsWith(u8, fields[1], ", First>")) {
            first = cp;
            continue;
        }
        const r: Range = .{ first orelse cp, cp };
        first = null;
        try data.categories.add(arena, fields[2], r);
        const lower = std.mem.trim(u8, fields[13], " \r");
        if (lower.len > 0) {
            const to = try std.fmt.parseInt(u21, lower, 16);
            try data.lower.append(arena, .{ cp, to });
            try data.simple_lower.put(arena, cp, to);
        }
    }
    return data;
}

/// The code points of `text`, a property file of the Unicode Character
/// Database, that have the property `property`.
fn parseProperty(arena: Allocator, text: []const u8, property: []const u8) ![]Range {
    var out: std.ArrayList(Range) = .empty;
    errdefer out.deinit(arena);
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, std.mem.sliceTo(raw, '#'), " \r");
        if (line.len == 0) continue;
        var it = std.mem.splitScalar(u8, line, ';');
        const codes = std.mem.trim(u8, it.next() orelse continue, " ");
        const name = std.mem.trim(u8, it.next() orelse continue, " ");
        if (!std.mem.eql(u8, name, property)) continue;
        try out.append(arena, try parseRange(codes));
    }
    if (out.items.len == 0) return error.PropertyMissing;
    return out.items;
}

fn parseRange(codes: []const u8) !Range {
    if (std.mem.find(u8, codes, "..")) |dots| {
        const a = try std.fmt.parseInt(u21, codes[0..dots], 16);
        return .{ a, try std.fmt.parseInt(u21, codes[dots + 2 ..], 16) };
    }
    const cp = try std.fmt.parseInt(u21, codes, 16);
    return .{ cp, cp };
}

/// A mapping from one code point to up to three, the unused ones zero.
const Expansion = [4]u21;

/// Code points and their full case foldings, statuses C and F.
fn parseFolding(arena: Allocator, text: []const u8) ![]Expansion {
    var out: std.ArrayList(Expansion) = .empty;
    errdefer out.deinit(arena);
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, std.mem.sliceTo(raw, '#'), " \r");
        if (line.len == 0) continue;
        var it = std.mem.splitScalar(u8, line, ';');
        const code = std.mem.trim(u8, it.next() orelse continue, " ");
        const status = std.mem.trim(u8, it.next() orelse continue, " ");
        const mapping = std.mem.trim(u8, it.next() orelse continue, " ");
        if (!std.mem.eql(u8, status, "C") and !std.mem.eql(u8, status, "F")) continue;
        var e: Expansion = .{ try std.fmt.parseInt(u21, code, 16), 0, 0, 0 };
        try parseCodes(mapping, e[1..]);
        try out.append(arena, e);
    }
    return out.items;
}

/// Parses the blank-separated code points of `codes` into `into`.
fn parseCodes(codes: []const u8, into: []u21) !void {
    var it = std.mem.tokenizeScalar(u8, codes, ' ');
    var i: usize = 0;
    while (it.next()) |c| : (i += 1) {
        if (i == into.len) return error.TooManyCodePoints;
        into[i] = try std.fmt.parseInt(u21, c, 16);
    }
}

/// The lowercase mappings of `SpecialCasing.txt` that hold in every context
/// and language and differ from the simple ones: those a full lowercasing
/// adds. Final_Sigma is the context-dependent one, which `src/markdown/unicode.zig`
/// applies itself.
fn parseSpecialLower(arena: Allocator, text: []const u8, simple: anytype) ![]Expansion {
    var out: std.ArrayList(Expansion) = .empty;
    errdefer out.deinit(arena);
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, std.mem.sliceTo(raw, '#'), " \r");
        if (line.len == 0) continue;
        var fields: [5][]const u8 = .{ "", "", "", "", "" };
        var it = std.mem.splitScalar(u8, line, ';');
        for (&fields) |*f| f.* = std.mem.trim(u8, it.next() orelse break, " ");
        if (fields[4].len > 0) continue;
        var e: Expansion = .{ try std.fmt.parseInt(u21, fields[0], 16), 0, 0, 0 };
        try parseCodes(fields[1], e[1..]);
        const same = e[2] == 0 and e[1] == (simple.get(e[0]) orelse e[0]);
        if (!same) try out.append(arena, e);
    }
    return out.items;
}

/// `ranges` sorted, with ranges that touch or overlap joined into one.
fn merged(arena: Allocator, ranges: []const Range) ![]Range {
    const sorted = try arena.dupe(Range, ranges);
    std.mem.sort(Range, sorted, {}, rangeLess);
    var out: std.ArrayList(Range) = .empty;
    errdefer out.deinit(arena);
    for (sorted) |r| {
        if (out.items.len > 0) {
            const last = &out.items[out.items.len - 1];
            if (r[0] <= last[1] + 1) {
                last[1] = @max(last[1], r[1]);
                continue;
            }
        }
        try out.append(arena, r);
    }
    return out.items;
}

fn rangeLess(_: void, a: Range, b: Range) bool {
    return a[0] < b[0];
}

fn writeUcd(w: *Io.Writer, files: Files) !void {
    const arena = files.arena;
    const data = try parseUnicodeData(arena, try files.readUcd("UnicodeData.txt"));
    const derived = try files.readUcd("DerivedCoreProperties.txt");
    const props = try files.readUcd("PropList.txt");
    const special = try files.readUcd("SpecialCasing.txt");
    const folding = try files.readUcd("CaseFolding.txt");
    try w.print(
        \\//! Tables from version {s} of the Unicode Character Database, which the
        \\//! Markdown flavors use to render headings and make their anchors. Generated
        \\//! by `tools/unicode-tables.sh`: run it again rather than edit this file.
        \\
        \\/// The version of the Unicode Character Database these tables come from.
        \\pub const version = "{s}";
        \\
    , .{ unicode_version, unicode_version });
    const alphabetic = try parseProperty(arena, derived, "Alphabetic");
    const case_ignorable = try parseProperty(arena, derived, "Case_Ignorable");
    const cased = try parseProperty(arena, derived, "Cased");
    const join_control = try parseProperty(arena, props, "Join_Control");
    const c = data.categories;
    const tables = [_]struct { []const u8, []const u8, []const Range }{
        .{ "alphabetic", "the derived property Alphabetic", alphabetic },
        .{ "case_ignorable", "the derived property Case_Ignorable", case_ignorable },
        .{ "cased", "the derived property Cased", cased },
        .{ "connector_punctuation", "the general category Pc", c.connector_punctuation.items },
        .{ "decimal_number", "the general category Nd", c.decimal_number.items },
        .{ "join_control", "the property Join_Control", join_control },
        .{ "letter", "a general category L", c.letter.items },
        .{ "mark", "a general category M", c.mark.items },
        .{ "number", "a general category N", c.number.items },
        .{ "punctuation", "a general category P", c.punctuation.items },
        .{ "space_separator", "the general category Zs", c.space_separator.items },
        .{ "symbol", "a general category S", c.symbol.items },
    };
    for (tables) |t| try writeRanges(w, t[0], t[1], try merged(arena, t[2]));
    try writePairs(w, data.lower.items);
    const special_lower = try parseSpecialLower(arena, special, data.simple_lower);
    try writeExpansions(w, "special_lower", special_lower,
        \\/// The lowercase mappings of SpecialCasing.txt that hold in every context
        \\/// and language, where they differ from the simple ones: each code point
        \\/// followed by the up to three it maps to, the unused ones zero, sorted.
    );
    try writeExpansions(w, "folding", try parseFolding(arena, folding),
        \\/// The full case foldings, statuses C and F of CaseFolding.txt: each code
        \\/// point followed by the up to three it folds to, the unused ones zero,
        \\/// sorted.
    );
}

fn writeRanges(w: *Io.Writer, name: []const u8, what: []const u8, ranges: []const Range) !void {
    try w.print(
        \\
        \\/// The code points with {s}, as sorted runs of first and
        \\/// last.
        \\pub const {s} = [_][2]u21{{
        \\
    , .{ what, name });
    for (ranges, 0..) |r, i| {
        const sep: []const u8 = if (i % 4 == 3 or i + 1 == ranges.len) ",\n" else ", ";
        const lead: []const u8 = if (i % 4 == 0) "    " else "";
        try w.print("{s}.{{ 0x{X}, 0x{X} }}{s}", .{ lead, r[0], r[1], sep });
    }
    try w.writeAll("};\n");
}

fn writePairs(w: *Io.Writer, pairs: []const [2]u21) !void {
    try w.writeAll(
        \\
        \\/// The simple lowercase mappings of UnicodeData.txt, as code point and
        \\/// lowercase, sorted.
        \\pub const lower = [_][2]u21{
        \\
    );
    for (pairs, 0..) |p, i| {
        const sep: []const u8 = if (i % 4 == 3 or i + 1 == pairs.len) ",\n" else ", ";
        const lead: []const u8 = if (i % 4 == 0) "    " else "";
        try w.print("{s}.{{ 0x{X}, 0x{X} }}{s}", .{ lead, p[0], p[1], sep });
    }
    try w.writeAll("};\n");
}

fn writeExpansions(
    w: *Io.Writer,
    name: []const u8,
    rows: []const Expansion,
    doc: []const u8,
) !void {
    try w.print("\n{s}\npub const {s} = [_][4]u21{{\n", .{ doc, name });
    for (rows, 0..) |e, i| {
        const sep: []const u8 = if (i % 2 == 1 or i + 1 == rows.len) ",\n" else ", ";
        const lead: []const u8 = if (i % 2 == 0) "    " else "";
        const row = "{s}.{{ 0x{X}, 0x{X}, 0x{X}, 0x{X} }}{s}";
        try w.print(row, .{ lead, e[0], e[1], e[2], e[3], sep });
    }
    try w.writeAll("};\n");
}

/// An HTML named character reference, without its `&` and `;`.
const Entity = struct {
    codepoints: [2]u21,
    name: []const u8,
};

fn entityLess(_: void, a: Entity, b: Entity) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

fn writeEntities(w: *Io.Writer, json: []const u8, arena: Allocator) !void {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
    var list: std.ArrayList(Entity) = .empty;
    errdefer list.deinit(arena);
    var it = parsed.object.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        // CommonMark reads only the names that end with a semicolon.
        if (!std.mem.endsWith(u8, key, ";")) continue;
        var e: Entity = .{ .codepoints = .{ 0, 0 }, .name = key[1 .. key.len - 1] };
        const cps = kv.value_ptr.object.get("codepoints").?.array.items;
        for (cps, 0..) |cp, i| e.codepoints[i] = @intCast(cp.integer);
        try list.append(arena, e);
    }
    std.mem.sort(Entity, list.items, {}, entityLess);
    try w.writeAll(
        \\//! The HTML named character references that CommonMark reads, those whose
        \\//! names end with a semicolon, from WHATWG's `entities.json`. Generated by
        \\//! `tools/unicode-tables.sh`: run it again rather than edit this file.
        \\
        \\/// A named character reference, without its `&` and `;`, and the one or two
        \\/// code points it stands for, the unused one zero.
        \\pub const Entity = struct {
        \\    codepoints: [2]u21,
        \\    name: []const u8,
        \\};
        \\
        \\/// Every named character reference, sorted by name.
        \\pub const entities = [_]Entity{
        \\
    );
    for (list.items) |e| {
        const row = "    .{{ .codepoints = .{{ 0x{X}, 0x{X} }}, .name = \"{s}\" }},\n";
        try w.print(row, .{ e.codepoints[0], e.codepoints[1], e.name });
    }
    try w.writeAll("};\n");
}
