//! The block structure of a Markdown document, as CommonMark reads it, as
//! far as the anchors of its headings need it: which lines are headings, in
//! block quotes and list items too but not in code or HTML blocks, what each
//! holds, and which link reference and footnote definitions the document
//! makes (see `specs/format/links.spec.md` § 8). It follows cmark's reading
//! of a document line by line: the open blocks a line continues, the blocks
//! it opens, and the text it adds.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const markdown = @import("markdown.zig");
const Version = markdown.Version;

/// A heading of the document.
pub const Heading = struct {
    /// Its inline content: an ATX heading's without its closing sequence, a
    /// setext heading's lines joined by line feeds, without whitespace at
    /// either end.
    content: []const u8,
    /// The line it starts on, counted from 1 by line feeds, as specrail
    /// counts the lines of a spec file.
    line: u32,
};

/// An HTML block or a fenced code block of more than one line. Its lines
/// are its own, so a line in it that looks like a heading is none.
pub const Literal = struct {
    /// The last line it holds, counted as a heading's is.
    end: u32,
    html: bool,
    /// The line it starts on.
    start: u32,

    /// Whether what `line` starts with is inside the block, rather than
    /// what opens it.
    pub fn holds(l: Literal, line: u32) bool {
        return l.start < line and line <= l.end;
    }
};

/// A paragraph, or a setext heading's text: the lines its inline content is
/// on, the first and the last, counted as a heading's is. A code span can run
/// from one of them to the next, and never out of it.
pub const Paragraph = struct {
    end: u32,
    start: u32,
};

/// What the anchors of a document's headings depend on, and where its
/// paragraphs are.
pub const Document = struct {
    /// The normalized labels of its footnote definitions.
    footnotes: markdown.Labels,
    /// Its headings, in order.
    headings: []const Heading,
    /// Its HTML blocks and fenced code blocks, in order.
    literals: []const Literal,
    /// Its paragraphs, in the order they end.
    paragraphs: []const Paragraph,
    /// The normalized labels of its link reference definitions.
    references: markdown.Labels,
    /// The line of each underline that makes a setext heading, in order.
    underlines: []const u32,
};

/// How deep blocks may nest, as in cmark.
const depth_max = 100;

/// Reads the block structure of `text`, as CommonMark `version` has it.
pub fn parse(arena: Allocator, text: []const u8, version: Version) Allocator.Error!Document {
    var p: Parser = .{ .arena = arena, .version = version };
    try p.chain.append(arena, .{ .kind = .document, .start = 0 });
    // CommonMark ends a line at a carriage return of its own too, but a line
    // is numbered as specrail numbers the lines of a spec file, by line
    // feeds, so that what it says of a heading is at a line of the file.
    var number: u32 = 1;
    var rest = text;
    while (rest.len > 0) {
        const end = std.mem.findAny(u8, rest, "\r\n") orelse rest.len;
        var next = end;
        if (next < rest.len) next += if (rest[next] == '\r' and next + 1 < rest.len and
            rest[next + 1] == '\n') 2 else 1;
        try p.line(rest[0..end], number);
        if (std.mem.findScalar(u8, rest[end..next], '\n') != null) number += 1;
        rest = rest[next..];
    }
    while (p.chain.items.len > 1) try p.close();
    std.mem.sort(Heading, p.headings.items, {}, headingLess);
    return .{
        .footnotes = p.footnotes,
        .headings = p.headings.items,
        .literals = p.literals.items,
        .paragraphs = p.paragraphs.items,
        .references = p.references,
        .underlines = p.underlines.items,
    };
}

fn headingLess(_: void, a: Heading, b: Heading) bool {
    return a.line < b.line;
}

/// A position in a line, counted both in bytes and in columns, where a tab
/// reaches to the next multiple of four and can be partly consumed.
const Cursor = struct {
    column: usize = 0,
    line: []const u8,
    /// Whether the tab at `pos` is partly consumed.
    partial: bool = false,
    pos: usize = 0,

    /// Where the next character that is not a space or a tab is.
    const Nonspace = struct {
        column: usize,
        pos: usize,
    };

    fn tabWidth(column: usize) usize {
        return 4 - @mod(column, 4);
    }

    fn nonspace(c: Cursor) Nonspace {
        var pos = c.pos;
        var column = c.column;
        if (c.partial) {
            column += tabWidth(column);
            pos += 1;
        }
        while (pos < c.line.len) : (pos += 1) {
            switch (c.line[pos]) {
                ' ' => column += 1,
                '\t' => column += tabWidth(column),
                else => break,
            }
        }
        return .{ .column = column, .pos = pos };
    }

    /// The columns of whitespace before the next other character.
    fn indent(c: Cursor) usize {
        return c.nonspace().column - c.column;
    }

    fn blank(c: Cursor) bool {
        return c.nonspace().pos == c.line.len;
    }

    /// The rest of the line from the next character that is not whitespace.
    fn fromNonspace(c: Cursor) []const u8 {
        return c.line[c.nonspace().pos..];
    }

    fn advance(c: *Cursor, columns: usize) void {
        var n = columns;
        while (n > 0 and c.pos < c.line.len) {
            if (c.line[c.pos] == '\t') {
                const w = tabWidth(c.column);
                if (n < w) {
                    c.partial = true;
                    c.column += n;
                    return;
                }
                c.column += w;
                n -= w;
            } else {
                c.column += 1;
                n -= 1;
            }
            c.partial = false;
            c.pos += 1;
        }
    }

    fn advanceToNonspace(c: *Cursor) void {
        const n = c.nonspace();
        c.pos = n.pos;
        c.column = n.column;
        c.partial = false;
    }

    /// Steps over the marker of `len` bytes at the next character that is
    /// not whitespace, and then over one column of whitespace if there is.
    fn advanceMarker(c: *Cursor, len: usize) void {
        c.advanceToNonspace();
        c.pos += len;
        c.column += len;
        if (c.pos < c.line.len and (c.line[c.pos] == ' ' or c.line[c.pos] == '\t')) c.advance(1);
    }
};

const Kind = enum {
    block_quote,
    document,
    fenced_code,
    footnote,
    html_block,
    indented_code,
    list_item,
    paragraph,
    table,

    /// Whether a block of the kind takes the rest of each line it continues
    /// as its own, opening no block inside it.
    fn takesLines(k: Kind) bool {
        return k == .fenced_code or k == .indented_code or k == .html_block;
    }
};

/// A line of a paragraph.
const Line = struct {
    number: u32,
    text: []const u8,
};

/// An open block.
const Block = struct {
    /// The last line whose text was added to it after the one it starts on,
    /// or 0 when there is none.
    end: u32 = 0,
    fence_char: u8 = 0,
    fence_indent: usize = 0,
    fence_len: usize = 0,
    /// Whether a list item has a block in it yet.
    filled: bool = false,
    /// The type of an HTML block, from 1 to 7.
    html: u8 = 0,
    /// The columns a list item's content is indented by.
    item_indent: usize = 0,
    kind: Kind,
    /// A paragraph's lines, without the whitespace they start with.
    lines: std.ArrayList(Line) = .empty,
    /// The line it starts on.
    start: u32,
};

/// What a line opens at the end of the blocks it continues.
const Leaf = union(enum) {
    atx: []const u8,
    fence: struct { char: u8, indent: usize, len: usize },
    html: u8,
    indented_code,
    none,
    setext: u8,
    table,
    thematic,
};

const Parser = struct {
    arena: Allocator,
    chain: std.ArrayList(Block) = .empty,
    footnotes: markdown.Labels = .empty,
    headings: std.ArrayList(Heading) = .empty,
    literals: std.ArrayList(Literal) = .empty,
    paragraphs: std.ArrayList(Paragraph) = .empty,
    references: markdown.Labels = .empty,
    underlines: std.ArrayList(u32) = .empty,
    version: Version,

    fn top(p: *Parser) *Block {
        return &p.chain.items[p.chain.items.len - 1];
    }

    fn line(p: *Parser, raw: []const u8, number: u32) Allocator.Error!void {
        var c: Cursor = .{ .line = raw };
        const matched = p.continued(&c);
        const lazy_possible = p.top().kind == .paragraph;
        var opened: std.ArrayList(Block) = .empty;
        errdefer opened.deinit(p.arena);
        const leaf = try p.open(&c, matched, &opened, number);
        const blank = c.blank();
        const unmatched = matched < p.chain.items.len;
        if (opened.items.len == 0 and leaf == .none and unmatched and !blank and lazy_possible) {
            try p.top().lines.append(p.arena, .{ .number = number, .text = c.fromNonspace() });
            return p.fill();
        }
        if (leaf != .setext and leaf != .table) {
            while (p.chain.items.len > matched) try p.close();
            // A paragraph holds no blocks: one that interrupts it ends it.
            const opens = opened.items.len > 0 or leaf != .none;
            if (opens and p.top().kind == .paragraph) try p.close();
        }
        for (opened.items) |b| try p.chain.append(p.arena, b);
        try p.finish(leaf, &c, number);
        if (!blank) p.fill();
    }

    /// Marks each open list item as holding a block.
    fn fill(p: *Parser) void {
        for (p.chain.items) |*b| {
            if (b.kind == .list_item) b.filled = true;
        }
    }

    /// How many of the open blocks, from the document down, the line in `c`
    /// continues, moving `c` past their markers.
    fn continued(p: *Parser, c: *Cursor) usize {
        var i: usize = 1;
        while (i < p.chain.items.len) : (i += 1) {
            if (!p.continues(&p.chain.items[i], c)) break;
        }
        return i;
    }

    fn continues(p: *Parser, b: *Block, c: *Cursor) bool {
        const blank = c.blank();
        switch (b.kind) {
            .document => return true,
            .block_quote => {
                const rest = c.fromNonspace();
                if (c.indent() > 3 or rest.len == 0 or rest[0] != '>') return false;
                c.advanceMarker(1);
                return true;
            },
            .list_item => {
                if (blank) {
                    if (!b.filled) return false;
                    c.advanceToNonspace();
                    return true;
                }
                if (c.indent() < b.item_indent) return false;
                c.advance(b.item_indent);
                return true;
            },
            .footnote => {
                if (blank) {
                    c.advanceToNonspace();
                    return true;
                }
                if (c.indent() < 4) return false;
                c.advance(4);
                return true;
            },
            .fenced_code => {
                const start = c.column;
                while (c.column < start + b.fence_indent and c.pos < c.line.len and
                    (c.line[c.pos] == ' ' or c.line[c.pos] == '\t')) c.advance(1);
                return true;
            },
            .indented_code => {
                if (blank) {
                    c.advanceToNonspace();
                    return true;
                }
                if (c.indent() < 4) return false;
                c.advance(4);
                return true;
            },
            .html_block => return !(blank and b.html >= 6),
            .paragraph => return !blank,
            .table => return !blank and !p.startsBlock(c.*),
        }
    }

    /// Whether the line at `c` starts a block that ends a table.
    fn startsBlock(p: *Parser, c: Cursor) bool {
        if (c.indent() > 3) return false;
        const rest = c.fromNonspace();
        if (rest.len == 0) return false;
        return rest[0] == '>' or atxContent(rest) != null or fenceOpen(rest) != null or
            htmlStart(rest, p.version, .may_not_start) != 0 or isThematic(rest) or
            listMarker(rest, .nothing) != null;
    }

    /// Opens the blocks that the line at `c` starts inside the `matched`
    /// open blocks it continues: the containers go to `opened`, and the
    /// leaf, if any, is returned.
    fn open(
        p: *Parser,
        c: *Cursor,
        matched: usize,
        opened: *std.ArrayList(Block),
        number: u32,
    ) Allocator.Error!Leaf {
        const maybe_lazy = p.top().kind == .paragraph;
        var depth = matched + opened.items.len;
        while (depth < depth_max) : (depth = matched + opened.items.len) {
            const kind = if (opened.items.len > 0)
                opened.items[opened.items.len - 1].kind
            else
                p.chain.items[matched - 1].kind;
            if (kind.takesLines()) return .none;
            const paragraph = opened.items.len == 0 and kind == .paragraph;
            const indented = c.indent() >= 4;
            const rest = c.fromNonspace();
            if (!indented) {
                if (try p.openContainer(c, paragraph, opened, number)) continue;
                if (p.leafStart(rest, paragraph)) |leaf| return leaf;
            }
            if (indented and !maybe_lazy and !c.blank()) return .indented_code;
            if (paragraph and p.tableStarts(rest)) return .table;
            return .none;
        }
        return .none;
    }

    /// Opens the block quote, footnote definition or list item that the
    /// line at `c` starts, if any.
    fn openContainer(
        p: *Parser,
        c: *Cursor,
        paragraph: bool,
        opened: *std.ArrayList(Block),
        number: u32,
    ) Allocator.Error!bool {
        const rest = c.fromNonspace();
        if (rest.len > 0 and rest[0] == '>') {
            c.advanceMarker(1);
            try opened.append(p.arena, .{ .kind = .block_quote, .start = number });
            return true;
        }
        if (footnoteLabel(rest)) |f| {
            try p.footnotes.put(p.arena, try markdown.normalizeLabel(p.arena, f.label), {});
            c.advanceToNonspace();
            c.pos += f.len;
            c.column += f.len;
            c.advanceToNonspace();
            try opened.append(p.arena, .{ .kind = .footnote, .start = number });
            return true;
        }
        if (isThematic(rest) or (paragraph and setextLevel(rest) != 0)) return false;
        const interrupting: Interrupting = if (paragraph) .paragraph else .nothing;
        const marker = listMarker(rest, interrupting) orelse return false;
        const marker_indent = c.indent();
        c.advanceToNonspace();
        c.pos += marker.len;
        c.column += marker.len;
        const after = c.indent();
        const blank = c.blank();
        const spaces: usize = if (blank or after >= 5) 1 else after;
        if (!blank) c.advance(spaces);
        try opened.append(p.arena, .{
            .item_indent = marker_indent + marker.len + spaces,
            .kind = .list_item,
            .start = number,
        });
        return true;
    }

    /// The leaf block that `rest`, a line from its first character that is
    /// not whitespace, opens, if any.
    fn leafStart(p: *Parser, rest: []const u8, paragraph: bool) ?Leaf {
        if (atxContent(rest)) |content| return .{ .atx = content };
        if (fenceOpen(rest)) |f| {
            return .{ .fence = .{ .char = f.char, .indent = 0, .len = f.len } };
        }
        const html = htmlStart(rest, p.version, if (paragraph) .may_not_start else .may_start);
        if (html != 0) return .{ .html = html };
        if (paragraph) {
            const level = setextLevel(rest);
            if (level != 0) return .{ .setext = level };
        }
        if (isThematic(rest)) return .thematic;
        return null;
    }

    /// Whether `rest` is a table's delimiter row for the last line of the
    /// paragraph at the top, which is then its header row.
    fn tableStarts(p: *Parser, rest: []const u8) bool {
        const lines = p.top().lines.items;
        if (lines.len == 0) return false;
        const cells = delimiterCells(rest) orelse return false;
        return cells == rowCells(lines[lines.len - 1].text);
    }

    /// Ends the line: records the leaf it opened, or adds its text.
    fn finish(p: *Parser, leaf: Leaf, c: *Cursor, number: u32) Allocator.Error!void {
        switch (leaf) {
            .atx => |content| try p.headings.append(p.arena, .{
                .content = content,
                .line = number,
            }),
            .fence => |f| {
                const indent = c.indent();
                try p.chain.append(p.arena, .{
                    .fence_char = f.char,
                    .fence_indent = indent,
                    .fence_len = f.len,
                    .kind = .fenced_code,
                    .start = number,
                });
            },
            .html => |t| {
                try p.chain.append(p.arena, .{ .html = t, .kind = .html_block, .start = number });
                if (htmlEnds(t, c.fromNonspace())) try p.close();
            },
            .indented_code => try p.chain.append(p.arena, .{
                .kind = .indented_code,
                .start = number,
            }),
            .setext => |level| try p.setext(level, c, number),
            .table => try p.table(number),
            .thematic => {},
            .none => try p.addText(c, number),
        }
    }

    /// Adds the text of a line that opens no block to the block at the top.
    fn addText(p: *Parser, c: *Cursor, number: u32) Allocator.Error!void {
        const t = p.top();
        t.end = number;
        switch (t.kind) {
            .fenced_code => if (fenceCloses(t.*, c.*)) try p.close(),
            .html_block => if (htmlEnds(t.html, c.fromNonspace())) try p.close(),
            .indented_code, .table => {},
            .paragraph => try t.lines.append(p.arena, .{
                .number = number,
                .text = c.fromNonspace(),
            }),
            .block_quote, .document, .footnote, .list_item => if (!c.blank()) {
                var b: Block = .{ .kind = .paragraph, .start = number };
                try b.lines.append(p.arena, .{ .number = number, .text = c.fromNonspace() });
                try p.chain.append(p.arena, b);
            },
        }
    }

    /// Makes the paragraph at the top a setext heading, unless only link
    /// reference definitions are in it.
    fn setext(p: *Parser, level: u8, c: *Cursor, number: u32) Allocator.Error!void {
        const para = p.chain.pop().?;
        const remaining = try p.definitions(para.lines.items);
        if (remaining.len > 0) {
            try p.keepParagraph(remaining);
            try p.underlines.append(p.arena, number);
            var content: std.ArrayList(u8) = .empty;
            for (remaining, 0..) |l, i| {
                if (i > 0) try content.append(p.arena, '\n');
                try content.appendSlice(p.arena, l.text);
            }
            const trimmed = std.mem.trimEnd(u8, content.items, " \t");
            try p.headings.append(p.arena, .{ .content = trimmed, .line = remaining[0].number });
            return;
        }
        if (level == 2 and isThematic(c.fromNonspace())) return;
        try p.addText(c, number);
    }

    /// Makes the last line of the paragraph at the top a table's header.
    fn table(p: *Parser, number: u32) Allocator.Error!void {
        var para = p.chain.pop().?;
        _ = para.lines.pop();
        if (para.lines.items.len > 0) try p.keepParagraph(try p.definitions(para.lines.items));
        try p.chain.append(p.arena, .{ .kind = .table, .start = number });
    }

    /// Closes the block at the top.
    fn close(p: *Parser) Allocator.Error!void {
        const b = p.chain.pop().?;
        switch (b.kind) {
            .fenced_code, .html_block => if (b.end > b.start) try p.literals.append(p.arena, .{
                .end = b.end,
                .html = b.kind == .html_block,
                .start = b.start,
            }),
            .paragraph => try p.keepParagraph(try p.definitions(b.lines.items)),
            else => {},
        }
    }

    /// Records the paragraph of `lines`, what is left of one after its link
    /// reference definitions, if anything is.
    fn keepParagraph(p: *Parser, lines: []const Line) Allocator.Error!void {
        if (lines.len == 0) return;
        const last = lines[lines.len - 1].number;
        try p.paragraphs.append(p.arena, .{ .end = last, .start = lines[0].number });
    }

    /// Records the link reference definitions that the paragraph of `lines`
    /// starts with, and returns its lines after them.
    fn definitions(p: *Parser, lines: []const Line) Allocator.Error![]const Line {
        var joined: std.ArrayList(u8) = .empty;
        errdefer joined.deinit(p.arena);
        for (lines, 0..) |l, i| {
            if (i > 0) try joined.append(p.arena, '\n');
            try joined.appendSlice(p.arena, l.text);
        }
        const s = joined.items;
        var pos: usize = 0;
        while (pos < s.len) {
            const d = definition(s, pos) orelse break;
            const key = try markdown.normalizeLabel(p.arena, d.label);
            if (!p.references.contains(key)) try p.references.put(p.arena, key, {});
            pos = d.end;
        }
        // The lines left are those that start at or after `pos`.
        var offset: usize = 0;
        for (lines, 0..) |l, i| {
            if (offset >= pos) return lines[i..];
            offset += l.text.len + 1;
        }
        return lines[lines.len..];
    }
};

/// A link reference definition at the start of a paragraph's text.
const Definition = struct {
    /// The index past its line.
    end: usize,
    label: []const u8,
};

fn definition(s: []const u8, pos: usize) ?Definition {
    const l = markdown.label(s[pos..]) orelse return null;
    if (std.mem.trim(u8, l.inner, " \t\n").len == 0) return null;
    var i = pos + l.len;
    if (i >= s.len or s[i] != ':') return null;
    i = markdown.skipBlank(s, i + 1) orelse return null;
    const dest_end = markdown.destination(s, i) orelse return null;
    const after_dest = dest_end;
    if (markdown.skipBlank(s, after_dest)) |t| {
        if (t > after_dest) {
            if (markdown.title(s, t)) |title_end| {
                if (restOfLineBlank(s, title_end)) |end| return .{ .end = end, .label = l.inner };
            }
        }
    }
    const end = restOfLineBlank(s, after_dest) orelse return null;
    return .{ .end = end, .label = l.inner };
}

/// The index past the line ending after `s[i..]`, or the end of `s`, when
/// only spaces and tabs come before it, or null otherwise.
fn restOfLineBlank(s: []const u8, i: usize) ?usize {
    var j = i;
    while (j < s.len and (s[j] == ' ' or s[j] == '\t')) j += 1;
    if (j == s.len) return j;
    if (s[j] == '\n') return j + 1;
    return null;
}

/// The content of the ATX heading that `rest` is, or null when it is none.
fn atxContent(rest: []const u8) ?[]const u8 {
    var hashes: usize = 0;
    while (hashes < rest.len and rest[hashes] == '#') hashes += 1;
    if (hashes == 0 or hashes > 6) return null;
    if (hashes < rest.len and rest[hashes] != ' ' and rest[hashes] != '\t') return null;
    var content = std.mem.trim(u8, rest[hashes..], " \t");
    // A closing sequence of `#` is left out when whitespace comes before it,
    // or when it is all there is.
    var run = content.len;
    while (run > 0 and content[run - 1] == '#') run -= 1;
    if (run == 0) return content[0..0];
    if (run < content.len and (content[run - 1] == ' ' or content[run - 1] == '\t')) {
        content = std.mem.trimEnd(u8, content[0..run], " \t");
    }
    return content;
}

/// A code fence: its character and how many of it.
const Fence = struct {
    char: u8,
    len: usize,
};

fn fenceOpen(rest: []const u8) ?Fence {
    if (rest.len < 3 or (rest[0] != '`' and rest[0] != '~')) return null;
    var n: usize = 0;
    while (n < rest.len and rest[n] == rest[0]) n += 1;
    if (n < 3) return null;
    if (rest[0] == '`' and std.mem.findScalar(u8, rest[n..], '`') != null) return null;
    return .{ .char = rest[0], .len = n };
}

fn fenceCloses(b: Block, c: Cursor) bool {
    if (c.indent() > 3) return false;
    const rest = c.fromNonspace();
    var n: usize = 0;
    while (n < rest.len and rest[n] == b.fence_char) n += 1;
    if (n < b.fence_len) return false;
    return std.mem.trim(u8, rest[n..], " \t").len == 0;
}

/// The level of the setext heading underline that `rest` is, or zero.
fn setextLevel(rest: []const u8) u8 {
    if (rest.len == 0 or (rest[0] != '=' and rest[0] != '-')) return 0;
    var n: usize = 0;
    while (n < rest.len and rest[n] == rest[0]) n += 1;
    if (std.mem.trim(u8, rest[n..], " \t").len != 0) return 0;
    return if (rest[0] == '=') 1 else 2;
}

fn isThematic(rest: []const u8) bool {
    if (rest.len == 0) return false;
    const c = rest[0];
    if (c != '-' and c != '_' and c != '*') return false;
    var n: usize = 0;
    for (rest) |x| {
        if (x == c) {
            n += 1;
        } else if (x != ' ' and x != '\t') {
            return false;
        }
    }
    return n >= 3;
}

/// What a list item would interrupt, where a line starts one.
const Interrupting = enum { nothing, paragraph };

/// Whether an HTML block of type 7 may start where a line is: not where it
/// would interrupt a paragraph.
const Seven = enum { may_not_start, may_start };

/// A list item's marker.
const Marker = struct {
    len: usize,
};

/// The list item marker that `rest` starts with, if it starts one; when
/// it would interrupt a paragraph, only one that starts a list at 1 and is
/// not empty.
fn listMarker(rest: []const u8, interrupting: Interrupting) ?Marker {
    const interrupts = interrupting == .paragraph;
    if (rest.len == 0) return null;
    var len: usize = 0;
    if (rest[0] == '-' or rest[0] == '+' or rest[0] == '*') {
        len = 1;
    } else {
        while (len < rest.len and len < 10 and std.ascii.isDigit(rest[len])) len += 1;
        if (len == 0 or len > 9 or len >= rest.len) return null;
        if (rest[len] != '.' and rest[len] != ')') return null;
        if (interrupts and !std.mem.eql(u8, rest[0..len], "1")) return null;
        len += 1;
    }
    if (len < rest.len and rest[len] != ' ' and rest[len] != '\t') return null;
    if (interrupts and std.mem.trim(u8, rest[len..], " \t").len == 0) return null;
    return .{ .len = len };
}

/// A footnote definition's start: its label and the length of `[^label]:`.
const FootnoteStart = struct {
    label: []const u8,
    len: usize,
};

fn footnoteLabel(rest: []const u8) ?FootnoteStart {
    if (!std.mem.startsWith(u8, rest, "[^")) return null;
    var i: usize = 2;
    while (i < rest.len) : (i += 1) {
        switch (rest[i]) {
            ']' => break,
            ' ', '\t', 0 => return null,
            else => {},
        }
    }
    if (i == 2 or i + 1 >= rest.len or rest[i] != ']' or rest[i + 1] != ':') return null;
    return .{ .label = rest[2..i], .len = i + 2 };
}

/// The names that start an HTML block of type 6, as CommonMark `version`
/// has them.
fn blockTag(name: []const u8, version: Version) bool {
    const shared = [_][]const u8{
        "address",  "article",    "aside",   "base",     "basefont", "blockquote",
        "body",     "caption",    "center",  "col",      "colgroup", "dd",
        "details",  "dialog",     "dir",     "div",      "dl",       "dt",
        "fieldset", "figcaption", "figure",  "footer",   "form",     "frame",
        "frameset", "h1",         "h2",      "h3",       "h4",       "h5",
        "h6",       "head",       "header",  "hr",       "html",     "iframe",
        "legend",   "li",         "link",    "main",     "menu",     "menuitem",
        "nav",      "noframes",   "ol",      "optgroup", "option",   "p",
        "param",    "section",    "summary", "table",    "tbody",    "td",
        "tfoot",    "th",         "thead",   "title",    "tr",       "track",
        "ul",
    };
    for (shared) |t| {
        if (std.ascii.eqlIgnoreCase(t, name)) return true;
    }
    const own: []const u8 = switch (version) {
        .commonmark_0_29 => "source",
        .commonmark_0_31 => "search",
    };
    return std.ascii.eqlIgnoreCase(own, name);
}

/// The names of the HTML blocks of type 1, as CommonMark `version` has them.
fn rawTextTags(version: Version) []const []const u8 {
    return switch (version) {
        .commonmark_0_29 => &.{ "pre", "script", "style" },
        .commonmark_0_31 => &.{ "pre", "script", "style", "textarea" },
    };
}

/// Whether `s` starts with `prefix`, ignoring ASCII case.
fn startsWithIgnoreCase(s: []const u8, prefix: []const u8) bool {
    return s.len >= prefix.len and std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix);
}

/// The type of the HTML block that `rest` starts, from 1 to 7, or zero. Type
/// 7 counts only when `seven` says it may start here.
fn htmlStart(rest: []const u8, version: Version, seven: Seven) u8 {
    if (rest.len < 2 or rest[0] != '<') return 0;
    for (rawTextTags(version)) |t| {
        if (startsWithIgnoreCase(rest[1..], t)) {
            const after = 1 + t.len;
            if (after == rest.len) return 1;
            if (rest[after] == ' ' or rest[after] == '\t' or rest[after] == '>') return 1;
        }
    }
    if (std.mem.startsWith(u8, rest, "<!--")) return 2;
    if (std.mem.startsWith(u8, rest, "<?")) return 3;
    if (std.mem.startsWith(u8, rest, "<![CDATA[")) return 5;
    if (rest.len > 2 and rest[1] == '!' and markdown.declarationStarts(rest[2], version)) return 4;
    if (blockTagStarts(rest, version)) return 6;
    if (seven == .may_start and tagLine(rest, version)) return 7;
    return 0;
}

fn blockTagStarts(rest: []const u8, version: Version) bool {
    const at: usize = if (rest.len > 1 and rest[1] == '/') 2 else 1;
    var end = at;
    while (end < rest.len and std.ascii.isAlphanumeric(rest[end])) end += 1;
    if (end == at or !blockTag(rest[at..end], version)) return false;
    if (end == rest.len) return true;
    return switch (rest[end]) {
        ' ', '\t', '>' => true,
        '/' => end + 1 < rest.len and rest[end + 1] == '>',
        else => false,
    };
}

/// Whether `rest` is a whole open or closing tag, of a name other than
/// those of type 1, followed by nothing but whitespace.
fn tagLine(rest: []const u8, version: Version) bool {
    const n = markdown.openTag(rest) orelse markdown.closingTag(rest) orelse return false;
    const at: usize = if (rest[1] == '/') 2 else 1;
    for (rawTextTags(version)) |t| {
        if (startsWithIgnoreCase(rest[at..], t)) {
            const after = at + t.len;
            if (after == rest.len) return false;
            if (!std.ascii.isAlphanumeric(rest[after]) and rest[after] != '-') return false;
        }
    }
    return std.mem.trim(u8, rest[n..], " \t").len == 0;
}

/// Whether the line `rest` ends an HTML block of type `t`.
fn htmlEnds(t: u8, rest: []const u8) bool {
    return switch (t) {
        1 => containsIgnoreCase(rest, "</pre>") or containsIgnoreCase(rest, "</script>") or
            containsIgnoreCase(rest, "</style>") or containsIgnoreCase(rest, "</textarea>"),
        2 => std.mem.find(u8, rest, "-->") != null,
        3 => std.mem.find(u8, rest, "?>") != null,
        4 => std.mem.findScalar(u8, rest, '>') != null,
        5 => std.mem.find(u8, rest, "]]>") != null,
        else => false,
    };
}

fn containsIgnoreCase(s: []const u8, needle: []const u8) bool {
    if (s.len < needle.len) return false;
    for (0..s.len - needle.len + 1) |i| {
        if (std.ascii.eqlIgnoreCase(s[i..][0..needle.len], needle)) return true;
    }
    return false;
}

/// The number of cells of the table delimiter row that `rest` is, or null
/// when it is none. A row of a single cell needs a pipe.
fn delimiterCells(rest: []const u8) ?usize {
    const row = std.mem.trim(u8, rest, " \t");
    if (std.mem.findScalar(u8, row, '|') == null) return null;
    var cells: usize = 0;
    var it = std.mem.splitScalar(u8, trimPipes(row), '|');
    while (it.next()) |cell| {
        const t = std.mem.trim(u8, cell, " \t");
        const inner = std.mem.trimStart(u8, std.mem.trimEnd(u8, t, ":"), ":");
        if (inner.len == 0 or std.mem.trim(u8, inner, "-").len != 0) return null;
        cells += 1;
    }
    return cells;
}

/// The number of cells in the table row `text`.
fn rowCells(text: []const u8) usize {
    const row = trimPipes(std.mem.trim(u8, text, " \t"));
    var cells: usize = 1;
    var i: usize = 0;
    while (i < row.len) : (i += 1) {
        if (row[i] == '\\') {
            i += 1;
        } else if (row[i] == '|') {
            cells += 1;
        }
    }
    return cells;
}

/// `row` without one leading and one trailing pipe.
fn trimPipes(row: []const u8) []const u8 {
    var r = row;
    if (r.len > 0 and r[0] == '|') r = r[1..];
    const escaped = r.len > 1 and r[r.len - 2] == '\\';
    if (r.len > 0 and r[r.len - 1] == '|' and !escaped) r = r[0 .. r.len - 1];
    return r;
}

fn expectHeadings(text: []const u8, want: []const Heading) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const doc = try parse(arena_state.allocator(), text, .commonmark_0_29);
    try testing.expectEqual(want.len, doc.headings.len);
    for (want, doc.headings) |w, h| {
        try testing.expectEqualStrings(w.content, h.content);
        try testing.expectEqual(w.line, h.line);
    }
}

test "headings are found in containers but not in code or HTML" {
    try expectHeadings(
        \\# One #
        \\> ## Two
        \\- ### Three
        \\
        \\  #### Four, in the item
        \\
        \\Para
        \\
        \\    #### Not
        \\```
        \\# Not
        \\```
        \\<div>
        \\# Not
        \\</div>
        \\
        \\Five
        \\===
    , &.{
        .{ .content = "One", .line = 1 },
        .{ .content = "Two", .line = 2 },
        .{ .content = "Three", .line = 3 },
        .{ .content = "Four, in the item", .line = 5 },
        .{ .content = "Five", .line = 17 },
    });
}

test "a block that interrupts a paragraph ends it, and goes on past blank lines" {
    try expectHeadings("Text\n```\n\n# Not\n```\n\n# One\n", &.{
        .{ .content = "One", .line = 7 },
    });
    try expectHeadings("Text\n<!--\n\n# Not\n\n-->\n\n# One\n", &.{
        .{ .content = "One", .line = 8 },
    });
    // What comes after the block is a paragraph of its own.
    try expectHeadings("Text\n# One\nmore\n===\n", &.{
        .{ .content = "One", .line = 2 },
        .{ .content = "more", .line = 3 },
    });
    try expectHeadings("Text\n***\nmore\n---\n", &.{.{ .content = "more", .line = 3 }});
}

test "lines are numbered by line feeds, though a carriage return of its own ends one too" {
    // A carriage return ends "Intro" and the blank line after it, so "One"
    // is a heading, on the file's first line as specrail numbers them.
    try expectHeadings("Intro\r\r# One\n\n## Two\r\n# Three\n", &.{
        .{ .content = "One", .line = 1 },
        .{ .content = "Two", .line = 3 },
        .{ .content = "Three", .line = 4 },
    });
}

test "a paragraph of definitions alone is no setext heading" {
    try expectHeadings(
        \\[a]: /url
        \\===
        \\
        \\b
        \\c
        \\---
    , &.{.{ .content = "b\nc", .line = 4 }});
}
