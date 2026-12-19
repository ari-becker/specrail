//! `specrail check`: specs, references, dependencies and coverage.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const blocks = @import("../markdown/blocks.zig");
const cli = @import("../cli.zig");
const config = @import("../config.zig");
const date = @import("../spec/date.zig");
const diag = @import("../diag.zig");
const flavors = @import("../markdown/flavors.zig");
const judge_command = @import("../judge/judge.zig");
const links = @import("../spec/links.zig");
const platforms = @import("../spec/platforms.zig");
const project = @import("../project.zig");
const refs = @import("../spec/refs.zig");
const spec = @import("../spec/spec.zig");
const toml = @import("../spec/toml.zig");
const verdicts_file = @import("../judge/verdicts.zig");

/// The files `check` reads: the spec files, and the files scanned for
/// references.
pub const Input = struct {
    spec_files: []const project.SourceFile,
    source_files: []const project.SourceFile,
    /// `max_verifies_per_test` from `specrail.toml`; null for no limit.
    verifies_per_test_max: ?i64 = null,
    /// The `[[platforms]]` entries of `specrail.toml`.
    platforms: []const config.Platform = &.{},
    /// The judge, when the project uses it.
    judge: ?config.Judge = null,
    /// What `specrail.verdicts` holds, for a project that uses the judge.
    verdicts: verdicts_file.Verdicts = .{},
    /// The Markdown flavor whose anchors the targets of links follow.
    markdown_flavor: flavors.Flavor = .default,
};

/// Everything `analyze` found, before scoping and sorting.
pub const Analysis = struct {
    diagnostics: diag.List,
    specs: []spec.SpecFile,
    /// Index into `specs` of each spec file, by path.
    by_path: std.StringHashMapUnmanaged(usize),
    /// Every reference that names a leaf exactly.
    references: []const Reference,
    /// Every reference group, in the order the files were scanned.
    groups: []const Group,
    /// The scope of each section of each spec file, in the order of `specs`.
    scopes: []const platforms.Scopes,
    /// The `[[platforms]]` entries the scopes index.
    platforms: []const config.Platform,
    /// The judge, when the project uses it.
    judge: ?config.Judge = null,
    /// What check found of each subject the judge asks about, for a project
    /// that uses the judge.
    judgments: []const judge_command.Judgment = &.{},
    /// The Markdown flavor whose anchors the targets of links follow.
    markdown_flavor: flavors.Flavor = .default,

    /// The spec file at `path`, if the project has one.
    pub fn file(an: Analysis, path: []const u8) ?*const spec.SpecFile {
        const i = an.by_path.get(path) orelse return null;
        return &an.specs[i];
    }

    /// The section numbered `number` in the spec file at `path`, if there is one.
    pub fn section(an: Analysis, path: []const u8, number: []const u8) ?*const spec.Section {
        const sf = an.file(path) orelse return null;
        for (sf.sections) |*s| {
            if (std.mem.eql(u8, s.number, number)) return s;
        }
        return null;
    }
};

/// A reference that names a leaf exactly, and where it is written.
pub const Reference = struct {
    form: refs.Form,
    path: []const u8,
    line: u32,
    /// Index into `Analysis.groups` of the group it belongs to.
    group: usize,
    /// For a leaf with a scope, the cells the reference counts toward, by
    /// the index of their platforms.
    covers: ?platforms.Set = null,
};

/// A reference group: references on consecutive lines of one file, which
/// stand for the one test they sit above.
pub const Group = struct {
    path: []const u8,
    /// The line of its first reference.
    line: u32,
    /// The column of the marker on that line.
    column: u32,
    /// How many references it holds, malformed ones included.
    size: u32,
    /// The spec files its references name, each once.
    subjects: std.ArrayList([]const u8) = .empty,
};

const Kind = enum {
    citation,
    dependency,
    link,
    reference,

    fn name(k: Kind) []const u8 {
        return @tagName(k);
    }

    /// The code of a name of this kind that names no section.
    fn dangling(k: Kind) diag.Code {
        return switch (k) {
            .citation => .dangling_citation,
            .dependency => .dangling_dependency,
            .link => .dangling_section_link,
            .reference => .dangling_reference,
        };
    }

    /// The code of a name of this kind whose number or title no longer
    /// matches the section it names.
    fn stale(k: Kind) diag.Code {
        return switch (k) {
            .citation => .stale_citation,
            .dependency => .stale_dependency,
            .link => .stale_section_link,
            .reference => .stale_reference,
        };
    }

    fn of(k: refs.Kind) Kind {
        return switch (k) {
            .citation => .citation,
            .reference => .reference,
        };
    }
};

/// Where a reference, citation or dependency entry is written.
const Location = struct {
    path: []const u8,
    line: u32,
    column: u32,
};

const Analyzer = struct {
    arena: Allocator,
    out: diag.List = .empty,
    specs: []spec.SpecFile,
    /// The scope of each section of each spec file, in the order of `specs`.
    scopes: []platforms.Scopes = &.{},
    platforms: []const config.Platform = &.{},
    by_path: std.StringHashMapUnmanaged(usize) = .empty,
    found: std.ArrayList(Reference) = .empty,
    groups: std.ArrayList(Group) = .empty,

    fn report(a: *Analyzer, d: diag.Diagnostic) Allocator.Error!void {
        try a.out.append(a.arena, d);
    }

    fn print(a: *Analyzer, comptime fmt: []const u8, args: anytype) Allocator.Error![]const u8 {
        return a.arena.print(fmt, args);
    }

    /// Adds the reference at `where`, which names `form` when it parses, to
    /// the group of the reference on the line before it, at line `previous`,
    /// or else starts a group with it.
    fn joinGroup(
        a: *Analyzer,
        where: Location,
        form: ?refs.Form,
        previous: ?u32,
    ) Allocator.Error!void {
        const continues = if (previous) |line| where.line == line + 1 else false;
        if (!continues) try a.groups.append(a.arena, .{
            .path = where.path,
            .line = where.line,
            .column = where.column,
            .size = 0,
        });
        const g = &a.groups.items[a.groups.items.len - 1];
        g.size += 1;
        const f = form orelse return;
        if (!contains(g.subjects.items, f.path)) try g.subjects.append(a.arena, f.path);
    }

    /// Adds to `d`, about a `path` that names no spec file, the spec file it
    /// names once `/` replaces each `\` in it, when there is one.
    fn hintSlashes(a: *Analyzer, d: *diag.Diagnostic, path: []const u8) Allocator.Error!void {
        for (a.specs) |sf| {
            if (!refs.namesWithSlashes(path, sf.path)) continue;
            // It names that file's sections, for check given that file.
            d.subject = sf.path;
            const hint = "; with / it names {s}: run specrail fmt";
            d.message = try a.print("{s}" ++ hint, .{ d.message, sf.path });
            return;
        }
    }

    /// What to say of a form whose spec file has neither a section with its
    /// number nor one with its title under the parent its number points into.
    fn danglingSection(a: *Analyzer, kind: Kind, form: refs.Form) Allocator.Error![]const u8 {
        const missing = try spec.missingSection(a.arena, form.path, form.number, form.title);
        return a.print(
            "dangling {s} to § {s} {s}: {s}",
            .{ kind.name(), form.number, form.title, missing },
        );
    }

    /// Finds the section a reference, citation or dependency entry names.
    /// Reports dangling and stale ones at `where` and returns null for them.
    fn resolve(
        a: *Analyzer,
        kind: Kind,
        form: refs.Form,
        where: Location,
    ) Allocator.Error!?*spec.Section {
        const at: diag.Diagnostic = .{
            .path = where.path,
            .line = where.line,
            .column = where.column,
            .severity = .err,
            .code = kind.dangling(),
            .message = "",
            .subject = form.path,
        };
        const index = a.by_path.get(form.path) orelse {
            var d = at;
            d.message = try a.print(
                "dangling {s}: there is no spec file {s}",
                .{ kind.name(), form.path },
            );
            try a.hintSlashes(&d, form.path);
            try a.report(d);
            return null;
        };
        const sf = &a.specs[index];
        var by_number: ?usize = null;
        var by_title: std.ArrayList(usize) = .empty;
        defer by_title.deinit(a.arena);
        for (sf.sections, 0..) |*s, i| {
            const same_number = std.mem.eql(u8, s.number, form.number);
            const same_title = std.mem.eql(u8, s.title, form.title);
            if (same_number and same_title) return s;
            if (same_number and by_number == null) by_number = i;
            // A section with its title under another parent is not the one
            // it meant, and offering it would invite pointing it there.
            const under = spec.underParentOf(sf.sections, i, form.number);
            if (same_title and under) try by_title.append(a.arena, i);
        }
        var d = at;
        if (by_number == null and by_title.items.len == 0) {
            d.message = try a.danglingSection(kind, form);
        } else {
            var current: std.ArrayList(u8) = .empty;
            if (by_number) |i| try current.print(
                a.arena,
                "§ {s} {s}",
                .{ sf.sections[i].number, sf.sections[i].title },
            );
            for (by_title.items) |i| {
                if (current.items.len > 0) try current.appendSlice(a.arena, " and ");
                try current.print(
                    a.arena,
                    "§ {s} {s}",
                    .{ sf.sections[i].number, sf.sections[i].title },
                );
            }
            d.code = kind.stale();
            d.message = try a.print(
                "stale {s} to § {s} {s}: {s} now has {s}",
                .{ kind.name(), form.number, form.title, form.path, current.items },
            );
        }
        try a.report(d);
        return null;
    }
};

/// Parses every spec file, resolves references and dependency entries, and
/// reports coverage, unfinished work and expired claims. `now` is seconds since
/// the epoch.
pub fn analyze(arena: Allocator, input: Input, now: i64) Allocator.Error!Analysis {
    var a: Analyzer = .{
        .arena = arena,
        .specs = try arena.alloc(spec.SpecFile, input.spec_files.len),
        .scopes = try arena.alloc(platforms.Scopes, input.spec_files.len),
        .platforms = input.platforms,
    };
    for (input.spec_files, 0..) |f, i| {
        a.specs[i] = try spec.parse(arena, f.path, f.content, input.markdown_flavor, &a.out);
        try a.by_path.put(arena, f.path, i);
        a.scopes[i] = try platforms.resolve(arena, &a.specs[i], input.platforms, &a.out);
        sections: for (a.specs[i].sections, a.scopes[i]) |*s, scope| {
            if (!s.is_leaf or scope == null) continue :sections;
            s.cell_references = try arena.alloc(u32, input.platforms.len);
            @memset(s.cell_references, 0);
        }
    }
    for (input.source_files) |f| try scanReferences(&a, f);
    try checkCitations(&a);
    try checkLinks(&a, input.markdown_flavor);
    try checkDependencies(&a);
    try reportCoverage(&a);
    try reportScopedProse(&a);
    try reportBroadTests(&a, input.verifies_per_test_max);
    try noteUnfinishedWork(&a, now);
    var an: Analysis = .{
        .diagnostics = a.out,
        .specs = a.specs,
        .by_path = a.by_path,
        .references = try a.found.toOwnedSlice(arena),
        .groups = try a.groups.toOwnedSlice(arena),
        .scopes = a.scopes,
        .platforms = a.platforms,
        .judge = input.judge,
        .markdown_flavor = input.markdown_flavor,
    };
    if (input.judge) |j| {
        const sources = input.source_files;
        an.judgments = try judge_command.enforce(arena, &an, sources, j, input.verdicts);
    }
    return an;
}

/// Resolves the references and citations in one source file, gathers its
/// references into groups, and counts each reference toward the coverage of
/// the leaf it names.
fn scanReferences(a: *Analyzer, f: project.SourceFile) Allocator.Error!void {
    // The line of the last reference, which the next one continues the group
    // of when it is on the line after.
    var previous: ?u32 = null;
    // The platforms the file belongs to, worked out at its first reference
    // to a leaf with a scope.
    var file_platforms: ?platforms.Set = null;
    lines: for (try refs.scanText(a.arena, f.content)) |found| {
        const where: Location = .{
            .path = f.path,
            .line = found.line,
            .column = found.ref.column,
        };
        if (found.ref.kind == .citation) {
            try resolveCitation(a, found.ref, where);
            continue :lines;
        }
        const parsed: ?refs.Form = switch (found.ref.result) {
            .err => null,
            .ok => |form| form,
        };
        try a.joinGroup(where, parsed, previous);
        previous = found.line;
        switch (found.ref.result) {
            .err => |msg| try reportMalformed(a, .reference, msg, where),
            .ok => |form| try countReference(a, form, where, &file_platforms),
        }
    }
}

/// Counts the reference at `where`, which names `form`, toward the coverage
/// of the leaf it names, or reports why it cannot count. `file_platforms`
/// holds the platforms of the reference's file once they are worked out.
fn countReference(
    a: *Analyzer,
    form: refs.Form,
    where: Location,
    file_platforms: *?platforms.Set,
) Allocator.Error!void {
    const target = (try a.resolve(.reference, form, where)) orelse return;
    if (!target.is_leaf) return a.report(.{
        .path = where.path,
        .line = where.line,
        .column = where.column,
        .severity = .err,
        .code = .reference_to_parent_section,
        .message = try a.print(
            "reference to § {s} {s} names a parent section; reference its leaves instead",
            .{ target.number, target.title },
        ),
        .subject = form.path,
    });
    const fi = a.by_path.get(form.path).?;
    const si = indexOf(a.specs[fi].sections, target);
    const group = a.groups.items.len - 1;
    if (a.scopes[fi][si]) |scope| {
        const ours = file_platforms.* orelse try platforms.ofFile(a.arena, where.path, a.platforms);
        file_platforms.* = ours;
        const covers = try coverCells(a, .{
            .where = where,
            .form = form,
            .file = fi,
            .index = si,
            .scope = scope,
            .from = ours,
        });
        return a.found.append(a.arena, .{
            .form = form,
            .path = where.path,
            .line = where.line,
            .group = group,
            .covers = covers,
        });
    }
    try a.found.append(a.arena, .{
        .form = form,
        .path = where.path,
        .line = where.line,
        .group = group,
    });
    if (target.effective == .unverified) return reportUnverified(a, form, target, where);
    target.references += 1;
}

/// Reports a reference or citation that does not parse.
fn reportMalformed(
    a: *Analyzer,
    kind: Kind,
    msg: []const u8,
    where: Location,
) Allocator.Error!void {
    try a.report(.{
        .path = where.path,
        .line = where.line,
        .column = where.column,
        .severity = .err,
        .code = switch (kind) {
            .citation => .malformed_citation,
            .reference => .malformed_reference,
            // Dependency entries and links are read elsewhere.
            .dependency, .link => unreachable,
        },
        .message = try a.print("malformed {s}: {s}", .{ kind.name(), msg }),
    });
}

/// Resolves a citation, which may name any section and covers none.
fn resolveCitation(a: *Analyzer, ref: refs.LineRef, where: Location) Allocator.Error!void {
    switch (ref.result) {
        .err => |msg| try reportMalformed(a, Kind.of(ref.kind), msg, where),
        .ok => |form| _ = try a.resolve(.citation, form, where),
    }
}

/// Resolves the citations in every spec file's context and prose.
fn checkCitations(a: *Analyzer) Allocator.Error!void {
    for (a.specs) |sf| {
        for (sf.citations) |c| {
            const where: Location = .{ .path = sf.path, .line = c.line, .column = c.ref.column };
            try resolveCitation(a, c.ref, where);
        }
    }
}

/// Checks the links of every spec file, and the headings their targets
/// point at, as `specs/format/links.spec.md` has them.
fn checkLinks(a: *Analyzer, flavor: flavors.Flavor) Allocator.Error!void {
    const anchors = try a.arena.alloc(Anchors, a.specs.len);
    for (a.specs, anchors) |sf, *an| an.* = try checkHeadings(a, sf, flavor);
    const paths = try a.arena.alloc([]const u8, a.specs.len);
    for (a.specs, paths) |sf, *p| p.* = sf.path;
    for (a.specs) |*sf| {
        for (sf.links) |f| try checkLink(a, sf, f, anchors);
        try checkOutside(a, sf, paths);
        for (sf.reasons) |r| try checkReason(a, sf, r, paths);
    }
}

/// Checks the links of `reason`, in a metadata block of `sf`, and reports the
/// section numbers and spec file paths outside them.
fn checkReason(
    a: *Analyzer,
    sf: *const spec.SpecFile,
    reason: spec.Reason,
    paths: []const []const u8,
) Allocator.Error!void {
    const on_line = try a.arena.alloc(links.Link, reason.links.len);
    for (reason.links, on_line) |f, *l| {
        l.* = f.link;
        const column = reason.columnOf(f.link.span.start);
        const where: Location = .{ .path = sf.path, .line = f.line, .column = column };
        const target: ?[]const u8 = if (f.link.target) |t| t.of(reason.text) else null;
        const at: LinkAt = .{ .target = target, .where = where };
        // A host shows the block as code, so no target is right.
        try checkNames(a, sf, f.link.names, at, null);
        if (target != null and f.link.followed()) try a.report(.{
            .path = where.path,
            .line = where.line,
            .column = where.column,
            .severity = .err,
            .code = .link_target_in_reason,
            .message = "a link in a reason takes no target, as its block is shown as code: " ++
                "run specrail fmt",
        });
    }
    for (try links.outside(a.arena, reason.text, .{
        .code = try links.codeOn(a.arena, reason.text),
        .links = on_line,
    }, paths)) |o| {
        try a.report(.{
            .path = sf.path,
            .line = reason.line,
            .column = reason.columnOf(o.column - 1),
            .severity = .err,
            .code = outsideCode(o),
            .message = try outsideMessage(a, sf, o),
        });
    }
}

/// The anchors of a spec file's section headings, by the heading's line.
const Anchors = std.AutoHashMapUnmanaged(u32, []const u8);

/// Reports an error at the heading `h` of `sf`.
fn reportHeading(
    a: *Analyzer,
    sf: spec.SpecFile,
    h: flavors.Heading,
    code: diag.Code,
    message: []const u8,
) Allocator.Error!void {
    try a.report(.{
        .path = sf.path,
        .line = h.line,
        .column = 1,
        .severity = .err,
        .code = code,
        .message = message,
    });
}

/// Reports the headings of `sf` whose anchors cannot be known, and the
/// section headings that its host does not show as headings, and returns the
/// anchors of the others.
fn checkHeadings(a: *Analyzer, sf: spec.SpecFile, flavor: flavors.Flavor) Allocator.Error!Anchors {
    var out: Anchors = .empty;
    errdefer out.deinit(a.arena);
    const text = try std.mem.join(a.arena, "\n", sf.lines);
    const doc = try flavors.read(a.arena, flavor, text);
    try checkHidden(a, sf, doc.literals);
    for (doc.headings) |h| {
        // Raw HTML and a footnote reference are each reported. Either makes
        // the slug unknown, so only a heading with neither can be found to
        // have no word.
        var known = true;
        if (h.raw_html) {
            known = false;
            try reportHeading(a, sf, h, .raw_html_in_heading, "this heading holds raw HTML, " ++
                "so the anchors its host gives it and the headings after it cannot be known: " ++
                "put the HTML in a code span, or escape its '<' with a backslash");
        }
        if (h.footnote) {
            known = false;
            try reportHeading(a, sf, h, .footnote_in_heading, "this heading holds a footnote " ++
                "reference, which makes its anchor depend on the rest of the file: move the " ++
                "footnote into the prose");
        }
        if (known and h.slug.len == 0) {
            known = false;
            try reportHeading(a, sf, h, .heading_without_word, "this heading has no letter or " ++
                "digit, so the anchor its host gives it cannot be known: give it a word");
        }
        if (known) try out.put(a.arena, h.line, h.anchor);
    }
    return out;
}

/// Reports the section headings of `sf` that are inside one of `literals`,
/// its HTML blocks and fenced code blocks as its host reads them.
fn checkHidden(
    a: *Analyzer,
    sf: spec.SpecFile,
    literals: []const blocks.Literal,
) Allocator.Error!void {
    var rest = literals;
    for (sf.sections) |s| {
        while (rest.len > 0 and rest[0].end < s.line) rest = rest[1..];
        if (rest.len == 0) return;
        const l = rest[0];
        if (!l.holds(s.line)) continue;
        const escape = " before it, or escape the '<' that starts the block with a backslash";
        try a.report(.{
            .path = sf.path,
            .line = s.line,
            .column = 1,
            .severity = .err,
            .code = if (l.html) .heading_inside_html_block else .heading_inside_code_block,
            .message = try a.print("this heading is inside the {s} block that starts on line " ++
                "{d}, so its host does not show it as a heading: end the block{s}", .{
                if (l.html) "HTML" else "code", l.start, if (l.html) escape else " before it",
            }),
        });
    }
}

/// Where a link is, and its target as written, if it has one.
const LinkAt = struct {
    target: ?[]const u8,
    where: Location,
};

fn checkLink(
    a: *Analyzer,
    sf: *const spec.SpecFile,
    f: links.Found,
    anchors: []const Anchors,
) Allocator.Error!void {
    const column: u32 = @intCast(f.link.span.start + 1);
    const where: Location = .{ .path = sf.path, .line = f.line, .column = column };
    const line = sf.lines[f.line - 1];
    const target: ?[]const u8 = if (f.link.target) |t| t.of(line) else null;
    try checkNames(a, sf, f.link.names, .{ .target = target, .where = where }, anchors);
}

/// Checks what the link at `at` in `sf`, whose text names `names`, points
/// at, and its target against `anchors`, or no target when they are null.
fn checkNames(
    a: *Analyzer,
    sf: *const spec.SpecFile,
    names: links.Names,
    at: LinkAt,
    anchors: ?[]const Anchors,
) Allocator.Error!void {
    const target = at.target;
    const where = at.where;
    switch (names) {
        .external => {},
        .other => if (target) |t| {
            const path = (try links.targetPath(a.arena, sf.path, t)) orelse "";
            const into = links.isFragment(t) or a.by_path.contains(path);
            if (into) try a.report(.{
                .path = where.path,
                .line = where.line,
                .column = where.column,
                .severity = .err,
                .code = .unnamed_link_into_spec,
                .message = "a link into a spec names what it points at: write the section, as " ++
                    "[§ 1.2 Title], or the spec file's path as its text",
            });
        },
        .malformed => |why| try a.report(.{
            .path = where.path,
            .line = where.line,
            .column = where.column,
            .severity = .err,
            .code = .malformed_section_link,
            .message = try a.print("malformed link: {s}; a section link gives the section's " ++
                "number and title, as [§ 1.2 Title]", .{why}),
        }),
        .section => |form| try checkSectionLink(a, sf, form, at, anchors),
        .file => |path| try checkFileLink(a, sf, path, at, anchors != null),
    }
}

fn checkSectionLink(
    a: *Analyzer,
    sf: *const spec.SpecFile,
    form: refs.Form,
    at: LinkAt,
    anchors: ?[]const Anchors,
) Allocator.Error!void {
    const where = at.where;
    var f = form;
    if (f.path.len == 0) {
        f.path = sf.path;
    } else if (std.mem.eql(u8, f.path, sf.path)) {
        try a.report(.{
            .path = where.path,
            .line = where.line,
            .column = where.column,
            .severity = .err,
            .code = .own_path_in_section_link,
            .message = "a link to a section of its own file leaves out the path: run specrail fmt",
        });
    }
    const s = (try a.resolve(.link, f, where)) orelse return;
    const file = a.by_path.get(f.path).?;
    // A heading whose anchor cannot be known, or that its host does not show
    // as one, is reported as such.
    const anchor = (anchors orelse return)[file].get(s.line) orelse return;
    try checkTarget(a, at, try links.sectionTarget(a.arena, sf.path, f.path, anchor));
}

fn checkFileLink(
    a: *Analyzer,
    sf: *const spec.SpecFile,
    path: []const u8,
    at: LinkAt,
    targeted: bool,
) Allocator.Error!void {
    const where = at.where;
    if (!a.by_path.contains(path)) {
        var d: diag.Diagnostic = .{
            .path = where.path,
            .line = where.line,
            .column = where.column,
            .severity = .err,
            .code = .dangling_file_link,
            .message = try a.print("dangling link: there is no spec file {s}", .{path}),
        };
        try a.hintSlashes(&d, path);
        return a.report(d);
    }
    if (targeted) try checkTarget(a, at, try links.fileTarget(a.arena, sf.path, path));
}

/// Reports the link at `at` when its target is not `want`.
fn checkTarget(a: *Analyzer, at: LinkAt, want: []const u8) Allocator.Error!void {
    const where = at.where;
    const message = if (at.target) |t| msg: {
        if (std.mem.eql(u8, t, want)) return;
        break :msg try a.print("link target ({s}) should be ({s}): run specrail fmt", .{ t, want });
    } else try a.print("link has no target, and should have ({s}): run specrail fmt", .{want});
    try a.report(.{
        .path = where.path,
        .line = where.line,
        .column = where.column,
        .severity = .err,
        .code = if (at.target == null) .missing_link_target else .wrong_link_target,
        .message = message,
    });
}

/// Reports the section numbers and spec file paths in the prose of `sf`
/// that are outside links.
fn checkOutside(
    a: *Analyzer,
    sf: *const spec.SpecFile,
    paths: []const []const u8,
) Allocator.Error!void {
    var next: usize = 0;
    for (sf.prose) |n| {
        while (next < sf.links.len and sf.links[next].line < n) next += 1;
        var end = next;
        while (end < sf.links.len and sf.links[end].line == n) end += 1;
        const on_line = try a.arena.alloc(links.Link, end - next);
        for (sf.links[next..end], on_line) |f, *l| l.* = f.link;
        const line = sf.lines[n - 1];
        for (try links.outside(a.arena, line, .{
            .code = sf.code[n - 1],
            .links = on_line,
        }, paths)) |o| {
            try a.report(.{
                .path = sf.path,
                .line = n,
                .column = o.column,
                .severity = .err,
                .code = outsideCode(o),
                .message = try outsideMessage(a, sf, o),
            });
        }
    }
}

/// The code of a name outside a link.
fn outsideCode(o: links.Outside) diag.Code {
    return switch (o.kind) {
        .section_number => .section_number_outside_link,
        .code_span_path => .spec_path_in_code_span,
        .bare_path => .spec_path_outside_link,
    };
}

fn outsideMessage(
    a: *Analyzer,
    sf: *const spec.SpecFile,
    o: links.Outside,
) Allocator.Error![]const u8 {
    return switch (o.kind) {
        .section_number => for (sf.sections) |s| {
            if (!std.mem.eql(u8, s.number, o.text)) continue;
            break a.print("section number outside a link: name the section with a link, " ++
                "[§ {s} {s}]", .{ s.number, s.title });
        } else a.print("section number outside a link: name the section with a link, as " ++
            "[§ {s} Title], or put it in a code span if it names none", .{o.text}),
        .code_span_path => a.print("spec file path in a code span: name the file with a link, " ++
            "[{s}]", .{o.text}),
        .bare_path => a.print("spec file path outside a link: name the file with a link, " ++
            "[{s}]", .{o.text}),
    };
}

/// The index of `s` among `sections`, which hold it.
fn indexOf(sections: []const spec.Section, s: *const spec.Section) usize {
    return @divExact(@intFromPtr(s) - @intFromPtr(sections.ptr), @sizeOf(spec.Section));
}

/// A reference to a leaf with a scope, and what it needs to count it.
const Scoped = struct {
    where: Location,
    form: refs.Form,
    /// The index of the leaf's spec file, and of the leaf there.
    file: usize,
    index: usize,
    /// The leaf's scope.
    scope: platforms.Set,
    /// The platforms the reference's file belongs to.
    from: platforms.Set,
};

/// Counts the reference `r` toward the cells of its leaf for the platforms
/// its file belongs to, and returns them. Reports a reference that covers no
/// cell, and one that covers a cell still marked unverified, which it does
/// not count.
fn coverCells(a: *Analyzer, r: Scoped) Allocator.Error!platforms.Set {
    const file = &a.specs[r.file];
    const target = &file.sections[r.index];
    var reach = try r.from.clone(a.arena);
    reach.setIntersection(r.scope);
    var counted: platforms.Set = try .initEmpty(a.arena, a.platforms.len);
    if (reach.count() == 0) {
        try reportNoCell(a, r);
        return counted;
    }
    var unverified: platforms.Set = try .initEmpty(a.arena, a.platforms.len);
    var it = reach.iterator(.{});
    while (it.next()) |p| {
        if (platforms.cellStatus(file, r.index, a.platforms[p].name) == .unverified) {
            unverified.set(p);
            continue;
        }
        counted.set(p);
        target.cell_references[p] += 1;
    }
    if (counted.count() > 0) target.references += 1;
    if (unverified.count() > 0) try reportUnverifiedCells(a, r, unverified);
    return counted;
}

/// Reports a reference to a leaf with a scope that covers none of its
/// cells: as a warning when its file belongs to no platform, and as an error
/// when its platforms are all outside the leaf's scope.
fn reportNoCell(a: *Analyzer, r: Scoped) Allocator.Error!void {
    const target = a.specs[r.file].sections[r.index];
    const scope = try platforms.nameList(a.arena, r.scope, a.platforms);
    const none = r.from.count() == 0;
    const message = if (none) try a.print(
        "reference to § {s} {s} covers none of its cells: {s} belongs to no platform, and " ++
            "the leaf is verified on {s}",
        .{ target.number, target.title, r.where.path, scope },
    ) else try a.print(
        "reference to § {s} {s} covers none of its cells: {s} belongs to {s}, and the leaf " ++
            "is verified on {s}",
        .{
            target.number,
            target.title,
            r.where.path,
            try platforms.nameList(a.arena, r.from, a.platforms),
            scope,
        },
    );
    try a.report(.{
        .path = r.where.path,
        .line = r.where.line,
        .column = r.where.column,
        .severity = if (none) .warning else .err,
        .code = if (none) .reference_in_no_platform else .reference_outside_scope,
        .message = message,
        .subject = r.form.path,
    });
}

/// Reports a reference that covers cells still marked unverified, naming
/// them and the keys to change now that a test verifies them.
fn reportUnverifiedCells(a: *Analyzer, r: Scoped, cells: platforms.Set) Allocator.Error!void {
    const file = &a.specs[r.file];
    const target = &file.sections[r.index];
    var fixes: std.ArrayList([]const u8) = .empty;
    defer fixes.deinit(a.arena);
    var it = cells.iterator(.{});
    while (it.next()) |p| {
        const fix = if (target.effective == .unverified) general: {
            const declared = declaration(file.sections, target);
            break :general if (declared == target)
                "remove its 'status'"
            else
                try a.print("set its 'status' to done, which § {s} makes unverified", .{
                    declared.number,
                });
        } else own: {
            const name = a.platforms[p].name;
            const chained = spec.platformStatus(file.sections, r.index, name);
            break :own if (chained.section == r.index)
                try a.print("remove its 'status_{s}'", .{name})
            else
                try a.print(
                    "set its 'status_{s}' to done, which § {s} makes unverified",
                    .{ name, file.sections[chained.section.?].number },
                );
        };
        if (!contains(fixes.items, fix)) try fixes.append(a.arena, fix);
    }
    try a.report(.{
        .path = r.where.path,
        .line = r.where.line,
        .column = r.where.column,
        .severity = .err,
        .code = .reference_to_unverified_cell,
        .message = try a.print(
            "reference to § {s} {s}, which is unverified on {s}: now that a test verifies it " ++
                "there, {s}",
            .{
                target.number,
                target.title,
                try platforms.nameList(a.arena, cells, a.platforms),
                try std.mem.join(a.arena, ", and ", fixes.items),
            },
        ),
        .subject = r.form.path,
    });
}

/// Reports a reference to an unverified leaf, which a test now verifies,
/// saying where to clear the status.
fn reportUnverified(
    a: *Analyzer,
    form: refs.Form,
    target: *const spec.Section,
    where: Location,
) Allocator.Error!void {
    const sections = a.specs[a.by_path.get(form.path).?].sections;
    const declared = declaration(sections, target);
    const message = if (declared == target)
        try a.print(
            "reference to § {s} {s}, which is unverified: now that a test verifies it, remove " ++
                "its status",
            .{ target.number, target.title },
        )
    else
        try a.print(
            "reference to § {s} {s}, which inherits unverified from § {s} {s}: now that a test " ++
                "verifies it, set its status to done",
            .{ target.number, target.title, declared.number, declared.title },
        );
    try a.report(.{
        .path = where.path,
        .line = where.line,
        .column = where.column,
        .severity = .err,
        .code = .reference_to_unverified_leaf,
        .message = message,
        .subject = form.path,
    });
}

/// The section whose own `status` gives `s`, one of `sections`, its effective
/// status: `s` itself or its nearest ancestor that sets one. `s` itself when
/// none does.
fn declaration(sections: []const spec.Section, s: *const spec.Section) *const spec.Section {
    var at = s;
    while (at.metadata == null or at.metadata.?.status == null) {
        at = &sections[at.parent orelse return s];
    }
    return at;
}

/// Resolves dependency entries, and reports built sections that wait on
/// sections that are not built.
fn checkDependencies(a: *Analyzer) Allocator.Error!void {
    for (a.specs, a.scopes) |*sf, scopes| {
        sections: for (sf.sections, scopes, 0..) |s, scope, i| {
            const m = s.metadata orelse continue :sections;
            deps: for (m.dependencies) |dep| {
                const where: Location = .{
                    .path = sf.path,
                    .line = dep.line,
                    .column = dep.column,
                };
                const target = (try a.resolve(.dependency, dep.form, where)) orelse continue :deps;
                const ti = a.by_path.get(dep.form.path).?;
                const tsf = &a.specs[ti];
                const tj = indexOf(tsf.sections, target);
                const waiting: Waiting = .{
                    .section = .{ .file = sf, .index = i, .scope = scope },
                    .target = .{ .file = tsf, .index = tj, .scope = a.scopes[ti][tj] },
                    .dep = dep,
                };
                const message = try waitsOnUnbuilt(a, waiting) orelse continue :deps;
                const cells = waiting.section.scope != null and waiting.target.scope != null;
                try a.report(.{
                    .path = sf.path,
                    .line = dep.line,
                    .column = dep.column,
                    .severity = .err,
                    .code = if (cells) .cell_depends_on_unbuilt_cell else .built_depends_on_unbuilt,
                    .message = message,
                    .subject = dep.form.path,
                });
            }
        }
    }
}

/// A section, and the scope it has, if any.
const Placed = struct {
    file: *const spec.SpecFile,
    index: usize,
    scope: ?platforms.Set,

    fn section(x: Placed) spec.Section {
        return x.file.sections[x.index];
    }

    /// Whether the section is built: for one with a scope, on any of its
    /// platforms.
    fn isBuilt(x: Placed, declared: []const config.Platform) bool {
        const set = x.scope orelse return x.section().effective.isBuilt();
        return platforms.anyBuilt(x.file, x.index, set, declared);
    }

    /// The status of the section's cell for the platform at `p`.
    fn cell(x: Placed, declared: []const config.Platform, p: usize) spec.Status {
        return platforms.cellStatus(x.file, x.index, declared[p].name);
    }
};

/// A section that lists a dependency, and the section the entry names.
const Waiting = struct {
    section: Placed,
    target: Placed,
    dep: spec.Dependency,
};

/// Why the section of `w` is built while its dependency is not, as an error
/// message; null when it is not. When both have a scope, each of the
/// section's built cells waits on the dependency's cell for the same
/// platform, when it has one; otherwise a section with a scope is built when
/// any of its cells is.
fn waitsOnUnbuilt(a: *Analyzer, w: Waiting) Allocator.Error!?[]const u8 {
    const s = w.section.section();
    const t = w.target.section();
    const path = w.dep.form.path;
    if (w.section.scope != null and w.target.scope != null) {
        var waits: platforms.Set = try .initEmpty(a.arena, a.platforms.len);
        var it = w.section.scope.?.iterator(.{});
        while (it.next()) |p| {
            if (!w.target.scope.?.isSet(p)) continue;
            const built = w.section.cell(a.platforms, p).isBuilt();
            if (built and !w.target.cell(a.platforms, p).isBuilt()) waits.set(p);
        }
        if (waits.count() == 0) return null;
        const on = try platforms.nameList(a.arena, waits, a.platforms);
        return try a.print(
            "§ {s} {s} is built on {s}, but depends on § {s} {s} in {s}, which is not built there",
            .{ s.number, s.title, on, t.number, t.title, path },
        );
    }
    if (!w.section.isBuilt(a.platforms) or w.target.isBuilt(a.platforms)) return null;
    const is = if (w.section.scope) |set|
        try a.print("built on {s}", .{try builtCells(a, w.section, set)})
    else
        s.effective.name();
    const which = if (w.target.scope != null)
        "built on none of its platforms"
    else
        t.effective.name();
    return try a.print(
        "§ {s} {s} is {s}, but depends on § {s} {s} in {s}, which is {s}",
        .{ s.number, s.title, is, t.number, t.title, path, which },
    );
}

/// The names of the platforms on which the section `x`, whose scope is
/// `scope`, is built.
fn builtCells(a: *Analyzer, x: Placed, scope: platforms.Set) Allocator.Error![]const u8 {
    var built: platforms.Set = try .initEmpty(a.arena, a.platforms.len);
    var it = scope.iterator(.{});
    while (it.next()) |p| {
        if (x.cell(a.platforms, p).isBuilt()) built.set(p);
    }
    return platforms.nameList(a.arena, built, a.platforms);
}

/// Reports every done leaf that no reference names, and every leaf with a
/// scope that has a done cell no reference covers.
fn reportCoverage(a: *Analyzer) Allocator.Error!void {
    for (a.specs, a.scopes) |*sf, scopes| {
        sections: for (sf.sections, scopes, 0..) |s, scope, i| {
            if (s.is_leaf and scope != null) {
                try reportUncoveredCells(a, sf, i, scope.?);
                continue :sections;
            }
            if (s.is_leaf and s.effective == .done and s.references == 0) {
                try a.report(.{
                    .path = sf.path,
                    .line = s.line,
                    .column = 1,
                    .severity = .err,
                    .code = .uncovered_leaf,
                    .message = try a.print(
                        "§ {s} {s} is not covered: no test references it",
                        .{ s.number, s.title },
                    ),
                });
            }
        }
    }
}

/// Warns at each reference group that holds more references than `max`
/// allows, when there is a limit.
fn reportBroadTests(a: *Analyzer, max: ?i64) Allocator.Error!void {
    const limit = max orelse return;
    for (a.groups.items) |g| {
        if (g.size <= limit) continue;
        try a.report(.{
            .path = g.path,
            .line = g.line,
            .column = g.column,
            .severity = .warning,
            .code = .broad_test,
            .message = try a.print(
                "this test verifies {d} sections, more than the {d} that " ++
                    "max_verifies_per_test allows: split it into tests that each verify " ++
                    "fewer, rather than separating or removing its references",
                .{ g.size, limit },
            ),
            .subjects = g.subjects.items,
        });
    }
}

/// Notes each section whose own metadata block declares unfinished or
/// unverified work, with its due date and assignee, and each claim that has
/// expired.
fn noteUnfinishedWork(a: *Analyzer, now: i64) Allocator.Error!void {
    for (a.specs) |*sf| {
        sections: for (sf.sections, 0..) |s, i| {
            const m = s.metadata orelse continue :sections;
            if (try unfinishedNote(a, sf, i, now)) |message| try a.report(.{
                .path = sf.path,
                .line = s.line,
                .column = 1,
                .severity = .note,
                .code = null,
                .message = message,
            });
            if (m.assigned_until) |until| if (until.seconds < now) {
                try a.report(.{
                    .path = sf.path,
                    .line = s.line,
                    .column = 1,
                    .severity = .note,
                    .code = null,
                    .message = try a.print(
                        "the claim on § {s} {s} by {s} expired at {s}",
                        .{ s.number, s.title, m.assigned orelse "nobody", until.text },
                    ),
                });
            };
            keys: for (m.platform_keys) |k| {
                if (k.base != .assigned_until or k.value.until.seconds >= now) continue :keys;
                const holder = m.platformKey(.assigned, k.platform);
                try a.report(.{
                    .path = sf.path,
                    .line = s.line,
                    .column = 1,
                    .severity = .note,
                    .code = null,
                    .message = try a.print(
                        "the claim on § {s} {s} for {s} by {s} expired at {s}",
                        .{
                            s.number,
                            s.title,
                            k.platform,
                            if (holder) |h| h.value.text else "nobody",
                            k.value.until.text,
                        },
                    ),
                });
            }
        }
    }
}

/// The note for the section at `i` of `sf` about the work its own metadata
/// block says is left: its status, when it is not done, and the work on each
/// platform it names whose cell is not done, each with its due date and
/// claim; null when the block says none is left.
fn unfinishedNote(
    a: *Analyzer,
    sf: *const spec.SpecFile,
    i: usize,
    now: i64,
) Allocator.Error!?[]const u8 {
    const s = sf.sections[i];
    const m = s.metadata.?;
    var msg: std.ArrayList(u8) = .empty;
    errdefer msg.deinit(a.arena);
    try msg.print(a.arena, "§ {s} {s}", .{ s.number, s.title });
    var parts: usize = 0;
    if (m.status) |status| if (status != .done) {
        try msg.print(a.arena, " is {s}", .{status.name()});
        if (m.due) |due| try writeDue(a, &msg, "; due ", due, now);
        if (m.assigned) |who| try writeClaim(a, &msg, "; assigned to ", who, m.assigned_until);
        parts += 1;
    };
    var seen: std.ArrayList([]const u8) = .empty;
    defer seen.deinit(a.arena);
    keys: for (m.platform_keys) |k| {
        if (k.base == .excluded or contains(seen.items, k.platform)) continue :keys;
        try seen.append(a.arena, k.platform);
        const own = if (m.platformKey(.status, k.platform)) |x| x.value.status else .done;
        const due = m.platformKey(.due, k.platform);
        const who = m.platformKey(.assigned, k.platform);
        const cell_done = platforms.cellStatus(sf, i, k.platform) == .done;
        if (own == .done and (cell_done or (due == null and who == null))) continue :keys;
        try msg.print(a.arena, "{s}on {s}:", .{ if (parts > 0) "; " else ", ", k.platform });
        var sep: []const u8 = " ";
        if (own != .done) {
            try msg.print(a.arena, " {s}", .{own.name()});
            sep = ", ";
        }
        if (due) |d| {
            try writeDue(a, &msg, try a.print("{s}due ", .{sep}), d.value.due, now);
            sep = ", ";
        }
        if (who) |w| {
            const expiry = m.platformKey(.assigned_until, k.platform);
            const until = if (expiry) |u| u.value.until else null;
            try writeClaim(a, &msg, try a.print("{s}assigned to ", .{sep}), w.value.text, until);
        }
        parts += 1;
    }
    if (parts == 0) return null;
    return try msg.toOwnedSlice(a.arena);
}

/// Writes `lead`, then `due`, then whether it is overdue at `now`.
fn writeDue(
    a: *Analyzer,
    msg: *std.ArrayList(u8),
    lead: []const u8,
    due: date.Date,
    now: i64,
) Allocator.Error!void {
    try msg.print(
        a.arena,
        "{s}{d:0>4}-{d:0>2}-{d:0>2}",
        .{ lead, @as(u32, @intCast(due.year)), due.month, due.day },
    );
    if (date.isOverdue(due, now)) try msg.appendSlice(a.arena, ", overdue");
}

/// Writes `lead`, then who holds a claim, and until when.
fn writeClaim(
    a: *Analyzer,
    msg: *std.ArrayList(u8),
    lead: []const u8,
    who: []const u8,
    until: ?toml.DateTime,
) Allocator.Error!void {
    try msg.print(a.arena, "{s}{s}", .{ lead, who });
    if (until) |u| try msg.print(a.arena, " until {s}", .{u.text});
}

/// Reports the done cells of the leaf at `i` of `sf`, whose scope is
/// `scope`, that no reference covers, in one error at the leaf's heading.
fn reportUncoveredCells(
    a: *Analyzer,
    sf: *const spec.SpecFile,
    i: usize,
    scope: platforms.Set,
) Allocator.Error!void {
    const s = sf.sections[i];
    var missing: platforms.Set = try .initEmpty(a.arena, a.platforms.len);
    var it = scope.iterator(.{});
    while (it.next()) |p| {
        const done = platforms.cellStatus(sf, i, a.platforms[p].name) == .done;
        if (done and s.cell_references[p] == 0) missing.set(p);
    }
    if (missing.count() == 0) return;
    const those = if (missing.count() == 1) "that platform" else "those platforms";
    try a.report(.{
        .path = sf.path,
        .line = s.line,
        .column = 1,
        .severity = .err,
        .code = .uncovered_cell,
        .message = try a.print(
            "§ {s} {s} is not covered on {s}: no test from {s} references it",
            .{ s.number, s.title, try platforms.nameList(a.arena, missing, a.platforms), those },
        ),
    });
}

/// Reports each leaf with a scope whose own prose states no requirement: as
/// an error once it is built on any of its platforms, and until then as a
/// warning. The parser reports the leaves without a scope.
fn reportScopedProse(a: *Analyzer) Allocator.Error!void {
    for (a.specs, a.scopes) |*sf, scopes| {
        sections: for (sf.sections, scopes, 0..) |s, scope, i| {
            if (!s.is_leaf or s.has_keyword) continue :sections;
            const set = scope orelse continue :sections;
            const built = platforms.anyBuilt(sf, i, set, a.platforms);
            try a.report(.{
                .path = sf.path,
                .line = s.line,
                .column = 1,
                .severity = if (built) .err else .warning,
                .code = .leaf_without_requirement,
                .message = try a.print(spec.no_requirement, .{ s.number, s.title }),
            });
        }
    }
}

/// Counts for the summary line and the JSON summary.
pub const Stats = struct {
    errors: u32 = 0,
    warnings: u32 = 0,
    done_leaves: u32 = 0,
    covered_leaves: u32 = 0,
    planned_leaves: u32 = 0,
    in_progress_leaves: u32 = 0,
    unverified_leaves: u32 = 0,
    /// The subjects the judge asks about, those with a verdict, and those
    /// with a requirement in doubt.
    subjects: u32 = 0,
    judged_subjects: u32 = 0,
    doubted_subjects: u32 = 0,
    /// Of the subjects with a verdict, those whose current verdict is in
    /// doubt and that keep an older model's, which count as not in doubt.
    kept_subjects: u32 = 0,
    /// Subjects with requirements in spec files that `judge_include` and
    /// `judge_exclude` leave out, which count in no other number.
    left_out_subjects: u32 = 0,
};

/// Writes how many subjects keep an older model's verdict, to follow the
/// counts of the subjects judged, when any does.
pub fn writeKept(w: *Writer, s: Stats) Writer.Error!void {
    if (s.kept_subjects == 0) return;
    try w.print(", {d} kept from an older model", .{s.kept_subjects});
}

/// Writes how many subjects `judge_include` and `judge_exclude` leave out,
/// to follow the counts of the subjects judged, when they leave any out.
pub fn writeLeftOut(w: *Writer, s: Stats) Writer.Error!void {
    if (s.left_out_subjects == 0) return;
    try w.print(", {d} left out by judge_include/judge_exclude", .{s.left_out_subjects});
}

/// Counts of one platform's cells, for the JSON summary.
pub const CellStats = struct {
    done_cells: u32 = 0,
    covered_cells: u32 = 0,
    planned_cells: u32 = 0,
    in_progress_cells: u32 = 0,
    unverified_cells: u32 = 0,
};

/// One cell of a leaf with a scope: its platform, its status, and the
/// references that cover it.
pub const Cell = struct {
    platform: []const u8,
    status: spec.Status,
    references: []const Reference,
};

/// A leaf with a scope, its cells, and the platforms excluded on it or above
/// it, for the JSON output.
pub const ScopedLeaf = struct {
    path: []const u8,
    number: []const u8,
    title: []const u8,
    cells: []const Cell,
    excluded: []const spec.PlatformKey,
};

/// What `check` prints: sorted diagnostics and the summary counts.
pub const Report = struct {
    diagnostics: []diag.Diagnostic,
    stats: Stats,
    /// The `[[platforms]]` entries, which `cell_stats` follows.
    platforms: []const config.Platform = &.{},
    /// The counts of each platform's cells, by the index of the platform
    /// among the entries; a group's stay zero.
    cell_stats: []const CellStats = &.{},
    /// The leaves with a scope, in the order of their spec files and
    /// sections.
    scoped: []const ScopedLeaf = &.{},
    /// Whether the project uses the judge, whose counts the summary then
    /// gives.
    judged: bool = false,
};

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, item)) return true;
    return false;
}

/// Whether `d` is about a reference, a group of references or a dependency
/// entry that names one of the spec files in `selected`.
fn namesSelected(d: diag.Diagnostic, selected: []const []const u8) bool {
    if (d.subject) |s| if (contains(selected, s)) return true;
    for (d.subjects) |s| if (contains(selected, s)) return true;
    return false;
}

/// Scopes, sorts and counts, reporting as errors the warnings that
/// `promotion` names. `selected` limits the report to those spec files and
/// the references and dependency entries that name them.
pub fn finish(
    arena: Allocator,
    analysis: Analysis,
    selected: ?[]const []const u8,
    promotion: diag.Promotion,
) Allocator.Error!Report {
    var kept: std.ArrayList(diag.Diagnostic) = .empty;
    errdefer kept.deinit(arena);
    var stats: Stats = .{};
    for (analysis.diagnostics.items) |d| {
        if (selected) |sel| {
            if (!contains(sel, d.path) and !namesSelected(d, sel)) continue;
        }
        const copy = promotion.apply(d);
        switch (copy.severity) {
            .err => stats.errors += 1,
            .warning => stats.warnings += 1,
            .note => {},
        }
        try kept.append(arena, copy);
    }
    diag.sort(kept.items);
    var counts: Counts = .{
        .arena = arena,
        .analysis = analysis,
        .stats = &stats,
        .cells = try arena.alloc(CellStats, analysis.platforms.len),
    };
    @memset(counts.cells, .{});
    for (analysis.specs, analysis.scopes) |*sf, scopes| {
        if (selected) |sel| if (!contains(sel, sf.path)) continue;
        sections: for (sf.sections, scopes, 0..) |s, scope, i| {
            if (!s.is_leaf) continue :sections;
            if (scope) |set| {
                try counts.scopedLeaf(sf, i, set);
                continue :sections;
            }
            counts.leaf(s.effective, s.references > 0);
        }
    }
    for (analysis.judgments) |j| {
        if (selected) |sel| if (!contains(sel, analysis.specs[j.file].path)) continue;
        if (j.left_out) {
            stats.left_out_subjects += 1;
            continue;
        }
        stats.subjects += 1;
        if (j.verdict) stats.judged_subjects += 1;
        if (j.doubted) stats.doubted_subjects += 1;
        if (j.kept) stats.kept_subjects += 1;
    }
    return .{
        .diagnostics = try kept.toOwnedSlice(arena),
        .stats = stats,
        .platforms = analysis.platforms,
        .cell_stats = counts.cells,
        .scoped = try counts.scoped.toOwnedSlice(arena),
        .judged = analysis.judge != null,
    };
}

/// The leaves `finish` counts, and the cells of those with a scope.
const Counts = struct {
    arena: Allocator,
    analysis: Analysis,
    stats: *Stats,
    cells: []CellStats,
    scoped: std.ArrayList(ScopedLeaf) = .empty,

    /// Counts a leaf whose status is `status`.
    fn leaf(c: *Counts, status: spec.Status, covered: bool) void {
        switch (status) {
            .done => {
                c.stats.done_leaves += 1;
                if (covered) c.stats.covered_leaves += 1;
            },
            .planned => c.stats.planned_leaves += 1,
            .in_progress => c.stats.in_progress_leaves += 1,
            .unverified => c.stats.unverified_leaves += 1,
        }
    }

    /// Counts the leaf at `i` of `sf`, whose scope is `scope`, by the least
    /// finished of its cells, and as covered when each of its cells is, and
    /// counts each cell for its platform.
    fn scopedLeaf(
        c: *Counts,
        sf: *const spec.SpecFile,
        i: usize,
        scope: platforms.Set,
    ) Allocator.Error!void {
        const s = sf.sections[i];
        const declared = c.analysis.platforms;
        var cells: std.ArrayList(Cell) = .empty;
        errdefer cells.deinit(c.arena);
        var covered = true;
        var it = scope.iterator(.{});
        while (it.next()) |p| {
            const status = platforms.cellStatus(sf, i, declared[p].name);
            const references = s.cell_references[p];
            const n = &c.cells[p];
            switch (status) {
                .done => {
                    n.done_cells += 1;
                    if (references > 0) n.covered_cells += 1 else covered = false;
                },
                .planned => n.planned_cells += 1,
                .in_progress => n.in_progress_cells += 1,
                .unverified => n.unverified_cells += 1,
            }
            try cells.append(c.arena, .{
                .platform = declared[p].name,
                .status = status,
                .references = try c.covering(sf.path, s.number, p),
            });
        }
        const least = platforms.leastCell(sf, i, scope, declared) orelse s.effective;
        c.leaf(least, covered);
        try c.scoped.append(c.arena, .{
            .path = sf.path,
            .number = s.number,
            .title = s.title,
            .cells = try cells.toOwnedSlice(c.arena),
            .excluded = try platforms.exclusions(c.arena, sf, i),
        });
    }

    /// The references that cover the cell of the leaf numbered `number` in
    /// the spec file at `path` for the platform at `p`.
    fn covering(
        c: *Counts,
        path: []const u8,
        number: []const u8,
        p: usize,
    ) Allocator.Error![]const Reference {
        var out: std.ArrayList(Reference) = .empty;
        errdefer out.deinit(c.arena);
        for (c.analysis.references) |r| {
            const covers = r.covers orelse continue;
            if (!covers.isSet(p) or !std.mem.eql(u8, r.form.number, number)) continue;
            if (std.mem.eql(u8, r.form.path, path)) try out.append(c.arena, r);
        }
        return out.toOwnedSlice(c.arena);
    }
};

fn plural(n: u32, one: []const u8, many: []const u8) []const u8 {
    return if (n == 1) one else many;
}

/// Writes the diagnostic lines and then the summary line.
pub fn writeText(w: *Writer, r: Report, color: bool) Writer.Error!void {
    for (r.diagnostics) |d| try diag.write(w, d, color);
    const s = r.stats;
    try w.print("check: {d} {s}, {d} {s}; {d}/{d} done leaves covered; {d} planned, {d} in " ++
        "progress, {d} unverified", .{
        s.errors,            plural(s.errors, "error", "errors"),
        s.warnings,          plural(s.warnings, "warning", "warnings"),
        s.covered_leaves,    s.done_leaves,
        s.planned_leaves,    s.in_progress_leaves,
        s.unverified_leaves,
    });
    if (r.judged) {
        const judged = .{ s.judged_subjects, s.subjects, s.doubted_subjects };
        try w.print("; {d}/{d} subjects judged, {d} in doubt", judged);
        try writeKept(w, s);
        try writeLeftOut(w, s);
    }
    try w.writeByte('\n');
}

/// Writes one JSON object holding the diagnostics and the summary.
pub fn writeJson(w: *Writer, r: Report) Writer.Error!void {
    try w.writeAll("{\"diagnostics\":[");
    for (r.diagnostics, 0..) |d, i| {
        if (i > 0) try w.writeAll(",");
        try diag.writeJson(w, d);
    }
    const s = r.stats;
    try w.print(
        "],\"summary\":{{\"errors\":{d},\"warnings\":{d},\"done_leaves\":{d}," ++
            "\"covered_leaves\":{d},\"planned_leaves\":{d},\"in_progress_leaves\":{d}," ++
            "\"unverified_leaves\":{d},",
        .{
            s.errors,
            s.warnings,
            s.done_leaves,
            s.covered_leaves,
            s.planned_leaves,
            s.in_progress_leaves,
            s.unverified_leaves,
        },
    );
    if (r.judged) try w.print(
        "\"subjects\":{d},\"judged_subjects\":{d},\"doubted_subjects\":{d}," ++
            "\"kept_subjects\":{d},\"left_out_subjects\":{d},",
        .{
            s.subjects,
            s.judged_subjects,
            s.doubted_subjects,
            s.kept_subjects,
            s.left_out_subjects,
        },
    );
    try w.writeAll("\"platforms\":{");
    var first = true;
    for (r.platforms, r.cell_stats) |p, c| {
        if (p.isGroup()) continue;
        if (!first) try w.writeAll(",");
        first = false;
        try std.json.Stringify.encodeJsonString(p.name, .{}, w);
        try w.print(
            ":{{\"done_cells\":{d},\"covered_cells\":{d},\"planned_cells\":{d}," ++
                "\"in_progress_cells\":{d},\"unverified_cells\":{d}}}",
            .{
                c.done_cells,
                c.covered_cells,
                c.planned_cells,
                c.in_progress_cells,
                c.unverified_cells,
            },
        );
    }
    try w.writeAll("}},\"scoped_leaves\":[");
    for (r.scoped, 0..) |leaf, i| {
        if (i > 0) try w.writeAll(",");
        try writeScopedLeaf(w, leaf);
    }
    try w.writeAll("]}\n");
}

/// Writes one leaf with a scope as a JSON object.
fn writeScopedLeaf(w: *Writer, leaf: ScopedLeaf) Writer.Error!void {
    try w.writeAll("{\"path\":");
    try std.json.Stringify.encodeJsonString(leaf.path, .{}, w);
    try w.writeAll(",\"number\":");
    try std.json.Stringify.encodeJsonString(leaf.number, .{}, w);
    try w.writeAll(",\"title\":");
    try std.json.Stringify.encodeJsonString(leaf.title, .{}, w);
    try w.writeAll(",\"cells\":[");
    for (leaf.cells, 0..) |cell, i| {
        if (i > 0) try w.writeAll(",");
        try w.writeAll("{\"platform\":");
        try std.json.Stringify.encodeJsonString(cell.platform, .{}, w);
        try w.print(",\"status\":\"{s}\",\"references\":[", .{cell.status.name()});
        for (cell.references, 0..) |ref, k| {
            if (k > 0) try w.writeAll(",");
            try w.writeAll("{\"path\":");
            try std.json.Stringify.encodeJsonString(ref.path, .{}, w);
            try w.print(",\"line\":{d}}}", .{ref.line});
        }
        try w.writeAll("]}");
    }
    try w.writeAll("],\"excluded\":[");
    for (leaf.excluded, 0..) |k, i| {
        if (i > 0) try w.writeAll(",");
        try w.writeAll("{\"platform\":");
        try std.json.Stringify.encodeJsonString(k.platform, .{}, w);
        try w.writeAll(",\"reason\":");
        try std.json.Stringify.encodeJsonString(k.value.text, .{}, w);
        try w.writeAll("}");
    }
    try w.writeAll("]}");
}

/// Command-line options for `specrail check`.
pub const Options = struct {
    errors_only: bool = false,
    json: bool = false,
    warnings_as_errors: bool = false,
    paths: []const []const u8 = &.{},
};

/// `r` with only its errors, and its counts as they were. Warnings promoted
/// to errors are errors by now.
pub fn errorsOnly(r: Report) Report {
    var n: usize = 0;
    for (r.diagnostics) |d| {
        if (d.severity != .err) continue;
        r.diagnostics[n] = d;
        n += 1;
    }
    var kept = r;
    kept.diagnostics = r.diagnostics[0..n];
    return kept;
}

/// Help text for `specrail check --help`.
pub const usage =
    \\Usage: specrail check [options] [<spec file or directory>...]
    \\
    \\Verify specs, references, citations and coverage. Given paths, report only
    \\on those spec files and the references, citations and dependency entries
    \\that name them.
    \\
    \\Options:
    \\  --json                 Print one JSON object instead of diagnostic lines
    \\  --warnings-as-errors   Report warnings as errors
    \\  --errors-only          Print only errors; the summary still counts everything
    \\  --color=<when>         Color diagnostics: auto (default), always or never
    \\  --help                 Show this help
    \\
;

/// What `specrail.verdicts` holds, in a project that uses the judge, and
/// nothing in one that does not; null, once the reason is printed, when it
/// cannot be read, or a newer release of specrail wrote it.
fn readVerdicts(ctx: *cli.Ctx, p: project.Project) cli.Error!?verdicts_file.Verdicts {
    if (p.config.judge == null) return .{};
    const disk = (try judge_command.readVerdicts(ctx, p.root)) orelse return null;
    return disk.verdicts;
}

/// Runs `specrail check` and returns its exit status.
pub fn run(ctx: *cli.Ctx, opts: Options) cli.Error!u8 {
    const p = (try project.open(ctx)) orelse return 2;
    const selected: ?[]const []const u8 = switch (try project.selectSpecs(
        ctx,
        p,
        opts.paths,
        "check",
    )) {
        .refused => return 2,
        .all => null,
        .some => |paths| paths,
    };
    const recorded = (try readVerdicts(ctx, p)) orelse return 2;
    const analysis = try analyze(ctx.arena, .{
        .spec_files = p.spec_files,
        .source_files = p.source_files,
        .verifies_per_test_max = p.config.verifies_per_test_max,
        .platforms = p.config.platforms,
        .judge = p.config.judge,
        .verdicts = recorded,
        .markdown_flavor = p.config.markdown_flavor,
    }, ctx.now);
    const promotion: diag.Promotion = .{
        .all = opts.warnings_as_errors,
        .codes = p.config.warnings_as_errors,
    };
    const all = try finish(ctx.arena, analysis, selected, promotion);
    const r = if (opts.errors_only) errorsOnly(all) else all;
    if (opts.json) try writeJson(ctx.stdout, r) else try writeText(ctx.stdout, r, ctx.color);
    return if (r.stats.errors > 0) 1 else 0;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const ask = @import("../judge/ask.zig");
const gemini = @import("../judge/gemini.zig");

const sandbox = @import("../testing/sandbox.zig");

/// The tests' clock: noon UTC on 2026-11-17.
const test_now: i64 = 20774 * 86400 + 12 * 3600;

const Checked = struct {
    arena: std.heap.ArenaAllocator,
    analysis: Analysis,

    fn deinit(self: *Checked) void {
        self.arena.deinit();
    }

    fn report(self: *Checked, selected: ?[]const []const u8, warnings_as_errors: bool) !Report {
        const promotion: diag.Promotion = .{ .all = warnings_as_errors };
        return finish(self.arena.allocator(), self.analysis, selected, promotion);
    }

    fn expect(
        self: *const Checked,
        path: []const u8,
        line: u32,
        severity: diag.Severity,
        needle: []const u8,
    ) !void {
        for (self.analysis.diagnostics.items) |d| {
            const same_place = std.mem.eql(u8, d.path, path) and d.line == line;
            const says = std.mem.find(u8, d.message, needle) != null;
            if (same_place and d.severity == severity and says) return;
        }
        std.debug.print(
            "no {s} containing '{s}' at {s}:{d}; got:\n",
            .{ severity.name(), needle, path, line },
        );
        self.dump();
        return error.TestUnexpectedResult;
    }

    fn expectNone(self: *const Checked, severity: diag.Severity) !void {
        for (self.analysis.diagnostics.items) |d| {
            if (d.severity == severity) {
                self.dump();
                return error.TestUnexpectedResult;
            }
        }
    }

    fn dump(self: *const Checked) void {
        for (self.analysis.diagnostics.items) |d| std.debug.print(
            "  {s}:{d}:{d}: {s}: {s}\n",
            .{ d.path, d.line, d.column, d.severity.name(), d.message },
        );
    }
};

fn checkTest(
    spec_files: []const project.SourceFile,
    source_files: []const project.SourceFile,
) !Checked {
    return checkLimited(spec_files, source_files, null);
}

/// Like `checkTest`, with `max_verifies_per_test` set to `max`.
fn checkLimited(
    spec_files: []const project.SourceFile,
    source_files: []const project.SourceFile,
    max: ?i64,
) !Checked {
    var c: Checked = .{ .arena = .init(testing.allocator), .analysis = undefined };
    c.analysis = try analyze(c.arena.allocator(), .{
        .spec_files = spec_files,
        .source_files = source_files,
        .verifies_per_test_max = max,
    }, test_now);
    return c;
}

/// Like `checkTest`, for a project whose Markdown flavor is `flavor`.
fn checkFlavored(
    spec_files: []const project.SourceFile,
    source_files: []const project.SourceFile,
    flavor: flavors.Flavor,
) !Checked {
    var c: Checked = .{ .arena = .init(testing.allocator), .analysis = undefined };
    c.analysis = try analyze(c.arena.allocator(), .{
        .spec_files = spec_files,
        .source_files = source_files,
        .markdown_flavor = flavor,
    }, test_now);
    return c;
}

/// iOS, Android and Windows, in that order, with the tests under a directory
/// of each, and under `shared/` for both mobile clients; then the group
/// `clients`, of all three.
const client_platforms = [_]config.Platform{
    .{ .name = "ios", .line = 1, .include = &.{ "ios/**", "shared/**" } },
    .{ .name = "android", .line = 4, .include = &.{ "android/**", "shared/**" } },
    .{ .name = "windows", .line = 7, .include = &.{"windows/**"} },
    .{ .name = "clients", .line = 10, .members = &.{ 0, 1, 2 } },
};

/// Like `checkTest`, with the platforms `client_platforms` declares.
fn checkPlatforms(
    spec_files: []const project.SourceFile,
    source_files: []const project.SourceFile,
) !Checked {
    return checkDeclared(&client_platforms, spec_files, source_files);
}

/// Like `checkTest`, with `declared` as the platforms specrail.toml declares.
fn checkDeclared(
    declared: []const config.Platform,
    spec_files: []const project.SourceFile,
    source_files: []const project.SourceFile,
) !Checked {
    var c: Checked = .{ .arena = .init(testing.allocator), .analysis = undefined };
    c.analysis = try analyze(c.arena.allocator(), .{
        .spec_files = spec_files,
        .source_files = source_files,
        .platforms = declared,
    }, test_now);
    return c;
}

/// A test file at `path` whose first line verifies `section` of
/// `specs/clients.spec.md`.
fn verifying(comptime path: []const u8, comptime section: []const u8) project.SourceFile {
    const marker = comptime if (std.mem.endsWith(u8, path, ".py")) "# " else "// ";
    return .{
        .path = path,
        .content = marker ++ "specrail: verifies specs/clients.spec.md § " ++ section ++ "\n",
    };
}

/// Leaves for every client: one owed on Windows, one unverified on Android,
/// and one excluded from both mobile clients.
const clients_spec: project.SourceFile = .{ .path = "specs/clients.spec.md", .content =
    \\# § 1 Clients
    \\```toml
    \\platforms = ["clients"]
    \\```
    \\## § 1.1 Sync
    \\
    \\It MUST sync.
    \\
    \\## § 1.2 Menus
    \\```toml
    \\status_windows = "planned"
    \\```
    \\It MUST show menus.
    \\
    \\## § 1.3 Login
    \\```toml
    \\status_android = "unverified"
    \\```
    \\It MUST log in.
    \\
    \\## § 1.4 Tray
    \\```toml
    \\excluded_android = "No tray"
    \\excluded_ios     = "No tray"
    \\```
    \\It MUST sit in the tray.
    \\
};

// specrail: verifies specs/cli/check.spec.md § 1.4 Uncovered cells
test "a done cell that no test from its platform covers is an error at the leaf's heading" {
    // Each leaf is in the scope of iOS, Android and Windows. Sync, whose
    // heading is on line 5, is done on all three; Menus, on line 9, is
    // planned on Windows; Login, on line 15, is unverified on Android; and
    // Tray, on line 21, is excluded from iOS and Android.
    var c = try checkPlatforms(&.{clients_spec}, &.{
        verifying("ios/SyncTest.swift", "1.1 Sync"),
        verifying("android/SyncTest.kt", "1.1 Sync"),
        verifying("windows/SyncTest.cs", "1.1 Sync"),
        verifying("android/MenuTest.kt", "1.2 Menus"),
    });
    defer c.deinit();
    const path = "specs/clients.spec.md";
    // Each of Sync's cells has a test from its own platform.
    try expectNothingAt(&c, path, 5, "not covered");
    // The planned cell needs no test, so only iOS is missing.
    try c.expect(path, 9, .err, "§ 1.2 Menus is not covered on ios: no test from that " ++
        "platform references it");
    // Nor does the unverified one.
    try c.expect(path, 15, .err, "§ 1.3 Login is not covered on ios, windows: no test from " ++
        "those platforms references it");
    try c.expect(path, 21, .err, "§ 1.4 Tray is not covered on windows: no test from that " ++
        "platform references it");
    try c.expectNone(.warning);
}

// specrail: verifies specs/cli/check.spec.md § 1.5 Cells a reference covers
test "a reference covers each platform its file belongs to, so a shared test covers both" {
    // Files under shared/ belong to iOS and Android, under android/ to
    // Android alone, and under windows/ to Windows. Sync, whose heading is
    // on line 5, and Menus, on line 9, are in the scope of all three.
    var c = try checkPlatforms(&.{clients_spec}, &.{
        verifying("shared/SyncTest.kt", "1.1 Sync"),
        verifying("windows/SyncTest.cs", "1.1 Sync"),
        verifying("android/MenuTest.kt", "1.2 Menus"),
    });
    defer c.deinit();
    // The references that count toward each declared entry: iOS, Android,
    // Windows, and the group of all three, which has no cell of its own.
    const sync = c.analysis.specs[0].sections[1];
    try testing.expectEqualSlices(u32, &.{ 1, 1, 1, 0 }, sync.cell_references);
    const menus = c.analysis.specs[0].sections[2];
    try testing.expectEqualSlices(u32, &.{ 0, 1, 0, 0 }, menus.cell_references);
    // The one test under shared/ covers Sync on iOS and Android at once.
    try expectNothingAt(&c, "specs/clients.spec.md", 5, "not covered");
    // The test under android/ covers Menus on Android alone.
    try c.expect("specs/clients.spec.md", 9, .err, "§ 1.2 Menus is not covered on ios:");
    try c.expectNone(.warning);
}

// specrail: verifies specs/cli/check.spec.md § 1.5 Cells a reference covers
test "a reference that covers no cell is an error, or a warning from a file of no platform" {
    var c = try checkPlatforms(&.{clients_spec}, &.{
        verifying("android/TrayTest.kt", "1.4 Tray"),
        verifying("tools/sync_test.py", "1.1 Sync"),
    });
    defer c.deinit();
    try c.expect("android/TrayTest.kt", 1, .err, "reference to § 1.4 Tray covers none of its " ++
        "cells: android/TrayTest.kt belongs to android, and the leaf is verified on windows");
    try c.expect("tools/sync_test.py", 1, .warning, "reference to § 1.1 Sync covers none of " ++
        "its cells: tools/sync_test.py belongs to no platform, and the leaf is verified on " ++
        "ios, android, windows");
    // Neither counts, so both leaves stay uncovered.
    try c.expect("specs/clients.spec.md", 21, .err, "§ 1.4 Tray is not covered on windows");
    try c.expect("specs/clients.spec.md", 5, .err, "§ 1.1 Sync is not covered on ios, " ++
        "android, windows");
}

// specrail: verifies specs/cli/check.spec.md § 1.6 Unverified cells
test "a reference to an unverified cell says which key to change, and counts for the others" {
    const desktop: project.SourceFile = .{ .path = "specs/desktop.spec.md", .content =
        \\# § 1 Desktop
        \\```toml
        \\platforms      = ["windows", "ios"]
        \\status_windows = "unverified"
        \\```
        \\## § 1.1 Print
        \\
        \\It MUST print.
        \\
        \\## § 1.2 Scan
        \\```toml
        \\status = "unverified"
        \\```
        \\It MUST scan.
        \\
    };
    var c = try checkPlatforms(&.{ clients_spec, desktop }, &.{
        verifying("shared/LoginTest.kt", "1.3 Login"),
        .{ .path = "windows/PrintTest.cs", .content = "// specrail: verifies " ++
            "specs/desktop.spec.md § 1.1 Print\n" },
        .{ .path = "shared/ScanTest.kt", .content = "// specrail: verifies " ++
            "specs/desktop.spec.md § 1.2 Scan\n" },
    });
    defer c.deinit();
    try c.expect("shared/LoginTest.kt", 1, .err, "reference to § 1.3 Login, which is " ++
        "unverified on android: now that a test verifies it there, remove its 'status_android'");
    // The reference still covers iOS, so only Windows is missing.
    try c.expect("specs/clients.spec.md", 15, .err, "§ 1.3 Login is not covered on windows:");
    try c.expect("windows/PrintTest.cs", 1, .err, "reference to § 1.1 Print, which is " ++
        "unverified on windows: now that a test verifies it there, set its 'status_windows' " ++
        "to done, which § 1 makes unverified");
    try c.expect("shared/ScanTest.kt", 1, .err, "reference to § 1.2 Scan, which is " ++
        "unverified on ios: now that a test verifies it there, remove its 'status'");
    const login = c.analysis.specs[0].sections[3];
    try testing.expectEqualSlices(u32, &.{ 1, 0, 0, 0 }, login.cell_references);
}

/// The text report and the JSON report of `c`, each in full.
fn reports(c: *Checked) !struct { []const u8, []const u8 } {
    const arena = c.arena.allocator();
    const warnings_as_errors = false;
    const r = try c.report(null, warnings_as_errors);
    var text: Writer.Allocating = .init(arena);
    const color = false;
    try writeText(&text.writer, r, color);
    var json: Writer.Allocating = .init(arena);
    try writeJson(&json.writer, r);
    return .{ text.written(), json.written() };
}

// specrail: verifies specs/cli/check.spec.md § 3.10 Leaves with a scope in counts
test "the summaries count a leaf with a scope as its least finished cell, covered once all are" {
    // Each leaf is in the scope of iOS, Android and Windows. Sync is done on
    // all three; Menus is planned on Windows; Login is unverified on
    // Android; and Tray is done on Windows, and excluded from the others.
    // Files under shared/ belong to iOS and Android.
    var partly = try checkPlatforms(&.{clients_spec}, &.{
        verifying("shared/SyncTest.kt", "1.1 Sync"),
        verifying("shared/MenuTest.kt", "1.2 Menus"),
    });
    defer partly.deinit();
    // Menus counts as planned, and Login as unverified. Sync and Tray are
    // done, and neither is covered: no test covers their Windows cells.
    // Nor is Menus, which is not done, though each of its done cells is.
    const partly_text, const partly_json = try reports(&partly);
    try testing.expect(std.mem.endsWith(u8, partly_text, "; 0/2 done leaves covered; " ++
        "1 planned, 0 in progress, 1 unverified\n"));
    try sandbox.expectContains(partly_json, "\"done_leaves\":2,\"covered_leaves\":0," ++
        "\"planned_leaves\":1,\"in_progress_leaves\":0,\"unverified_leaves\":1,");
    // With its Windows cell covered too, Sync is covered.
    var fully = try checkPlatforms(&.{clients_spec}, &.{
        verifying("shared/SyncTest.kt", "1.1 Sync"),
        verifying("windows/SyncTest.cs", "1.1 Sync"),
        verifying("shared/MenuTest.kt", "1.2 Menus"),
    });
    defer fully.deinit();
    const fully_text, const fully_json = try reports(&fully);
    try testing.expect(std.mem.endsWith(u8, fully_text, "; 1/2 done leaves covered; " ++
        "1 planned, 0 in progress, 1 unverified\n"));
    try sandbox.expectContains(fully_json, "\"done_leaves\":2,\"covered_leaves\":1," ++
        "\"planned_leaves\":1,\"in_progress_leaves\":0,\"unverified_leaves\":1,");
}

/// Leaves in the scope of iOS and Android whose prose states no
/// requirement: § 1.1 Idea, planned on both; § 1.2 Started, in progress on
/// iOS; § 1.3 Shipped, done on iOS; and § 1.4 Backfilled, unverified on
/// Android; each of the last three planned on the other platform. Their
/// headings are on lines 6, 8, 14 and 20.
const scoped_drafts_spec: project.SourceFile = .{ .path = "specs/drafts.spec.md", .content =
    \\# § 1 Drafts
    \\```toml
    \\platforms = ["ios", "android"]
    \\status    = "planned"
    \\```
    \\## § 1.1 Idea
    \\TBD.
    \\## § 1.2 Started
    \\```toml
    \\status         = "in-progress"
    \\status_android = "planned"
    \\```
    \\TBD.
    \\## § 1.3 Shipped
    \\```toml
    \\status         = "done"
    \\status_android = "planned"
    \\```
    \\TBD.
    \\## § 1.4 Backfilled
    \\```toml
    \\status     = "unverified"
    \\status_ios = "planned"
    \\```
    \\TBD.
    \\
};

// specrail: verifies specs/format/platforms.spec.md § 2.2 Built and done with a scope
test "a leaf with a scope is built when any of its cells is, wherever check asks" {
    // Idea, in the scope of iOS and Android, is planned on both, and
    // Shipped is done on iOS and planned on Android.
    const server: project.SourceFile = .{ .path = "specs/server.spec.md", .content =
        \\# § 1 Server
        \\```toml
        \\dependencies = [
        \\  "specs/drafts.spec.md § 1.1 Idea",
        \\  "specs/drafts.spec.md § 1.3 Shipped",
        \\]
        \\```
        \\It MUST serve.
        \\
    };
    var c = try checkPlatforms(&.{ scoped_drafts_spec, server }, &.{});
    defer c.deinit();
    // A built leaf without a requirement keyword is an error, and one that
    // is not built yet a warning.
    try c.expect("specs/drafts.spec.md", 14, .err, "leaf § 1.3 Shipped states no requirement");
    try c.expect("specs/drafts.spec.md", 6, .warning, "leaf § 1.1 Idea states no requirement");
    for (c.analysis.diagnostics.items) |d| {
        const at_idea = d.line == 6 and std.mem.eql(u8, d.path, "specs/drafts.spec.md");
        if (at_idea) try testing.expectEqual(diag.Severity.warning, d.severity);
    }
    // Done work may depend only on built work.
    try c.expect("specs/server.spec.md", 4, .err, "§ 1 Server is done, but depends on " ++
        "§ 1.1 Idea in specs/drafts.spec.md, which is built on none of its platforms");
    try expectNothingAt(&c, "specs/server.spec.md", 5, "depends on");
}

// specrail: verifies specs/format/platforms.spec.md § 2.2 Built and done with a scope
test "a leaf with a scope counts by status as its least finished cell" {
    // Work goes from planned to in-progress, then unverified, then done.
    // Each leaf's title names its least finished cell.
    const mixed: project.SourceFile = .{ .path = "specs/mixed.spec.md", .content =
        \\# § 1 Clients
        \\```toml
        \\platforms = ["ios", "android", "windows"]
        \\```
        \\## § 1.1 Done everywhere
        \\
        \\It MUST work.
        \\## § 1.2 Unverified on Android
        \\```toml
        \\status_android = "unverified"
        \\```
        \\It MUST work.
        \\## § 1.3 In progress on Windows
        \\```toml
        \\status_android = "unverified"
        \\status_windows = "in-progress"
        \\```
        \\It MUST work.
        \\## § 1.4 Planned on Windows
        \\```toml
        \\status_ios     = "in-progress"
        \\status_windows = "planned"
        \\```
        \\It MUST work.
        \\
    };
    var c = try checkPlatforms(&.{mixed}, &.{});
    defer c.deinit();
    const stats = (try c.report(null, false)).stats;
    try testing.expectEqual(@as(u32, 1), stats.done_leaves);
    try testing.expectEqual(@as(u32, 1), stats.unverified_leaves);
    try testing.expectEqual(@as(u32, 1), stats.in_progress_leaves);
    try testing.expectEqual(@as(u32, 1), stats.planned_leaves);
}

// specrail: verifies specs/format/spec-files.spec.md § 5.3 Leaves state requirements
test "a leaf with a done or unverified cell is an error when it states no requirement" {
    // Shipped is done on iOS, and Backfilled unverified on Android; both
    // are planned on the other platform, and neither has a keyword.
    var c = try checkPlatforms(&.{scoped_drafts_spec}, &.{});
    defer c.deinit();
    const path = "specs/drafts.spec.md";
    try c.expect(path, 14, .err, "leaf § 1.3 Shipped states no requirement; state it with a " ++
        "requirement keyword (MUST, SHOULD, MAY, ...) or move the text into context");
    try c.expect(path, 20, .err, "leaf § 1.4 Backfilled states no requirement; state it " ++
        "with a requirement keyword (MUST, SHOULD, MAY, ...) or move the text into context");
}

// specrail: verifies specs/format/spec-files.spec.md § 5.4 Unfinished leaves without requirements
test "a leaf with a scope and no built cell is a warning when it states no requirement" {
    // Idea is planned on iOS and Android, and Started is in progress on iOS
    // and planned on Android; neither has a keyword.
    var c = try checkPlatforms(&.{scoped_drafts_spec}, &.{});
    defer c.deinit();
    const path = "specs/drafts.spec.md";
    try c.expect(path, 6, .warning, "leaf § 1.1 Idea states no requirement; state it with a " ++
        "requirement keyword (MUST, SHOULD, MAY, ...) or move the text into context");
    try c.expect(path, 8, .warning, "leaf § 1.2 Started states no requirement; state it with " ++
        "a requirement keyword (MUST, SHOULD, MAY, ...) or move the text into context");
    // Each is a warning only, not an error.
    for (c.analysis.diagnostics.items) |d| {
        if (d.line != 6 and d.line != 8) continue;
        if (std.mem.find(u8, d.message, "states no requirement") == null) continue;
        try testing.expectEqual(diag.Severity.warning, d.severity);
    }
}

// specrail: verifies specs/cli/check.spec.md § 3.11 Cells in JSON
test "JSON output holds each platform's cell counts, and the cells of each leaf with a scope" {
    const declared = [_]config.Platform{
        .{ .name = "ios", .line = 1, .include = &.{ "ios/**", "shared/**" } },
        .{ .name = "android", .line = 4, .include = &.{ "android/**", "shared/**" } },
        .{ .name = "windows", .line = 7, .include = &.{"windows/**"} },
    };
    const synced: project.SourceFile = .{ .path = "specs/clients.spec.md", .content =
        \\# § 1 Clients
        \\```toml
        \\platforms        = ["windows", "android", "ios"]
        \\excluded_windows = "No \"windows\" here"
        \\```
        \\## § 1.1 Sync
        \\
        \\It MUST sync.
        \\
    };
    const sync_test = verifying("shared/SyncTest.kt", "1.1 Sync");
    var c = try checkDeclared(&declared, &.{synced}, &.{sync_test});
    defer c.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeJson(&out.writer, try c.report(null, false));
    const counted = "{\"done_cells\":1,\"covered_cells\":1,\"planned_cells\":0," ++
        "\"in_progress_cells\":0,\"unverified_cells\":0}";
    const none = "{\"done_cells\":0,\"covered_cells\":0,\"planned_cells\":0," ++
        "\"in_progress_cells\":0,\"unverified_cells\":0}";
    const cell = "\"status\":\"done\",\"references\":[{\"path\":\"shared/SyncTest.kt\"," ++
        "\"line\":1}]}";
    try testing.expectEqualStrings(
        "{\"diagnostics\":[],\"summary\":{\"errors\":0,\"warnings\":0,\"done_leaves\":1," ++
            "\"covered_leaves\":1,\"planned_leaves\":0,\"in_progress_leaves\":0," ++
            "\"unverified_leaves\":0,\"platforms\":{\"ios\":" ++ counted ++ ",\"android\":" ++
            counted ++ ",\"windows\":" ++ none ++ "}},\"scoped_leaves\":[{\"path\":" ++
            "\"specs/clients.spec.md\",\"number\":\"1.1\",\"title\":\"Sync\",\"cells\":[" ++
            "{\"platform\":\"ios\"," ++ cell ++ ",{\"platform\":\"android\"," ++ cell ++
            "],\"excluded\":[{\"platform\":\"windows\",\"reason\":" ++
            "\"No \\\"windows\\\" here\"}]}]}\n",
        out.written(),
    );
}

// specrail: verifies specs/config.spec.md § 2.9.5 Platform order
test "check lists platforms in the order specrail.toml declares them" {
    // Declared in neither alphabetical order nor the order the section
    // names them in.
    const declared = [_]config.Platform{
        .{ .name = "ios", .line = 1, .include = &.{"ios/**"} },
        .{ .name = "android", .line = 4, .include = &.{"android/**"} },
        .{ .name = "windows", .line = 7, .include = &.{"windows/**"} },
    };
    const sync: project.SourceFile = .{ .path = "specs/clients.spec.md", .content =
        \\# § 1 Clients
        \\```toml
        \\platforms = ["windows", "android", "ios"]
        \\```
        \\## § 1.1 Sync
        \\
        \\It MUST sync.
        \\
    };
    // A test file of no platform, whose reference covers no cell.
    const tool_test = verifying("tools/sync_test.py", "1.1 Sync");
    var c = try checkDeclared(&declared, &.{sync}, &.{tool_test});
    defer c.deinit();
    const in_order = "ios, android, windows";
    try c.expect("specs/clients.spec.md", 5, .err, "§ 1.1 Sync is not covered on " ++ in_order);
    try c.expect("tools/sync_test.py", 1, .warning, "the leaf is verified on " ++ in_order);
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeJson(&out.writer, try c.report(null, false));
    const json = out.written();
    // The members of the summary's platforms object.
    const counts = "{\"done_cells\":1,\"covered_cells\":0,\"planned_cells\":0," ++
        "\"in_progress_cells\":0,\"unverified_cells\":0}";
    try sandbox.expectContains(json, "\"platforms\":{\"ios\":" ++ counts ++ ",\"android\":" ++
        counts ++ ",\"windows\":" ++ counts ++ "}");
    // The leaf's cells.
    const ios = std.mem.find(u8, json, "{\"platform\":\"ios\",").?;
    const android = std.mem.find(u8, json, "{\"platform\":\"android\",").?;
    const windows = std.mem.find(u8, json, "{\"platform\":\"windows\",").?;
    try testing.expect(ios < android);
    try testing.expect(android < windows);
}

// specrail: verifies specs/format/metadata.spec.md § 6.3 Built work does not wait on unbuilt work
test "built work waits on unbuilt work across a scope, and without one on any platform" {
    // § 1 is in the scope of the group clients: iOS, Android and Windows.
    // § 2 has no scope.
    const deps: project.SourceFile = .{ .path = "specs/deps.spec.md", .content =
        \\# § 1 Clients
        \\```toml
        \\platforms = ["clients"]
        \\```
        \\## § 1.1 Store
        \\```toml
        \\status_windows = "planned"
        \\```
        \\It MUST store.
        \\## § 1.2 Sync
        \\```toml
        \\dependencies = ["specs/deps.spec.md § 2.1 Server"]
        \\```
        \\It MUST sync.
        \\## § 1.3 Nowhere
        \\```toml
        \\status = "planned"
        \\```
        \\It MUST wait.
        \\# § 2 Server
        \\## § 2.1 Server
        \\```toml
        \\status = "planned"
        \\```
        \\It MUST serve.
        \\## § 2.2 Api
        \\```toml
        \\dependencies = [
        \\  "specs/deps.spec.md § 1.1 Store",
        \\  "specs/deps.spec.md § 1.3 Nowhere",
        \\]
        \\```
        \\It MUST answer.
        \\
    };
    var c = try checkPlatforms(&.{deps}, &.{});
    defer c.deinit();
    const path = "specs/deps.spec.md";
    // Sync, built on every client, waits on a planned section.
    try c.expect(path, 12, .err, "§ 1.2 Sync is built on ios, android, windows, but depends " ++
        "on § 2.1 Server in specs/deps.spec.md, which is planned");
    // Without a scope, Api waits only for each dependency to be built on
    // some platform: Store is built on iOS and Android, and Nowhere on none.
    try expectNothingAt(&c, path, 29, "depends on");
    try c.expect(path, 30, .err, "§ 2.2 Api is done, but depends on § 1.3 Nowhere in " ++
        "specs/deps.spec.md, which is built on none of its platforms");
}

// specrail: verifies specs/format/metadata.spec.md § 6.4 Dependencies between scopes
test "a built cell waits on the same platform's cell of a dependency, in one error per entry" {
    // § 1 is in the scope of the group clients: iOS, Android and Windows.
    // § 1.4 narrows it to iOS and Android.
    const deps: project.SourceFile = .{ .path = "specs/deps.spec.md", .content =
        \\# § 1 Clients
        \\```toml
        \\platforms = ["clients"]
        \\```
        \\## § 1.1 Store
        \\```toml
        \\status_windows = "planned"
        \\```
        \\It MUST store.
        \\## § 1.2 Cache
        \\```toml
        \\status_ios     = "in-progress"
        \\status_android = "planned"
        \\```
        \\It MUST cache.
        \\## § 1.3 Sync
        \\```toml
        \\dependencies = [
        \\  "specs/deps.spec.md § 1.1 Store",
        \\  "specs/deps.spec.md § 1.2 Cache",
        \\  "specs/deps.spec.md § 1.4 Mobile only",
        \\]
        \\```
        \\It MUST sync.
        \\## § 1.4 Mobile only
        \\```toml
        \\platforms    = ["ios", "android"]
        \\dependencies = ["specs/deps.spec.md § 1.1 Store"]
        \\```
        \\It MUST work.
        \\
    };
    var c = try checkPlatforms(&.{deps}, &.{});
    defer c.deinit();
    const path = "specs/deps.spec.md";
    // Sync is built on all three platforms.
    try c.expect(path, 19, .err, "§ 1.3 Sync is built on windows, but depends on § 1.1 Store " ++
        "in specs/deps.spec.md, which is not built there");
    try c.expect(path, 20, .err, "§ 1.3 Sync is built on ios, android, but depends on § 1.2 " ++
        "Cache in specs/deps.spec.md, which is not built there");
    var errors_at_cache: usize = 0;
    for (c.analysis.diagnostics.items) |d| {
        if (d.line == 20 and std.mem.find(u8, d.message, "depends on") != null) {
            errors_at_cache += 1;
        }
    }
    try testing.expectEqual(@as(usize, 1), errors_at_cache);
    // Mobile only has no Windows cell for Sync's to wait on.
    try expectNothingAt(&c, path, 21, "depends on");
    // Windows, where Store is planned, is outside the scope of Mobile only.
    try expectNothingAt(&c, path, 28, "depends on");
}

// specrail: verifies specs/cli/check.spec.md § 3.4 Unfinished work on a platform
test "a note gives the work a block leaves on each platform, and none for what it inherits" {
    // Every date is still ahead, and every claim still held.
    const notes: project.SourceFile = .{ .path = "specs/clients.spec.md", .content =
        \\# § 1 Clients
        \\```toml
        \\platforms      = ["clients"]
        \\status         = "planned"
        \\due            = 2027-01-01
        \\status_windows = "planned"
        \\due_windows    = 2027-03-01
        \\```
        \\## § 1.1 Menus
        \\```toml
        \\status             = "done"
        \\status_ios         = "in-progress"
        \\due_ios            = 2027-02-01
        \\assigned_ios       = "agent-7"
        \\assigned-until_ios = 2026-11-18T08:00:00Z
        \\due_android        = 2027-02-01
        \\```
        \\It MUST show menus.
        \\## § 1.2 Claimed
        \\```toml
        \\assigned_android       = "agent-3"
        \\assigned-until_android = 2026-11-18T08:00:00Z
        \\```
        \\It MUST work.
        \\## § 1.3 Backfilled
        \\```toml
        \\status         = "done"
        \\status_windows = "unverified"
        \\```
        \\It MUST be tested.
        \\
    };
    var c = try checkPlatforms(&.{notes}, &.{});
    defer c.deinit();
    const path = "specs/clients.spec.md";
    try c.expect(path, 1, .note, "§ 1 Clients is planned; due 2027-01-01; on windows: " ++
        "planned, due 2027-03-01");
    // A block that sets no unfinished status gets a note for its platforms.
    try c.expect(path, 9, .note, "§ 1.1 Menus, on ios: in-progress, due 2027-02-01, " ++
        "assigned to agent-7 until 2026-11-18T08:00:00Z");
    // Android is done on § 1.1, so its due date is no work left; and the
    // Windows plan it inherits gets no note of its own.
    for (c.analysis.diagnostics.items) |d| {
        if (d.line != 9 or d.severity != .note) continue;
        try testing.expect(std.mem.find(u8, d.message, "android") == null);
        try testing.expect(std.mem.find(u8, d.message, "windows") == null);
    }
    // A claim on a platform whose cell is not done is work in hand.
    try c.expect(path, 19, .note, "§ 1.2 Claimed, on android: assigned to agent-3 until " ++
        "2026-11-18T08:00:00Z");
    try c.expect(path, 25, .note, "§ 1.3 Backfilled, on windows: unverified");
    // Neither gets a note for the plans it inherits from § 1.
    for ([_]u32{ 19, 25 }) |line| try expectNothingAt(&c, path, line, "planned");
}

// specrail: verifies specs/cli/check.spec.md § 3.5 Overdue work
test "a note says work is overdue from noon UTC the day after it is due, on a platform too" {
    // The clock reads noon UTC on 2026-11-17: 2026-11-16 has just ended
    // everywhere on Earth, and 2026-11-17 has not.
    const late: project.SourceFile = .{ .path = "specs/clients.spec.md", .content =
        \\# § 1 Clients
        \\```toml
        \\platforms      = ["clients"]
        \\status         = "in-progress"
        \\due            = 2026-11-16
        \\status_windows = "planned"
        \\due_windows    = 2026-11-17
        \\```
        \\## § 1.1 Menus
        \\```toml
        \\status     = "in-progress"
        \\due        = 2026-11-17
        \\status_ios = "planned"
        \\due_ios    = 2026-11-16
        \\```
        \\It MUST show menus.
        \\
    };
    var c = try checkPlatforms(&.{late}, &.{});
    defer c.deinit();
    const path = "specs/clients.spec.md";
    try c.expect(path, 1, .note, "§ 1 Clients is in-progress; due 2026-11-16, overdue; on " ++
        "windows: planned, due 2026-11-17");
    try c.expect(path, 9, .note, "§ 1.1 Menus is in-progress; due 2026-11-17; on ios: " ++
        "planned, due 2026-11-16, overdue");
    for ([_]u32{ 1, 9 }) |line| try expectNothingAt(&c, path, line, "2026-11-17, overdue");
}

// specrail: verifies specs/cli/check.spec.md § 3.6 Expired claims
test "an expired claim for a platform is noted with the platform and its assignee" {
    // The clock reads noon UTC on 2026-11-17.
    const claimed: project.SourceFile = .{ .path = "specs/clients.spec.md", .content =
        \\# § 1 Clients
        \\```toml
        \\platforms = ["clients"]
        \\status    = "planned"
        \\```
        \\## § 1.1 Menus
        \\```toml
        \\assigned_ios           = "agent-7"
        \\assigned-until_ios     = 2026-11-17T08:00:00Z
        \\assigned_android       = "agent-3"
        \\assigned-until_android = 2026-11-17T12:00:00Z
        \\```
        \\It MUST show menus.
        \\
    };
    var c = try checkPlatforms(&.{claimed}, &.{});
    defer c.deinit();
    const path = "specs/clients.spec.md";
    try c.expect(path, 6, .note, "the claim on § 1.1 Menus for ios by agent-7 expired at " ++
        "2026-11-17T08:00:00Z");
    // A claim that ends this very second has not expired yet.
    try expectNothingAt(&c, path, 6, "for android by agent-3 expired");
}

const login_spec: project.SourceFile = .{ .path = "specs/login.spec.md", .content =
    \\# § 1 Login
    \\## § 1.1 Password
    \\
    \\It MUST accept a password.
    \\
    \\## § 1.2 Google
    \\```toml
    \\status = "planned"
    \\```
    \\It MUST accept Google.
    \\
};

const unverified_spec: project.SourceFile = .{ .path = "specs/u.spec.md", .content =
    \\# § 1 Backfill
    \\```toml
    \\status = "unverified"
    \\```
    \\## § 1.1 Inherits
    \\
    \\It MUST be built.
    \\
    \\## § 1.2 Tested
    \\```toml
    \\status = "done"
    \\```
    \\It MUST be tested.
    \\
    \\# § 2 Marked
    \\```toml
    \\status = "unverified"
    \\```
    \\It MUST be marked.
    \\
    \\# § 3 Waits on unverified work
    \\```toml
    \\dependencies = ["specs/u.spec.md § 2 Marked"]
    \\```
    \\It MUST wait.
    \\
    \\# § 4 Unverified waits on planned work
    \\```toml
    \\status       = "unverified"
    \\dependencies = ["specs/login.spec.md § 1.2 Google"]
    \\```
    \\It MUST wait.
    \\
};

/// Fails unless no diagnostic at `path`:`line` says `needle`.
fn expectNothingAt(c: *const Checked, path: []const u8, line: u32, needle: []const u8) !void {
    for (c.analysis.diagnostics.items) |d| {
        const here = std.mem.eql(u8, d.path, path) and d.line == line;
        if (here and std.mem.find(u8, d.message, needle) != null) {
            c.dump();
            return error.TestUnexpectedResult;
        }
    }
}

// specrail: verifies specs/format/references.spec.md § 3.1 Dangling references
test "references to missing files or sections are dangling" {
    var c = try checkTest(&.{login_spec}, &.{.{ .path = "t.zig", .content =
        \\// specrail: verifies specs/nope.spec.md § 1 Gone
        \\// specrail: verifies specs/login.spec.md § 9 Nothing like it
    }});
    defer c.deinit();
    try c.expect("t.zig", 1, .err, "dangling reference: there is no spec file specs/nope.spec.md");
    try c.expect("t.zig", 2, .err, "dangling reference to § 9 Nothing like it");
}

// specrail: verifies specs/format/references.spec.md § 3.4 Backslashes in paths
test "a path written with backslashes is dangling, and check names it with slashes" {
    const waits: project.SourceFile = .{ .path = "specs/a/waits.spec.md", .content =
        \\# § 1 Waits
        \\```toml
        \\dependencies = ['specs\a\login.spec.md § 1.1 Password']
        \\```
        \\It MUST wait.
        \\
    };
    const login: project.SourceFile = .{
        .path = "specs/a/login.spec.md",
        .content = login_spec.content,
    };
    var c = try checkTest(&.{ login, waits }, &.{.{ .path = "t.zig", .content =
        \\// specrail: verifies specs\a\login.spec.md § 1.1 Password
        \\
        \\// specrail: see specs/a\login.spec.md § 1 Login
        \\// specrail: verifies specs\a\nope.spec.md § 1 Gone
    }});
    defer c.deinit();
    const hint = "; with / it names specs/a/login.spec.md: run specrail fmt";
    const none = "there is no spec file ";
    const backslashed = none ++ "specs\\a\\login.spec.md" ++ hint;
    try c.expect("t.zig", 1, .err, "dangling reference: " ++ backslashed);
    const mixed = none ++ "specs/a\\login.spec.md" ++ hint;
    try c.expect("t.zig", 3, .err, "dangling citation: " ++ mixed);
    try c.expect("specs/a/waits.spec.md", 3, .err, "dangling dependency: " ++ backslashed);
    try c.expect("t.zig", 4, .err, "dangling reference: " ++ none ++ "specs\\a\\nope.spec.md");
    try expectNothingAt(&c, "t.zig", 4, "with /");
    // A path that names no spec file names no section either.
    try c.expect("specs/a/login.spec.md", 2, .err, "§ 1.1 Password is not covered");
}

// specrail: verifies specs/format/references.spec.md § 3.2 Stale references
test "a reference that matches a section's number or its title, but not both, is stale" {
    // specs/login.spec.md has § 1.1 Password and § 1.2 Google.
    var c = try checkTest(&.{login_spec}, &.{.{ .path = "t.zig", .content =
        \\// specrail: verifies specs/login.spec.md § 1.1 Passphrase
        \\// specrail: verifies specs/login.spec.md § 1.3 Google
        \\// specrail: verifies specs/login.spec.md § 1.1 Google
    }});
    defer c.deinit();
    try c.expect("t.zig", 1, .err, "stale reference to § 1.1 Passphrase: specs/login.spec.md " ++
        "now has § 1.1 Password");
    try expectNothingAt(&c, "t.zig", 1, "§ 1.2");
    try c.expect("t.zig", 2, .err, "stale reference to § 1.3 Google: specs/login.spec.md " ++
        "now has § 1.2 Google");
    try expectNothingAt(&c, "t.zig", 2, "§ 1.1");
    // Its number names one section, and its title another.
    try c.expect("t.zig", 3, .err, "stale reference to § 1.1 Google: specs/login.spec.md " ++
        "now has § 1.1 Password and § 1.2 Google");
}

// specrail: verifies specs/format/spec-files.spec.md § 3.7 Title comparison
test "check compares titles byte for byte, once the whitespace around them is removed" {
    // specs/login.spec.md has § 1 Login, and under it § 1.1 Password.
    const waits: project.SourceFile = .{
        .path = "specs/waits.spec.md",
        .content = "# § 1 Waits\n```toml\ndependencies = [\n" ++
            "  \"specs/login.spec.md § 1.1 password\",\n" ++
            "  \"specs/login.spec.md § 1.1   Password  \",\n" ++
            "]\n```\nIt MUST wait.\n",
    };
    const t: project.SourceFile = .{
        .path = "t.zig",
        .content = "// specrail: verifies specs/login.spec.md § 1.1 password\n" ++
            "// specrail: verifies specs/login.spec.md § 1.1   Password  \n" ++
            "\n" ++
            "// specrail: see specs/login.spec.md § 1 login\n" ++
            "// specrail: see specs/login.spec.md § 1   Login  \n",
    };
    var c = try checkTest(&.{ login_spec, waits }, &.{t});
    defer c.deinit();
    // A title that differs in case is another title, in a reference, a
    // citation and a dependency entry alike.
    try c.expect("t.zig", 1, .err, "stale reference to § 1.1 password: specs/login.spec.md " ++
        "now has § 1.1 Password");
    try c.expect("t.zig", 4, .err, "stale citation to § 1 login: specs/login.spec.md now " ++
        "has § 1 Login");
    try c.expect("specs/waits.spec.md", 4, .err, "stale dependency to § 1.1 password: " ++
        "specs/login.spec.md now has § 1.1 Password");
    // One with spaces around it is the same title.
    try expectNothingAt(&c, "t.zig", 2, "");
    try expectNothingAt(&c, "t.zig", 5, "");
    try expectNothingAt(&c, "specs/waits.spec.md", 5, "");
}

/// A spec file whose only section titled 'Existing destination' is § 1.1,
/// under § 1, while § 2 holds § 2.1 Valid destination alone.
const other_parent_spec: project.SourceFile = .{ .path = "specs/d.spec.md", .content =
    \\# § 1 Files
    \\## § 1.1 Existing destination
    \\
    \\It MUST refuse.
    \\
    \\# § 2 Sections
    \\## § 2.1 Valid destination
    \\
    \\It MUST check.
    \\
};

// specrail: verifies specs/format/references.spec.md § 3.1 Dangling references
test "a reference whose title is only under another parent is dangling" {
    // § 1.1 is the only section titled 'Existing destination', and § 2
    // holds § 2.1 Valid destination alone. Say § 2.2 Existing destination
    // was deleted by hand: offering § 1.1 would invite pointing its test
    // there.
    var c = try checkTest(&.{other_parent_spec}, &.{.{ .path = "t.zig", .content =
        \\// specrail: verifies specs/d.spec.md § 2.2 Existing destination
        \\// specrail: verifies specs/d.spec.md § 3 Existing destination
    }});
    defer c.deinit();
    try c.expect("t.zig", 1, .err, "dangling reference to § 2.2 Existing destination: " ++
        "specs/d.spec.md has no § 2.2 and no section titled 'Existing destination' under § 2");
    try c.expect("t.zig", 2, .err, "dangling reference to § 3 Existing destination: " ++
        "specs/d.spec.md has no § 3 and no top-level section titled 'Existing destination'");
    for ([_]u32{ 1, 2 }) |line| try expectNothingAt(&c, "t.zig", line, "§ 1.1");
}

// specrail: verifies specs/format/references.spec.md § 3.2 Stale references
test "a stale reference shows only the sections under the parent its number points into" {
    // § 1.1 is the only section titled 'Existing destination', and § 2
    // holds § 2.1 Valid destination alone.
    var c = try checkTest(&.{other_parent_spec}, &.{.{ .path = "t.zig", .content =
        \\// specrail: verifies specs/d.spec.md § 2.1 Existing destination
        \\// specrail: verifies specs/d.spec.md § 2.7 Valid destination
    }});
    defer c.deinit();
    try c.expect("t.zig", 1, .err, "stale reference to § 2.1 Existing destination: " ++
        "specs/d.spec.md now has § 2.1 Valid destination");
    try expectNothingAt(&c, "t.zig", 1, "§ 1.1");
    try c.expect("t.zig", 2, .err, "stale reference to § 2.7 Valid destination: " ++
        "specs/d.spec.md now has § 2.1 Valid destination");
}

// specrail: verifies specs/format/references.spec.md § 3.3 References name leaves
test "a reference to a parent section is an error" {
    var c = try checkTest(
        &.{login_spec},
        &.{.{
            .path = "t.zig",
            .content = "// specrail: verifies specs/login.spec.md § 1 Login\n",
        }},
    );
    defer c.deinit();
    try c.expect("t.zig", 1, .err, "names a parent section");
}

// specrail: verifies specs/format/references.spec.md § 1.5 Malformed references
test "malformed references are reported where they are" {
    var c = try checkTest(
        &.{login_spec},
        &.{.{
            .path = "t.zig",
            .content = "x\n# specrail: verifies specs/login.spec.md 1.1 Password\n",
        }},
    );
    defer c.deinit();
    try c.expect("t.zig", 2, .err, "malformed reference");
}

// specrail: verifies specs/format/references.spec.md § 1.5 Malformed references
test "a line without verifies or see is a malformed reference that covers nothing" {
    var c = try checkTest(&.{login_spec}, &.{.{ .path = "t.zig", .content =
        \\// specrail: specs/login.spec.md § 1.1 Password
        \\// specrail: See specs/login.spec.md § 1.1 Password
        \\// specrail: sees specs/login.spec.md § 1.1 Password
        \\// specrail: verify specs/login.spec.md § 1.1 Password
    }});
    defer c.deinit();
    for (1..5) |line| {
        const msg = "malformed reference: expected 'verifies' or 'see'";
        try c.expect("t.zig", @intCast(line), .err, msg);
    }
    try c.expect("specs/login.spec.md", 2, .err, "§ 1.1 Password is not covered");
}

/// A spec file whose context and prose cite sections of `login_spec`.
const cites_spec: project.SourceFile = .{ .path = "specs/cites.spec.md", .content =
    \\Context that cites the whole of login.
    \\specrail: see specs/login.spec.md § 1 Login
    \\- specrail: see specs/login.spec.md § 1 Logon
    \\
    \\---
    \\
    \\# § 1 Cites
    \\
    \\It MUST cite.
    \\<!-- specrail: see specs/nope.spec.md § 1 Gone -->
    \\specrail: see specs/login.spec.md 1.1 Password
    \\
    \\```
    \\specrail: see specs/nope.spec.md § 1 An example
    \\```
    \\
};

// specrail: verifies specs/format/references.spec.md § 2.4 Citations in spec files
test "check finds the citations in a spec file's context and prose, but not in a code block" {
    // The spec file's context cites § 1 Login on line 2, bare, and § 1
    // Logon on line 3, as a list item. Its prose cites a missing file on
    // line 10, in an HTML comment, and has a citation without its § on
    // line 11. Line 14, inside a fenced code block, cites a missing file.
    var c = try checkTest(&.{ login_spec, cites_spec }, &.{});
    defer c.deinit();
    const cites = "specs/cites.spec.md";
    try expectNothingAt(&c, cites, 2, "");
    const stale = "stale citation to § 1 Logon: specs/login.spec.md now has § 1 Login";
    try c.expect(cites, 3, .err, stale);
    try c.expect(cites, 10, .err, "dangling citation: there is no spec file specs/nope.spec.md");
    try c.expect(cites, 11, .err, "malformed citation");
    try expectNothingAt(&c, cites, 14, "");
}

// specrail: verifies specs/format/references.spec.md § 4.2 Citation targets
test "a dangling, stale or malformed citation is an error, but one may name a parent" {
    // specs/login.spec.md has § 1 Login, and under it § 1.1 Password.
    var c = try checkTest(&.{login_spec}, &.{.{ .path = "t.zig", .content =
        \\// specrail: see specs/login.spec.md § 1 Login
        \\// specrail: see specs/login.spec.md § 9 Nothing like it
        \\// specrail: see specs/login.spec.md
        \\// specrail: see specs/login.spec.md § 1.1 Passphrase
    }});
    defer c.deinit();
    try expectNothingAt(&c, "t.zig", 1, "");
    try c.expect("t.zig", 2, .err, "dangling citation to § 9 Nothing like it");
    try c.expect("t.zig", 3, .err, "malformed citation");
    try c.expect("t.zig", 4, .err, "stale citation to § 1.1 Passphrase: specs/login.spec.md " ++
        "now has § 1.1 Password");
}

// specrail: verifies specs/format/references.spec.md § 4.3 Never coverage
test "a citation alone covers nothing, and may name work that is not done" {
    var c = try checkTest(&.{ login_spec, unverified_spec }, &.{.{ .path = "t.zig", .content =
        \\// specrail: see specs/login.spec.md § 1.1 Password
        \\// specrail: see specs/login.spec.md § 1.2 Google
        \\// specrail: see specs/u.spec.md § 2 Marked
    }});
    defer c.deinit();
    try c.expect("specs/login.spec.md", 2, .err, "§ 1.1 Password is not covered");
    for (1..4) |line| try expectNothingAt(&c, "t.zig", @intCast(line), "");
    try testing.expectEqual(@as(u32, 0), c.analysis.specs[0].sections[1].references);
    try testing.expectEqual(@as(usize, 0), c.analysis.references.len);
}

// specrail: verifies specs/cli/check.spec.md § 1.2 Unfinished leaves
test "unfinished leaves need no reference, and planned and in-progress ones take one" {
    const work: project.SourceFile = .{ .path = "specs/work.spec.md", .content =
        \\# § 1 Work
        \\## § 1.1 Planned
        \\```toml
        \\status = "planned"
        \\```
        \\It MUST be planned.
        \\## § 1.2 Started
        \\```toml
        \\status = "in-progress"
        \\```
        \\It MUST be started.
        \\## § 1.3 Backfilled
        \\```toml
        \\status = "unverified"
        \\```
        \\It MUST be backfilled.
        \\## § 1.4 Done
        \\
        \\It MUST be done.
        \\# § 2 Later
        \\```toml
        \\status = "planned"
        \\```
        \\## § 2.1 Inherits planned
        \\
        \\It MUST wait.
        \\# § 3 Backfill
        \\```toml
        \\status = "unverified"
        \\```
        \\## § 3.1 Inherits unverified
        \\
        \\It MUST be backfilled too.
        \\
    };
    // With no references, the done leaf alone is not covered.
    var bare = try checkTest(&.{work}, &.{});
    defer bare.deinit();
    try bare.expect("specs/work.spec.md", 17, .err, "§ 1.4 Done is not covered");
    var errors: usize = 0;
    for (bare.analysis.diagnostics.items) |d| {
        if (d.severity == .err) errors += 1;
    }
    try testing.expectEqual(@as(usize, 1), errors);
    // Nor are the leaves that inherit their status, on lines 24 and 31.
    for ([_]u32{ 24, 31 }) |line| {
        try expectNothingAt(&bare, "specs/work.spec.md", line, "not covered");
    }
    // References to the planned and the in-progress leaf are accepted.
    var referenced = try checkTest(&.{work}, &.{.{ .path = "t.zig", .content =
        \\// specrail: verifies specs/work.spec.md § 1.1 Planned
        \\// specrail: verifies specs/work.spec.md § 1.2 Started
        \\// specrail: verifies specs/work.spec.md § 1.4 Done
    }});
    defer referenced.deinit();
    try referenced.expectNone(.err);
    const sections = referenced.analysis.specs[0].sections;
    try testing.expectEqual(@as(u32, 1), sections[1].references);
    try testing.expectEqual(@as(u32, 1), sections[2].references);
}

// specrail: verifies specs/cli/check.spec.md § 1.1 Uncovered leaves
test "a done leaf that no reference names is an error at its heading" {
    // specs/login.spec.md has § 1.1 Password, done, with its heading on
    // line 2, and § 1.2 Google, planned, on line 6.
    var bare = try checkTest(&.{login_spec}, &.{});
    defer bare.deinit();
    try bare.expect("specs/login.spec.md", 2, .err, "§ 1.1 Password is not covered: no " ++
        "test references it");
    try expectNothingAt(&bare, "specs/login.spec.md", 6, "not covered");
    var covered = try checkTest(&.{login_spec}, &.{.{
        .path = "t.zig",
        .content = "// specrail: verifies specs/login.spec.md § 1.1 Password\n",
    }});
    defer covered.deinit();
    try covered.expectNone(.err);
    // In specs/u.spec.md, § 1.2 Tested, on line 9, is done, though the
    // § 1 it is under is unverified.
    var unverified = try checkTest(&.{ login_spec, unverified_spec }, &.{});
    defer unverified.deinit();
    try unverified.expect("specs/u.spec.md", 9, .err, "§ 1.2 Tested is not covered: no test " ++
        "references it");
}

// specrail: verifies specs/format/references.spec.md § 2.5 Reference groups
test "references on consecutive lines form one group, and any other line ends it" {
    // Nine blank lines put b.zig's reference on the line after a.zig's last.
    const blanks = "\n\n\n\n\n\n\n\n\n";
    var c = try checkTest(&.{login_spec}, &.{
        .{ .path = "src/a.zig", .content =
        \\// specrail: verifies specs/login.spec.md § 1.1 Password
        \\# specrail: verifies specs/login.spec.md § 1.2 Google
        \\// specrail: verfies specs/login.spec.md § 1.1 Password
        \\
        \\// specrail: verifies specs/login.spec.md § 1.1 Password
        \\// specrail: see specs/login.spec.md § 1.2 Google
        \\// specrail: verifies specs/login.spec.md § 1.1 Password
        \\const x = 1;
        \\// specrail: verifies specs/login.spec.md § 1.1 Password
        },
        .{
            .path = "src/b.zig",
            .content = blanks ++ "// specrail: verifies specs/login.spec.md § 1.2 Google\n",
        },
    });
    defer c.deinit();
    const Expected = struct { path: []const u8, line: u32, size: u32 };
    const expected = [_]Expected{
        .{ .path = "src/a.zig", .line = 1, .size = 3 },
        .{ .path = "src/a.zig", .line = 5, .size = 1 },
        .{ .path = "src/a.zig", .line = 7, .size = 1 },
        .{ .path = "src/a.zig", .line = 9, .size = 1 },
        .{ .path = "src/b.zig", .line = 10, .size = 1 },
    };
    try testing.expectEqual(expected.len, c.analysis.groups.len);
    for (expected, c.analysis.groups) |want, got| {
        try testing.expectEqualStrings(want.path, got.path);
        try testing.expectEqual(want.line, got.line);
        try testing.expectEqual(want.size, got.size);
    }
    try testing.expectEqual(@as(usize, 0), c.analysis.references[1].group);
    try testing.expectEqual(@as(usize, 4), c.analysis.references[5].group);
}

const other_spec: project.SourceFile = .{
    .path = "specs/other.spec.md",
    .content = "# § 1 Other\n\nIt MUST work.\n",
};

// specrail: verifies specs/cli/check.spec.md § 1.7 Broad tests
test "with max_verifies_per_test set, check warns at a test that verifies more sections" {
    const sources = [_]project.SourceFile{.{ .path = "src/a.zig", .content =
        \\// specrail: verifies specs/login.spec.md § 1.1 Password
        \\// specrail: verifies specs/login.spec.md § 1.2 Google
        \\// specrail: verifies specs/other.spec.md § 1 Other
        \\test "three" {}
        \\
        \\// specrail: verifies specs/login.spec.md § 1.1 Password
        \\// specrail: verifies specs/other.spec.md § 1 Other
        \\test "two" {}
        \\
    }};
    const specs = [_]project.SourceFile{ login_spec, other_spec };
    var unlimited = try checkTest(&specs, &sources);
    defer unlimited.deinit();
    try unlimited.expectNone(.warning);
    var c = try checkLimited(&specs, &sources, 2);
    defer c.deinit();
    try c.expect("src/a.zig", 1, .warning, "this test verifies 3 sections, more than the 2");
    try c.expect("src/a.zig", 1, .warning, "split it into tests that each verify fewer");
    try expectNothingAt(&c, "src/a.zig", 6, "max_verifies_per_test");
    // The warning concerns every spec file the test's references name.
    for ([_][]const u8{ "specs/login.spec.md", "specs/other.spec.md" }) |path| {
        const scoped = try c.report(&.{path}, false);
        try testing.expectEqual(@as(u32, 1), scoped.stats.warnings);
    }
    const strict = try c.report(null, true);
    try testing.expectEqual(@as(u32, 1), strict.stats.errors);
    var wide = try checkLimited(&specs, &sources, 3);
    defer wide.deinit();
    try wide.expectNone(.warning);
}

// specrail: verifies specs/cli/check.spec.md § 1.3 References to unverified leaves
test "a reference to an unverified leaf is an error that says to clear the status" {
    var c = try checkTest(&.{ login_spec, unverified_spec }, &.{.{ .path = "t.zig", .content =
        \\// specrail: verifies specs/u.spec.md § 1.1 Inherits
        \\// specrail: verifies specs/u.spec.md § 1.2 Tested
        \\// specrail: verifies specs/u.spec.md § 2 Marked
    }});
    defer c.deinit();
    try c.expect(
        "t.zig",
        1,
        .err,
        "reference to § 1.1 Inherits, which inherits unverified from § 1 Backfill: now that a " ++
            "test verifies it, set its status to done",
    );
    try c.expect(
        "t.zig",
        3,
        .err,
        "reference to § 2 Marked, which is unverified: now that a test verifies it, remove its " ++
            "status",
    );
    try expectNothingAt(&c, "t.zig", 2, "");
    const sections = c.analysis.specs[1].sections;
    try testing.expectEqual(@as(u32, 0), sections[1].references);
    try testing.expectEqual(@as(u32, 1), sections[2].references);
    try testing.expectEqual(@as(u32, 0), sections[3].references);
    const scoped = try c.report(&.{"specs/u.spec.md"}, false);
    var at_reference: usize = 0;
    for (scoped.diagnostics) |d| {
        if (std.mem.eql(u8, d.path, "t.zig")) at_reference += 1;
    }
    try testing.expectEqual(@as(usize, 2), at_reference);
}

const deps_spec: project.SourceFile = .{ .path = "specs/deps.spec.md", .content =
    \\# § 1 Waits on planned work
    \\```toml
    \\dependencies = ["specs/login.spec.md § 1.2 Google"]
    \\```
    \\It MUST wait.
    \\
    \\# § 2 Waits on a parent
    \\```toml
    \\status       = "planned"
    \\dependencies = [
    \\  "specs/login.spec.md § 1 Login",
    \\  "specs/login.spec.md § 1 Logon",
    \\  "specs/missing.spec.md § 1 Gone",
    \\]
    \\```
    \\It MUST wait.
    \\
};

// specrail: verifies specs/format/metadata.spec.md § 6.2 Targets
test "dependency entries are checked like references, but may name parents" {
    var c = try checkTest(&.{ login_spec, deps_spec }, &.{});
    defer c.deinit();
    try c.expect("specs/deps.spec.md", 12, .err, "stale dependency to § 1 Logon");
    try c.expect(
        "specs/deps.spec.md",
        13,
        .err,
        "dangling dependency: there is no spec file specs/missing.spec.md",
    );
    for (c.analysis.diagnostics.items) |d| {
        const in_deps = std.mem.eql(u8, d.path, "specs/deps.spec.md");
        if (d.line == 11 and in_deps) return error.TestUnexpectedResult;
    }
}

// specrail: verifies specs/format/metadata.spec.md § 6.3 Built work does not wait on unbuilt work
test "a built section cannot depend on work that is not built" {
    var c = try checkTest(&.{ login_spec, deps_spec, unverified_spec }, &.{});
    defer c.deinit();
    try c.expect(
        "specs/deps.spec.md",
        3,
        .err,
        "§ 1 Waits on planned work is done, but depends on § 1.2 Google in specs/login.spec.md, " ++
            "which is planned",
    );
    try c.expect(
        "specs/u.spec.md",
        30,
        .err,
        "§ 4 Unverified waits on planned work is unverified, but depends on § 1.2 Google in " ++
            "specs/login.spec.md, which is planned",
    );
    try expectNothingAt(&c, "specs/u.spec.md", 23, "");
}

// specrail: verifies specs/format/metadata.spec.md § 6.3 Built work does not wait on unbuilt work
test "a built section that lists an unbuilt one is an error, whatever makes them so" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const declared = [_]config.Platform{
        .{ .name = "ios", .line = 1, .include = &.{"ios/**"} },
        .{ .name = "android", .line = 4, .include = &.{"android/**"} },
    };
    const State = struct { built: bool, keys: []const u8, scope: bool = false };
    const states = [_]State{
        .{ .built = true, .keys = "status = \"done\"" },
        .{ .built = true, .keys = "status = \"unverified\"" },
        .{ .built = false, .keys = "status = \"in-progress\"" },
        .{ .built = false, .keys = "status = \"planned\"" },
        .{
            .built = true,
            .keys = "platforms = [\"ios\", \"android\"]\nstatus_ios = \"planned\"",
            .scope = true,
        },
        .{
            .built = false,
            .keys = "platforms = [\"ios\", \"android\"]\nstatus = \"planned\"",
            .scope = true,
        },
    };
    const path = "specs/a.spec.md";
    // § 1.1 and § 2.1 inherit from their parents what makes them built or not.
    const content = "# § 1 Later\n```toml\n{s}\n```\n## § 1.1 Waits\n```toml\n" ++
        "dependencies = [\"specs/a.spec.md § 2.1 First\"]\n```\nIt MUST wait.\n" ++
        "# § 2 Sooner\n```toml\n{s}\n```\n## § 2.1 First\n\nIt MUST come first.\n";
    for (states) |waiting| {
        others: for (states) |awaited| {
            // Between two scopes, each platform waits on its own.
            if (waiting.scope and awaited.scope) continue :others;
            errdefer std.debug.print("{s}\nwaits on\n{s}\n", .{ waiting.keys, awaited.keys });
            var c = try checkDeclared(&declared, &.{.{
                .path = path,
                .content = try arena.print(content, .{ waiting.keys, awaited.keys }),
            }}, &.{});
            defer c.deinit();
            const found = try errorsSaying(&c, path, "but depends on § 2.1 First");
            const wrong = waiting.built and !awaited.built;
            // The entry is a line lower when its section's parent has two keys.
            const entry = if (waiting.scope) "8:17" else "7:17";
            try testing.expectEqualStrings(if (wrong) entry else "", found);
        }
    }
    // § 1.1 is built, and § 2.1 is not, but both have a scope, which share no platform.
    const ios = "platforms = [\"ios\"]";
    const android = "platforms = [\"android\"]\nstatus = \"planned\"";
    var scoped = try checkDeclared(&declared, &.{.{
        .path = path,
        .content = try arena.print(content, .{ ios, android }),
    }}, &.{});
    defer scoped.deinit();
    try testing.expectEqualStrings("", try errorsSaying(&scoped, path, "depends on"));
}

const notes_spec: project.SourceFile = .{ .path = "specs/notes.spec.md", .content =
    \\# § 1 Planned area
    \\```toml
    \\status         = "planned"
    \\due            = 2026-11-15
    \\assigned       = "agent-7"
    \\assigned-until = 2026-11-17T11:00:00Z
    \\```
    \\## § 1.1 Inherits
    \\
    \\It MUST be noted only once.
    \\
    \\# § 2 In progress
    \\```toml
    \\status = "in-progress"
    \\due    = 2026-11-17
    \\```
    \\It MUST be noted.
    \\
};

// specrail: verifies specs/cli/check.spec.md § 3.3 Unfinished work
test "unfinished work is noted once per declaration" {
    // § 1 Planned area, on line 1, sets its status, due date and claim, and
    // § 1.1, on line 8, inherits them. § 2 In progress is on line 12.
    var c = try checkTest(&.{notes_spec}, &.{});
    defer c.deinit();
    try c.expect(
        "specs/notes.spec.md",
        1,
        .note,
        "§ 1 Planned area is planned; due 2026-11-15, overdue; assigned to agent-7 until " ++
            "2026-11-17T11:00:00Z",
    );
    try c.expect(
        "specs/notes.spec.md",
        12,
        .note,
        "§ 2 In progress is in-progress; due 2026-11-17",
    );
    for (c.analysis.diagnostics.items) |d| {
        if (d.line == 8) return error.TestUnexpectedResult;
    }
    // In specs/u.spec.md, § 1, § 2 and § 4, on lines 1, 15 and 27, set
    // unverified; § 1.1 and § 1.2, on lines 5 and 9, are under § 1.
    var u = try checkTest(&.{ login_spec, unverified_spec }, &.{});
    defer u.deinit();
    try u.expect("specs/u.spec.md", 1, .note, "§ 1 Backfill is unverified");
    try u.expect("specs/u.spec.md", 15, .note, "§ 2 Marked is unverified");
    try u.expect("specs/u.spec.md", 27, .note, "§ 4 Unverified waits on planned work is " ++
        "unverified");
    for ([_]u32{ 5, 9 }) |line| try expectNothingAt(&u, "specs/u.spec.md", line, "unverified");
}

// specrail: verifies specs/cli/check.spec.md § 3.6 Expired claims
test "expired claims are noted with their assignee" {
    var c = try checkTest(&.{notes_spec}, &.{});
    defer c.deinit();
    try c.expect(
        "specs/notes.spec.md",
        1,
        .note,
        "the claim on § 1 Planned area by agent-7 expired at 2026-11-17T11:00:00Z",
    );
}

/// A test file with a stale reference and a stale citation to
/// `login_spec`, and a dangling reference to `deps_spec`.
const broken_refs: project.SourceFile = .{ .path = "t.zig", .content =
    \\// specrail: verifies specs/login.spec.md § 1.1 Wrong title
    \\// specrail: verifies specs/deps.spec.md § 9 Missing
    \\// specrail: see specs/login.spec.md § 1 Wrong title
};

// specrail: verifies specs/cli/check.spec.md § 2.1 Whole project
test "with no specs selected, check reports every error in the project in one run" {
    var c = try checkTest(&.{ login_spec, deps_spec }, &.{broken_refs});
    defer c.deinit();
    // Nothing selected, as when check is given no paths.
    const all = try c.report(null, false);
    try testing.expectEqual(@as(u32, 8), all.stats.errors);
    // Errors of every kind, in each of the three files.
    try c.expect("specs/login.spec.md", 2, .err, "§ 1.1 Password is not covered");
    try c.expect("specs/deps.spec.md", 1, .err, "§ 1 Waits on planned work is not covered");
    try c.expect("specs/deps.spec.md", 3, .err, "depends on § 1.2 Google");
    try c.expect("specs/deps.spec.md", 12, .err, "stale dependency to § 1 Logon");
    try c.expect("specs/deps.spec.md", 13, .err, "dangling dependency");
    try c.expect("t.zig", 1, .err, "stale reference to § 1.1 Wrong title");
    try c.expect("t.zig", 2, .err, "dangling reference to § 9 Missing");
    try c.expect("t.zig", 3, .err, "stale citation to § 1 Wrong title");
}

// specrail: verifies specs/cli/check.spec.md § 2.2 Selected specs
test "given a spec file, check reports only on it and on the entries that name its sections" {
    var c = try checkTest(&.{ login_spec, deps_spec }, &.{broken_refs});
    defer c.deinit();
    const only_login = try c.report(&.{"specs/login.spec.md"}, false);
    // What is in specs/login.spec.md, and the dependency entries, the
    // reference and the citation that name its sections. Left out: the rest
    // of specs/deps.spec.md, such as its uncovered § 1 on line 1 and its
    // entry for a missing file on line 13, and the reference to it on line
    // 2 of t.zig.
    const kept = [_]struct { []const u8, u32 }{
        .{ "specs/deps.spec.md", 3 },
        .{ "specs/deps.spec.md", 12 },
        .{ "specs/login.spec.md", 2 },
        .{ "specs/login.spec.md", 6 },
        .{ "t.zig", 1 },
        .{ "t.zig", 3 },
    };
    try testing.expectEqual(kept.len, only_login.diagnostics.len);
    for (kept, only_login.diagnostics) |k, d| {
        try testing.expectEqualStrings(k[0], d.path);
        try testing.expectEqual(k[1], d.line);
    }
    try testing.expectEqual(@as(u32, 5), only_login.stats.errors);
    try testing.expectEqual(@as(u32, 1), only_login.stats.done_leaves);
}

// specrail: verifies specs/cli/check.spec.md § 2.2 Selected specs
test "given a directory under the spec root, check reports only on the spec files under it" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.passing();
    try s.write("specs/web/b.spec.md", "# § 1 Two\n\nIt MUST be reported.\n");
    try s.write("specs/web/c.spec.md", "# § 1 Three\n\nIt MUST be reported.\n");
    try s.write("specs/d.spec.md", "# § 1 Four\n\nIt MUST be left out.\n");
    const o = try s.runAtRoot(&.{ "check", "specs/web" });
    try testing.expectEqual(@as(u8, 1), o.code);
    try testing.expectEqualStrings(
        "specs/web/b.spec.md:1:1: error: § 1 Two is not covered: no test references it " ++
            "[uncovered-leaf]\n" ++
            "specs/web/c.spec.md:1:1: error: § 1 Three is not covered: no test references it " ++
            "[uncovered-leaf]\n" ++
            "check: 2 errors, 0 warnings; 0/2 done leaves covered; 0 planned, 0 in progress, " ++
            "0 unverified\n",
        o.stdout,
    );
}

// specrail: verifies specs/cli/check.spec.md § 3.7 Summary line
test "the text output ends with a summary line" {
    var c = try checkTest(&.{login_spec}, &.{});
    defer c.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeText(&out.writer, try c.report(null, false), false);
    const summary = "\ncheck: 1 error, 0 warnings; 0/1 done leaves covered; 1 planned, 0 in " ++
        "progress, 0 unverified\n";
    try testing.expect(std.mem.endsWith(u8, out.written(), summary));
    var u = try checkTest(&.{ login_spec, unverified_spec }, &.{});
    defer u.deinit();
    var with_unverified: Writer.Allocating = .init(testing.allocator);
    defer with_unverified.deinit();
    try writeText(&with_unverified.writer, try u.report(null, false), false);
    const counts = "; 0/3 done leaves covered; 1 planned, 0 in progress, 3 unverified\n";
    try testing.expect(std.mem.endsWith(u8, with_unverified.written(), counts));
}

// specrail: verifies specs/cli/check.spec.md § 3.2 Stable order
test "check prints its diagnostics sorted by path, then line, the same on every run" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    const later = "# § 1 Later\n```toml\nstatus = \"planned\"\n```\nIt MUST come later.\n";
    try s.write("specs/a.spec.md", later);
    try s.write("specs/b.spec.md", later ++ "\n# § 2 Now\n\n" ++
        "It MUST be done now, as § 1 says, and [§ 9 Gone](#-9-gone) too.\n");
    try s.write("src/a_test.zig", "// specrail: verifies specs/c.spec.md § 1 Gone\n");
    // `analyze` finds these out of order: the reference first; then, on
    // line 9, the dangling link at column 40 before the number outside a
    // link at column 25; then the uncovered leaf, and the planned work last.
    const first = try s.runAtRoot(&.{"check"});
    try testing.expectEqual(@as(u8, 1), first.code);
    try testing.expectEqualStrings(
        "specs/a.spec.md:1:1: note: § 1 Later is planned\n" ++
            "specs/b.spec.md:1:1: note: § 1 Later is planned\n" ++
            "specs/b.spec.md:7:1: error: § 2 Now is not covered: no test references it " ++
            "[uncovered-leaf]\n" ++
            "specs/b.spec.md:9:25: error: section number outside a link: name the section " ++
            "with a link, [§ 1 Later] [section-number-outside-link]\n" ++
            "specs/b.spec.md:9:40: error: dangling link to § 9 Gone: specs/b.spec.md has no " ++
            "§ 9 and no top-level section titled 'Gone' [dangling-section-link]\n" ++
            "src/a_test.zig:1:4: error: dangling reference: there is no spec file " ++
            "specs/c.spec.md [dangling-reference]\n" ++
            "check: 4 errors, 0 warnings; 0/1 done leaves covered; 2 planned, 0 in progress, " ++
            "0 unverified\n",
        first.stdout,
    );
    const second = try s.runAtRoot(&.{"check"});
    try testing.expectEqualStrings(first.stdout, second.stdout);
}

/// The spec file of `writeJudgedProject`: one leaf, with one requirement.
const judged_leaf = "# § 1 One\n\nIt MUST work.\n";

/// The test file of `writeJudgedProject`, whose one test verifies that leaf.
const judged_test = "// specrail: verifies specs/a.spec.md § 1 One\ntest \"one\" {}\n";

/// Writes into `s` a project that uses the judge, Gemini's decision model,
/// with `judged_leaf` in specs/a.spec.md and `judged_test` in
/// src/a_test.zig, and no specrail.verdicts yet.
fn writeJudgedProject(s: *sandbox.Sandbox) !void {
    try s.write("specrail.toml",
        \\spec_root      = "specs"
        \\judge_provider = "gemini"
        \\judge_model    = "gemini-decision-1"
        \\
    );
    try s.write("specs/a.spec.md", judged_leaf);
    try s.write("src/a_test.zig", judged_test);
}

/// The text of a specrail.verdicts in which the judge gave the one
/// requirement of `writeJudgedProject`'s leaf `confidence`, in percent.
fn judgedVerdicts(s: *sandbox.Sandbox, confidence: u8) ![]const u8 {
    const arena = s.arena_state.allocator();
    var found: diag.List = .empty;
    defer found.deinit(arena);
    const file = try spec.parse(arena, "specs/a.spec.md", judged_leaf, .default, &found);
    const k = try verdicts_file.key(arena, .{
        .wording = gemini.wording,
        .platform = null,
        .file = &file,
        .leaf = 0,
        .tests = &.{try judge_command.testLines(arena, "src/a_test.zig", judged_test, 1)},
    });
    const line = "format 2\n{s} - gemini gemini-decision-1 judged {d} specs/a.spec.md § 1 One\n";
    return arena.print(line, .{ &k, confidence });
}

/// A stand-in for the network that counts the requests sent to it, and
/// answers none of them.
const CountingNetwork = struct {
    requests: usize = 0,

    fn transport(n: *CountingNetwork) ask.Transport {
        const vtable: ask.Transport.VTable = .{ .post = post, .sleep = sleep, .now = now };
        return .{ .ptr = n, .vtable = &vtable };
    }

    fn post(ptr: *anyopaque, _: Allocator, _: ask.Request) Allocator.Error!ask.Sent {
        const n: *CountingNetwork = @ptrCast(@alignCast(ptr));
        n.requests += 1;
        return .{ .failed = "this test has no network" };
    }

    fn sleep(_: *anyopaque, _: u64) Allocator.Error!void {
        // No request is answered, so none waits to be retried.
    }

    fn now(_: *anyopaque) u64 {
        return 0;
    }
};

// specrail: verifies specs/cli/judge.spec.md § 7.1 Offline
test "in a project that uses the judge, check needs neither the network nor the API key" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try writeJudgedProject(&s);
    // Each run's requests would be counted here rather than sent, and its
    // environment is empty, so it has no API key: judge, which needs one,
    // refuses to run.
    var network: CountingNetwork = .{};
    const judge = try s.runIn("", &.{"judge"}, .{ .transport = network.transport() });
    try testing.expectEqual(@as(u8, 2), judge.code);
    try sandbox.expectContains(judge.stderr, "judge needs the API key for gemini in " ++
        "GEMINI_API_KEY, which is unset");
    // But check runs, and reports the subject that has no verdict yet.
    const none = try s.runIn("", &.{"check"}, .{ .transport = network.transport() });
    try testing.expectEqual(@as(u8, 1), none.code);
    try sandbox.expectContains(none.stdout, "specs/a.spec.md:1:1: error: § 1 One has no verdict");
    try testing.expectEqualStrings("", none.stderr);
    try s.write(verdicts_file.file_name, try judgedVerdicts(&s, 95));
    const sure = try s.runIn("", &.{"check"}, .{ .transport = network.transport() });
    try testing.expectEqual(@as(u8, 0), sure.code);
    try testing.expectEqualStrings("", sure.stderr);
    try testing.expectEqual(@as(usize, 0), network.requests);
}

// specrail: verifies specs/cli/judge.spec.md § 7.6 Counts
test "check counts the subjects judged and in doubt, in its summary line and JSON summary" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    // One leaf with one requirement: one subject.
    try writeJudgedProject(&s);
    const none = try s.runAtRoot(&.{"check"});
    try sandbox.expectContains(none.stdout, "unverified; 0/1 subjects judged, 0 in doubt\n");
    const none_json = try s.runAtRoot(&.{ "check", "--json" });
    try sandbox.expectContains(none_json.stdout, "\"subjects\":1,\"judged_subjects\":0," ++
        "\"doubted_subjects\":0,\"kept_subjects\":0,\"left_out_subjects\":0");
    // Judged with a confidence above the minimum of 80.
    try s.write(verdicts_file.file_name, try judgedVerdicts(&s, 95));
    const sure = try s.runAtRoot(&.{"check"});
    try sandbox.expectContains(sure.stdout, "unverified; 1/1 subjects judged, 0 in doubt\n");
    const sure_json = try s.runAtRoot(&.{ "check", "--json" });
    try sandbox.expectContains(sure_json.stdout, "\"subjects\":1,\"judged_subjects\":1," ++
        "\"doubted_subjects\":0,\"kept_subjects\":0,\"left_out_subjects\":0");
    // And below it.
    try s.write(verdicts_file.file_name, try judgedVerdicts(&s, 50));
    const doubted = try s.runAtRoot(&.{"check"});
    try sandbox.expectContains(doubted.stdout, "unverified; 1/1 subjects judged, 1 in doubt\n");
    const doubted_json = try s.runAtRoot(&.{ "check", "--json" });
    try sandbox.expectContains(doubted_json.stdout, "\"subjects\":1,\"judged_subjects\":1," ++
        "\"doubted_subjects\":1,\"kept_subjects\":0,\"left_out_subjects\":0");
    // Below it, but kept by an older model's verdict, which passed: judged,
    // and not in doubt.
    const arena = s.arena_state.allocator();
    const in = try judgedInput(arena);
    const k = try verdicts_file.key(arena, in);
    const older = "{s} - gemini gemini-decision-2 judged 95 specs/a.spec.md § 1 One\n";
    const both = try std.mem.concat(arena, u8, &.{
        try judgedVerdicts(&s, 50),
        try arena.print(older, .{&k}),
    });
    try s.write(verdicts_file.file_name, both);
    const kept = try s.runAtRoot(&.{"check"});
    try sandbox.expectContains(
        kept.stdout,
        "unverified; 1/1 subjects judged, 0 in doubt, 1 kept from an older model\n",
    );
    const kept_json = try s.runAtRoot(&.{ "check", "--json" });
    try sandbox.expectContains(kept_json.stdout, "\"subjects\":1,\"judged_subjects\":1," ++
        "\"doubted_subjects\":0,\"kept_subjects\":1,\"left_out_subjects\":0");
}

/// What the key of `writeJudgedProject`'s one subject is computed from.
fn judgedInput(arena: Allocator) !verdicts_file.KeyInput {
    var found: diag.List = .empty;
    defer found.deinit(arena);
    const file = try arena.create(spec.SpecFile);
    file.* = try spec.parse(arena, "specs/a.spec.md", judged_leaf, .default, &found);
    const tests = try arena.alloc(judge_command.Test, 1);
    tests[0] = try judge_command.testLines(arena, "src/a_test.zig", judged_test, 1);
    return .{
        .wording = gemini.wording,
        .platform = null,
        .file = file,
        .leaf = 0,
        .tests = tests,
    };
}

// specrail: verifies specs/cli/judge.spec.md § 4.8 Older formats
test "check reads a verdicts file of format 1, and judge writes it in format 2, asking nothing" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try writeJudgedProject(&s);
    const in = try judgedInput(arena);
    const now = try verdicts_file.key(arena, in);
    // In format 1, the key held the provider and the model.
    const by_one: verdicts_file.Judge = .{ .provider = "gemini", .model = "gemini-decision-1" };
    const by_two: verdicts_file.Judge = .{ .provider = "gemini", .model = "gemini-decision-2" };
    const one = try verdicts_file.keyOfFormat1(arena, in, by_one);
    const two = try verdicts_file.keyOfFormat1(arena, in, by_two);
    // The current model, gemini-decision-1, doubts the leaf, which
    // gemini-decision-2 passed with an acceptance; a third line has a key no
    // subject has, under any model.
    const old = try arena.print(
        "format 1\n{s} - judged 40 specs/a.spec.md § 1 One\n" ++
            "{s} - accepted 30 specs/a.spec.md § 1 One\n" ++
            "{s} - judged 90 specs/gone.spec.md § 1 Gone\n",
        .{ &one, &two, "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" },
    );
    try s.write(verdicts_file.file_name, old);
    // `check` reads each line as given by the model whose name its key holds.
    const checked = try s.runAtRoot(&.{"check"});
    try testing.expectEqual(@as(u8, 0), checked.code);
    try sandbox.expectContains(checked.stdout, "warning: 'MUST' keeps the verdict that gemini " ++
        "gemini-decision-2 gave: gemini gemini-decision-1 is 40% sure");
    try testing.expectEqualStrings(old, try s.read(verdicts_file.file_name));
    // `judge` writes it in format 2, without the API: each verdict and the
    // acceptance under the subject's key, and nothing of the line no
    // subject has.
    const judged = try s.runIn("", &.{"judge"}, .{ .environ = &.init(arena) });
    try testing.expectEqual(@as(u8, 0), judged.code);
    try testing.expectEqualStrings(try arena.print(
        "format 2\n{s} - gemini gemini-decision-1 judged 40 specs/a.spec.md § 1 One\n" ++
            "{s} - gemini gemini-decision-2 accepted 30 specs/a.spec.md § 1 One\n",
        .{ &now, &now },
    ), try s.read(verdicts_file.file_name));
}

// specrail: verifies specs/cli/judge.spec.md § 4.1 Location
test "check reads specrail.verdicts in the project root, and a missing one as no verdicts" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try writeJudgedProject(&s);
    // Each run is in src/, below the project root.
    const missing = try s.runIn("src", &.{"check"}, .{});
    try testing.expectEqual(@as(u8, 1), missing.code);
    try sandbox.expectContains(missing.stdout, "specs/a.spec.md:1:1: error: § 1 One has no " ++
        "verdict");
    try sandbox.expectContains(missing.stdout, "; 0/1 subjects judged, 0 in doubt\n");
    // A file in the working directory is not the one in the root.
    try s.write("src/" ++ verdicts_file.file_name, try judgedVerdicts(&s, 95));
    const elsewhere = try s.runIn("src", &.{"check"}, .{});
    try testing.expectEqual(@as(u8, 1), elsewhere.code);
    try sandbox.expectContains(elsewhere.stdout, "; 0/1 subjects judged, 0 in doubt\n");
    try s.write(verdicts_file.file_name, try judgedVerdicts(&s, 95));
    const at_root = try s.runIn("src", &.{"check"}, .{});
    try testing.expectEqual(@as(u8, 0), at_root.code);
    try sandbox.expectContains(at_root.stdout, "; 1/1 subjects judged, 0 in doubt\n");
}

// specrail: verifies specs/cli/judge.spec.md § 4.9 Newer formats
test "check refuses a specrail.verdicts that a newer release wrote, changing nothing" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try writeJudgedProject(&s);
    // This release writes format 1.
    try s.write(verdicts_file.file_name, "format 3\n");
    const newer = try s.runAtRoot(&.{"check"});
    try testing.expectEqual(@as(u8, 2), newer.code);
    try sandbox.expectContains(newer.stderr, "a newer release of specrail wrote specrail.verdicts");
    try testing.expectEqualStrings("", newer.stdout);
    try testing.expectEqualStrings("format 3\n", try s.read(verdicts_file.file_name));
}

// specrail: verifies specs/cli/check.spec.md § 3.8 JSON output
test "check --json prints one object instead: the diagnostics, in the text's order, and a summary" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.passing();
    // A planned leaf without a keyword, and a done leaf without a test.
    try s.write("specs/w.spec.md", "# § 1 Draft\n```toml\nstatus = \"planned\"\n```\nTBD.\n");
    try s.write("specs/b.spec.md", "# § 1 Uncovered\n\nIt MUST be reported.\n");
    const text = try s.runAtRoot(&.{"check"});
    const json = try s.runAtRoot(&.{ "check", "--json" });
    const arena = s.arena_state.allocator();
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, json.stdout, .{});
    try testing.expect(parsed == .object);
    try testing.expect(parsed.object.get("summary").? == .object);
    // Each element of the diagnostics array, written out as a diagnostic
    // line from its fields, with its code, when it has one, at the end.
    var lines: Writer.Allocating = .init(arena);
    const diagnostics = parsed.object.get("diagnostics").?.array.items;
    try testing.expectEqual(@as(usize, 3), diagnostics.len);
    for (diagnostics) |d| {
        try lines.writer.print("{s}:{d}:{d}: {s}: {s}", .{
            d.object.get("path").?.string,
            d.object.get("line").?.integer,
            d.object.get("column").?.integer,
            d.object.get("severity").?.string,
            d.object.get("message").?.string,
        });
        if (d.object.get("code")) |code| try lines.writer.print(" [{s}]", .{code.string});
        try lines.writer.writeAll("\n");
    }
    // The text output is those lines, in that order, and its summary line.
    const summary = "check: 1 error, 1 warning; 1/2 done leaves covered; 1 planned, 0 in " ++
        "progress, 0 unverified\n";
    try testing.expectEqualStrings(
        try std.mem.concat(arena, u8, &.{ lines.written(), summary }),
        text.stdout,
    );
}

// specrail: verifies specs/cli/check.spec.md § 3.9 JSON summary
test "the JSON summary holds the counts of errors, warnings and leaves as integers" {
    const draft: project.SourceFile = .{
        .path = "specs/w.spec.md",
        .content = "# § 1 Draft\n```toml\nstatus = \"planned\"\n```\nTBD.\n",
    };
    var c = try checkTest(&.{ login_spec, notes_spec, unverified_spec, draft }, &.{.{
        .path = "t.zig",
        .content = "// specrail: verifies specs/login.spec.md § 1.1 Password\n",
    }});
    defer c.deinit();
    _, const json = try reports(&c);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, c.arena.allocator(), json, .{});
    const summary = parsed.object.get("summary").?.object;
    const want = [_]struct { []const u8, i64 }{
        .{ "errors", 3 },
        .{ "warnings", 1 },
        .{ "done_leaves", 3 },
        .{ "covered_leaves", 1 },
        .{ "planned_leaves", 3 },
        .{ "in_progress_leaves", 1 },
        .{ "unverified_leaves", 3 },
    };
    for (want) |w| {
        const field = summary.get(w[0]) orelse return error.TestUnexpectedResult;
        try testing.expect(field == .integer);
        try testing.expectEqual(w[1], field.integer);
    }
}

// specrail: verifies specs/cli/check.spec.md § 3.12 Errors only
test "errors only leaves out warnings and notes, but not what they count" {
    const draft: project.SourceFile = .{
        .path = "specs/w.spec.md",
        .content = "# § 1 Draft\n```toml\nstatus = \"planned\"\n```\nTBD.\n",
    };
    var c = try checkTest(&.{ login_spec, notes_spec, draft }, &.{});
    defer c.deinit();
    const all = try c.report(null, false);
    const only = errorsOnly(try c.report(null, false));
    try testing.expectEqual(all.stats, only.stats);
    try testing.expectEqual(@as(usize, all.stats.errors), only.diagnostics.len);
    for (only.diagnostics) |d| try testing.expectEqual(diag.Severity.err, d.severity);
    try testing.expect(only.diagnostics.len < all.diagnostics.len);
    const strict = errorsOnly(try c.report(null, true));
    try testing.expectEqual(@as(usize, strict.stats.errors), strict.diagnostics.len);
    try testing.expectEqual(@as(usize, only.diagnostics.len + 1), strict.diagnostics.len);
    var text: Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try writeText(&text.writer, only, false);
    const summary = "check: 1 error, 1 warning; 0/1 done leaves covered; 3 planned, 1 in " ++
        "progress, 0 unverified\n";
    try testing.expectEqualStrings("specs/login.spec.md:2:1: error: § 1.1 Password is not " ++
        "covered: no test references it [uncovered-leaf]\n" ++ summary, text.written());
    var json: Writer.Allocating = .init(testing.allocator);
    defer json.deinit();
    try writeJson(&json.writer, only);
    try sandbox.expectContains(json.written(), "\"summary\":{\"errors\":1,\"warnings\":1,");
    try testing.expect(std.mem.find(u8, json.written(), "\"note\"") == null);
}

// specrail: verifies specs/cli/check.spec.md § 3.12 Errors only
test "check --errors-only prints only errors, and keeps the summary and the exit status" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.passing();
    // A planned leaf without a keyword: a warning, and a note.
    try s.write("specs/w.spec.md", "# § 1 Draft\n```toml\nstatus = \"planned\"\n```\nTBD.\n");
    const plain = try s.runAtRoot(&.{"check"});
    const quiet = try s.runAtRoot(&.{ "check", "--errors-only" });
    try testing.expectEqual(@as(u8, 0), plain.code);
    try testing.expectEqual(plain.code, quiet.code);
    const summary = "check: 0 errors, 1 warning; 1/1 done leaves covered; 1 planned, 0 in " ++
        "progress, 0 unverified\n";
    try testing.expectEqualStrings(summary, quiet.stdout);
    // The warning that --warnings-as-errors makes an error is printed, and
    // the note is not.
    const all_strict = try s.runAtRoot(&.{ "check", "--warnings-as-errors", "--json" });
    const flags = [_][]const u8{ "check", "--errors-only", "--warnings-as-errors", "--json" };
    const strict = try s.runAtRoot(&flags);
    try testing.expectEqual(@as(u8, 1), all_strict.code);
    try testing.expectEqual(all_strict.code, strict.code);
    try sandbox.expectContains(strict.stdout, "\"severity\":\"error\"," ++
        "\"code\":\"leaf-without-requirement\",\"message\":\"leaf § 1 Draft states no requirement");
    try testing.expect(std.mem.find(u8, strict.stdout, "\"note\"") == null);
    try sandbox.expectContains(strict.stdout, "\"summary\":{\"errors\":1,\"warnings\":0," ++
        "\"done_leaves\":1,\"covered_leaves\":1,\"planned_leaves\":1,");
    // So is the warning that warnings_as_errors lists, in text as in JSON,
    // and the exit status is still that of check without the flag.
    try s.write("specrail.toml", "spec_root = \"specs\"\n" ++
        "warnings_as_errors = [\"leaf-without-requirement\"]\n");
    const listed_all = try s.runAtRoot(&.{"check"});
    const listed = try s.runAtRoot(&.{ "check", "--errors-only" });
    try testing.expectEqual(@as(u8, 1), listed_all.code);
    try testing.expectEqual(listed_all.code, listed.code);
    try testing.expectEqualStrings("specs/w.spec.md:1:1: error: leaf § 1 Draft states no " ++
        "requirement; state it with a requirement keyword (MUST, SHOULD, MAY, ...) or move " ++
        "the text into context [leaf-without-requirement]\n" ++
        "check: 1 error, 0 warnings; 1/1 done leaves covered; 1 planned, 0 in progress, " ++
        "0 unverified\n", listed.stdout);
}

// specrail: verifies specs/cli/check.spec.md § 4.2 Warnings as errors
test "check --warnings-as-errors prints a warning as an error, counts it, and exits 1" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.passing();
    // A planned leaf without a keyword: a warning.
    try s.write("specs/w.spec.md", "# § 1 Draft\n```toml\nstatus = \"planned\"\n```\nTBD.\n");
    const normal = try s.runAtRoot(&.{"check"});
    try testing.expectEqual(@as(u8, 0), normal.code);
    try sandbox.expectContains(normal.stdout, "specs/w.spec.md:1:1: warning: leaf § 1 Draft " ++
        "states no requirement");
    try sandbox.expectContains(normal.stdout, "\ncheck: 0 errors, 1 warning;");
    const strict = try s.runAtRoot(&.{ "check", "--warnings-as-errors" });
    try testing.expectEqual(@as(u8, 1), strict.code);
    try sandbox.expectContains(strict.stdout, "specs/w.spec.md:1:1: error: leaf § 1 Draft " ++
        "states no requirement");
    try sandbox.expectContains(strict.stdout, "\ncheck: 1 error, 0 warnings;");
}

// specrail: verifies specs/cli/check.spec.md § 4.2 Warnings as errors
test "warnings can be reported as errors" {
    var c = try checkTest(
        &.{
            .{
                .path = "specs/w.spec.md",
                .content = "# § 1 Draft\n```toml\nstatus = \"planned\"\n```\nTBD.\n",
            },
        },
        &.{},
    );
    defer c.deinit();
    const normal = try c.report(null, false);
    try testing.expectEqual(@as(u32, 0), normal.stats.errors);
    try testing.expectEqual(@as(u32, 1), normal.stats.warnings);
    const strict = try c.report(null, true);
    try testing.expectEqual(@as(u32, 1), strict.stats.errors);
    try testing.expectEqual(@as(u32, 0), strict.stats.warnings);
    try testing.expectEqual(diag.Severity.err, strict.diagnostics[0].severity);
}

// specrail: verifies specs/cli/check.spec.md § 3.1 Diagnostic lines
test "check prints each diagnostic to stdout as a diagnostic line" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.passing();
    // A planned leaf without a keyword, and a done leaf without a test.
    try s.write("specs/w.spec.md", "# § 1 Draft\n```toml\nstatus = \"planned\"\n```\nTBD.\n");
    try s.write("specs/b.spec.md", "# § 1 Uncovered\n\nIt MUST be reported.\n");
    const o = try s.runAtRoot(&.{"check"});
    // Each is <path>:<line>:<column>: <severity>: <message>, and the
    // summary line comes last.
    try testing.expectEqualStrings(
        "specs/b.spec.md:1:1: error: § 1 Uncovered is not covered: no test references it " ++
            "[uncovered-leaf]\n" ++
            "specs/w.spec.md:1:1: warning: leaf § 1 Draft states no requirement; state it " ++
            "with a requirement keyword (MUST, SHOULD, MAY, ...) or move the text into " ++
            "context [leaf-without-requirement]\n" ++
            "specs/w.spec.md:1:1: note: § 1 Draft is planned\n" ++
            "check: 1 error, 1 warning; 1/2 done leaves covered; 1 planned, 0 in progress, " ++
            "0 unverified\n",
        o.stdout,
    );
    try testing.expectEqualStrings("", o.stderr);
}

// specrail: verifies specs/cli/check.spec.md § 4.1 Pass and fail
test "check exits 0 without errors, whatever warnings and notes it prints, and 1 with one" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.passing();
    // The clock reads 2026-11-17T00:00:00Z: the draft is overdue, and its
    // claim has expired.
    try s.write("specs/w.spec.md",
        \\# § 1 Draft
        \\```toml
        \\status         = "planned"
        \\due            = 2026-11-01
        \\assigned       = "agent-7"
        \\assigned-until = 2026-11-16T00:00:00Z
        \\```
        \\TBD.
        \\
    );
    const ok = try s.runAtRoot(&.{"check"});
    try testing.expectEqual(@as(u8, 0), ok.code);
    try sandbox.expectContains(ok.stdout, "warning: leaf § 1 Draft states no requirement");
    try sandbox.expectContains(ok.stdout, "note: § 1 Draft is planned; due 2026-11-01, overdue");
    try sandbox.expectContains(ok.stdout, "note: the claim on § 1 Draft by agent-7 expired");
    try sandbox.expectContains(ok.stdout, "\ncheck: 0 errors, 1 warning;");
    try s.write("specs/b.spec.md", "# § 1 Uncovered\n\nIt MUST be reported.\n");
    const failing = try s.runAtRoot(&.{"check"});
    try testing.expectEqual(@as(u8, 1), failing.code);
    try sandbox.expectContains(failing.stdout, "\ncheck: 1 error, 1 warning;");
}

// ---------------------------------------------------------------- fuzz tests

const fuzzing = @import("../testing/fuzzing.zig");

/// The line `number`, counted from 1, of `content`; null past the end.
fn lineOf(content: []const u8, number: u32) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, content, '\n');
    var n: u32 = 1;
    while (lines.next()) |l| : (n += 1) {
        if (n == number) return std.mem.trimEnd(u8, l, "\r");
    }
    return null;
}

/// Every diagnostic names a file check was given, and a line and column in
/// that file, whatever the files hold.
fn positionsInside(_: void, smith: *testing.Smith) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [400]u8 = undefined;
    const raw = fuzzing.bytes(smith, &buf);
    // Mostly a spec file; sometimes any bytes.
    const first = if (smith.boolWeighted(3, 1)) raw else try fuzzing.specText(smith, arena);
    const specs = [_]project.SourceFile{
        .{ .path = fuzzing.spec_paths[0], .content = first },
        .{ .path = fuzzing.spec_paths[1], .content = try fuzzing.specText(smith, arena) },
    };
    // A test of no platform, of one, or of two at once.
    const paths = [_][]const u8{ "src/t.zig", "ios/t.zig", "shared/t.zig" };
    const sources = [_]project.SourceFile{
        .{ .path = fuzzing.pick(smith, &paths), .content = try fuzzing.sourceText(smith, arena) },
    };
    const declared: []const config.Platform = if (smith.value(bool)) &fuzzing.platforms else &.{};
    // Sometimes with the judge, and the bytes as its verdicts.
    const judged = smith.value(bool);
    const recorded: verdicts_file.Verdicts = switch (try verdicts_file.parse(arena, raw)) {
        .ok => |v| v,
        .newer => .{},
    };
    const input: Input = .{
        .spec_files = &specs,
        .source_files = &sources,
        .platforms = declared,
        .judge = if (judged) .{ .provider = .gemini, .model = "gemini-decision-1" } else null,
        .verdicts = recorded,
    };
    const analysis = try analyze(arena, input, test_now);
    // Counting and writing the cells must hold up too.
    var discard: Writer.Discarding = .init(&.{});
    const promotion: diag.Promotion = .{
        .all = smith.value(bool),
        .codes = if (smith.value(bool)) &diag.Code.warnings else &.{},
    };
    try writeJson(&discard.writer, try finish(arena, analysis, null, promotion));
    const verdicts_text: project.SourceFile = .{ .path = verdicts_file.file_name, .content = raw };
    try expectInside(analysis, &(specs ++ sources ++ .{verdicts_text}));
    try judgedInside(arena, analysis, &specs, sources[0].content, raw);
}

/// Every diagnostic names one of `files`, and a line and column in it.
fn expectInside(analysis: Analysis, files: []const project.SourceFile) !void {
    for (analysis.diagnostics.items) |d| {
        const content = for (files) |f| {
            if (std.mem.eql(u8, f.path, d.path)) break f.content;
        } else return error.TestUnexpectedResult;
        const l = lineOf(content, d.line) orelse return error.TestUnexpectedResult;
        try testing.expect(d.line >= 1);
        try testing.expect(d.column >= 1);
        try testing.expect(d.column <= l.len + 1);
    }
}

/// What the judge reads points inside the files too: each requirement is at
/// its keyword, the test below each reference group is lines of its file,
/// and any text reads as a verdicts file. `content` is the file the groups
/// are in, and `raw` is any bytes.
fn judgedInside(
    arena: std.mem.Allocator,
    analysis: Analysis,
    specs: []const project.SourceFile,
    content: []const u8,
    raw: []const u8,
) !void {
    // Each requirement the judge asks about is at its keyword, where check
    // points at one in doubt, and its sentence holds the keyword.
    for (analysis.specs, specs) |*sf, f| {
        sections: for (sf.sections, 0..) |s, i| {
            if (!s.is_leaf) continue :sections;
            for (try spec.requirements(arena, sf, i)) |q| {
                const l = lineOf(f.content, q.line) orelse return error.TestUnexpectedResult;
                try testing.expect(q.column >= 1 and q.column - 1 + q.word.len <= l.len);
                try testing.expectEqualStrings(q.word, l[q.column - 1 ..][0..q.word.len]);
                try testing.expect(q.offset + q.word.len <= q.sentence.len);
                try testing.expectEqualStrings(q.word, q.sentence[q.offset..][0..q.word.len]);
                // Its clause is a part of the sentence that holds the keyword
                // too, at the same place.
                try testing.expect(q.clause_offset + q.word.len <= q.clause.len);
                try testing.expectEqualStrings(q.word, q.clause[q.clause_offset..][0..q.word.len]);
                const in_sentence = @intFromPtr(q.clause.ptr) - @intFromPtr(q.sentence.ptr);
                try testing.expect(@intFromPtr(q.clause.ptr) >= @intFromPtr(q.sentence.ptr));
                try testing.expect(in_sentence + q.clause.len <= q.sentence.len);
                try testing.expectEqual(q.offset, in_sentence + q.clause_offset);
            }
        }
    }
    // Any text reads as a verdicts file, or names a newer format, and each
    // error in it is at one of its lines.
    switch (try verdicts_file.parse(arena, raw)) {
        .newer => {},
        .ok => |v| for (v.diagnostics) |d| {
            try testing.expect(lineOf(raw, d.line) != null);
        },
    }
    // The test the judge is shown below each reference group is lines of its
    // file after the group, in order, with no reference or citation among
    // them.
    for (analysis.groups) |g| {
        const last = g.line + g.size - 1;
        const t = try judge_command.testLines(arena, g.path, content, last);
        try testing.expect(t.first > last);
        var n: u32 = t.first;
        for (t.lines) |l| {
            try testing.expect(refs.scanLine(l) == null);
            while (lineOf(content, n)) |in_file| : (n += 1) {
                if (std.mem.eql(u8, in_file, l)) break;
            } else return error.TestUnexpectedResult;
            n += 1;
        }
    }
}

test "fuzz: check takes any files, and points inside them" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const corpus = try fuzzing.seeds(arena_state.allocator(), &.{});
    try testing.fuzz({}, positionsInside, .{ .corpus = corpus });
}

// ---------------------------------------------------------------- naughty strings

const blns = @import("../testing/blns.zig");
const rewrite = @import("../spec/rewrite.zig");

/// Checks `specs` and `sources`, and holds check to what it promises whatever
/// they hold: each diagnostic is at a line and column of one of them, the
/// text report has a line for each and the summary line, and the JSON report
/// parses, with the same paths and messages in the same order.
fn checkAnyText(
    arena: Allocator,
    specs: []const project.SourceFile,
    sources: []const project.SourceFile,
) !Report {
    const input: Input = .{ .spec_files = specs, .source_files = sources };
    const analysis = try analyze(arena, input, test_now);
    try expectInside(analysis, try std.mem.concat(arena, project.SourceFile, &.{ specs, sources }));
    const report = try finish(arena, analysis, null, .{});
    var text: Writer.Allocating = .init(arena);
    const color = false;
    try writeText(&text.writer, report, color);
    try testing.expectEqual(report.diagnostics.len + 1, std.mem.count(u8, text.written(), "\n"));
    var json: Writer.Allocating = .init(arena);
    try writeJson(&json.writer, report);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, json.written(), .{});
    const written = parsed.object.get("diagnostics").?.array.items;
    try testing.expectEqual(report.diagnostics.len, written.len);
    for (report.diagnostics, written) |d, w| {
        try testing.expectEqualStrings(d.path, w.object.get("path").?.string);
        try testing.expectEqualStrings(d.message, w.object.get("message").?.string);
    }
    return report;
}

/// Where a naughty string goes in a spec file and its test.
const Place = enum {
    /// The assignee of an expired claim on the leaf, whom check names, and
    /// the value of an extension key.
    metadata,
    /// A line of the leaf's prose, before its requirement.
    prose,
    /// The leaf's title, which a diagnostic shows for a stale reference.
    stale,
    /// A line of the test file, before its reference.
    test_line,
    /// The leaf's title, which a reference closed as a block comment names.
    title,
};

/// The spec file and the test file with `s` in `place`.
fn placed(arena: Allocator, place: Place, s: []const u8) !struct { []const u8, []const u8 } {
    const leaf = "# § 1 One\n\nIt MUST work.\n";
    const reference = "// specrail: verifies specs/a.spec.md § 1 One\n";
    const titled = try std.mem.concat(arena, u8, &.{ "# § 1 ", s, "\n\nIt MUST work.\n" });
    return switch (place) {
        .title => .{ titled, try std.mem.concat(arena, u8, &.{
            "/* specrail: verifies specs/a.spec.md § 1 ",
            s,
            " */\n",
        }) },
        .prose => .{
            try std.mem.concat(arena, u8, &.{ "# § 1 One\n\n", s, "\nIt MUST work.\n" }),
            reference,
        },
        .metadata => .{ try std.mem.concat(arena, u8, &.{
            "# § 1 One\n\n```toml\nassigned = ",
            try rewrite.basicString(arena, s),
            "\nassigned-until = 2000-01-01T00:00:00Z\nx-owner = ",
            try rewrite.basicString(arena, s),
            "\n```\n\nIt MUST work.\n",
        }), reference },
        .test_line => .{ leaf, try std.mem.concat(arena, u8, &.{ s, "\n", reference }) },
        .stale => .{ titled, reference },
    };
}

/// What check makes of `s` in `place`: a title it accepts can be named, and
/// shown; a title it does not is an error; and wherever else `s` is, the
/// leaf is covered, and an assignee named.
/// Whether `d` is one of the errors that links.spec.md asks for of a
/// heading or a link: what a naughty string may make of a title, or of a
/// line of prose.
fn aboutLinks(d: diag.Diagnostic) bool {
    const starts = [_][]const u8{
        "this heading ",          "malformed link",  "a link into a spec",
        "section number outside", "spec file path ", "dangling link",
        "stale link",             "link target",     "link has no target",
        "a link to a section of",
    };
    for (starts) |prefix| {
        if (std.mem.startsWith(u8, d.message, prefix)) return true;
    }
    return false;
}

/// How many of the errors of `report` are not about links or headings.
fn otherErrors(report: Report) u32 {
    var n: u32 = 0;
    for (report.diagnostics) |d| {
        if (d.severity == .err and !aboutLinks(d)) n += 1;
    }
    return n;
}

fn expectPlaced(report: Report, place: Place, s: []const u8) !void {
    // A heading's title ends with its line.
    const first_line = s[0 .. std.mem.findScalar(u8, s, '\n') orelse s.len];
    const title = std.mem.trim(u8, first_line, " \t\r");
    // A string may make a heading's anchor unknowable, or a line of prose
    // name a section outside a link, which links.spec.md reports; nothing
    // else is an error.
    const covered = otherErrors(report) == 0 and report.stats.covered_leaves == 1;
    switch (place) {
        .title => try testing.expect(if (title.len == 0) report.stats.errors > 0 else covered),
        .prose, .test_line => try testing.expect(covered),
        .metadata => {
            try testing.expect(covered);
            for (report.diagnostics) |d| {
                if (std.mem.find(u8, d.message, s) != null) break;
            } else return error.TestUnexpectedResult;
        },
        .stale => if (title.len > 0 and !std.mem.eql(u8, title, "One")) {
            // The reference is stale, and so the leaf is not covered.
            try testing.expectEqual(@as(u32, 2), otherErrors(report));
            for (report.diagnostics) |d| {
                if (std.mem.find(u8, d.message, title) != null) break;
            } else return error.TestUnexpectedResult;
        },
    }
}

test "naughty strings: check reads any in a title, prose, metadata or a test, a line each" {
    var list_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer list_arena.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for (try blns.all(list_arena.allocator())) |s| {
        for (std.enums.values(Place)) |place| {
            _ = arena_state.reset(.retain_capacity);
            const arena = arena_state.allocator();
            errdefer std.debug.print("{s}: \"{f}\"\n", .{ @tagName(place), std.zig.fmtString(s) });
            const spec_text, const test_text = try placed(arena, place, s);
            const specs = [_]project.SourceFile{
                .{ .path = "specs/a.spec.md", .content = spec_text },
            };
            const sources = [_]project.SourceFile{.{ .path = "src/t.zig", .content = test_text }};
            try expectPlaced(try checkAnyText(arena, &specs, &sources), place, s);
        }
    }
}

/// Whether a test may name a spec file after `name` in a sandbox: it must
/// stay one file name, inside the directory it is written in, and so hold no
/// separator, nor the `:` that names a stream of another file on Windows.
/// At 120 bytes at most, it leaves room for the sandbox's own path within
/// the 260 characters Windows allows a path.
fn safeFileName(name: []const u8) bool {
    if (name.len == 0 or name.len > 120) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    return std.mem.findAny(u8, name, "/\\:\x00") == null;
}

/// The spec files git lists in the sandbox under `dir`.
fn listedUnder(s: *sandbox.Sandbox, arena: Allocator, dir: []const u8) ![]const []const u8 {
    const raw = try s.gitRaw(&.{ "git", "ls-files", "-z", "--others", "--exclude-standard", dir });
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(arena);
    var it = std.mem.splitScalar(u8, raw, 0);
    while (it.next()) |p| {
        if (std.mem.endsWith(u8, p, ".spec.md")) try out.append(arena, p);
    }
    return out.toOwnedSlice(arena);
}

// A file system refuses some names, and takes others for names it already
// holds, ignoring case or Unicode normalization, so the spec files are the
// ones git lists. A line break would split a reference over two lines, so
// no reference names those spec files.
test "naughty strings: check finds spec files named after any, and their tests" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    for (try blns.all(arena)) |name| {
        if (!safeFileName(name)) continue;
        const path = try std.mem.concat(arena, u8, &.{ "specs/n/", name, ".spec.md" });
        s.write(path, "# § 1 One\n\nIt MUST work.\n") catch continue;
    }
    const listed = try listedUnder(&s, arena, "specs/n");
    var tests: std.ArrayList(u8) = .empty;
    var nameable: i64 = 0;
    for (listed) |path| {
        if (std.mem.findAny(u8, path, "\r\n") != null) continue;
        const form = try std.mem.concat(arena, u8, &.{ path, " § 1 One" });
        const named = switch (refs.parseForm(form, .required)) {
            .ok => |f| f.path,
            .err => "",
        };
        try testing.expectEqualStrings(path, named);
        nameable += 1;
        try tests.print(arena, "/* specrail: verifies {s} § 1 One */\n", .{path});
    }
    try s.write("src/t.zig", tests.items);
    const o = try s.runAtRoot(&.{ "check", "--json" });
    const report = try std.json.parseFromSliceLeaky(std.json.Value, arena, o.stdout, .{});
    const summary = report.object.get("summary").?.object;
    const found: i64 = @intCast(listed.len);
    try testing.expectEqual(found, summary.get("done_leaves").?.integer);
    try testing.expectEqual(nameable, summary.get("covered_leaves").?.integer);
    try testing.expectEqual(found - nameable, summary.get("errors").?.integer);
    // Every file system tried holds more than 150 of the names.
    try testing.expect(nameable > 150);
    // The text report has a line for each diagnostic, and the summary line.
    const diagnostics = report.object.get("diagnostics").?.array.items.len;
    const text = try s.runAtRoot(&.{"check"});
    try testing.expectEqual(diagnostics + 1, std.mem.count(u8, text.stdout, "\n"));
}

/// A spec file of links, beside `linked_b`, with a line for each case the
/// tests of links.spec.md look at, numbered in its comments.
const linking_a: project.SourceFile = .{ .path = "specs/a.spec.md", .content =
    \\Context, with [specs/b.spec.md](b.spec.md) and [§ 1 One](#-1-one).
    \\
    \\---
    \\
    \\# § 1 One
    \\
    \\## § 1.1 Leaf
    \\
    \\It MUST hold, as [specs/b.spec.md § 1 Bee](b.spec.md#-1-bee) says.
    \\
    \\Line 11: [§ 1](#-1), and [see § 1 below](#x).
    \\Line 12: [the other spec](b.spec.md), [above](#-1-one), [RFC § 1 X](https://x.y/z).
    \\Line 13: as § 1.1 says, `§ 2` does not, nor `specs/b.spec.md`.
    \\Line 14: see specs/b.spec.md, and (specs/b.spec.md); xspecs/b.spec.md is no path.
    \\Line 15: [§ 1.1 Wrong](#-11-leaf), [§ 9 Nothing](#x), [specs/b.spec.md § 2 Wasp](b.spec.md#-2-wasp).
    \\Line 16: [§ 1 One](#-1-one), the parent, and [§ 2 Later](#-2-later), planned.
    \\Line 17: [specs/a.spec.md § 1 One](#-1-one), with its own path.
    \\Line 18: [specs/nope.spec.md](nope.spec.md), [specs\b.spec.md](b.spec.md).
    \\Line 19: [§ 1.1 Leaf](#wrong), [§ 1 One], [specs/b.spec.md](wrong.md).
    \\
    \\# § 2 Later
    \\```toml
    \\status = "planned"
    \\```
    \\
    \\It MUST come later.
    \\
};

const linked_b: project.SourceFile = .{ .path = "specs/b.spec.md", .content =
    \\# § 1 Bee
    \\
    \\It MUST buzz.
    \\
};

fn linkCheck() !Checked {
    return checkTest(&.{ linking_a, linked_b }, &.{});
}

/// A spec file with a reason for each case that the tests of links.spec.md
/// § 9 look at, beside `linked_b`.
const reasons_a: project.SourceFile = .{ .path = "specs/a.spec.md", .content =
    \\# § 1 One
    \\
    \\## § 1.1 Right
    \\```toml
    \\unjudged = "as [§ 1 One], [specs/b.spec.md § 1 Bee], [specs/b.spec.md] and `§ 4` say"
    \\```
    \\It MUST hold.
    \\## § 1.2 Naked
    \\```toml
    \\unjudged = "\"as\" § 1.1 says, `specs/b.spec.md` too, and specs/b.spec.md"
    \\```
    \\It MUST hold.
    \\## § 1.3 Drifted
    \\```toml
    \\unjudged = "[§ 1.1 Wrong], [§ 9 Nothing], [specs/b.spec.md § 2 Wasp], [specs/nope.spec.md]"
    \\```
    \\It MUST hold.
    \\## § 1.4 Miswritten
    \\```toml
    \\unjudged = "[§ 1], [above](#-1-one), [specs/a.spec.md § 1 One]"
    \\```
    \\It MUST hold.
    \\## § 1.5 Targeted
    \\```toml
    \\unjudged = "[§ 1 One](#-1-one), [specs/b.spec.md](b.spec.md), [RFC § 1 X](https://x.y/z)"
    \\```
    \\It MUST hold.
    \\
};

fn reasonCheck() !Checked {
    return checkTest(&.{ reasons_a, linked_b }, &.{});
}

/// The columns of the diagnostics on line `line` of `reasons_a` whose
/// message starts with `start`.
fn reasonColumns(c: *Checked, line: u32, start: []const u8) ![]const u32 {
    const arena = c.arena.allocator();
    var out: std.ArrayList(u32) = .empty;
    errdefer out.deinit(arena);
    for (c.analysis.diagnostics.items) |d| {
        if (!std.mem.eql(u8, d.path, reasons_a.path) or d.line != line) continue;
        if (std.mem.startsWith(u8, d.message, start)) try out.append(arena, d.column);
    }
    return out.toOwnedSlice(arena);
}

// specrail: verifies specs/format/links.spec.md § 9.2 Names outside links in reasons
test "a section number or a spec file's path outside a link in a reason is an error" {
    var c = try reasonCheck();
    defer c.deinit();
    const a = "specs/a.spec.md";
    const naked = "section number outside a link: name the section with a link, [§ 1.1 Right]";
    try c.expect(a, 10, .err, naked);
    try c.expect(a, 10, .err, "spec file path in a code span: name the file with a link");
    try c.expect(a, 10, .err, "spec file path outside a link: name the file with a link");
    // Each is reported where the line has it, past the escapes before it.
    const line = std.mem.trimEnd(u8, sourceLine(reasons_a.content, 10), "\n");
    const number = try reasonColumns(&c, 10, "section number");
    try testing.expectEqualSlices(u32, &.{columnAt(line, "§ 1.1")}, number);
    const span = try reasonColumns(&c, 10, "spec file path in");
    try testing.expectEqualSlices(u32, &.{columnAt(line, "`specs/b")}, span);
    const bare = try reasonColumns(&c, 10, "spec file path outside");
    try testing.expectEqualSlices(u32, &.{columnAt(line, "specs/b.spec.md\"")}, bare);
    // Names in links, and a number in a code span, are right.
    try expectNothingAt(&c, a, 5, "");
}

/// Line `number`, counted from 1, of `content`.
fn sourceLine(content: []const u8, number: usize) []const u8 {
    var it = std.mem.splitScalar(u8, content, '\n');
    for (1..number) |_| _ = it.next();
    return it.next().?;
}

/// The 1-based column where `needle` starts in `line`.
fn columnAt(line: []const u8, needle: []const u8) u32 {
    return @intCast(std.mem.find(u8, line, needle).? + 1);
}

// specrail: verifies specs/format/links.spec.md § 9.3 Drifted links in reasons
test "a link in a reason that is stale or dangling is an error" {
    var c = try reasonCheck();
    defer c.deinit();
    const a = "specs/a.spec.md";
    try c.expect(a, 15, .err, "stale link to § 1.1 Wrong: specs/a.spec.md now has § 1.1 Right");
    try c.expect(a, 15, .err, "dangling link to § 9 Nothing: specs/a.spec.md has no § 9");
    try c.expect(a, 15, .err, "dangling link to § 2 Wasp: specs/b.spec.md has no § 2");
    try c.expect(a, 15, .err, "dangling link: there is no spec file specs/nope.spec.md");
    // A link that names its section or its file exactly is right.
    try expectNothingAt(&c, a, 5, "");
}

// specrail: verifies specs/format/links.spec.md § 9.4 Miswritten links in reasons
test "a link in a reason is malformed, or gives its own path, as one in prose does" {
    var c = try reasonCheck();
    defer c.deinit();
    const a = "specs/a.spec.md";
    try c.expect(a, 20, .err, "malformed link: expected a section title after the number");
    try c.expect(a, 20, .err, "a link into a spec names what it points at");
    try c.expect(a, 20, .err, "a link to a section of its own file leaves out the path");
    try testing.expectEqual(@as(usize, 1), (try reasonColumns(&c, 20, "malformed link")).len);
    try testing.expectEqual(@as(usize, 1), (try reasonColumns(&c, 20, "a link into")).len);
    try testing.expectEqual(@as(usize, 1), (try reasonColumns(&c, 20, "a link to a")).len);
}

// specrail: verifies specs/format/links.spec.md § 9.5 Targets in reasons
test "a section link or file link in a reason with a target is an error, which fmt fixes" {
    var c = try reasonCheck();
    defer c.deinit();
    const a = "specs/a.spec.md";
    const says = "a link in a reason takes no target, as its block is shown as code: " ++
        "run specrail fmt";
    try c.expect(a, 25, .err, says);
    // The section link and the file link, though each target would be right
    // in prose; not the link out of the project.
    const line = sourceLine(reasons_a.content, 25);
    const want = [_]u32{ columnAt(line, "[§ 1 One]"), columnAt(line, "[specs/b") };
    try testing.expectEqualSlices(u32, &want, try reasonColumns(&c, 25, "a link in a reason"));
    // Without a target, there is nothing to report.
    try expectNothingAt(&c, a, 5, "target");
}

/// Where `c` has errors in the spec file at `path` that say `says`, each as
/// `line:column`, in order.
fn errorsSaying(c: *Checked, path: []const u8, says: []const u8) ![]const u8 {
    const arena = c.arena.allocator();
    var places: std.ArrayList([]const u8) = .empty;
    errdefer places.deinit(arena);
    for (c.analysis.diagnostics.items) |d| {
        const here = d.severity == .err and std.mem.eql(u8, d.path, path);
        if (!here or std.mem.find(u8, d.message, says) == null) continue;
        try places.append(arena, try arena.print("{d}:{d}", .{ d.line, d.column }));
    }
    return std.mem.join(arena, " ", places.items);
}

// specrail: verifies specs/format/links.spec.md § 1.6 Malformed section links
test "a link that starts to name a section, but does not, is malformed" {
    var c = try linkCheck();
    defer c.deinit();
    const says = "a section link gives the section's number and title";
    const missing = "malformed link: expected a section title after the number; ";
    try c.expect("specs/a.spec.md", 11, .err, missing ++ says);
}

// specrail: verifies specs/format/links.spec.md § 1.6 Malformed section links
test "a link's text that starts with a section's number, or holds one, gives its title too" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { malformed: bool = true, text: []const u8 };
    const cases = [_]Case{
        .{ .text = "§ 1" },
        .{ .text = "% 1" },
        .{ .text = "§ 1st One" },
        .{ .text = "§ 1.0 One" },
        .{ .text = "see § 1" },
        .{ .text = "see % 1" },
        .{ .text = "§  1" },
        .{ .text = "§\t1" },
        .{ .text = "specs/a.spec.md § 1" },
        // A section link, and texts without a blank before the section sign
        // or a digit after it.
        .{ .malformed = false, .text = "§ 1 One" },
        .{ .malformed = false, .text = "see§ 1 below" },
        .{ .malformed = false, .text = "see § One" },
    };
    for (cases) |case| {
        // With a target and without one.
        for ([_][]const u8{ "(x)", "" }) |target| {
            const content = "# § 1 One\n\nIt MUST hold, as [{s}]{s} says.\n";
            var c = try checkTest(&.{.{
                .path = "specs/a.spec.md",
                .content = try arena.print(content, .{ case.text, target }),
            }}, &.{});
            defer c.deinit();
            errdefer std.debug.print("[{s}]{s}\n", .{ case.text, target });
            if (case.malformed) {
                try c.expect("specs/a.spec.md", 3, .err, "malformed link: ");
                try c.expect("specs/a.spec.md", 3, .err, "; a section link gives the section's " ++
                    "number and title, as [§ 1.2 Title]");
            } else try expectNothingAt(&c, "specs/a.spec.md", 3, "malformed link");
        }
    }
}

// specrail: verifies specs/format/links.spec.md § 1.7 Other links into specs
test "a link into a spec whose text names neither a section nor a file is an error" {
    var c = try linkCheck();
    defer c.deinit();
    const says = "a link into a spec names what it points at";
    var n: usize = 0;
    for (c.analysis.diagnostics.items) |d| {
        if (d.line == 12 and std.mem.startsWith(u8, d.message, says)) n += 1;
    }
    // The file's path and the fragment alone are; the external link is not.
    try testing.expectEqual(@as(usize, 2), n);
}

// specrail: verifies specs/format/links.spec.md § 1.7 Other links into specs
test "a link's target leads into a spec by a fragment, or a path from its file's directory" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const b: project.SourceFile = .{
        .path = "specs/b.spec.md",
        .content = "# § 1 Bee\n\nIt MUST buzz.\n",
    };
    const Case = struct { into: bool = true, target: []const u8, text: []const u8 = "the rules" };
    const cases = [_]Case{
        .{ .target = "#-1-one" },
        .{ .target = "#nowhere" },
        .{ .target = "../b.spec.md" },
        .{ .target = "../b.spec.md#-1-bee" },
        .{ .target = "a.spec.md" },
        .{ .target = "../auth/a.spec.md#nowhere" },
        // Read from specs/auth/, these name no spec file.
        .{ .into = false, .target = "b.spec.md" },
        .{ .into = false, .target = "specs/b.spec.md#-1-bee" },
        .{ .into = false, .target = "../b.md" },
        // The text names what these point at.
        .{ .into = false, .target = "#-1-one", .text = "§ 1 One" },
        .{ .into = false, .target = "../b.spec.md", .text = "specs/b.spec.md" },
    };
    for (cases) |case| {
        const content = "# § 1 One\n\nIt MUST hold, as [{s}]({s}) say.\n";
        const a: project.SourceFile = .{
            .path = "specs/auth/a.spec.md",
            .content = try arena.print(content, .{ case.text, case.target }),
        };
        var c = try checkTest(&.{ a, b }, &.{});
        defer c.deinit();
        errdefer std.debug.print("[{s}]({s})\n", .{ case.text, case.target });
        if (case.into) {
            try c.expect(a.path, 3, .err, "a link into a spec names what it points at: write " ++
                "the section, as [§ 1.2 Title], or the spec file's path as its text");
        } else try expectNothingAt(&c, a.path, 3, "");
    }
}

// specrail: verifies specs/format/links.spec.md § 1.1 Link text
test "a code span that runs over the end of a line hides the links in it, on either line" {
    const Case = struct { text: []const u8, links: []const u8 };
    const cases = [_]Case{
        .{ .text = "as `code\nand [§ 1 One] end` say", .links = "" },
        .{ .text = "as `code [§ 1 One]\nand end` say", .links = "" },
        .{ .text = "as ``code\nand ` [§ 1 One]\nend`` say", .links = "" },
        // What is outside the span is a link, on the same lines.
        .{ .text = "as [§ 1 One] `code\nend` [§ 1 One] say", .links = "3:18 4:6" },
        // These backticks pair with none in the same paragraph.
        .{ .text = "as ` code\nand [§ 1 One] say", .links = "4:5" },
        .{ .text = "as ` code\n\nand [§ 1 One] ` say", .links = "5:5" },
        .{ .text = "as ` code\n- and [§ 1 One] ` say", .links = "4:7" },
        .{ .text = "as \\`code\nand [§ 1 One] end` say", .links = "4:5" },
        .{ .text = "as:\n\n| a ` b | c |\n| --- | --- |\n| [§ 1 One] | ` |", .links = "7:3" },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.text});
        const form = "# § 1 One\n\nIt MUST hold, {s}.\n";
        const content = try testing.allocator.print(form, .{case.text});
        defer testing.allocator.free(content);
        var c = try checkTest(&.{.{ .path = "specs/a.spec.md", .content = content }}, &.{});
        defer c.deinit();
        // A link that check finds needs a target, and has none.
        const found = try errorsSaying(&c, "specs/a.spec.md", "link has no target");
        try testing.expectEqualStrings(case.links, found);
    }
}

// specrail: verifies specs/format/links.spec.md § 1.1 Link text
test "a code span runs over the end of a line where the project's flavor reads a paragraph" {
    // `<!a` is text of the paragraph to GitHub. To GitLab it opens an HTML
    // block, where no code span runs from one line to the next.
    const file: project.SourceFile = .{
        .path = "specs/a.spec.md",
        .content = "# § 1 One\n\nIt MUST hold.\n<!a\nas `code\nand [§ 1 One] end` say\n",
    };
    var hub = try checkFlavored(&.{file}, &.{}, .github);
    defer hub.deinit();
    try testing.expectEqualStrings("", try errorsSaying(&hub, file.path, "link has no target"));
    var lab = try checkFlavored(&.{file}, &.{}, .gitlab);
    defer lab.deinit();
    try testing.expectEqualStrings("6:5", try errorsSaying(&lab, file.path, "link has no target"));
}

// specrail: verifies specs/format/links.spec.md § 2.1 Section numbers
test "a code span that runs over the end of a line holds no section number or path" {
    var c = try checkTest(&.{.{ .path = "specs/a.spec.md", .content =
        \\# § 1 One
        \\
        \\It MUST hold, as `one
        \\§ 1 and specs/a.spec.md two` say, and § 1 too,
        \\and specs/a.spec.md.
        \\
    }}, &.{});
    defer c.deinit();
    const path = "specs/a.spec.md";
    try testing.expectEqualStrings("4:40", try errorsSaying(&c, path, "section number outside"));
    try testing.expectEqualStrings("5:5", try errorsSaying(&c, path, "spec file path outside"));
}

// specrail: verifies specs/format/links.spec.md § 2.1 Section numbers
test "a section number in a link's target is no section number outside a link" {
    var c = try checkTest(&.{.{ .path = "specs/a.spec.md", .content =
        \\# § 1 One
        \\
        \\It MUST hold, as [the notes](notes § 1) say.
        \\
    }}, &.{});
    defer c.deinit();
    try expectNothingAt(&c, "specs/a.spec.md", 3, "section number outside");
}

// specrail: verifies specs/format/links.spec.md § 2.3 Bare paths
test "a spec file's path in a link's target is no path outside a link" {
    var c = try checkTest(&.{
        .{ .path = "specs/a.spec.md", .content =
        \\# § 1 One
        \\
        \\It MUST hold, as [the other spec](specs/b.spec.md) says.
        \\
        },
        .{ .path = "specs/b.spec.md", .content = "# § 1 Bee\n\nIt MUST buzz.\n" },
    }, &.{});
    defer c.deinit();
    try expectNothingAt(&c, "specs/a.spec.md", 3, "spec file path outside");
}

// specrail: verifies specs/format/links.spec.md § 4.5 Checked targets
test "a link to a section whose anchor cannot be known needs no target" {
    var c = try checkTest(&.{.{ .path = "specs/a.spec.md", .content =
        \\# § 1 One
        \\
        \\It MUST hold, as [§ 2 Two] says.
        \\
        \\<script src="x">
        \\
        \\# § 2 Two
        \\
        \\It MUST too.
        \\
    }}, &.{});
    defer c.deinit();
    try c.expect("specs/a.spec.md", 7, .err, "this heading is inside the HTML block");
    try expectNothingAt(&c, "specs/a.spec.md", 3, "target");
}

// specrail: verifies specs/format/links.spec.md § 1.8 External links
test "check takes no link to an absolute URI for a section or file link, whatever its text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // What check says of each text when its target is no URI.
    const Case = struct { otherwise: []const u8, text: []const u8 };
    const cases = [_]Case{
        .{ .text = "§ 9 Gone", .otherwise = "dangling link to § 9 Gone" },
        .{ .text = "§ 1 One", .otherwise = "link target (z) should be (#-1-one)" },
        .{ .text = "specs/gone.spec.md", .otherwise = "dangling link: there is no spec file" },
        .{ .text = "§ 1", .otherwise = "malformed link" },
        .{ .text = "RFC 9110 § 1 Intro", .otherwise = "dangling link: there is no spec file" },
    };
    const content = "# § 1 One\n\nIt MUST hold, as [{s}]({s}) says.\n";
    const path = "specs/a.spec.md";
    for (cases) |case| {
        errdefer std.debug.print("text: {s}\n", .{case.text});
        for ([_][]const u8{ "https://x.y/z#1", "mailto:z@x.y", "urn:z", "a+b-c.1:z" }) |uri| {
            const external = try arena.print(content, .{ case.text, uri });
            var c = try checkTest(&.{.{ .path = path, .content = external }}, &.{});
            defer c.deinit();
            try expectNothingAt(&c, path, 3, "");
        }
        const internal = try arena.print(content, .{ case.text, "z" });
        var c = try checkTest(&.{.{ .path = path, .content = internal }}, &.{});
        defer c.deinit();
        try c.expect(path, 3, .err, case.otherwise);
    }
    // Read as a path, the URI urn:b.spec.md would name a spec file.
    const a = try arena.print(content, .{ "the other spec", "urn:b.spec.md" });
    var c = try checkTest(&.{
        .{ .path = path, .content = a },
        .{ .path = "specs/urn:b.spec.md", .content = "# § 1 Bee\n\nIt MUST buzz.\n" },
    }, &.{});
    defer c.deinit();
    try expectNothingAt(&c, path, 3, "");
}

// specrail: verifies specs/format/links.spec.md § 2.1 Section numbers
test "a section number outside a link and a code span is an error, suggesting the link" {
    var c = try linkCheck();
    defer c.deinit();
    try c.expect("specs/a.spec.md", 13, .err, "section number outside a link: name the section " ++
        "with a link, [§ 1.1 Leaf]");
    var n: usize = 0;
    for (c.analysis.diagnostics.items) |d| {
        if (d.line == 13 and std.mem.startsWith(u8, d.message, "section number")) n += 1;
    }
    try testing.expectEqual(@as(usize, 1), n);
}

// specrail: verifies specs/format/links.spec.md § 2.1 Section numbers
test "each section number in prose is an error, but for code, headings, citations and links" {
    var c = try checkTest(&.{.{ .path = "specs/a.spec.md", .content =
        \\Context of § 1, and of § 7.2 too.
        \\specrail: see specs/a.spec.md § 2 Not § 1
        \\
        \\```
        \\§ 1 in a code block
        \\```
        \\
        \\---
        \\
        \\# § 1 One
        \\
        \\The prose of a parent: § 3
        \\
        \\## § 1.1 Leaf
        \\
        \\It MUST hold (§ 2), unlike `§ 1` or [§ 1 One](#-1-one) or
        \\[RFC 9110 § 1 Introduction](https://x.y/z), or §1, or § one.
        \\
        \\# § 2 Not § 1
        \\
        \\It MUST also hold.
        \\
    }}, &.{});
    defer c.deinit();
    const says = "section number outside a link: name the section with a link, ";
    const path = "specs/a.spec.md";
    // Columns count bytes, and § is two.
    try testing.expectEqualStrings("1:12 1:25 12:24 16:15", try errorsSaying(&c, path, says));
    try c.expect(path, 1, .err, says ++ "[§ 1 One]");
    try c.expect(path, 1, .err, says ++ "as [§ 7.2 Title], or put it in a code span");
}

// specrail: verifies specs/format/links.spec.md § 2.2 Paths in code spans
test "a code span that holds a spec file's path is an error" {
    var c = try linkCheck();
    defer c.deinit();
    try c.expect("specs/a.spec.md", 13, .err, "spec file path in a code span: name the file " ++
        "with a link, [specs/b.spec.md]");
}

// specrail: verifies specs/format/links.spec.md § 2.2 Paths in code spans
test "each code span in prose that is a spec file's path is an error, with blanks at its ends too" {
    var c = try checkTest(&.{
        .{ .path = "specs/a.spec.md", .content =
        \\Context of `specs/b.spec.md` and `` specs/a.spec.md ``.
        \\specrail: see specs/a.spec.md § 2 Reads `specs/b.spec.md`
        \\
        \\```
        \\`specs/b.spec.md` in a code block
        \\```
        \\
        \\---
        \\
        \\# § 1 One
        \\
        \\The prose of a parent: `specs/b.spec.md`
        \\
        \\## § 1.1 Leaf
        \\
        \\It MUST hold, as ` specs/b.spec.md ` says, unlike `specs/gone.spec.md`,
        \\`b.spec.md` and `cat specs/b.spec.md`.
        \\
        \\# § 2 Reads `specs/b.spec.md`
        \\
        \\It MUST also hold.
        \\
        },
        .{ .path = "specs/b.spec.md", .content = "# § 1 Bee\n\nIt MUST buzz.\n" },
    }, &.{});
    defer c.deinit();
    const path = "specs/a.spec.md";
    const says = "spec file path in a code span: name the file with a link, ";
    try testing.expectEqualStrings("1:12 1:34 12:24 16:18", try errorsSaying(&c, path, says));
    const of_b = try errorsSaying(&c, path, says ++ "[specs/b.spec.md]");
    try testing.expectEqualStrings("1:12 12:24 16:18", of_b);
    const of_a = try errorsSaying(&c, path, says ++ "[specs/a.spec.md]");
    try testing.expectEqualStrings("1:34", of_a);
}

// specrail: verifies specs/format/links.spec.md § 2.2 Paths in code spans
test "whitespace of any kind at the ends of a code span leaves it a spec file's path" {
    const spans = [_][]const u8{
        "`\tspecs/a.spec.md`", "`specs/a.spec.md \t`", "`\nspecs/a.spec.md`", "`specs/a.spec.md\n`",
    };
    for (spans) |span| {
        errdefer std.debug.print("{s}\n", .{span});
        const form = "# § 1 One\n\nIt MUST hold, as {s} says.\n";
        const content = try testing.allocator.print(form, .{span});
        defer testing.allocator.free(content);
        var c = try checkTest(&.{.{ .path = "specs/a.spec.md", .content = content }}, &.{});
        defer c.deinit();
        const says = "spec file path in a code span: name the file with a link, [specs/a.spec.md]";
        const line: u32 = if (span[1] == '\n') 4 else 3;
        try c.expect("specs/a.spec.md", line, .err, says);
    }
}

// specrail: verifies specs/format/links.spec.md § 2.3 Bare paths
test "a spec file's path written on its own outside a link is an error" {
    var c = try linkCheck();
    defer c.deinit();
    var n: usize = 0;
    for (c.analysis.diagnostics.items) |d| {
        const bare = std.mem.startsWith(u8, d.message, "spec file path outside a link");
        if (d.line == 14 and bare) n += 1;
    }
    // After a blank, and after a parenthesis; not after an x.
    try testing.expectEqual(@as(usize, 2), n);
    try expectNothingAt(&c, "specs/a.spec.md", 1, "outside a link");
}

// specrail: verifies specs/format/links.spec.md § 2.3 Bare paths
test "each spec file's path in prose is an error, but for code, headings, citations and links" {
    var c = try checkTest(&.{
        .{ .path = "specs/a.spec.md", .content =
        \\Context of specs/b.spec.md and specs/a.spec.md.
        \\specrail: see specs/b.spec.md § 1 Bee
        \\
        \\```
        \\specs/b.spec.md in a code block
        \\```
        \\
        \\---
        \\
        \\# § 1 One
        \\
        \\The prose of a parent: specs/b.spec.md
        \\
        \\## § 1.1 Leaf
        \\
        \\It MUST hold, as [see specs/b.spec.md there](https://x.y/z), unlike
        \\`cat specs/b.spec.md`, [ specs/b.spec.md ](b.spec.md) and
        \\[ specs/b.spec.md § 1 Bee](b.spec.md#-1-bee), or specs/gone.spec.md.
        \\
        \\# § 2 Reads specs/b.spec.md
        \\
        \\It MUST also hold.
        \\
        },
        .{ .path = "specs/b.spec.md", .content = "# § 1 Bee\n\nIt MUST buzz.\n" },
    }, &.{});
    defer c.deinit();
    const path = "specs/a.spec.md";
    const says = "spec file path outside a link: name the file with a link, ";
    try testing.expectEqualStrings("1:12 1:32 12:24 16:23", try errorsSaying(&c, path, says));
    const of_b = try errorsSaying(&c, path, says ++ "[specs/b.spec.md]");
    try testing.expectEqualStrings("1:12 12:24 16:23", of_b);
    const of_a = try errorsSaying(&c, path, says ++ "[specs/a.spec.md]");
    try testing.expectEqualStrings("1:32", of_a);
}

// specrail: verifies specs/format/links.spec.md § 2.3 Bare paths
test "a spec file's path is on its own between blanks, brackets, quotes and punctuation" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The empty string is the start of the line, and its end.
    const before = [_][]const u8{ "", "as ", "as\t", "(", "\"", "'", "“", "‘" };
    const after = [_][]const u8{
        "", " is", "\tis", ".", ",", ";", ":", "!", "?", ")", "\"", "'",
        "”",
        "’",
    };
    const Around = struct { after: []const u8, bare: bool, before: []const u8 };
    var cases: std.ArrayList(Around) = .empty;
    for (before) |b| {
        for (after) |a| try cases.append(arena, .{ .after = a, .bare = true, .before = b });
    }
    for ([_][]const u8{ "x", "/", "-", "{", "<", "*", "”", ")", "." }) |b| {
        try cases.append(arena, .{ .after = "", .bare = false, .before = b });
    }
    for ([_][]const u8{ "x", "/", "-", "}", ">", "*", "“", "(" }) |a| {
        try cases.append(arena, .{ .after = a, .bare = false, .before = "" });
    }
    for (cases.items) |case| {
        const content = "# § 1 One\n\nIt MUST hold.\n\n{s}specs/b.spec.md{s}\n";
        var c = try checkTest(&.{
            .{
                .path = "specs/a.spec.md",
                .content = try arena.print(content, .{ case.before, case.after }),
            },
            .{ .path = "specs/b.spec.md", .content = "# § 1 Bee\n\nIt MUST buzz.\n" },
        }, &.{});
        defer c.deinit();
        errdefer std.debug.print("{s}specs/b.spec.md{s}\n", .{ case.before, case.after });
        const says = "spec file path outside a link: name the file with a link, [specs/b.spec.md]";
        if (case.bare) {
            try c.expect("specs/a.spec.md", 5, .err, says);
        } else try expectNothingAt(&c, "specs/a.spec.md", 5, "");
    }
}

// specrail: verifies specs/format/links.spec.md § 3.1 Drifted section links
test "a section link that is stale or dangling is reported as a reference would be" {
    var c = try linkCheck();
    defer c.deinit();
    const a = "specs/a.spec.md";
    try c.expect(a, 15, .err, "stale link to § 1.1 Wrong: specs/a.spec.md now has § 1.1 Leaf");
    try c.expect(a, 15, .err, "dangling link to § 9 Nothing: specs/a.spec.md has no § 9");
    try c.expect(a, 15, .err, "dangling link to § 2 Wasp: specs/b.spec.md has no § 2");
}

// specrail: verifies specs/format/links.spec.md § 3.2 Parents and unfinished sections
test "a section link may name a parent section or an unfinished one" {
    var c = try linkCheck();
    defer c.deinit();
    try expectNothingAt(&c, "specs/a.spec.md", 16, "");
}

// specrail: verifies specs/format/links.spec.md § 3.3 Never coverage
test "a section link counts toward no section's coverage" {
    var c = try linkCheck();
    defer c.deinit();
    // § 1.1 Leaf and § 1 Bee are linked to, and no test claims them.
    try c.expect("specs/a.spec.md", 7, .err, "is not covered");
    try c.expect("specs/b.spec.md", 1, .err, "is not covered");
}

// specrail: verifies specs/format/links.spec.md § 3.4 Own file
test "a section link that gives its own file's path is an error, which fmt fixes" {
    var c = try linkCheck();
    defer c.deinit();
    try c.expect("specs/a.spec.md", 17, .err, "a link to a section of its own file leaves out " ++
        "the path: run specrail fmt");
}

// specrail: verifies specs/format/links.spec.md § 3.5 Dangling file links
test "a file link to no spec file is dangling, and one written with \\ says so" {
    var c = try linkCheck();
    defer c.deinit();
    const a = "specs/a.spec.md";
    try c.expect(a, 18, .err, "dangling link: there is no spec file specs/nope.spec.md");
    try c.expect(a, 18, .err, "with / it names specs/b.spec.md: run specrail fmt");
}

// specrail: verifies specs/format/links.spec.md § 4.1 Section link targets
test "a section link's target is the anchor, after the relative path for another file" {
    var c = try linkCheck();
    defer c.deinit();
    const a = "specs/a.spec.md";
    // The targets on lines 1, 9 and 16 are right; on line 19, a wrong one
    // and a missing one say what they should be.
    for ([_]u32{ 1, 9, 16 }) |line| try expectNothingAt(&c, a, line, "target");
    try c.expect(a, 19, .err, "link target (#wrong) should be (#-11-leaf)");
    try c.expect(a, 19, .err, "link has no target, and should have (#-1-one)");
}

// specrail: verifies specs/format/links.spec.md § 4.1 Section link targets
test "check asks for # and the anchor, after the relative path of any file but the link's own" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = "specs/auth/a.spec.md";
    const Case = struct { target: []const u8, text: []const u8 };
    const cases = [_]Case{
        .{ .text = "§ 1 One", .target = "#-1-one" },
        .{ .text = "§ 1.1 A leaf", .target = "#-11-a-leaf" },
        .{ .text = "specs/auth/b.spec.md § 1 Bee", .target = "b.spec.md#-1-bee" },
        .{ .text = "specs/b.spec.md § 1 Bee", .target = "../b.spec.md#-1-bee" },
        .{ .text = "specs/cli/b.spec.md § 1 Bee", .target = "../cli/b.spec.md#-1-bee" },
    };
    for (cases) |case| {
        errdefer std.debug.print("[{s}]({s})\n", .{ case.text, case.target });
        const head = "# § 1 One\n\n## § 1.1 A leaf\n\nIt MUST hold, as [{s}]";
        const right = try arena.print(head ++ "({s}) says.\n", .{ case.text, case.target });
        const none = try arena.print(head ++ " says.\n", .{case.text});
        const bee = "# § 1 Bee\n\nIt MUST buzz.\n";
        var specs = [_]project.SourceFile{
            .{ .path = path, .content = right },
            .{ .path = "specs/auth/b.spec.md", .content = bee },
            .{ .path = "specs/b.spec.md", .content = bee },
            .{ .path = "specs/cli/b.spec.md", .content = bee },
        };
        var accepted = try checkTest(&specs, &.{});
        defer accepted.deinit();
        try expectNothingAt(&accepted, path, 5, "");
        specs[0].content = none;
        var asked = try checkTest(&specs, &.{});
        defer asked.deinit();
        const want = try arena.print("link has no target, and should have ({s}): ", .{case.target});
        try asked.expect(path, 5, .err, want);
    }
}

// specrail: verifies specs/format/links.spec.md § 4.2 File link targets
test "a file link's target is the file's path relative to the link's file" {
    var c = try linkCheck();
    defer c.deinit();
    try c.expect("specs/a.spec.md", 19, .err, "link target (wrong.md) should be (b.spec.md)");
    try expectNothingAt(&c, "specs/a.spec.md", 1, "target");
}

// specrail: verifies specs/format/links.spec.md § 4.5 Checked targets
test "a missing or wrong target is an error that says to run specrail fmt" {
    var c = try linkCheck();
    defer c.deinit();
    var n: usize = 0;
    for (c.analysis.diagnostics.items) |d| {
        const target = std.mem.find(u8, d.message, "target") != null;
        if (target and std.mem.endsWith(u8, d.message, ": run specrail fmt")) n += 1;
    }
    try testing.expectEqual(@as(usize, 3), n);
}

// specrail: verifies specs/format/links.spec.md § 4.5 Checked targets
test "a section link and a file link that name something need the target specrail gives" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { target: []const u8, text: []const u8 };
    const cases = [_]Case{
        .{ .text = "§ 1 One", .target = "#-1-one" },
        .{ .text = "specs/b.spec.md § 1 Bee", .target = "b.spec.md#-1-bee" },
        .{ .text = "specs/b.spec.md", .target = "b.spec.md" },
    };
    const path = "specs/a.spec.md";
    const content = "# § 1 One\n\nIt MUST hold, as [{s}]{s} says.\n";
    var specs = [_]project.SourceFile{
        .{ .path = path, .content = "" },
        .{ .path = "specs/b.spec.md", .content = "# § 1 Bee\n\nIt MUST buzz.\n" },
    };
    for (cases) |case| {
        errdefer std.debug.print("text: {s}\n", .{case.text});
        const right = try arena.print("({s})", .{case.target});
        specs[0].content = try arena.print(content, .{ case.text, right });
        var same = try checkTest(&specs, &.{});
        defer same.deinit();
        try expectNothingAt(&same, path, 3, "");
        specs[0].content = try arena.print(content, .{ case.text, "" });
        var missing = try checkTest(&specs, &.{});
        defer missing.deinit();
        const has_none = "link has no target, and should have ({s}): run specrail fmt";
        try missing.expect(path, 3, .err, try arena.print(has_none, .{case.target}));
        // An empty target, one that leads elsewhere, and the right one but
        // for its case, or for more at its end.
        const upper = try std.ascii.allocUpperString(arena, case.target);
        const longer = try arena.print("{s}-1", .{case.target});
        for ([_][]const u8{ "", "c.spec.md#-2-two", upper, longer }) |wrong| {
            const target = try arena.print("({s})", .{wrong});
            specs[0].content = try arena.print(content, .{ case.text, target });
            var differs = try checkTest(&specs, &.{});
            defer differs.deinit();
            const should_be = "link target ({s}) should be ({s}): run specrail fmt";
            const says = try arena.print(should_be, .{ wrong, case.target });
            try differs.expect(path, 3, .err, says);
        }
    }
    // Links that name nothing have no target to be held to.
    for ([_][]const u8{ "§ 9 Gone", "specs/gone.spec.md" }) |text| {
        specs[0].content = try arena.print(content, .{ text, "(#wrong)" });
        var c = try checkTest(&specs, &.{});
        defer c.deinit();
        try c.expect(path, 3, .err, "dangling link");
        try expectNothingAt(&c, path, 3, "target");
    }
}

// specrail: verifies specs/format/links.spec.md § 5.3 Section anchors
test "a section's anchor is the one the project's flavor gives its heading" {
    const greek: project.SourceFile = .{ .path = "specs/g.spec.md", .content =
        \\# § 1 ΑΣ
        \\
        \\It MUST hold, as [§ 1 ΑΣ](#-1-ασ) says.
        \\
    };
    var hub = try checkFlavored(&.{greek}, &.{}, .github);
    defer hub.deinit();
    try expectNothingAt(&hub, greek.path, 3, "target");
    var lab = try checkFlavored(&.{greek}, &.{}, .gitlab);
    defer lab.deinit();
    try lab.expect(greek.path, 3, .err, "link target (#-1-ασ) should be (#-1-ας)");
}

fn headingCheck(content: []const u8) !Checked {
    return checkTest(&.{.{ .path = "specs/h.spec.md", .content = content }}, &.{});
}

// specrail: verifies specs/format/links.spec.md § 5.4.1 Raw HTML in headings
test "a heading that holds raw HTML is an error" {
    var c = try headingCheck("# § 1 A <br> break\n\nIt MUST hold.\n\n" ++
        "# § 2 A `<br>` code\n\nIt MUST too.\n");
    defer c.deinit();
    try c.expect("specs/h.spec.md", 1, .err, "this heading holds raw HTML");
    try expectNothingAt(&c, "specs/h.spec.md", 5, "raw HTML");
}

// specrail: verifies specs/format/links.spec.md § 5.4.1 Raw HTML in headings
test "raw HTML in any heading of a spec is an error that says how to write it instead" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { html: bool = true, title: []const u8 };
    const cases = [_]Case{
        .{ .title = "A <br> break" },
        .{ .title = "A break<br/>" },
        .{ .title = "The <b class=\"x\">bold</b>" },
        .{ .title = "Closed</b>" },
        .{ .title = "A <!-- hidden --> comment" },
        .{ .title = "A <?php echo ?> instruction" },
        .{ .title = "A <!DOCTYPE html> declaration" },
        .{ .title = "Some <![CDATA[data]]> here" },
        // In a code span, escaped, an autolink, and no tag at all.
        .{ .html = false, .title = "A `<br>` break" },
        .{ .html = false, .title = "A \\<br> break" },
        .{ .html = false, .title = "On <https://x.y>" },
        .{ .html = false, .title = "When 1 < 2 > 0" },
    };
    for (cases) |case| {
        errdefer std.debug.print("title: {s}\n", .{case.title});
        // A heading in the context, one of a parent, one of a leaf, and one
        // underlined in prose, which a host shows as a heading too.
        const content = "## {0s}\n\n---\n\n# § 1 {0s}\n\n## § 1.1 {0s}\n\nIt MUST hold.\n\n" ++
            "{0s}\n===\n";
        var c = try checkTest(&.{.{
            .path = "specs/h.spec.md",
            .content = try arena.print(content, .{case.title}),
        }}, &.{});
        defer c.deinit();
        const found = try errorsSaying(&c, "specs/h.spec.md", "this heading holds raw HTML");
        try testing.expectEqualStrings(if (case.html) "1:1 5:1 7:1 11:1" else "", found);
        const instead = try errorsSaying(&c, "specs/h.spec.md", "put the HTML in a code span, " ++
            "or escape its '<' with a backslash");
        try testing.expectEqualStrings(found, instead);
    }
}

// specrail: verifies specs/format/links.spec.md § 5.4.2 Footnotes in headings
test "a heading that holds a footnote reference is an error, raw HTML in it or not" {
    var c = try headingCheck("# § 1 Noted[^n]\n\nIt MUST hold.\n\n" ++
        "# § 2 Both <br>[^n]\n\nIt MUST too.\n\n[^n]: A note.\n");
    defer c.deinit();
    try c.expect("specs/h.spec.md", 1, .err, "this heading holds a footnote reference");
    try c.expect("specs/h.spec.md", 5, .err, "this heading holds a footnote reference");
    try c.expect("specs/h.spec.md", 5, .err, "this heading holds raw HTML");
}

// specrail: verifies specs/format/links.spec.md § 5.4.3 Headings without a word
test "a heading whose slug is empty is an error, unless raw HTML or a footnote hides its slug" {
    // A space would be a hyphen in the slug; these are symbols alone. The
    // slug of the third and fourth headings is not known, as raw HTML and a
    // footnote reference make it, and the errors about those say so.
    var c = try headingCheck("## 🎉✨\n\n## <b></b>\n\n## [^n]\n\n---\n\n# § 1 One\n\n" ++
        "It MUST hold.\n\n[^n]: A note.\n");
    defer c.deinit();
    try c.expect("specs/h.spec.md", 1, .err, "this heading has no letter or digit");
    try c.expect("specs/h.spec.md", 3, .err, "this heading holds raw HTML");
    try expectNothingAt(&c, "specs/h.spec.md", 3, "no letter");
    try c.expect("specs/h.spec.md", 5, .err, "this heading holds a footnote reference");
    try expectNothingAt(&c, "specs/h.spec.md", 5, "no letter");
    try expectNothingAt(&c, "specs/h.spec.md", 9, "no letter");
}

// specrail: verifies specs/format/links.spec.md § 5.4.4 Headings inside blocks
test "a section heading inside an HTML or code block is an error that names the block's line" {
    // The host reads on for the script's closing tag, to the end of the file.
    var script = try headingCheck("# § 1 One\n\nIt MUST hold.\n\n<script src=\"x\">\n\n" ++
        "# § 2 Two\n\nIt MUST too.\n\n# § 3 Three\n\nIt MUST as well.\n");
    defer script.deinit();
    const in_script = "this heading is inside the HTML block that starts on line 5";
    try expectNothingAt(&script, "specs/h.spec.md", 1, "this heading");
    try script.expect("specs/h.spec.md", 7, .err, in_script);
    try script.expect("specs/h.spec.md", 11, .err, in_script);

    // Only a blank line ends the block of a <details> tag.
    var details = try headingCheck("# § 1 One\n\nIt MUST hold.\n<details>\n" ++
        "# § 2 Two\n\nIt MUST too.\n\n# § 3 Three\n\nIt MUST as well.\n");
    defer details.deinit();
    const in_details = "this heading is inside the HTML block that starts on line 4";
    try details.expect("specs/h.spec.md", 5, .err, in_details);
    try expectNothingAt(&details, "specs/h.spec.md", 9, "this heading");

    // A comment that ends before the heading holds none.
    var comment = try headingCheck("# § 1 One\n\nIt MUST hold.\n\n<!--\nA note.\n-->\n" ++
        "# § 2 Two\n\nIt MUST too.\n");
    defer comment.deinit();
    try expectNothingAt(&comment, "specs/h.spec.md", 8, "this heading");

    // A host ends a line at a carriage return of its own, so it sees a
    // fence on the third line where specrail sees prose.
    var code = try headingCheck("# § 1 One\n\nIt MUST hold.\r```\n\n# § 2 Two\n\nIt MUST too.\n");
    defer code.deinit();
    const in_code = "this heading is inside the code block that starts on line 3";
    try code.expect("specs/h.spec.md", 5, .err, in_code);

    // GitLab reads a <textarea> up to its closing tag, and GitHub up to a
    // blank line.
    const area: project.SourceFile = .{
        .path = "specs/h.spec.md",
        .content = "# § 1 One\n\nIt MUST hold.\n\n<textarea>\n\n# § 2 Two\n\nIt MUST too.\n",
    };
    var hub = try checkFlavored(&.{area}, &.{}, .github);
    defer hub.deinit();
    try expectNothingAt(&hub, area.path, 7, "this heading");
    var lab = try checkFlavored(&.{area}, &.{}, .gitlab);
    defer lab.deinit();
    try lab.expect(area.path, 7, .err, in_script);
}

// specrail: verifies specs/format/spec-files.spec.md § 3.3 Setext headings
test "an underline is an error where the project's flavor makes a heading of it, and nowhere else" {
    const Case = struct { opening: []const u8, github: bool, gitlab: bool };
    const cases = [_]Case{
        // GitHub reads `<!` and a lowercase letter as text, where GitLab
        // reads an HTML block up to the next `>`.
        .{ .opening = "<!a", .github = true, .gitlab = false },
        .{ .opening = "<!A", .github = false, .gitlab = false },
        // GitLab reads a <textarea> up to its closing tag, and GitHub up to
        // a blank line.
        .{ .opening = "<textarea>", .github = true, .gitlab = false },
        .{ .opening = "<script>", .github = false, .gitlab = false },
        .{ .opening = "<b>", .github = true, .gitlab = true },
    };
    for (cases) |case| {
        errdefer std.debug.print("opening: {s}\n", .{case.opening});
        const content = try testing.allocator.print(
            "# § 1 One\n\nIt MUST hold.\n\n{s}\n\nText\n---\n",
            .{case.opening},
        );
        defer testing.allocator.free(content);
        const file: project.SourceFile = .{ .path = "specs/h.spec.md", .content = content };
        for ([_]flavors.Flavor{ .github, .gitlab }) |flavor| {
            errdefer std.debug.print("flavor: {s}\n", .{flavor.name()});
            var c = try checkFlavored(&.{file}, &.{}, flavor);
            defer c.deinit();
            const found = try errorsSaying(&c, file.path, "this underline makes the line above");
            const heading = if (flavor == .github) case.github else case.gitlab;
            try testing.expectEqualStrings(if (heading) "8:1" else "", found);
        }
    }
}

// specrail: see specs/format/links.spec.md § 4.5 Checked targets
test "a link to a section whose heading its host hides does not pass" {
    const t: project.SourceFile = .{ .path = "src/t.zig", .content =
        \\// specrail: verifies specs/h.spec.md § 1 One
        \\test {}
        \\// specrail: verifies specs/h.spec.md § 2 Two
        \\test {}
    };
    const start = "Context, see [§ 2 Two](#nowhere).\n\n---\n\n# § 1 One\n\nIt MUST hold.\n\n";
    const end = "\n# § 2 Two\n\nIt MUST too.\n";
    const path = "specs/h.spec.md";
    var hidden = try checkTest(&.{.{
        .path = path,
        .content = start ++ "<script>\n" ++ end,
    }}, &.{t});
    defer hidden.deinit();
    try testing.expectEqual(@as(usize, 1), hidden.analysis.diagnostics.items.len);
    try hidden.expect(path, 11, .err, "this heading is inside the HTML block");
    // Once the host shows the heading, its target can be checked.
    var shown = try checkTest(&.{.{
        .path = path,
        .content = start ++ "`<script>`\n" ++ end,
    }}, &.{t});
    defer shown.deinit();
    try testing.expectEqual(@as(usize, 1), shown.analysis.diagnostics.items.len);
    try shown.expect(path, 1, .err, "link target (#nowhere) should be (#-2-two)");
}

test "a heading after lone carriage returns is reported on its line of the file" {
    // Markdown ends a line at each carriage return, but the file's lines
    // end at line feeds: the heading is on the file's seventh line, its last.
    const content = "## A\n\n---\n\n# § 1 One\n\nIt MUST hold.\r\r\r\r## 🎉✨";
    var c = try headingCheck(content);
    defer c.deinit();
    try c.expect("specs/h.spec.md", 7, .err, "this heading has no letter or digit");
    try expectInside(c.analysis, &.{.{ .path = "specs/h.spec.md", .content = content }});
}

// specrail: verifies specs/cli.spec.md § 3.2.4 Coverage codes
test "check reports each coverage problem under its code" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml",
        \\spec_root             = "specs"
        \\max_verifies_per_test = 1
        \\
        \\[[platforms]]
        \\name    = "ios"
        \\include = ["ios/**"]
        \\
        \\[[platforms]]
        \\name    = "android"
        \\include = ["android/**"]
        \\
    );
    const verifies = "// specrail: verifies ";
    // A done leaf that no test references.
    try s.write("specs/uncovered.spec.md", "# § 1 One\n\nIt MUST work.\n");
    // A reference to a leaf whose status is unverified.
    try s.write("specs/unverified.spec.md", "# § 1 One\n```toml\nstatus = \"unverified\"\n```\n" ++
        "It MUST work.\n");
    try s.write("src/unverified_test.zig", verifies ++ "specs/unverified.spec.md § 1 One\n");
    // A done cell, Android's, that no test from its platform references.
    try s.write("specs/cells.spec.md", "# § 1 Both\n```toml\n" ++
        "platforms = [\"ios\", \"android\"]\n```\nIt MUST work.\n");
    try s.write("ios/cells_test.swift", verifies ++ "specs/cells.spec.md § 1 Both\n");
    // References to a leaf of iOS alone: from a file of Android, outside
    // its scope; from a file of no platform; and from iOS, to a cell still
    // unverified there.
    try s.write("specs/scoped.spec.md",
        \\# § 1 Only iOS
        \\```toml
        \\platforms = ["ios"]
        \\```
        \\It MUST work.
        \\
        \\# § 2 Not yet on iOS
        \\```toml
        \\platforms  = ["ios"]
        \\status_ios = "unverified"
        \\```
        \\It MUST work.
        \\
    );
    try s.write("android/scoped_test.kt", verifies ++ "specs/scoped.spec.md § 1 Only iOS\n");
    try s.write("src/scoped_test.zig", verifies ++ "specs/scoped.spec.md § 1 Only iOS\n");
    try s.write("ios/scoped_test.swift", verifies ++ "specs/scoped.spec.md § 1 Only iOS\n\n" ++
        verifies ++ "specs/scoped.spec.md § 2 Not yet on iOS\n");
    // A test that verifies more sections than the 1 that
    // max_verifies_per_test allows.
    try s.write("specs/broad.spec.md", "# § 1 One\n\nIt MUST work.\n\n# § 2 Two\n\nIt MUST too.\n");
    try s.write("src/broad_test.zig", verifies ++ "specs/broad.spec.md § 1 One\n" ++
        verifies ++ "specs/broad.spec.md § 2 Two\n");
    const o = try s.runAtRoot(&.{"check"});
    const want = [_]sandbox.Coded{
        .{ .where = "specs/uncovered.spec.md:1", .code = .uncovered_leaf },
        .{ .where = "src/unverified_test.zig:1", .code = .reference_to_unverified_leaf },
        .{ .where = "specs/cells.spec.md:1", .code = .uncovered_cell },
        .{ .where = "android/scoped_test.kt:1", .code = .reference_outside_scope },
        .{
            .where = "src/scoped_test.zig:1",
            .severity = .warning,
            .code = .reference_in_no_platform,
        },
        .{ .where = "ios/scoped_test.swift:3", .code = .reference_to_unverified_cell },
        .{ .where = "src/broad_test.zig:1", .severity = .warning, .code = .broad_test },
    };
    for (want) |w| try sandbox.expectCoded(o.stdout, w);
}

// specrail: verifies specs/cli.spec.md § 3.2.8 Reference and citation codes
test "check reports each problem of a reference or a citation under its code" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/a.spec.md", "# § 1 One\n\nIt MUST work.\n\n# § 2 Parent\n\n" ++
        "## § 2.1 Child\n\nIt MUST work.\n");
    // Each line its own group, a blank line apart: a line with specrail:
    // that is not a reference or a citation, and one that names no section;
    // a reference that names no section, one whose title has changed, and
    // one to a parent section; a citation that names no section, one to a
    // section that is not there, and one whose title has changed.
    try s.write("src/a_test.zig",
        \\// specrail: checks specs/a.spec.md § 1 One
        \\
        \\// specrail: verifies specs/a.spec.md
        \\
        \\// specrail: verifies specs/a.spec.md § 3 Gone
        \\
        \\// specrail: verifies specs/a.spec.md § 1 Uno
        \\
        \\// specrail: verifies specs/a.spec.md § 2 Parent
        \\
        \\// specrail: see specs/a.spec.md
        \\
        \\// specrail: see specs/a.spec.md § 3 Gone
        \\
        \\// specrail: see specs/a.spec.md § 1 Uno
        \\
    );
    const o = try s.runAtRoot(&.{"check"});
    const want = [_]sandbox.Coded{
        .{ .where = "src/a_test.zig:1", .code = .malformed_reference },
        .{ .where = "src/a_test.zig:3", .code = .malformed_reference },
        .{ .where = "src/a_test.zig:5", .code = .dangling_reference },
        .{ .where = "src/a_test.zig:7", .code = .stale_reference },
        .{ .where = "src/a_test.zig:9", .code = .reference_to_parent_section },
        .{ .where = "src/a_test.zig:11", .code = .malformed_citation },
        .{ .where = "src/a_test.zig:13", .code = .dangling_citation },
        .{ .where = "src/a_test.zig:15", .code = .stale_citation },
    };
    for (want) |w| try sandbox.expectCoded(o.stdout, w);
}

// specrail: verifies specs/cli.spec.md § 3.2.9 Link codes
test "check reports each problem of a link or a heading under its code" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/b.spec.md", "# § 1 Bee\n\nIt MUST buzz.\n");
    // A link with a target in a reason, on line 7, and then a line of
    // prose for each other problem of a link or of a name outside one.
    try s.write("specs/a.spec.md",
        \\# § 1 One
        \\
        \\It MUST work.
        \\
        \\# § 2 Links
        \\```toml
        \\unjudged = "as [§ 1 One](#-1-one) says"
        \\```
        \\It MUST hold, as [§ 1](#-1-one) says,
        \\as [the bee](b.spec.md) says,
        \\as § 1 says,
        \\as `specs/b.spec.md` says,
        \\as specs/b.spec.md says,
        \\as [§ 3 Gone](#-3-gone) says,
        \\as [§ 1 Uno](#-1-uno) says,
        \\as [specs/a.spec.md § 1 One](#-1-one) says,
        \\as [specs/c.spec.md](c.spec.md) says,
        \\as [§ 1 One] says,
        \\and as [§ 1 One](#one) says.
        \\
    );
    // A heading with no letter or digit, one with raw HTML, and one with a
    // footnote reference.
    try s.write("specs/headings.spec.md", "## !!!\n\n---\n\n# § 1 A <br> break\n\n" ++
        "It MUST hold.\n\n# § 2 Noted[^n]\n\nIt MUST hold.\n\n[^n]: A note.\n");
    // A section heading inside the HTML block of a <details> tag, and one
    // inside a code block that a carriage return opens for the host.
    try s.write("specs/html.spec.md", "# § 1 One\n\nIt MUST hold.\n<details>\n" ++
        "# § 2 Two\n\nIt MUST too.\n");
    try s.write("specs/code.spec.md", "# § 1 One\n\nIt MUST hold.\r```\n\n# § 2 Two\n\n" ++
        "It MUST too.\n");
    const o = try s.runAtRoot(&.{"check"});
    const want = [_]sandbox.Coded{
        .{ .where = "specs/a.spec.md:7", .code = .link_target_in_reason },
        .{ .where = "specs/a.spec.md:9", .code = .malformed_section_link },
        .{ .where = "specs/a.spec.md:10", .code = .unnamed_link_into_spec },
        .{ .where = "specs/a.spec.md:11", .code = .section_number_outside_link },
        .{ .where = "specs/a.spec.md:12", .code = .spec_path_in_code_span },
        .{ .where = "specs/a.spec.md:13", .code = .spec_path_outside_link },
        .{ .where = "specs/a.spec.md:14", .code = .dangling_section_link },
        .{ .where = "specs/a.spec.md:15", .code = .stale_section_link },
        .{ .where = "specs/a.spec.md:16", .code = .own_path_in_section_link },
        .{ .where = "specs/a.spec.md:17", .code = .dangling_file_link },
        .{ .where = "specs/a.spec.md:18", .code = .missing_link_target },
        .{ .where = "specs/a.spec.md:19", .code = .wrong_link_target },
        .{ .where = "specs/headings.spec.md:1", .code = .heading_without_word },
        .{ .where = "specs/headings.spec.md:5", .code = .raw_html_in_heading },
        .{ .where = "specs/headings.spec.md:9", .code = .footnote_in_heading },
        .{ .where = "specs/html.spec.md:5", .code = .heading_inside_html_block },
        .{ .where = "specs/code.spec.md:5", .code = .heading_inside_code_block },
    };
    for (want) |w| try sandbox.expectCoded(o.stdout, w);
}

// specrail: verifies specs/cli.spec.md § 3.2.1 Codes
test "each error and warning has the code of its kind, which a warning keeps as an error" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\nmax_verifies_per_test = 1\n");
    // An uncovered leaf, a malformed heading, a planned leaf without a
    // requirement, a test that verifies two sections, and a stale reference.
    try s.write("specs/a.spec.md", "# § 1 One\n\nIt MUST work.\n\n# § 2 Two\n\nIt MUST too.\n\n" ++
        "## Notes\n\n# § 3 Later\n```toml\nstatus = \"planned\"\n```\nTBD.\n");
    try s.write("src/a_test.zig", "// specrail: verifies specs/a.spec.md § 2 Two\n" ++
        "// specrail: verifies specs/a.spec.md § 1 Uno\n");
    const o = try s.runAtRoot(&.{"check"});
    // Each has the code that the tables give its kind.
    const want = [_]sandbox.Coded{
        .{ .where = "specs/a.spec.md:1", .code = .uncovered_leaf },
        .{ .where = "specs/a.spec.md:9", .code = .malformed_section_heading },
        .{ .where = "specs/a.spec.md:11", .severity = .warning, .code = .leaf_without_requirement },
        .{ .where = "src/a_test.zig:1", .severity = .warning, .code = .broad_test },
        .{ .where = "src/a_test.zig:2", .code = .stale_reference },
    };
    for (want) |w| try sandbox.expectCoded(o.stdout, w);
    // And they are all the errors and warnings there are.
    var problems: usize = 0;
    var lines = std.mem.splitScalar(u8, o.stdout, '\n');
    while (lines.next()) |line| {
        const severe = std.mem.find(u8, line, ": error: ") != null or
            std.mem.find(u8, line, ": warning: ") != null;
        if (severe) problems += 1;
    }
    try testing.expectEqual(want.len, problems);
    // `fmt`, which refuses the file, reports its error under the same code.
    const formatted = try s.runAtRoot(&.{"fmt"});
    try sandbox.expectCoded(formatted.stdout, want[1]);
    // Reported as errors, by the flag or by the project, the warnings keep
    // their codes.
    const flagged = try s.runAtRoot(&.{ "check", "--warnings-as-errors" });
    try s.write("specrail.toml", "spec_root = \"specs\"\nmax_verifies_per_test = 1\n" ++
        "warnings_as_errors = [\"broad-test\", \"leaf-without-requirement\"]\n");
    const listed = try s.runAtRoot(&.{"check"});
    for ([_][]const u8{ flagged.stdout, listed.stdout }) |out| {
        try sandbox.expectCoded(out, .{ .where = "src/a_test.zig:1", .code = .broad_test });
        const at = "specs/a.spec.md:11";
        try sandbox.expectCoded(out, .{ .where = at, .code = .leaf_without_requirement });
    }
}

// specrail: verifies specs/cli.spec.md § 3.2.3 Codes in JSON
test "given --json, a diagnostic with a code has a code field, and its message leaves it out" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    // An uncovered leaf, an error, and a planned leaf, a note, which has no
    // code; and a file that fmt would renumber.
    try s.write("specs/a.spec.md", "# § 1 One\n\nIt MUST work.\n\n# § 2 Later\n```toml\n" ++
        "status = \"planned\"\n```\nIt MUST wait.\n");
    try s.write("specs/b.spec.md", "# § 2 Bee\n\nIt MUST buzz.\n");
    const checked = try s.runAtRoot(&.{ "check", "--json" });
    try sandbox.expectContains(checked.stdout, "{\"path\":\"specs/a.spec.md\",\"line\":1," ++
        "\"column\":1,\"severity\":\"error\",\"code\":\"uncovered-leaf\",\"message\":\"§ 1 One " ++
        "is not covered: no test references it\"}");
    try sandbox.expectContains(checked.stdout, "{\"path\":\"specs/a.spec.md\",\"line\":5," ++
        "\"column\":1,\"severity\":\"note\",\"message\":\"§ 2 Later is planned\"}");
    const formatted = try s.runAtRoot(&.{ "fmt", "--check", "--json" });
    try sandbox.expectContains(formatted.stdout, "{\"path\":\"specs/b.spec.md\",\"line\":1," ++
        "\"column\":1,\"severity\":\"error\",\"code\":\"unformatted-file\",\"message\":\"not " ++
        "formatted; run specrail fmt\"}");
}

// specrail: verifies specs/cli/check.spec.md § 4.3 Warnings the project makes errors
test "check reports the warnings that warnings_as_errors lists as errors, counts them, and fails" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.passing();
    // A planned leaf without a requirement, and a test that verifies two
    // sections where one is allowed: two warnings, of two codes.
    try s.write("specs/b.spec.md", "# § 1 Later\n```toml\nstatus = \"planned\"\n```\nTBD.\n\n" ++
        "# § 2 Two\n\nIt MUST work.\n\n# § 3 Three\n\nIt MUST work.\n");
    try s.write("src/b_test.zig", "// specrail: verifies specs/b.spec.md § 2 Two\n" ++
        "// specrail: verifies specs/b.spec.md § 3 Three\n");
    const config_text = "spec_root = \"specs\"\nmax_verifies_per_test = 1\n";
    try s.write("specrail.toml", config_text);
    const before = try s.runAtRoot(&.{"check"});
    try testing.expectEqual(@as(u8, 0), before.code);
    try sandbox.expectContains(before.stdout, "check: 0 errors, 2 warnings;");
    // Only the warning whose code the project lists is an error.
    try s.write("specrail.toml", config_text ++ "warnings_as_errors = [\"broad-test\"]\n");
    const after = try s.runAtRoot(&.{"check"});
    try testing.expectEqual(@as(u8, 1), after.code);
    try sandbox.expectCoded(after.stdout, .{ .where = "src/b_test.zig:1", .code = .broad_test });
    const still: sandbox.Coded = .{
        .where = "specs/b.spec.md:1",
        .severity = .warning,
        .code = .leaf_without_requirement,
    };
    try sandbox.expectCoded(after.stdout, still);
    try sandbox.expectContains(after.stdout, "check: 1 error, 1 warning;");
}

// specrail: verifies specs/cli.spec.md § 3.2.2 Codes in diagnostic lines
test "check ends each diagnostic line that has a code with the code in square brackets" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\nmax_verifies_per_test = 1\n");
    // A test that verifies 3 sections, and a planned leaf, whose note has
    // no code.
    try s.write("specs/a.spec.md", "# § 1 One\n\nIt MUST work.\n\n# § 2 Two\n\nIt MUST too.\n\n" ++
        "# § 3 Three\n\nIt MUST as well.\n\n# § 4 Later\n```toml\nstatus = \"planned\"\n```\n" ++
        "It MUST wait.\n");
    try s.write("src/a_test.zig", "// specrail: verifies specs/a.spec.md § 1 One\n" ++
        "// specrail: verifies specs/a.spec.md § 2 Two\n" ++
        "// specrail: verifies specs/a.spec.md § 3 Three\n");
    const o = try s.runAtRoot(&.{"check"});
    try testing.expectEqualStrings(
        "specs/a.spec.md:13:1: note: § 4 Later is planned\n" ++
            "src/a_test.zig:1:4: warning: this test verifies 3 sections, more than the 1 that " ++
            "max_verifies_per_test allows: split it into tests that each verify fewer, rather " ++
            "than separating or removing its references [broad-test]\n" ++
            "check: 0 errors, 1 warning; 3/3 done leaves covered; 1 planned, 0 in progress, " ++
            "0 unverified\n",
        o.stdout,
    );
    // On stderr too, as an error in specrail.toml is printed.
    try s.write("specrail.toml", "spec_root = \"specs\"\nmax_verifies_per_test = 0\n");
    const refused = try s.runAtRoot(&.{"check"});
    try testing.expectEqualStrings("specrail.toml:2:1: error: 'max_verifies_per_test' must be a " ++
        "positive integer [invalid-max-verifies-per-test]\n", refused.stderr);
}
