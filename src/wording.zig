//! The wording of the judge's question (`specs/cli/judge.spec.md` § 1.6):
//! the question, as a template, and what the answers yes and no mean. Each
//! provider has its own, and `specrail.toml` can replace any part of it, to
//! try other words.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// How the judge's question is worded.
pub const Wording = struct {
    /// The question, with placeholders for what it asks about.
    question: []const u8,
    /// What the answer yes means.
    yes_means: []const u8,
    /// What the answer no means.
    no_means: []const u8,
};

/// What a question's placeholders stand for.
pub const Values = struct {
    /// The requirement's keyword, such as `MUST`: `{keyword}`.
    keyword: []const u8,
    /// The requirement's sentence, with its keyword marked: `{sentence}`.
    sentence: []const u8,
    /// For a cell, ` on the platform <name>`, and nothing for a leaf without
    /// a scope: `{on_platform}`.
    on_platform: []const u8,
};

/// The placeholders a question can hold, as `{keyword}` holds one.
const Placeholder = std.meta.FieldEnum(Values);

/// A piece of a template: text to keep as it is, or a placeholder's name.
const Piece = union(enum) {
    placeholder: []const u8,
    text: []const u8,
};

/// The pieces of a template, in order. `{` and a name of lowercase letters
/// and `_` closed by `}` is a placeholder, `{{` and `}}` are a brace each,
/// and anything else is text.
const Pieces = struct {
    rest: []const u8,

    fn next(p: *Pieces) ?Piece {
        if (p.rest.len == 0) return null;
        if (std.mem.startsWith(u8, p.rest, "{{") or std.mem.startsWith(u8, p.rest, "}}")) {
            const brace = p.rest[0..1];
            p.rest = p.rest[2..];
            return .{ .text = brace };
        }
        if (p.rest[0] == '{') {
            var n: usize = 1;
            while (n < p.rest.len and (std.ascii.isLower(p.rest[n]) or p.rest[n] == '_')) n += 1;
            if (n > 1 and n < p.rest.len and p.rest[n] == '}') {
                const name = p.rest[1..n];
                p.rest = p.rest[n + 1 ..];
                return .{ .placeholder = name };
            }
        }
        const end = std.mem.findAnyPos(u8, p.rest, 1, "{}") orelse p.rest.len;
        const text = p.rest[0..end];
        p.rest = p.rest[end..];
        return .{ .text = text };
    }
};

/// Why `question` cannot word the judge's question, ready to print, or null
/// when it can: it must quote the requirement's sentence, and hold no
/// placeholder but those `Values` names.
pub fn problem(arena: Allocator, question: []const u8) Allocator.Error!?[]const u8 {
    var quotes = false;
    var it: Pieces = .{ .rest = question };
    while (it.next()) |piece| switch (piece) {
        .text => {},
        .placeholder => |name| {
            const p = std.meta.stringToEnum(Placeholder, name) orelse {
                const msg = "{{{s}}} is not a placeholder; the placeholders are {{keyword}}, " ++
                    "{{sentence}} and {{on_platform}}, and {{{{ and }}}} are braces";
                return try arena.print(msg, .{name});
            };
            if (p == .sentence) quotes = true;
        },
    };
    if (!quotes) return "it must quote the requirement's sentence, as {sentence}";
    return null;
}

/// The question that `template` words, with its placeholders filled in
/// from `v`. A name that is not a placeholder's stays as it is written.
pub fn ask(arena: Allocator, template: []const u8, v: Values) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    var it: Pieces = .{ .rest = template };
    while (it.next()) |piece| switch (piece) {
        .text => |text| try out.appendSlice(arena, text),
        .placeholder => |name| {
            const p = std.meta.stringToEnum(Placeholder, name) orelse {
                try out.print(arena, "{{{s}}}", .{name});
                continue;
            };
            try out.appendSlice(arena, switch (p) {
                .keyword => v.keyword,
                .sentence => v.sentence,
                .on_platform => v.on_platform,
            });
        },
    };
    return out.toOwnedSlice(arena);
}

/// Writes `w` as the lines of `specrail.toml` that would set it.
pub fn writeToml(out: *std.Io.Writer, w: Wording) std.Io.Writer.Error!void {
    const keys = [_]struct { []const u8, []const u8 }{
        .{ "judge_question", w.question },
        .{ "judge_yes", w.yes_means },
        .{ "judge_no", w.no_means },
    };
    for (keys) |entry| {
        const name, const value = entry;
        try out.print("{s} = \"", .{name});
        for (value) |c| switch (c) {
            '"' => try out.writeAll("\\\""),
            '\\' => try out.writeAll("\\\\"),
            '\n' => try out.writeAll("\\n"),
            '\t' => try out.writeAll("\\t"),
            0...8, 11...0x1f, 0x7f => try out.print("\\u{x:0>4}", .{c}),
            else => try out.writeByte(c),
        };
        try out.writeAll("\"\n");
    }
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

// specrail: verifies specs/cli/judge.spec.md § 1.6 Wording
test "a question's placeholders stand for the requirement, and braces can be written" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const v: Values = .{
        .keyword = "MUST",
        .sentence = "It [[MUST]] work.",
        .on_platform = " on the platform ios",
    };
    try testing.expectEqualStrings(
        "Is [[MUST]] in \"It [[MUST]] work.\" verified on the platform ios? {not} {} {x",
        try ask(arena, "Is [[{keyword}]] in \"{sentence}\" verified{on_platform}? " ++
            "{{not}} {} {x", v),
    );
    var leaf = v;
    leaf.on_platform = "";
    try testing.expectEqualStrings("It [[MUST]] work. Verified?", try ask(
        arena,
        "{sentence} Verified{on_platform}?",
        leaf,
    ));
    try testing.expectEqual(@as(?[]const u8, null), try problem(arena, "Q: {sentence} {{x}}"));
    try testing.expectEqualStrings(
        "{sentnce} is not a placeholder; the placeholders are {keyword}, {sentence} and " ++
            "{on_platform}, and {{ and }} are braces",
        (try problem(arena, "Q: {sentnce}")).?,
    );
    try testing.expectEqualStrings(
        "it must quote the requirement's sentence, as {sentence}",
        (try problem(arena, "Is {keyword} verified? {{sentence}}")).?,
    );
}

test "the wording is written as specrail.toml lines, with what TOML must escape escaped" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeToml(&out.writer, .{
        .question = "A \"q\"\n\\{sentence}\x01",
        .yes_means = "y",
        .no_means = "n",
    });
    try testing.expectEqualStrings(
        "judge_question = \"A \\\"q\\\"\\n\\\\{sentence}\\u0001\"\n" ++
            "judge_yes = \"y\"\njudge_no = \"n\"\n",
        out.written(),
    );
}
