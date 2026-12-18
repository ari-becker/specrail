//! The small subset of TOML v1.0 that metadata blocks and `specrail.toml` use:
//! bare keys, strings, integers, booleans, local dates, offset date-times and
//! arrays of those, and in `specrail.toml` only, arrays of tables. Everything
//! else is reported as unsupported.

const std = @import("std");
const Allocator = std.mem.Allocator;
const date = @import("date.zig");
const diag = @import("../diag.zig");

/// An offset date-time.
pub const DateTime = struct {
    /// Seconds since the epoch.
    seconds: i64,
    /// The value as written.
    text: []const u8,
};

/// An array element and its 1-based position.
pub const Item = struct {
    value: Value,
    line: u32,
    column: u32,
    /// The value as written.
    text: []const u8,
};

/// A value of one of the supported types.
pub const Value = union(enum) {
    array: []const Item,
    boolean: bool,
    date: date.Date,
    datetime: DateTime,
    integer: i64,
    string: []const u8,

    /// The type's name, for error messages.
    pub fn kind(v: Value) []const u8 {
        return switch (v) {
            .array => "an array",
            .boolean => "a boolean",
            .date => "a local date",
            .datetime => "an offset date-time",
            .integer => "an integer",
            .string => "a string",
        };
    }
};

/// A `key = value` line.
pub const Entry = struct {
    key: []const u8,
    value: Value,
    /// The value as written, which may span several lines.
    text: []const u8,
    /// 1-based position of the key.
    line: u32,
    column: u32,
    /// 1-based column of the value, which starts on the key's line.
    value_column: u32,
};

/// One table of an array of tables: a `[[name]]` header, and the entries
/// after it up to the next header.
pub const Table = struct {
    /// The bare key between the brackets.
    name: []const u8,
    /// 1-based position of the header.
    line: u32,
    column: u32,
    entries: []const Entry,

    /// The entry for `key`, if the table has one.
    pub fn get(t: Table, key: []const u8) ?Entry {
        for (t.entries) |e| if (std.mem.eql(u8, e.key, key)) return e;
        return null;
    }
};

/// A parsed document.
pub const Document = struct {
    /// The entries before the first table.
    entries: []const Entry,
    /// The tables of every array of tables, in the order of their headers.
    tables: []const Table = &.{},
    /// Lines (1-based) that hold a comment.
    comment_lines: []const u32,

    /// The entry for `key`, if the document has one before its first table.
    pub fn get(doc: Document, key: []const u8) ?Entry {
        for (doc.entries) |e| if (std.mem.eql(u8, e.key, key)) return e;
        return null;
    }
};

/// Where the byte at `offset` of a string is in `token`, the string as it is
/// written, with its quotes: that of the escape that gives it, if one does,
/// and that of the closing quote for the offset after the last byte.
pub fn offsetIn(token: []const u8, offset: usize) usize {
    // Only a basic string escapes anything.
    if (token[0] != '"') return 1 + offset;
    var at: usize = 1;
    var read: usize = 0;
    while (read < offset and at < token.len - 1) {
        var width: usize = 1;
        var gives: usize = 1;
        if (token[at] == '\\') {
            const digits: usize = switch (token[at + 1]) {
                'u' => 4,
                'U' => 8,
                else => 0,
            };
            width = 2 + digits;
            if (digits > 0) {
                const hex = token[at + 2 ..][0..digits];
                const cp = std.fmt.parseInt(u21, hex, 16) catch 0;
                gives = std.unicode.utf8CodepointSequenceLength(cp) catch 1;
            }
        }
        // A byte inside a character that one escape gives is at the escape.
        if (read + gives > offset) break;
        read += gives;
        at += width;
    }
    return at;
}

/// What a document may hold beyond the subset every document shares.
pub const Options = struct {
    /// `[[name]]` headers, each starting a table of an array of tables, as
    /// `specrail.toml` may hold. Metadata blocks hold no tables at all.
    array_tables: bool = false,
};

/// Why a document does not parse, and where.
pub const Error = struct {
    line: u32,
    column: u32,
    /// `invalid_toml`, or the code of the construct specrail does not
    /// support.
    code: diag.Code,
    message: []const u8,
};

/// A parsed document, or its first error.
pub const Result = union(enum) {
    err: Error,
    ok: Document,
};

/// Parses a document in the supported subset of TOML, without tables.
pub fn parse(arena: Allocator, text: []const u8) Allocator.Error!Result {
    return parseWith(arena, text, .{});
}

/// Parses a document in the supported subset of TOML, with what `options`
/// allows beyond it.
pub fn parseWith(arena: Allocator, text: []const u8, options: Options) Allocator.Error!Result {
    const all = try parseAll(arena, text, options);
    if (all.errors.len > 0) return .{ .err = all.errors[0] };
    return .{ .ok = all.document };
}

/// Every error of a document, and what parses of it.
pub const Parsed = struct {
    /// The statements that parse, without those that do not.
    document: Document,
    /// In the order of the text.
    errors: []const Error,
};

/// Parses a document as `parseWith` does, but goes on past each statement
/// that does not parse, at the next line that starts a statement, so that
/// every error is found in one pass.
pub fn parseAll(arena: Allocator, text: []const u8, options: Options) Allocator.Error!Parsed {
    var p: Parser = .{ .arena = arena, .text = text, .options = options };
    var errors: std.ArrayList(Error) = .empty;
    errdefer errors.deinit(arena);
    while (p.pos < p.text.len) {
        p.statement() catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => {
                try errors.append(arena, p.failure.?);
                p.recover();
            },
        };
    }
    try p.endTable();
    const top = if (p.tables.items.len > 0) p.top else p.entries.items;
    return .{
        .document = .{
            .entries = top,
            .tables = p.tables.items,
            .comment_lines = p.comments.items,
        },
        .errors = try errors.toOwnedSlice(arena),
    };
}

/// A 1-based line and column in the document.
const Position = struct {
    line: u32,
    column: u32,
};

const Parser = struct {
    arena: Allocator,
    text: []const u8,
    options: Options = .{},
    pos: usize = 0,
    line: u32 = 1,
    line_start: usize = 0,
    /// The entries of the table being read, or of the top level before the
    /// first table.
    entries: std.ArrayList(Entry) = .empty,
    /// The entries of the top level, once the first table has started.
    top: []const Entry = &.{},
    tables: std.ArrayList(Table) = .empty,
    comments: std.ArrayList(u32) = .empty,
    failure: ?Error = null,

    const Fail = error{ Invalid, OutOfMemory };

    fn column(p: *const Parser) u32 {
        return @intCast(p.pos - p.line_start + 1);
    }

    fn failAt(
        p: *Parser,
        code: diag.Code,
        at: Position,
        comptime fmt: []const u8,
        args: anytype,
    ) Fail {
        p.failure = .{
            .line = at.line,
            .column = at.column,
            .code = code,
            .message = try p.arena.print(fmt, args),
        };
        return error.Invalid;
    }

    fn fail(p: *Parser, code: diag.Code, comptime fmt: []const u8, args: anytype) Fail {
        return p.failAt(code, .{ .line = p.line, .column = p.column() }, fmt, args);
    }

    fn peek(p: *const Parser) ?u8 {
        return if (p.pos < p.text.len) p.text[p.pos] else null;
    }

    fn atLineEnd(p: *const Parser) bool {
        const c = p.peek() orelse return true;
        if (c == '\n') return true;
        return c == '\r' and p.pos + 1 < p.text.len and p.text[p.pos + 1] == '\n';
    }

    fn newline(p: *Parser) void {
        if (p.peek() == '\r') p.pos += 1;
        if (p.peek() == '\n') p.pos += 1;
        p.line += 1;
        p.line_start = p.pos;
    }

    fn skipSpaces(p: *Parser) void {
        while (p.peek()) |c| {
            if (c != ' ' and c != '\t') return;
            p.pos += 1;
        }
    }

    fn comment(p: *Parser) Fail!void {
        try p.comments.append(p.arena, p.line);
        while (!p.atLineEnd()) p.pos += 1;
    }

    /// Reads what starts at the current position: a blank line, a comment,
    /// a header, or a key and its value.
    fn statement(p: *Parser) Fail!void {
        p.skipSpaces();
        const c = p.peek() orelse return;
        if (p.atLineEnd()) return p.newline();
        if (c == '#') return p.comment();
        if (c == '[') return p.header();
        {
            if (c == '"' or c == '\'') {
                return p.fail(.unsupported_quoted_key, "quoted keys are not supported", .{});
            }
            const key_at: Position = .{ .line = p.line, .column = p.column() };
            const start = p.pos;
            while (p.peek()) |k| {
                if (!isBareKeyChar(k)) break;
                p.pos += 1;
            }
            if (p.pos == start) return p.fail(.invalid_toml, "expected a key", .{});
            const key = p.text[start..p.pos];
            p.skipSpaces();
            if (p.peek() == '.') return p.fail(
                .unsupported_dotted_key,
                "dotted keys are not supported",
                .{},
            );
            if (p.peek() != '=') return p.fail(
                .invalid_toml,
                "expected '=' after the key '{s}'",
                .{key},
            );
            p.pos += 1;
            p.skipSpaces();
            const value_start = p.pos;
            const value_column = p.column();
            const v = try p.value();
            const value_text = p.text[value_start..p.pos];
            p.skipSpaces();
            if (p.peek() == '#') try p.comment();
            if (!p.atLineEnd()) return p.fail(
                .invalid_toml,
                "unexpected text after the value of '{s}'",
                .{key},
            );
            for (p.entries.items) |e| {
                if (std.mem.eql(u8, e.key, key)) return p.failAt(
                    .duplicate_key,
                    key_at,
                    "duplicate key '{s}'",
                    .{key},
                );
            }
            try p.entries.append(
                p.arena,
                .{
                    .key = key,
                    .value = v,
                    .text = value_text,
                    .line = key_at.line,
                    .column = key_at.column,
                    .value_column = value_column,
                },
            );
        }
    }

    /// Skips the rest of a statement that did not parse: the rest of its
    /// line, and the lines after it that cannot start a statement, such as
    /// the items of an array it opened.
    fn recover(p: *Parser) void {
        while (!p.atLineEnd()) p.pos += 1;
        while (p.pos < p.text.len) {
            p.newline();
            var at = p.pos;
            while (at < p.text.len and (p.text[at] == ' ' or p.text[at] == '\t')) at += 1;
            if (at == p.text.len) return;
            const c = p.text[at];
            if (c == '\n' or c == '\r' or c == '#' or c == '[' or isBareKeyChar(c)) return;
            while (!p.atLineEnd()) p.pos += 1;
        }
    }

    /// Reads a `[[name]]` header, which ends the table before it and starts
    /// a new one.
    fn header(p: *Parser) Fail!void {
        if (!p.options.array_tables) return p.fail(
            .unsupported_table,
            "tables are not supported",
            .{},
        );
        if (!p.startsWith("[[")) {
            return p.fail(
                .unsupported_table,
                "tables are not supported, only arrays of tables, [[name]]",
                .{},
            );
        }
        const at: Position = .{ .line = p.line, .column = p.column() };
        p.pos += 2;
        p.skipSpaces();
        const start = p.pos;
        while (p.peek()) |k| {
            if (!isBareKeyChar(k)) break;
            p.pos += 1;
        }
        if (p.pos == start) {
            const quoted = p.peek() == '"' or p.peek() == '\'';
            if (quoted) return p.fail(
                .unsupported_quoted_key,
                "quoted keys are not supported",
                .{},
            );
            return p.fail(.invalid_toml, "expected a bare key as the name of the table", .{});
        }
        const name = p.text[start..p.pos];
        p.skipSpaces();
        if (p.peek() == '.') return p.fail(
            .unsupported_dotted_key,
            "dotted keys are not supported",
            .{},
        );
        if (!p.startsWith("]]")) return p.fail(.invalid_toml, "expected ']]' after [[{s}", .{name});
        p.pos += 2;
        p.skipSpaces();
        if (p.peek() == '#') try p.comment();
        if (!p.atLineEnd()) return p.fail(.invalid_toml, "unexpected text after [[{s}]]", .{name});
        try p.endTable();
        if (p.tables.items.len == 0) p.top = try p.entries.toOwnedSlice(p.arena);
        try p.tables.append(p.arena, .{
            .name = name,
            .line = at.line,
            .column = at.column,
            .entries = &.{},
        });
    }

    /// Gives the table being read the entries read since its header.
    fn endTable(p: *Parser) Allocator.Error!void {
        if (p.tables.items.len == 0) return;
        const last = &p.tables.items[p.tables.items.len - 1];
        last.entries = try p.entries.toOwnedSlice(p.arena);
    }

    fn startsWith(p: *const Parser, s: []const u8) bool {
        return std.mem.startsWith(u8, p.text[p.pos..], s);
    }

    fn value(p: *Parser) Fail!Value {
        if (p.atLineEnd()) return p.fail(.invalid_toml, "expected a value", .{});
        switch (p.peek().?) {
            '"' => {
                if (p.startsWith("\"\"\"")) return p.fail(
                    .unsupported_multi_line_string,
                    "multi-line strings are not supported",
                    .{},
                );
                return .{ .string = try p.basicString() };
            },
            '\'' => {
                if (p.startsWith("'''")) return p.fail(
                    .unsupported_multi_line_string,
                    "multi-line strings are not supported",
                    .{},
                );
                return .{ .string = try p.literalString() };
            },
            '[' => return .{ .array = try p.array() },
            '{' => return p.fail(.unsupported_inline_table, "inline tables are not supported", .{}),
            else => return p.scalar(),
        }
    }

    fn basicString(p: *Parser) Fail![]const u8 {
        p.pos += 1;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(p.arena);
        while (p.pos < p.text.len) {
            if (p.atLineEnd()) return p.fail(.invalid_toml, "unterminated string", .{});
            const c = p.peek().?;
            if (c == '"') {
                p.pos += 1;
                return out.toOwnedSlice(p.arena);
            }
            if (c == '\\') {
                // Errors in an escape sequence point at its backslash.
                const at: Position = .{ .line = p.line, .column = p.column() };
                p.pos += 1;
                // Only multi-line strings, which are not supported, continue
                // past a backslash at the end of a line.
                if (p.atLineEnd()) return p.fail(.invalid_toml, "unterminated string", .{});
                const e = p.peek().?;
                p.pos += 1;
                switch (e) {
                    'b' => try out.append(p.arena, 0x08),
                    't' => try out.append(p.arena, '\t'),
                    'n' => try out.append(p.arena, '\n'),
                    'f' => try out.append(p.arena, 0x0c),
                    'r' => try out.append(p.arena, '\r'),
                    '"' => try out.append(p.arena, '"'),
                    '\\' => try out.append(p.arena, '\\'),
                    'u', 'U' => {
                        const n: usize = if (e == 'u') 4 else 8;
                        const rest = p.text[p.pos..];
                        const digits = if (rest.len >= n) rest[0..n] else "";
                        const cp = std.fmt.parseInt(u21, digits, 16) catch
                            return p.failAt(.invalid_toml, at, "invalid unicode escape", .{});
                        var buf: [4]u8 = undefined;
                        const len = std.unicode.utf8Encode(cp, &buf) catch
                            return p.failAt(.invalid_toml, at, "invalid unicode escape", .{});
                        try out.appendSlice(p.arena, buf[0..len]);
                        p.pos += n;
                    },
                    // A message names only a character that prints as itself.
                    else => if (std.ascii.isPrint(e)) {
                        return p.failAt(.invalid_toml, at, "invalid escape sequence '\\{c}'", .{e});
                    } else {
                        return p.failAt(.invalid_toml, at, "invalid escape sequence", .{});
                    },
                }
                continue;
            }
            if (c < 0x20 and c != '\t') return p.fail(
                .invalid_toml,
                "control character in string",
                .{},
            );
            try out.append(p.arena, c);
            p.pos += 1;
        }
        return p.fail(.invalid_toml, "unterminated string", .{});
    }

    fn literalString(p: *Parser) Fail![]const u8 {
        p.pos += 1;
        const start = p.pos;
        while (!p.atLineEnd()) : (p.pos += 1) {
            if (p.peek().? == '\'') break;
        } else return p.fail(.invalid_toml, "unterminated string", .{});
        const s = p.text[start..p.pos];
        p.pos += 1;
        return s;
    }

    fn skipArrayFiller(p: *Parser) Fail!void {
        while (p.pos < p.text.len) {
            p.skipSpaces();
            const c = p.peek() orelse return;
            if (p.atLineEnd()) {
                p.newline();
                continue;
            }
            if (c == '#') {
                try p.comment();
                continue;
            }
            return;
        }
    }

    fn array(p: *Parser) Fail![]const Item {
        p.pos += 1;
        var items: std.ArrayList(Item) = .empty;
        errdefer items.deinit(p.arena);
        while (p.pos < p.text.len) {
            try p.skipArrayFiller();
            const c = p.peek() orelse return p.fail(.invalid_toml, "unterminated array", .{});
            if (c == ']') {
                p.pos += 1;
                return items.toOwnedSlice(p.arena);
            }
            const line = p.line;
            const col = p.column();
            const start = p.pos;
            const v = try p.value();
            try items.append(
                p.arena,
                .{ .value = v, .line = line, .column = col, .text = p.text[start..p.pos] },
            );
            try p.skipArrayFiller();
            const d = p.peek() orelse return p.fail(.invalid_toml, "unterminated array", .{});
            if (d == ',') {
                p.pos += 1;
            } else if (d == ']') {
                p.pos += 1;
                return items.toOwnedSlice(p.arena);
            } else return p.fail(.invalid_toml, "expected ',' or ']' in the array", .{});
        }
        return p.fail(.invalid_toml, "unterminated array", .{});
    }

    fn scanToken(p: *Parser) void {
        while (p.peek()) |c| {
            if (isScalarEnd(c)) return;
            p.pos += 1;
        }
    }

    fn scalar(p: *Parser) Fail!Value {
        const at: Position = .{ .line = p.line, .column = p.column() };
        const start = p.pos;
        p.scanToken();
        // TOML allows a space instead of `T` between the date and the time.
        const rest = p.text[p.pos..];
        const spaced_time = p.pos - start == 10 and rest.len > 3 and rest[0] == ' ' and
            std.ascii.isDigit(rest[1]) and std.ascii.isDigit(rest[2]) and rest[3] == ':';
        if (spaced_time) {
            p.pos += 1;
            p.scanToken();
        }
        const tok = p.text[start..p.pos];
        if (tok.len == 0) return p.failAt(.invalid_toml, at, "expected a value", .{});
        if (std.mem.eql(u8, tok, "true")) return .{ .boolean = true };
        if (std.mem.eql(u8, tok, "false")) return .{ .boolean = false };
        if (date.looksLikeDate(tok)) {
            if (tok.len == 10) {
                const d = date.parseDate(tok) orelse {
                    return p.failAt(.invalid_toml, at, "invalid date '{s}'", .{tok});
                };
                return .{ .date = d };
            }
            return switch (date.parseOffsetDateTime(tok)) {
                .ok => |s| .{ .datetime = .{ .seconds = s, .text = tok } },
                .no_offset => p.failAt(
                    .date_time_without_offset,
                    at,
                    "date-times without an offset are not supported, since machines in " ++
                        "different time zones would read them differently: '{s}'",
                    .{tok},
                ),
                .invalid => p.failAt(.invalid_toml, at, "invalid date-time '{s}'", .{tok}),
            };
        }
        if (tok.len >= 3 and std.ascii.isDigit(tok[0]) and tok[2] == ':') {
            return p.failAt(
                .unsupported_local_time,
                at,
                "local times are not supported: '{s}'",
                .{tok},
            );
        }
        if (isFloat(tok)) return p.failAt(
            .unsupported_float,
            at,
            "floats are not supported: '{s}'",
            .{tok},
        );
        const n = std.fmt.parseInt(
            i64,
            tok,
            0,
        ) catch return p.failAt(.invalid_toml, at, "invalid value '{s}'", .{tok});
        return .{ .integer = n };
    }
};

fn isBareKeyChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

fn isScalarEnd(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\n', '\r', ',', ']', '#' => true,
        else => false,
    };
}

/// Whether `tok` is a TOML float: `inf` or `nan`, or a decimal integer part
/// followed by a fractional part, an exponent or both, each signed or not.
/// A bare word, such as `planned`, is none: it is not TOML at all.
fn isFloat(tok: []const u8) bool {
    const t = if (tok.len > 0 and (tok[0] == '+' or tok[0] == '-')) tok[1..] else tok;
    if (std.mem.eql(u8, t, "inf") or std.mem.eql(u8, t, "nan")) return true;
    const whole = digitRun(t);
    if (whole == 0) return false;
    var rest = t[whole..];
    var decimal = false;
    if (rest.len > 0 and rest[0] == '.') {
        const n = digitRun(rest[1..]);
        if (n == 0) return false;
        rest = rest[1 + n ..];
        decimal = true;
    }
    if (rest.len > 0 and (rest[0] == 'e' or rest[0] == 'E')) {
        var exponent = rest[1..];
        if (exponent.len > 0 and (exponent[0] == '+' or exponent[0] == '-')) {
            exponent = exponent[1..];
        }
        const n = digitRun(exponent);
        if (n == 0) return false;
        rest = exponent[n..];
        decimal = true;
    }
    return decimal and rest.len == 0;
}

/// The length of the run of digits and underscores that `s` starts with,
/// when it starts with a digit, and 0 when it does not.
fn digitRun(s: []const u8) usize {
    if (s.len == 0 or !std.ascii.isDigit(s[0])) return 0;
    var n: usize = 1;
    while (n < s.len and (std.ascii.isDigit(s[n]) or s[n] == '_')) n += 1;
    return n;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn expectOk(arena: Allocator, text: []const u8) !Document {
    return switch (try parse(arena, text)) {
        .ok => |doc| doc,
        .err => |e| {
            std.debug.print(
                "unexpected TOML error {d}:{d}: {s}\n",
                .{ e.line, e.column, e.message },
            );
            return error.TestUnexpectedResult;
        },
    };
}

fn expectErr(arena: Allocator, text: []const u8, needle: []const u8) !Error {
    switch (try parse(arena, text)) {
        .ok => return error.TestUnexpectedResult,
        .err => |e| {
            if (std.mem.find(u8, e.message, needle) == null) {
                std.debug.print("expected '{s}' in '{s}'\n", .{ needle, e.message });
                return error.TestUnexpectedResult;
            }
            return e;
        },
    }
}

// specrail: verifies specs/format/metadata.spec.md § 2.1 Supported syntax
test "the supported subset parses" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const doc = try expectOk(arena,
        \\# a comment
        \\
        \\basic   = "a \"quoted\" \u00a7 string" # trailing comment
        \\literal = 'C:\path'
        \\count   = 1_000
        \\hex     = 0x10
        \\flag    = true
        \\due     = 2027-06-29
        \\until   = 2026-11-17T16:00:00Z
        \\list    = [
        \\  "one",
        \\  'two', # comment inside an array
        \\]
        \\empty   = []
    );
    try testing.expectEqualStrings("a \"quoted\" § string", doc.get("basic").?.value.string);
    try testing.expectEqualStrings("C:\\path", doc.get("literal").?.value.string);
    try testing.expectEqual(@as(i64, 1000), doc.get("count").?.value.integer);
    try testing.expectEqual(@as(i64, 16), doc.get("hex").?.value.integer);
    try testing.expect(doc.get("flag").?.value.boolean);
    try testing.expectEqual(@as(u8, 29), doc.get("due").?.value.date.day);
    try testing.expectEqualStrings("2026-11-17T16:00:00Z", doc.get("until").?.value.datetime.text);
    const list = doc.get("list").?.value.array;
    try testing.expectEqual(@as(usize, 2), list.len);
    try testing.expectEqualStrings("two", list[1].value.string);
    try testing.expectEqual(@as(u32, 12), list[1].line);
    try testing.expectEqual(@as(usize, 0), doc.get("empty").?.value.array.len);
    try testing.expectEqualSlices(u32, &.{ 1, 3, 12 }, doc.comment_lines);
}

// specrail: verifies specs/format/metadata.spec.md § 2.2 Unsupported syntax
test "constructs outside the subset are errors that name the construct and its line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    _ = try expectErr(arena, "[table]", "tables");
    _ = try expectErr(arena, "a = { b = 1 }", "inline tables");
    _ = try expectErr(arena, "a.b = 1", "dotted keys");
    _ = try expectErr(arena, "\"a\" = 1", "quoted keys");
    _ = try expectErr(arena, "a = \"\"\"x\"\"\"", "multi-line strings");
    _ = try expectErr(arena, "a = 1.5", "floats");
    _ = try expectErr(arena, "a = 1e5", "floats");
    _ = try expectErr(arena, "a = -inf", "floats");
    _ = try expectErr(arena, "a = 07:30:00", "local times");
    const e = try expectErr(arena, "ok = 1\nb = 2026-11-17T16:00:00", "without an offset");
    try testing.expectEqual(@as(u32, 2), e.line);
    // A document with several of them has each reported, at its line, and
    // what is in the subset still read.
    const several = try parseAll(arena,
        \\a = 1.5
        \\b = { c = 1 }
        \\d = 2
        \\e.f = 3
        \\g = [
        \\  07:30:00,
        \\]
        \\h = "kept"
    , .{});
    try testing.expectEqual(@as(usize, 4), several.errors.len);
    for (several.errors, [_]u32{ 1, 2, 4, 6 }, [_][]const u8{
        "floats", "inline tables", "dotted keys", "local times",
    }) |err, line, construct| {
        try testing.expectEqual(line, err.line);
        try testing.expect(std.mem.find(u8, err.message, construct) != null);
    }
    try testing.expectEqual(@as(i64, 2), several.document.get("d").?.value.integer);
    try testing.expectEqualStrings("kept", several.document.get("h").?.value.string);
}

// specrail: verifies specs/format/metadata.spec.md § 2.3 Duplicate keys
test "a key that appears twice is an error" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const e = try expectErr(arena_state.allocator(), "a = 1\nb = 2\na = 3", "duplicate key 'a'");
    try testing.expectEqual(@as(u32, 3), e.line);
}

// specrail: verifies specs/format/metadata.spec.md § 2.4 Arrays of tables in specrail.toml
test "arrays of tables parse where they are allowed, and only there" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\spec_root = "specs"
        \\
        \\[[platforms]]  # a comment
        \\name    = "android"
        \\include = ["a/**"]
        \\
        \\[[ platforms ]]
        \\name    = "ios"
        \\
    ;
    const doc = switch (try parseWith(arena, text, .{ .array_tables = true })) {
        .ok => |d| d,
        .err => return error.TestUnexpectedResult,
    };
    // The keys before the first header belong to no table, and a key may
    // appear once in each table.
    try testing.expectEqual(@as(usize, 1), doc.entries.len);
    try testing.expectEqualStrings("spec_root", doc.entries[0].key);
    try testing.expectEqual(@as(usize, 2), doc.tables.len);
    try testing.expectEqualStrings("platforms", doc.tables[0].name);
    try testing.expectEqual(@as(u32, 3), doc.tables[0].line);
    try testing.expectEqual(@as(usize, 2), doc.tables[0].entries.len);
    // Each header starts a table that holds the lines after it, up to the
    // next header: `include` is the first table's, not the second's.
    try testing.expectEqualStrings("\"ios\"", doc.tables[1].get("name").?.text);
    try testing.expectEqual(@as(?Entry, null), doc.tables[1].get("include"));
    // A table, a key given twice in one table, and a header that is not
    // `[[<key>]]` with a bare key are errors, even in specrail.toml.
    const cases = [_]struct { text: []const u8, message: []const u8 }{
        .{ .text = "[[t]]\nname = 1\nname = 2\n", .message = "duplicate key 'name'" },
        .{ .text = "[t]\n", .message = "tables are not supported, only arrays of tables" },
        .{ .text = "[[a.b]]\n", .message = "dotted keys are not supported" },
        .{ .text = "[[\"t\"]]\n", .message = "quoted keys are not supported" },
        .{ .text = "[[]]\n", .message = "expected a bare key as the name of the table" },
        .{ .text = "[[t]\n", .message = "expected ']]' after [[t" },
        .{ .text = "[[t]] x\n", .message = "unexpected text after [[t]]" },
    };
    for (cases) |c| {
        switch (try parseWith(arena, c.text, .{ .array_tables = true })) {
            .ok => return error.TestUnexpectedResult,
            .err => |e| try testing.expectEqualStrings(c.message, e.message[0..c.message.len]),
        }
    }
    // A metadata block holds no tables at all, and each one is reported.
    _ = try expectErr(arena, "[[platforms]]\nname = \"ios\"\n", "tables are not supported");
    const tables = try parseAll(arena, "[[platforms]]\nname = \"ios\"\n[t]\nx = 1\n", .{});
    try testing.expectEqual(@as(usize, 2), tables.errors.len);
    for (tables.errors, [_]u32{ 1, 3 }) |err, line| {
        try testing.expectEqual(line, err.line);
        try testing.expectEqualStrings("tables are not supported", err.message);
    }
}

// specrail: verifies specs/format/metadata.spec.md § 2.6 Text that is not TOML
test "each statement that is not TOML is an error that says where and what was expected" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = try parseAll(arena,
        \\a = "unterminated
        \\b 2
        \\c = 1 2
        \\d = [1 2]
        \\e = 2027-02-30
        \\f = "ok"
        \\= 1
        \\g = planned
        \\h = 1.2.3
    , .{});
    const want = [_]struct { line: u32, column: u32, message: []const u8 }{
        .{ .line = 1, .column = 18, .message = "unterminated string" },
        .{ .line = 2, .column = 3, .message = "expected '=' after the key 'b'" },
        .{ .line = 3, .column = 7, .message = "unexpected text after the value of 'c'" },
        .{ .line = 4, .column = 8, .message = "expected ',' or ']' in the array" },
        .{ .line = 5, .column = 5, .message = "invalid date '2027-02-30'" },
        .{ .line = 7, .column = 1, .message = "expected a key" },
        // A bare word, and what only looks like a float, are not values.
        .{ .line = 8, .column = 5, .message = "invalid value 'planned'" },
        .{ .line = 9, .column = 5, .message = "invalid value '1.2.3'" },
    };
    for (parsed.errors, 0..) |err, i| {
        errdefer std.debug.print(
            "error {d}: {d}:{d}: {s}\n",
            .{ i, err.line, err.column, err.message },
        );
        try testing.expect(i < want.len);
        try testing.expectEqual(want[i].line, err.line);
        try testing.expectEqual(want[i].column, err.column);
        try testing.expectEqualStrings(want[i].message, err.message);
    }
    try testing.expectEqual(want.len, parsed.errors.len);
    try testing.expectEqualStrings("ok", parsed.document.get("f").?.value.string);
}

test "an error in an escape sequence points at its backslash, on its line" {
    // Found by fuzzing: a backslash at the end of a line took the line break
    // for the character it escapes, and the error pointed past the line, with
    // the line break in its message.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "a = \"x\\\nb = 1", "a = \"x\\\r\nb = 1", "a = \"x\\" }) |text| {
        const ended = try expectErr(arena, text, "unterminated string");
        try testing.expectEqual(Position{ .line = 1, .column = 8 }, Position{
            .line = ended.line,
            .column = ended.column,
        });
    }
    const unknown = try expectErr(arena, "a = \"x\\q\"", "invalid escape sequence '\\q'");
    try testing.expectEqual(@as(u32, 7), unknown.column);
    const control = try expectErr(arena, "a = \"x\\\x01\"", "invalid escape sequence");
    try testing.expectEqual(@as(u32, 7), control.column);
    try testing.expectEqualStrings("invalid escape sequence", control.message);
    const unicode = try expectErr(arena, "a = \"\\u12\"", "invalid unicode escape");
    try testing.expectEqual(@as(u32, 6), unicode.column);
}

// ---------------------------------------------------------------- fuzz tests

const fuzzing = @import("../testing/fuzzing.zig");

/// Expects `entries` to have unique keys, each on one of the text's `lines`.
fn expectEntries(entries: []const Entry, lines: u32) !void {
    for (entries, 0..) |entry, i| {
        try testing.expect(entry.line >= 1);
        try testing.expect(entry.line <= lines);
        for (entries[0..i]) |earlier| {
            try testing.expect(!std.mem.eql(u8, earlier.key, entry.key));
        }
    }
}

/// Any text parses to a document whose keys are unique, in each table and
/// before the first, and lie in the text, or to an error at a position in
/// the text. Only a document that may hold arrays of tables has tables.
fn anyDocument(_: void, smith: *testing.Smith) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pieces = [_][]const u8{
        "a = 1",
        "b = \"x\"",
        "c = [1, 2,",
        "]",
        "d = 2026-11-18T00:00:00Z",
        "e = 'lit'",
        "# note",
        "a = true",
        "f = [\"x\", ['y']]",
        "g = 1.5",
        "[table]",
        "h = {}",
        "",
        "i = \"\\t\\u00e9\"",
        "j = \"a\\",
        "k = \"a\\\r",
        "l = \"\\q\"",
        "m = \"\\u12\"",
        "n = \"\\\t\"",
        "[[t]]",
        "[[ u ]] # note",
        "[[t]",
    };
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(arena);
    var buf: [24]u8 = undefined;
    // The fuzzer ends the document; a seed ends it when its bytes run out.
    while (!smith.eosWeightedSimple(7, 1)) {
        // Mostly the lines above, and every time in a seed read back, which
        // takes false; otherwise any bytes.
        const piece = if (smith.boolWeighted(3, 1))
            fuzzing.bytes(smith, &buf)
        else
            fuzzing.pick(smith, &pieces);
        try text.appendSlice(arena, piece);
        try text.append(arena, '\n');
    }
    const lines: u32 = @intCast(std.mem.count(u8, text.items, "\n") + 1);
    const options: Options = .{ .array_tables = smith.value(bool) };
    switch (try parseWith(arena, text.items, options)) {
        .err => |e| {
            try testing.expect(e.line >= 1);
            try testing.expect(e.line <= lines);
            try testing.expect(e.column >= 1);
            // The column is on the line, or just past its last character.
            var it = std.mem.splitScalar(u8, text.items, '\n');
            for (1..e.line) |_| _ = it.next();
            const line = it.next().?;
            const len = line.len - @intFromBool(std.mem.endsWith(u8, line, "\r"));
            try testing.expect(e.column <= len + 1);
            // A message is one line.
            try testing.expect(std.mem.findAny(u8, e.message, "\r\n") == null);
        },
        .ok => |doc| {
            try expectEntries(doc.entries, lines);
            if (!options.array_tables) try testing.expectEqual(@as(usize, 0), doc.tables.len);
            for (doc.tables) |t| {
                try testing.expect(t.line >= 1 and t.line <= lines);
                try expectEntries(t.entries, lines);
            }
        },
    }
}

test "a byte of a string is found where the string is written, past its escapes" {
    const token = "\"a\\\"b\\u00a7\\U0001f600c\"";
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const doc = (try parse(arena, try std.mem.concat(arena, u8, &.{ "k  = ", token }))).ok;
    const e = doc.get("k").?;
    try testing.expectEqual(@as(u32, 6), e.value_column);
    try testing.expectEqualStrings("a\"b§\u{1f600}c", e.value.string);
    const at = [_]struct { usize, []const u8 }{
        .{ 0, "a" },       .{ 1, "\\\"" },                .{ 2, "b" },
        .{ 3, "\\u00a7" }, .{ 4, "\\u00a7" },             .{ 5, "\\U0001f600" },
        .{ 9, "c" },       .{ e.value.string.len, "\"" },
    };
    for (at) |x| {
        const written = token[offsetIn(token, x[0])..];
        try testing.expect(std.mem.startsWith(u8, written, x[1]));
    }
    try testing.expectEqual(token.len - 1, offsetIn(token, e.value.string.len));
    // A literal string escapes nothing.
    try testing.expectEqual(@as(usize, 3), offsetIn("'\\u00a7'", 2));
}

// specrail: see specs/format/metadata.spec.md § 2.3 Duplicate keys
// specrail: see specs/format/metadata.spec.md § 2.4 Arrays of tables in specrail.toml
test "fuzz: any text is a document or an error inside it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const corpus = try fuzzing.seeds(arena_state.allocator(), &.{});
    try testing.fuzz({}, anyDocument, .{ .corpus = corpus });
}
