//! Diagnostics: `<path>:<line>:<column>: <severity>: <message>`.

const std = @import("std");
const Writer = std.Io.Writer;

/// How serious a diagnostic is. Only errors fail a command.
pub const Severity = enum {
    err,
    note,
    warning,

    /// The word printed in diagnostic lines and JSON.
    pub fn name(s: Severity) []const u8 {
        return switch (s) {
            .err => "error",
            .note => "note",
            .warning => "warning",
        };
    }

    /// Where diagnostics at the same position sort: errors first, then
    /// warnings, then notes.
    pub fn rank(s: Severity) u8 {
        return switch (s) {
            .err => 0,
            .note => 2,
            .warning => 1,
        };
    }

    fn color(s: Severity) []const u8 {
        return switch (s) {
            .err => "\x1b[31m",
            .note => "\x1b[36m",
            .warning => "\x1b[33m",
        };
    }
};

/// The kind of an error or a warning: a name that stays the same from one
/// release to the next, which the reference docs explain and
/// `warnings_as_errors` lists. Each value is a row of the tables of
/// cli.spec.md § 3.2, which group them by area. Notes have no code.
pub const Code = enum {
    broad_test,
    built_depends_on_unbuilt,
    cell_depends_on_unbuilt_cell,
    citation_of_removed_section,
    comment_in_metadata,
    confidence_count_mismatch,
    content_before_first_section,
    dangling_citation,
    dangling_dependency,
    dangling_file_link,
    dangling_reference,
    dangling_section_link,
    date_time_without_offset,
    dependency_on_removed_section,
    duplicate_key,
    duplicate_platform,
    duplicate_section,
    duplicate_verdict,
    empty_context,
    empty_exclusion_reason,
    empty_group,
    empty_scope,
    empty_unjudged_reason,
    exclude_without_include,
    exclusion_outside_scope,
    expiry_without_assignee,
    first_heading_not_level_1,
    footnote_in_heading,
    group_in_group,
    group_in_platform_key,
    heading_inside_code_block,
    heading_inside_html_block,
    heading_level_jump,
    heading_level_mismatch,
    heading_without_word,
    invalid_claim_max_hours,
    invalid_judge_concurrency,
    invalid_judge_min_confidence,
    invalid_max_verifies_per_test,
    invalid_platform_name,
    invalid_toml,
    judge_model_missing,
    judge_provider_missing,
    kept_verdict,
    leaf_without_requirement,
    link_target_in_reason,
    link_to_removed_file,
    link_to_removed_section,
    malformed_citation,
    malformed_dependency,
    malformed_format_line,
    malformed_reference,
    malformed_section_heading,
    malformed_section_link,
    malformed_verdict_line,
    missing_link_target,
    missing_spec_root,
    neither_platform_nor_group,
    own_path_in_section_link,
    platform_and_group,
    platform_key_outside_scope,
    platform_key_without_scope,
    platform_outside_parent_scope,
    platform_status_changes_nothing,
    question_without_sentence,
    raw_html_in_heading,
    reference_in_no_platform,
    reference_outside_scope,
    reference_to_parent_section,
    reference_to_removed_section,
    reference_to_unverified_cell,
    reference_to_unverified_leaf,
    requirement_in_doubt,
    requirement_outside_leaf,
    section_heading_in_context,
    section_number_outside_link,
    section_out_of_order,
    setext_heading,
    spec_path_in_code_span,
    spec_path_outside_link,
    spec_root_not_directory,
    spec_root_not_found,
    spec_root_outside_project,
    spec_root_symbolic_link,
    stale_citation,
    stale_citation_of_removed_section,
    stale_dependency,
    stale_dependency_on_removed_section,
    stale_link_to_removed_section,
    stale_reference,
    stale_reference_to_removed_section,
    stale_section_link,
    subject_not_judged,
    unclosed_code_block,
    uncovered_cell,
    uncovered_leaf,
    undeclared_group_member,
    undeclared_platform,
    unformatted_file,
    unknown_config_key,
    unknown_config_table,
    unknown_metadata_key,
    unknown_platform_entry_key,
    unknown_question_placeholder,
    unknown_status,
    unknown_warning_code,
    unnamed_link_into_spec,
    unnamed_platform_entry,
    unsupported_dotted_key,
    unsupported_float,
    unsupported_inline_table,
    unsupported_judge_model,
    unsupported_judge_provider,
    unsupported_local_time,
    unsupported_markdown_flavor,
    unsupported_multi_line_string,
    unsupported_quoted_key,
    unsupported_table,
    wrong_config_type,
    wrong_link_target,
    wrong_metadata_type,

    /// The code as it is written: the value's name, with `-` for `_`.
    pub fn name(c: Code) []const u8 {
        return names[@backingInt(c)];
    }

    const names = blk: {
        @setEvalBranchQuota(20_000);
        const fields = @typeInfo(Code).@"enum".field_names;
        var out: [fields.len][]const u8 = undefined;
        for (fields, &out) |f, *n| {
            var written: [f.len]u8 = f[0..f.len].*;
            std.mem.replaceScalar(u8, &written, '_', '-');
            const final = written;
            n.* = &final;
        }
        break :blk out;
    };

    /// The code written as `text`, if there is one.
    pub fn parse(written: []const u8) ?Code {
        for (names, 0..) |n, i| {
            if (std.mem.eql(u8, n, written)) return @fromBackingInt(@intCast(i));
        }
        return null;
    }

    /// The codes of warnings, which `warnings_as_errors` may list: those
    /// that cli.spec.md § 3.2 gives as reported as a warning, alone or as
    /// an error in some cases and a warning in others.
    pub const warnings = [_]Code{
        .reference_in_no_platform,
        .broad_test,
        .leaf_without_requirement,
        .platform_status_changes_nothing,
        .kept_verdict,
    };

    /// Whether specrail reports this kind of problem as a warning, in some
    /// cases or all.
    pub fn isWarning(c: Code) bool {
        return std.mem.findScalar(Code, &warnings, c) != null;
    }
};

/// The warnings that a command reports as errors: every one, as
/// `--warnings-as-errors` asks, or those whose codes the project lists in
/// `warnings_as_errors`.
pub const Promotion = struct {
    all: bool = false,
    codes: []const Code = &.{},

    /// Whether `d` is a warning to report as an error.
    pub fn promotes(p: Promotion, d: Diagnostic) bool {
        if (d.severity != .warning) return false;
        if (p.all) return true;
        const c = d.code orelse return false;
        return std.mem.findScalar(Code, p.codes, c) != null;
    }

    /// `d`, an error when it is a warning that `p` promotes. It keeps its
    /// code.
    pub fn apply(p: Promotion, d: Diagnostic) Diagnostic {
        var out = d;
        if (p.promotes(d)) out.severity = .err;
        return out;
    }
};

/// A 1-based line and column in a file.
pub const Position = struct {
    line: u32,
    column: u32,
};

/// One problem, located in a file.
pub const Diagnostic = struct {
    /// Relative to the project root.
    path: []const u8,
    line: u32,
    column: u32,
    severity: Severity,
    /// The kind of an error or a warning; null for a note.
    code: ?Code,
    /// Without the code, which `write` adds.
    message: []const u8,
    /// For diagnostics about a reference or dependency entry: the spec file it
    /// names. Used to scope `check` to selected spec files.
    subject: ?[]const u8 = null,
    /// For diagnostics about a reference group: the spec files its references
    /// name. Used like `subject`.
    subjects: []const []const u8 = &.{},
};

/// Diagnostics as they are collected.
pub const List = std.ArrayList(Diagnostic);

fn lessThan(_: void, a: Diagnostic, b: Diagnostic) bool {
    switch (std.mem.order(u8, a.path, b.path)) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }
    if (a.line != b.line) return a.line < b.line;
    if (a.column != b.column) return a.column < b.column;
    if (a.severity != b.severity) return a.severity.rank() < b.severity.rank();
    return std.mem.order(u8, a.message, b.message) == .lt;
}

/// Sorts by path, then line, then column.
pub fn sort(items: []Diagnostic) void {
    std.mem.sort(Diagnostic, items, {}, lessThan);
}

const bold = "\x1b[1m";
const reset = "\x1b[0m";

/// Text in a diagnostic line, written with each control character but tab
/// escaped, so that the line stays one line and sends a terminal nothing
/// but text.
const Escaped = struct {
    text: []const u8,

    /// Writes the text, escaped.
    pub fn format(e: Escaped, w: *Writer) Writer.Error!void {
        var start: usize = 0;
        for (e.text, 0..) |c, i| {
            if (c == '\t' or (c >= 0x20 and c != 0x7f)) continue;
            try w.writeAll(e.text[start..i]);
            switch (c) {
                '\n' => try w.writeAll("\\n"),
                '\r' => try w.writeAll("\\r"),
                else => try w.print("\\x{x:0>2}", .{c}),
            }
            start = i + 1;
        }
        try w.writeAll(e.text[start..]);
    }
};

/// Writes one diagnostic line, colored when `color` is set, with its code,
/// if it has one, in square brackets at the end.
pub fn write(w: *Writer, d: Diagnostic, color: bool) Writer.Error!void {
    const path: Escaped = .{ .text = d.path };
    const message: Escaped = .{ .text = d.message };
    if (color) {
        try w.print(bold ++ "{f}:{d}:{d}:" ++ reset ++ " {s}{s}" ++ reset ++ ": {f}", .{
            path, d.line, d.column, d.severity.color(), d.severity.name(), message,
        });
    } else {
        try w.print(
            "{f}:{d}:{d}: {s}: {f}",
            .{ path, d.line, d.column, d.severity.name(), message },
        );
    }
    if (d.code) |c| try w.print(" [{s}]", .{c.name()});
    try w.writeAll("\n");
}

/// The diagnostic line of `d`, without color and without its line feed, as
/// part of a message of its own.
pub fn text(arena: std.mem.Allocator, d: Diagnostic) std.mem.Allocator.Error![]const u8 {
    var out: Writer.Allocating = .init(arena);
    const color = false;
    write(&out.writer, d, color) catch return error.OutOfMemory;
    const line = out.written();
    return line[0 .. line.len - 1];
}

/// Writes one diagnostic as a JSON object.
pub fn writeJson(w: *Writer, d: Diagnostic) Writer.Error!void {
    try w.writeAll("{\"path\":");
    try std.json.Stringify.encodeJsonString(d.path, .{}, w);
    try w.print(
        ",\"line\":{d},\"column\":{d},\"severity\":\"{s}\",",
        .{ d.line, d.column, d.severity.name() },
    );
    if (d.code) |c| try w.print("\"code\":\"{s}\",", .{c.name()});
    try w.writeAll("\"message\":");
    try std.json.Stringify.encodeJsonString(d.message, .{}, w);
    try w.writeAll("}");
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "a diagnostic line has the shape path:line:column: severity: message" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write(
        &out.writer,
        .{
            .path = "specs/a.spec.md",
            .line = 3,
            .column = 1,
            .severity = .warning,
            .code = null,
            .message = "m",
        },
        false,
    );
    try testing.expectEqualStrings("specs/a.spec.md:3:1: warning: m\n", out.written());
}

// specrail: verifies specs/cli.spec.md § 3.2.2 Codes in diagnostic lines
test "a diagnostic line with a code ends its message with the code in square brackets" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const d: Diagnostic = .{
        .path = "src/a_test.zig",
        .line = 1,
        .column = 4,
        .severity = .warning,
        .code = .broad_test,
        .message = "this test verifies 3 sections",
    };
    try write(&out.writer, d, false);
    try write(&out.writer, d, true);
    // A note has no code, and nothing follows its message.
    var note = d;
    note.severity = .note;
    note.code = null;
    try write(&out.writer, note, false);
    try testing.expectEqualStrings(
        "src/a_test.zig:1:4: warning: this test verifies 3 sections [broad-test]\n" ++
            "\x1b[1msrc/a_test.zig:1:4:\x1b[0m \x1b[33mwarning\x1b[0m: this test verifies 3 " ++
            "sections [broad-test]\n" ++
            "src/a_test.zig:1:4: note: this test verifies 3 sections\n",
        out.written(),
    );
}

// specrail: verifies specs/cli.spec.md § 2.1 Colored diagnostics
test "colored diagnostics put the location in bold and color the severity" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const d: Diagnostic = .{
        .path = "p",
        .line = 1,
        .column = 2,
        .severity = .err,
        .code = null,
        .message = "m",
    };
    try write(&out.writer, d, true);
    try write(
        &out.writer,
        .{
            .path = "p",
            .line = 1,
            .column = 2,
            .severity = .warning,
            .code = null,
            .message = "m",
        },
        true,
    );
    try write(
        &out.writer,
        .{ .path = "p", .line = 1, .column = 2, .severity = .note, .code = null, .message = "m" },
        true,
    );
    try testing.expectEqualStrings(
        "\x1b[1mp:1:2:\x1b[0m \x1b[31merror\x1b[0m: m\n" ++
            "\x1b[1mp:1:2:\x1b[0m \x1b[33mwarning\x1b[0m: m\n" ++
            "\x1b[1mp:1:2:\x1b[0m \x1b[36mnote\x1b[0m: m\n",
        out.written(),
    );
}

// specrail: verifies specs/cli.spec.md § 3.1 Control characters
test "a diagnostic line escapes the control characters but tab of its path and message" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const d: Diagnostic = .{
        .path = "specs/a\nb.spec.md",
        .line = 1,
        .column = 2,
        .severity = .note,
        .code = null,
        .message = "the claim of \x1b[31mEve\x00\x7f\r\n\tends",
    };
    try write(&out.writer, d, false);
    try testing.expectEqualStrings(
        "specs/a\\nb.spec.md:1:2: note: the claim of \\x1b[31mEve\\x00\\x7f\\r\\n\tends\n",
        out.written(),
    );
    out.clearRetainingCapacity();
    try write(&out.writer, d, true);
    try testing.expectEqualStrings(
        "\x1b[1mspecs/a\\nb.spec.md:1:2:\x1b[0m \x1b[36mnote\x1b[0m: " ++
            "the claim of \\x1b[31mEve\\x00\\x7f\\r\\n\tends\n",
        out.written(),
    );
    // Each control character alone, in the path and in the message: a tab
    // as it is, a line feed and a carriage return by name, and every other
    // one of U+0000 to U+001F, and U+007F, as \x and two lowercase
    // hexadecimal digits.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (0..0x80) |i| {
        const c: u8 = @intCast(i);
        if (c >= 0x20 and c != 0x7f) continue;
        const want = switch (c) {
            '\t' => "\t",
            '\n' => "\\n",
            '\r' => "\\r",
            else => try arena.print("\\x{x:0>2}", .{c}),
        };
        var alone = d;
        alone.path = &.{c};
        alone.message = &.{c};
        out.clearRetainingCapacity();
        try write(&out.writer, alone, false);
        const line = try arena.print("{s}:1:2: note: {s}\n", .{ want, want });
        try testing.expectEqualStrings(line, out.written());
    }
}

// specrail: verifies specs/cli/check.spec.md § 3.2 Stable order
test "diagnostics sort by path, then line, then column" {
    var items = [_]Diagnostic{
        .{ .path = "b", .line = 1, .column = 1, .severity = .err, .code = null, .message = "6" },
        .{ .path = "a", .line = 2, .column = 1, .severity = .err, .code = null, .message = "5" },
        .{ .path = "a", .line = 1, .column = 5, .severity = .err, .code = null, .message = "4" },
        .{ .path = "a", .line = 1, .column = 1, .severity = .note, .code = null, .message = "3" },
        .{
            .path = "a",
            .line = 1,
            .column = 1,
            .severity = .warning,
            .code = null,
            .message = "2",
        },
        .{ .path = "a", .line = 1, .column = 1, .severity = .err, .code = null, .message = "1" },
    };
    sort(&items);
    for (items, 0..) |d, i| try testing.expectEqual(
        @as(u8, '1') + @as(u8, @intCast(i)),
        d.message[0],
    );
}
