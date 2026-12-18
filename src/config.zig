//! `specrail.toml` and the project root.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const diag = @import("diag.zig");
const files = @import("files.zig");
const flavors = @import("markdown/flavors.zig");
const providers = @import("judge/providers.zig");
const Provider = providers.Provider;
const templates = @import("judge/wording.zig");
const toml = @import("spec/toml.zig");

/// The file that marks the project root.
pub const file_name = "specrail.toml";

/// The settings in `specrail.toml`.
pub const Config = struct {
    /// Relative to the project root, without a trailing slash. "" means the
    /// project root itself.
    spec_root: []const u8,
    /// Where `spec_root` is set, for the errors about the directory it names.
    spec_root_at: diag.Position = top,
    exclude: []const []const u8 = &.{},
    /// Null when `specrail.toml` has no `include`, which scans every file;
    /// empty when it is an empty array, which scans none.
    include: ?[]const []const u8 = null,
    claim_branch: []const u8 = "main",
    claim_remote: []const u8 = "origin",
    claim_max_hours: ?i64 = null,
    /// The most references one reference group may hold before `check`
    /// warns; null for no limit.
    verifies_per_test_max: ?i64 = null,
    /// The `[[platforms]]` entries, in the order they are declared.
    platforms: []const Platform = &.{},
    /// The judge, when the project uses it; null when it does not, as when
    /// `judge_provider` is `none` or absent.
    judge: ?Judge = null,
    /// The Markdown flavor whose anchors the targets of links follow.
    markdown_flavor: flavors.Flavor = .default,
    /// The codes of the warnings that check reports as errors.
    warnings_as_errors: []const diag.Code = &.{},

    /// The index in `platforms` of the entry named `name`, if there is one.
    pub fn platformIndex(cfg: Config, name: []const u8) ?usize {
        for (cfg.platforms, 0..) |p, i| {
            if (std.mem.eql(u8, p.name, name)) return i;
        }
        return null;
    }
};

/// The model that judges whether a project's tests still check what its
/// requirements say, and the provider that serves it, as `specrail.toml`
/// names them.
pub const Judge = struct {
    provider: Provider,
    /// One of the models that `provider` serves.
    model: []const u8,
    /// The confidence, in percent, that a requirement needs to pass.
    confidence_min: u8 = 80,
    /// The most requests judge has in flight at once, as `specrail.toml`
    /// says; null for the provider's own number.
    concurrency: ?u8 = null,

    /// The patterns of the spec files whose leaves are judged; null for
    /// every spec file.
    include: ?[]const []const u8 = null,
    /// The patterns of the spec files whose leaves are not judged.
    exclude: []const []const u8 = &.{},

    /// The words that `specrail.toml` gives the question and its answers, in
    /// place of the provider's; null where it gives none.
    question: ?[]const u8 = null,
    yes_means: ?[]const u8 = null,
    no_means: ?[]const u8 = null,

    /// The most requests judge has in flight at once, unless `--jobs` says
    /// otherwise.
    pub fn jobs(j: Judge) u8 {
        return j.concurrency orelse j.provider.concurrency();
    }

    /// How the judge's question is worded: as `specrail.toml` words each
    /// part, or else as the provider does.
    pub fn wording(j: Judge) templates.Wording {
        const own = j.provider.wording();
        return .{
            .question = j.question orelse own.question,
            .yes_means = j.yes_means orelse own.yes_means,
            .no_means = j.no_means orelse own.no_means,
        };
    }
};

/// A `[[platforms]]` entry: a platform, with the test files that verify it,
/// or a group of platforms that a section can name at once.
pub const Platform = struct {
    name: []const u8,
    /// The line of the entry's `[[platforms]]` header.
    line: u32,
    /// The patterns of the test files that verify the platform; empty for a
    /// group.
    include: []const []const u8 = &.{},
    exclude: []const []const u8 = &.{},
    /// The platforms a group stands for, as indexes into `Config.platforms`;
    /// null for a platform.
    members: ?[]const usize = null,

    /// Whether the entry is a group rather than a platform.
    pub fn isGroup(p: Platform) bool {
        return p.members != null;
    }
};

/// The nearest directory, from `start` up through its parents, that holds a
/// `specrail.toml`. The search does not go above `ceiling`, when given.
pub fn findProjectRoot(
    arena: Allocator,
    io: Io,
    start: []const u8,
    ceiling: ?[]const u8,
) Allocator.Error!?[]const u8 {
    var next: ?[]const u8 = start;
    while (next) |dir| {
        const candidate = try std.Io.Dir.path.join(arena, &.{ dir, file_name });
        // Any failure, such as a missing file or a directory we may not
        // read, means the root is not here, and the search goes on upward.
        const found = if (Io.Dir.cwd().access(io, candidate, .{})) |_| true else |_| false;
        if (found) return dir;
        if (ceiling) |c| if (std.mem.eql(u8, dir, c)) return null;
        const parent = std.Io.Dir.path.dirname(dir) orelse return null;
        next = if (std.mem.eql(u8, parent, dir)) null else parent;
    }
    return null;
}

/// A parsed configuration, or the error that says why it is invalid.
pub const Result = union(enum) {
    /// An error in `specrail.toml`, at what it is about.
    err: diag.Diagnostic,
    ok: Config,
};

/// Where in `specrail.toml` a key, a value or a table header is.
fn placeOf(x: anytype) diag.Position {
    return .{ .line = x.line, .column = x.column };
}

/// Where an error about a key that is missing goes, as it has no place of its
/// own.
const top: diag.Position = .{ .line = 1, .column = 1 };

fn fail(
    arena: Allocator,
    code: diag.Code,
    where: diag.Position,
    comptime fmt: []const u8,
    args: anytype,
) Allocator.Error!Result {
    return .{ .err = .{
        .path = file_name,
        .line = where.line,
        .column = where.column,
        .severity = .err,
        .code = code,
        .message = try arena.print(fmt, args),
    } };
}

fn wrongType(arena: Allocator, e: toml.Entry, expected: []const u8) Allocator.Error!Result {
    return fail(
        arena,
        .wrong_config_type,
        placeOf(e),
        "'{s}' must be {s}, not {s}",
        .{ e.key, expected, e.value.kind() },
    );
}

/// Normalizes a relative directory path; null when it is absolute or leaves
/// the project root.
pub fn normalizeDir(s: []const u8) ?[]const u8 {
    if (std.Io.Dir.path.isAbsolute(s)) return null;
    var t = s;
    while (std.mem.startsWith(u8, t, "./")) t = t[2..];
    t = std.mem.trimEnd(u8, t, "/");
    if (t.len == 0 or std.mem.eql(u8, t, ".")) return "";
    var it = std.mem.splitScalar(u8, t, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return null;
    }
    return t;
}

/// Parses the text of `specrail.toml` for the project at `root`, and checks
/// that the spec root is a directory there.
pub fn parse(arena: Allocator, io: Io, root: []const u8, text: []const u8) Allocator.Error!Result {
    const cfg = switch (try parseText(arena, text)) {
        .ok => |c| c,
        .err => |d| return .{ .err = d },
    };
    // Git lists a link, and nothing below it, so no spec file would be found.
    const linked = if (cfg.spec_root.len == 0)
        null
    else
        try files.symlinkOn(arena, io, root, cfg.spec_root);
    if (linked) |link| return fail(
        arena,
        .spec_root_symbolic_link,
        cfg.spec_root_at,
        "spec_root '{s}' must name a directory inside the project root, and {s} is a " ++
            "symbolic link, which specrail does not follow",
        .{ cfg.spec_root, link },
    );
    const abs = if (cfg.spec_root.len == 0)
        root
    else
        try std.Io.Dir.path.join(arena, &.{ root, cfg.spec_root });
    const st = Io.Dir.cwd().statFile(io, abs, .{}) catch {
        return fail(
            arena,
            .spec_root_not_found,
            cfg.spec_root_at,
            "spec_root '{s}' does not exist",
            .{cfg.spec_root},
        );
    };
    if (st.kind != .directory) {
        return fail(
            arena,
            .spec_root_not_directory,
            cfg.spec_root_at,
            "spec_root '{s}' is not a directory",
            .{cfg.spec_root},
        );
    }
    return .{ .ok = cfg };
}

/// Parses the text of `specrail.toml` without looking at the disk, as for one
/// read from a git object.
pub fn parseText(arena: Allocator, text: []const u8) Allocator.Error!Result {
    const doc = switch (try toml.parseWith(arena, text, .{ .array_tables = true })) {
        .ok => |d| d,
        .err => |e| return fail(arena, e.code, placeOf(e), "{s}", .{e.message}),
    };
    var cfg: Config = .{ .spec_root = "" };
    for (doc.entries) |e| {
        if (try readKey(arena, &cfg, e)) |failure| return failure;
    }
    cfg.platforms = switch (try readPlatforms(arena, doc.tables)) {
        .ok => |platforms| platforms,
        .err => |failure| return failure,
    };
    cfg.judge = switch (try readJudge(arena, doc)) {
        .ok => |judge| judge,
        .err => |failure| return failure,
    };
    if (doc.get("spec_root") == null) {
        return fail(
            arena,
            .missing_spec_root,
            top,
            "'spec_root' is missing; set it to the directory that holds the specs, " ++
                "such as \"specs\"",
            .{},
        );
    }
    return .{ .ok = cfg };
}

/// Reads one key of `specrail.toml` into `cfg`. Returns the failure when the key
/// is unknown or its value is invalid.
fn readKey(arena: Allocator, cfg: *Config, e: toml.Entry) Allocator.Error!?Result {
    if (std.mem.eql(u8, e.key, "spec_root")) {
        if (e.value != .string) return try wrongType(arena, e, "a string");
        cfg.spec_root_at = placeOf(e);
        cfg.spec_root = normalizeDir(e.value.string) orelse return try fail(
            arena,
            .spec_root_outside_project,
            placeOf(e),
            "'spec_root' must name a directory inside the project root, not '{s}'",
            .{e.value.string},
        );
    } else if (std.mem.eql(u8, e.key, "exclude")) {
        cfg.exclude = switch (try readPatterns(arena, e)) {
            .ok => |patterns| patterns,
            .err => |failure| return failure,
        };
    } else if (std.mem.eql(u8, e.key, "include")) {
        cfg.include = switch (try readPatterns(arena, e)) {
            .ok => |patterns| patterns,
            .err => |failure| return failure,
        };
    } else if (std.mem.eql(u8, e.key, "claim_branch")) {
        if (e.value != .string) return try wrongType(arena, e, "a string");
        cfg.claim_branch = e.value.string;
    } else if (std.mem.eql(u8, e.key, "claim_remote")) {
        if (e.value != .string) return try wrongType(arena, e, "a string");
        cfg.claim_remote = e.value.string;
    } else if (std.mem.eql(u8, e.key, "claim_max_hours")) {
        cfg.claim_max_hours = switch (try positive(arena, e, .invalid_claim_max_hours)) {
            .ok => |n| n,
            .err => |failure| return failure,
        };
    } else if (std.mem.eql(u8, e.key, "max_verifies_per_test")) {
        const most = try positive(arena, e, .invalid_max_verifies_per_test);
        cfg.verifies_per_test_max = switch (most) {
            .ok => |n| n,
            .err => |failure| return failure,
        };
    } else if (std.mem.eql(u8, e.key, "markdown_flavor")) {
        const named = if (e.value == .string) flavors.Flavor.named(e.value.string) else null;
        cfg.markdown_flavor = named orelse return try fail(
            arena,
            .unsupported_markdown_flavor,
            placeOf(e),
            "'markdown_flavor' must name a flavor specrail supports: " ++
                flavors.supported,
            .{},
        );
    } else if (std.mem.eql(u8, e.key, "warnings_as_errors")) {
        cfg.warnings_as_errors = switch (try readWarningCodes(arena, e)) {
            .ok => |codes| codes,
            .err => |failure| return failure,
        };
    } else if (!isJudgeKey(e.key)) {
        return try fail(
            arena,
            .unknown_config_key,
            placeOf(e),
            "unknown key '{s}'; the keys are spec_root, include, exclude, " ++
                "claim_branch, claim_remote, claim_max_hours, max_verifies_per_test, " ++
                "markdown_flavor, warnings_as_errors, " ++
                "judge_provider, judge_model, judge_min_confidence, judge_concurrency, " ++
                "judge_include, judge_exclude, judge_question, " ++
                "judge_yes and judge_no, " ++
                "and platforms are declared in [[platforms]] entries",
            .{e.key},
        );
    }
    return null;
}

/// The positive integer that `e` holds, or the failure, with the code
/// `code`, when it holds none.
fn positive(arena: Allocator, e: toml.Entry, code: diag.Code) Allocator.Error!union(enum) {
    err: Result,
    ok: i64,
} {
    if (e.value == .integer and e.value.integer > 0) return .{ .ok = e.value.integer };
    const msg = "'{s}' must be a positive integer";
    return .{ .err = try fail(arena, code, placeOf(e), msg, .{e.key}) };
}

/// Whether `key` is one of the keys that set up the judge, which
/// `readJudge` reads.
fn isJudgeKey(key: []const u8) bool {
    const keys = [_][]const u8{ "judge_provider", "judge_model", "judge_min_confidence" } ++
        later_keys;
    for (keys) |k| {
        if (std.mem.eql(u8, key, k)) return true;
    }
    return false;
}

/// The judge that `doc` sets up, null when it sets up none, as when
/// `judge_provider` is `none` or absent, or the failure when its keys are
/// invalid. `none` leaves the other keys unread, valid or not, so that a
/// project can turn the judge off for a while by changing one line.
fn readJudge(arena: Allocator, doc: toml.Document) Allocator.Error!union(enum) {
    err: Result,
    ok: ?Judge,
} {
    const provider = doc.get("judge_provider");
    const model = doc.get("judge_model");
    const min = doc.get("judge_min_confidence");
    if (provider) |e| {
        if (e.value != .string) return .{ .err = try wrongType(arena, e, "a string") };
        if (std.mem.eql(u8, e.value.string, providers.none)) return .{ .ok = null };
    }
    if (model) |e| if (e.value != .string) {
        return .{ .err = try wrongType(arena, e, "a string") };
    };
    if (min) |e| if (e.value != .integer or e.value.integer < 1 or e.value.integer > 100) {
        const msg = "'judge_min_confidence' must be an integer from 1 to 100";
        return .{ .err = try fail(arena, .invalid_judge_min_confidence, placeOf(e), msg, .{}) };
    };
    const p = provider orelse {
        const e = model orelse min orelse for (later_keys) |k| {
            if (doc.get(k)) |e| break e;
        } else return .{ .ok = null };
        const msg = "'{s}' needs 'judge_provider', to name the provider " ++
            "that serves the judge";
        return .{ .err = try fail(arena, .judge_provider_missing, placeOf(e), msg, .{e.key}) };
    };
    const supported = Provider.named(p.value.string) orelse {
        const msg = "judge_provider '{s}' is not one specrail supports; " ++
            "it supports {s}, or none for no judge";
        const names = try std.mem.join(arena, ", ", providers.names);
        const args = .{ p.value.string, names };
        return .{ .err = try fail(arena, .unsupported_judge_provider, placeOf(p), msg, args) };
    };
    const m = model orelse {
        const msg = "'judge_provider' needs 'judge_model', to name the " ++
            "model that judges";
        return .{ .err = try fail(arena, .judge_model_missing, placeOf(p), msg, .{}) };
    };
    if (!supported.serves(m.value.string)) {
        const msg = "judge_model '{s}' is not one specrail supports from " ++
            "{s}; it supports {s}";
        const args = .{
            m.value.string,
            supported.name(),
            try std.mem.join(arena, ", ", supported.models()),
        };
        return .{ .err = try fail(arena, .unsupported_judge_model, placeOf(m), msg, args) };
    }
    var judge: Judge = .{ .provider = supported, .model = m.value.string };
    if (min) |e| judge.confidence_min = @intCast(e.value.integer);
    if (try readConcurrency(arena, doc, &judge)) |failure| return .{ .err = failure };
    if (try readJudged(arena, doc, &judge)) |failure| return .{ .err = failure };
    if (try readWording(arena, doc, &judge)) |failure| return .{ .err = failure };
    return .{ .ok = judge };
}

/// The keys that word the judge's question in place of the provider.
const wording_keys = [_][]const u8{ "judge_question", "judge_yes", "judge_no" };

/// The keys that set up the judge besides its provider, model and minimum.
const later_keys = [_][]const u8{ "judge_concurrency", "judge_include", "judge_exclude" } ++
    wording_keys;

/// The most requests judge may have in flight at once: the most it was
/// measured with.
pub const concurrency_max = 128;

/// Reads `judge_concurrency` of `doc` into `judge`, and gives the failure
/// when it is invalid.
fn readConcurrency(arena: Allocator, doc: toml.Document, judge: *Judge) Allocator.Error!?Result {
    const e = doc.get("judge_concurrency") orelse return null;
    if (e.value != .integer or e.value.integer < 1 or e.value.integer > concurrency_max) {
        const msg = "'judge_concurrency' must be an integer from 1 to {d}";
        return try fail(arena, .invalid_judge_concurrency, placeOf(e), msg, .{concurrency_max});
    }
    judge.concurrency = @intCast(e.value.integer);
    return null;
}

/// Reads `judge_include` and `judge_exclude` of `doc` into `judge`, and
/// gives the failure when one is invalid.
fn readJudged(arena: Allocator, doc: toml.Document, judge: *Judge) Allocator.Error!?Result {
    if (doc.get("judge_include")) |e| switch (try readPatterns(arena, e)) {
        .err => |failure| return failure,
        .ok => |patterns| judge.include = patterns,
    };
    if (doc.get("judge_exclude")) |e| switch (try readPatterns(arena, e)) {
        .err => |failure| return failure,
        .ok => |patterns| judge.exclude = patterns,
    };
    return null;
}

/// Reads the keys of `doc` that word the judge's question into `judge`, and
/// gives the failure when one is invalid.
fn readWording(arena: Allocator, doc: toml.Document, judge: *Judge) Allocator.Error!?Result {
    const fields = [_]*?[]const u8{ &judge.question, &judge.yes_means, &judge.no_means };
    for (wording_keys, fields) |k, f| {
        const e = doc.get(k) orelse continue;
        if (e.value != .string) return try wrongType(arena, e, "a string");
        f.* = e.value.string;
    }
    const question = judge.question orelse return null;
    const why = (try templates.problem(arena, question)) orelse return null;
    const e = doc.get("judge_question").?;
    const msg = "'judge_question' cannot word the question: {s}";
    return try fail(arena, why.code, placeOf(e), msg, .{why.message});
}

/// The glob patterns of an `include` or `exclude` key, or why they are not.
const Patterns = union(enum) {
    err: Result,
    ok: []const []const u8,
};

/// Reads the array of glob patterns that `e`, an `include` or `exclude` key,
/// holds.
fn readPatterns(arena: Allocator, e: toml.Entry) Allocator.Error!Patterns {
    if (e.value != .array) return .{ .err = try wrongType(arena, e, "an array of glob patterns") };
    var patterns: std.ArrayList([]const u8) = .empty;
    errdefer patterns.deinit(arena);
    for (e.value.array) |item| {
        if (item.value != .string) return .{ .err = try fail(
            arena,
            .wrong_config_type,
            placeOf(item),
            "'{s}' patterns must be strings, not {s}",
            .{ e.key, item.value.kind() },
        ) };
        try patterns.append(arena, item.value.string);
    }
    return .{ .ok = try patterns.toOwnedSlice(arena) };
}

/// The codes a `warnings_as_errors` key lists, or why they are not.
const WarningCodes = union(enum) {
    err: Result,
    ok: []const diag.Code,
};

/// Reads the codes of warnings that `e`, a `warnings_as_errors` key, holds.
fn readWarningCodes(arena: Allocator, e: toml.Entry) Allocator.Error!WarningCodes {
    if (e.value != .array) return .{ .err = try wrongType(arena, e, "an array of strings") };
    const out = try arena.alloc(diag.Code, e.value.array.len);
    for (e.value.array, out) |item, *code| {
        if (item.value != .string) return .{ .err = try fail(
            arena,
            .wrong_config_type,
            placeOf(item),
            "'warnings_as_errors' names warnings by their codes, as strings, not {s}",
            .{item.value.kind()},
        ) };
        const named = diag.Code.parse(item.value.string);
        const warning = if (named) |c| c.isWarning() else false;
        if (!warning) return .{ .err = try fail(
            arena,
            .unknown_warning_code,
            placeOf(item),
            "'{s}' is not the code of a warning; the codes of warnings are {s}",
            .{ item.value.string, try warningCodes(arena) },
        ) };
        code.* = named.?;
    }
    return .{ .ok = out };
}

/// The codes of warnings, listed in a sentence.
fn warningCodes(arena: Allocator) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    const all = diag.Code.warnings;
    for (all, 0..) |c, i| {
        if (i > 0) try out.appendSlice(arena, if (i == all.len - 1) " and " else ", ");
        try out.appendSlice(arena, c.name());
    }
    return out.toOwnedSlice(arena);
}

/// The `[[platforms]]` entries of `specrail.toml`, or why they are not.
const Platforms = union(enum) {
    err: Result,
    ok: []const Platform,
};

/// An entry read, with its `members` not yet resolved to entries, which may be
/// declared after it.
const Read = struct {
    platform: Platform,
    members: ?toml.Entry = null,
};

/// Reads the `[[platforms]]` entries among `tables`, which must hold no other
/// array of tables.
fn readPlatforms(arena: Allocator, tables: []const toml.Table) Allocator.Error!Platforms {
    var read: std.ArrayList(Read) = .empty;
    defer read.deinit(arena);
    for (tables) |t| {
        if (!std.mem.eql(u8, t.name, "platforms")) return .{ .err = try fail(
            arena,
            .unknown_config_table,
            placeOf(t),
            "unknown table [[{s}]]; the only array of tables is [[platforms]]",
            .{t.name},
        ) };
        const entry = switch (try readEntry(arena, t)) {
            .ok => |r| r,
            .err => |failure| return .{ .err = failure },
        };
        earlier: for (read.items) |earlier| {
            if (!std.mem.eql(u8, earlier.platform.name, entry.platform.name)) continue :earlier;
            return .{ .err = try fail(
                arena,
                .duplicate_platform,
                placeOf(t),
                "'{s}' is declared twice; the first [[platforms]] entry " ++
                    "with that name is on line {d}",
                .{ entry.platform.name, earlier.platform.line },
            ) };
        }
        try read.append(arena, entry);
    }
    const out = try arena.alloc(Platform, read.items.len);
    const groups = try arena.alloc(bool, read.items.len);
    for (read.items, out, groups) |r, *p, *g| {
        p.* = r.platform;
        g.* = r.members != null;
    }
    for (read.items, out) |r, *p| {
        const e = r.members orelse continue;
        const declared: Declared = .{ .platforms = out, .groups = groups };
        p.members = switch (try resolveMembers(arena, declared, p.name, e)) {
            .ok => |indexes| indexes,
            .err => |failure| return .{ .err = failure },
        };
    }
    return .{ .ok = out };
}

/// The entries declared, before groups know their members: which of them
/// are groups is kept beside them.
const Declared = struct {
    platforms: []const Platform,
    groups: []const bool,
};

/// The members of a group as indexes into the entries, or why they are not.
const Members = union(enum) {
    err: Result,
    ok: []const usize,
};

/// One `[[platforms]]` entry read, or why it is not valid.
const EntryRead = union(enum) {
    err: Result,
    ok: Read,
};

/// Reads the `[[platforms]]` entry `t`.
fn readEntry(arena: Allocator, t: toml.Table) Allocator.Error!EntryRead {
    var r: Read = .{ .platform = .{ .name = "", .line = t.line } };
    var named = false;
    var included = false;
    var excluded = false;
    for (t.entries) |e| {
        if (std.mem.eql(u8, e.key, "name")) {
            if (e.value != .string) return .{ .err = try wrongType(arena, e, "a string") };
            if (!isPlatformName(e.value.string)) return .{ .err = try fail(
                arena,
                .invalid_platform_name,
                placeOf(e),
                "'{s}' is not a platform name; use lowercase letters, digits " ++
                    "and '-'",
                .{e.value.string},
            ) };
            r.platform.name = e.value.string;
            named = true;
        } else if (std.mem.eql(u8, e.key, "include") or std.mem.eql(u8, e.key, "exclude")) {
            const patterns = switch (try readPatterns(arena, e)) {
                .ok => |ps| ps,
                .err => |failure| return .{ .err = failure },
            };
            if (e.key[0] == 'i') {
                r.platform.include = patterns;
                included = true;
            } else {
                r.platform.exclude = patterns;
                excluded = true;
            }
        } else if (std.mem.eql(u8, e.key, "members")) {
            r.members = e;
        } else return .{ .err = try fail(
            arena,
            .unknown_platform_entry_key,
            placeOf(e),
            "unknown key '{s}' in a [[platforms]] entry, whose keys are name, " ++
                "include, exclude and members; the keys of specrail.toml itself go before its " ++
                "first [[platforms]]",
            .{e.key},
        ) };
    }
    return checkEntry(arena, t, r, .{ .named = named, .included = included, .excluded = excluded });
}

/// Which keys a `[[platforms]]` entry has.
const Has = struct {
    named: bool,
    included: bool,
    excluded: bool,
};

/// `r`, read from the entry `t`, unless it lacks a name or is neither, or
/// both, a platform and a group.
fn checkEntry(arena: Allocator, t: toml.Table, r: Read, has: Has) Allocator.Error!EntryRead {
    const where = placeOf(t);
    if (!has.named) return .{ .err = try fail(
        arena,
        .unnamed_platform_entry,
        where,
        "a [[platforms]] entry needs a 'name'",
        .{},
    ) };
    const name = .{r.platform.name};
    if (has.included and r.members != null) return .{ .err = try fail(
        arena,
        .platform_and_group,
        where,
        "'{s}' has both 'include', which makes it a platform, and 'members', " ++
            "which makes it a group",
        name,
    ) };
    if (has.excluded and !has.included) return .{ .err = try fail(
        arena,
        .exclude_without_include,
        where,
        "'{s}' has 'exclude' without 'include'; only a platform has test files",
        name,
    ) };
    if (!has.included and r.members == null) return .{ .err = try fail(
        arena,
        .neither_platform_nor_group,
        where,
        "'{s}' needs 'include', the test files of a platform, or 'members', " ++
            "the platforms of a group",
        name,
    ) };
    return .{ .ok = r };
}

/// Whether `name` can name a platform: lowercase ASCII letters, digits and
/// `-`, which can follow the `_` in a metadata key.
pub fn isPlatformName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-') return false;
    }
    return true;
}

/// The indexes of the members `e` names of the group `group`, among
/// `platforms`, or why they are not all platforms declared there.
fn resolveMembers(
    arena: Allocator,
    declared: Declared,
    group: []const u8,
    e: toml.Entry,
) Allocator.Error!Members {
    const kind = "an array of the names of platforms";
    if (e.value != .array) return .{ .err = try wrongType(arena, e, kind) };
    if (e.value.array.len == 0) return .{ .err = try fail(
        arena,
        .empty_group,
        placeOf(e),
        "the group '{s}' must have at least one member",
        .{group},
    ) };
    const out = try arena.alloc(usize, e.value.array.len);
    for (e.value.array, out) |item, *index| {
        if (item.value != .string) return .{ .err = try fail(
            arena,
            .wrong_config_type,
            placeOf(item),
            "'members' must name platforms with strings, not {s}",
            .{item.value.kind()},
        ) };
        const name = item.value.string;
        const at = for (declared.platforms, 0..) |p, i| {
            if (std.mem.eql(u8, p.name, name)) break i;
        } else return .{ .err = try fail(
            arena,
            .undeclared_group_member,
            placeOf(item),
            "'{s}', a member of '{s}', is not declared in a [[platforms]] entry",
            .{ name, group },
        ) };
        if (declared.groups[at]) return .{ .err = try fail(
            arena,
            .group_in_group,
            placeOf(item),
            "'{s}', a member of '{s}', is a group; a group's members are " ++
                "platforms",
            .{ name, group },
        ) };
        index.* = at;
    }
    return .{ .ok = out };
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const sandbox = @import("testing/sandbox.zig");

fn testRoot(arena: Allocator, tmp: *testing.TmpDir) ![]const u8 {
    try tmp.dir.createDirPath(testing.io, "specs");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a-file", .data = "" });
    return tmp.dir.realPathFileAlloc(testing.io, ".", arena);
}

fn expectErr(r: Result, needle: []const u8) !void {
    switch (r) {
        .ok => return error.TestUnexpectedResult,
        .err => |d| {
            var buf: [4096]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            const color = false;
            try diag.write(&w, d, color);
            const msg = w.buffered();
            if (std.mem.find(u8, msg, needle) != null) return;
            std.debug.print("expected '{s}' in '{s}'\n", .{ needle, msg });
            return error.TestUnexpectedResult;
        },
    }
}

// specrail: verifies specs/config.spec.md § 1.1 Finding the project root
test "the project root is the nearest directory up with specrail.toml" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "outer/inner/deeper");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "outer/specrail.toml", .data = "" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "outer/inner/specrail.toml", .data = "" });
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const deeper = try std.Io.Dir.path.join(arena, &.{ base, "outer/inner/deeper" });
    const found = (try findProjectRoot(arena, testing.io, deeper, null)).?;
    try testing.expectEqualStrings(
        try std.Io.Dir.path.join(arena, &.{ base, "outer/inner" }),
        found,
    );
}

// specrail: verifies specs/config.spec.md § 2.1 Spec root
test "spec_root must name an existing directory inside the project" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(arena, &tmp);
    try testing.expectEqualStrings(
        "specs",
        (try parse(arena, testing.io, root, "spec_root = \"./specs/\"")).ok.spec_root,
    );
    try expectErr(try parse(arena, testing.io, root, ""), "'spec_root' is missing");
    try expectErr(try parse(arena, testing.io, root, "spec_root = 3"), "must be a string");
    try expectErr(
        try parse(arena, testing.io, root, "spec_root = \"../elsewhere\""),
        "inside the project root",
    );
    try expectErr(
        try parse(arena, testing.io, root, "spec_root = \"/abs\""),
        "inside the project root",
    );
    try expectErr(try parse(arena, testing.io, root, "spec_root = \"missing\""), "does not exist");
    try expectErr(try parse(arena, testing.io, root, "spec_root = \"a-file\""), "not a directory");
}

// specrail: verifies specs/config.spec.md § 2.1 Spec root
test "with a spec_root that names no directory inside the project, commands exit 2 and say why" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    // The project root is app/, with a directory beside it and a file in it.
    try s.write("app/specs/a.spec.md", "# § 1 One\n\nIt MUST work.\n");
    try s.write("app/t.zig", "// specrail: verifies specs/a.spec.md § 1 One\n");
    try s.write("beside/a.spec.md", "# § 1 One\n\nIt MUST work.\n");
    try s.write("app/a-file", "");
    try s.write("app/specrail.toml", "spec_root = \"specs\"\n");
    try testing.expectEqual(@as(u8, 0), (try s.runIn("app", &.{"check"}, .{})).code);
    const outside = "'spec_root' must name a directory inside the project root";
    const cases = [_]struct { toml: []const u8, says: []const u8 }{
        .{ .toml = "", .says = "'spec_root' is missing" },
        .{ .toml = "exclude = []\n", .says = "'spec_root' is missing" },
        .{ .toml = "spec_root = 3\n", .says = "'spec_root' must be a string, not" },
        .{ .toml = "spec_root = [\"specs\"]\n", .says = "'spec_root' must be a string, not" },
        .{ .toml = "spec_root = \"../beside\"\n", .says = outside },
        .{ .toml = "spec_root = \"specs/../../beside\"\n", .says = outside },
        .{ .toml = "spec_root = \"/\"\n", .says = outside },
        .{ .toml = "spec_root = \"gone\"\n", .says = "spec_root 'gone' does not exist" },
        .{ .toml = "spec_root = \"a-file\"\n", .says = "spec_root 'a-file' is not a directory" },
    };
    for (cases) |c| {
        try s.write("app/specrail.toml", c.toml);
        for ([_][]const u8{ "check", "fmt" }) |command| {
            const o = try s.runIn("app", &.{command}, .{});
            try testing.expectEqual(@as(u8, 2), o.code);
            try sandbox.expectContains(o.stderr, c.says);
        }
    }
}

// specrail: verifies specs/cli.spec.md § 3.3 Errors in specrail.toml
test "an error in specrail.toml is a diagnostic line, at what it is about, escaped and colored" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try s.write("specs/a.spec.md", "# § 1 One\n\nIt MUST work.\n");
    const cases = [_]struct { toml: []const u8, says: []const u8 }{
        // At a key, with the control character in its value escaped.
        .{
            .toml = "spec_root = \"specs\"\njudge_provider = \"ge\\u001bmini\"\n" ++
                "judge_model = \"m\"\n",
            .says = "specrail.toml:2:1: error: judge_provider 'ge\\x1bmini' is not one specrail " ++
                "supports; it supports gemini, typesafe, or none for no judge " ++
                "[unsupported-judge-provider]",
        },
        // At a value: the item of an array that is not a string.
        .{
            .toml = "spec_root = \"specs\"\ninclude   = [\"src/**\", 3]\n",
            .says = "specrail.toml:2:24: error: 'include' patterns must be strings, not an " ++
                "integer [wrong-config-type]",
        },
        // At the key of a spec root that is no directory.
        .{
            .toml = "claim_branch = \"main\"\nspec_root = \"gone\"\n",
            .says = "specrail.toml:2:1: error: spec_root 'gone' does not exist " ++
                "[spec-root-not-found]",
        },
        // At a table header.
        .{
            .toml = "spec_root = \"specs\"\n[[suites]]\nname = \"x\"\n",
            .says = "specrail.toml:2:1: error: unknown table [[suites]]; the only array of " ++
                "tables is [[platforms]] [unknown-config-table]",
        },
        // At line 1, column 1, for a key that is missing.
        .{
            .toml = "claim_branch = \"main\"\n",
            .says = "specrail.toml:1:1: error: 'spec_root' is missing; set it to the directory " ++
                "that holds the specs, such as \"specs\" [missing-spec-root]",
        },
    };
    // Every command that the file keeps from running prints the one line.
    const commands = [_][]const []const u8{
        &.{"check"},
        &.{"fmt"},
        &.{ "context", "specs/a.spec.md § 1 One" },
        &.{ "mv", "specs/a.spec.md § 1 One", "specs/a.spec.md § 1 Uno" },
    };
    for (cases) |c| {
        try s.write("specrail.toml", c.toml);
        for (commands) |args| {
            errdefer std.debug.print("{s}: {s}\n", .{ args[0], c.toml });
            const o = try s.runAtRoot(args);
            try testing.expectEqual(@as(u8, 2), o.code);
            try testing.expectEqualStrings("", o.stdout);
            try testing.expectEqualStrings(try arena.print("{s}\n", .{c.says}), o.stderr);
        }
        // Colored as any diagnostic line is: the location bold, the
        // severity red.
        const colored = try s.runAtRoot(&.{ "check", "--color=always" });
        const split = std.mem.find(u8, c.says, ": error: ").?;
        const want = try arena.print("\x1b[1m{s}:\x1b[0m \x1b[31merror\x1b[0m: {s}\n", .{
            c.says[0..split],
            c.says[split + ": error: ".len ..],
        });
        try testing.expectEqualStrings(want, colored.stderr);
    }
}

// specrail: verifies specs/config.spec.md § 2.1 Spec root
test "a spec_root that is a symbolic link, or below one, is no directory inside the project" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    const leaf = "# § 1 One\n\nIt MUST work.\n";
    try s.write("outside/specs/a.spec.md", leaf);
    try s.write("app/real/specs/a.spec.md", leaf);
    try s.write("app/t.zig", "// specrail: verifies real/specs/a.spec.md § 1 One\n");
    try s.symlink("../outside", "app/away");
    try s.symlink("real", "app/linked");
    // Each names a directory that exists, through a link out of the project
    // or within it.
    const cases = [_]struct { spec_root: []const u8, link: []const u8 }{
        .{ .spec_root = "away", .link = "away" },
        .{ .spec_root = "away/specs", .link = "away" },
        .{ .spec_root = "linked/specs", .link = "linked" },
    };
    const arena = s.arena_state.allocator();
    for (cases) |c| {
        errdefer std.debug.print("spec_root: {s}\n", .{c.spec_root});
        const toml_text = try arena.print("spec_root = \"{s}\"\n", .{c.spec_root});
        try s.write("app/specrail.toml", toml_text);
        for ([_][]const u8{ "check", "fmt" }) |command| {
            const o = try s.runIn("app", &.{command}, .{});
            try testing.expectEqual(@as(u8, 2), o.code);
            const says = "specrail.toml:1:1: error: spec_root '{s}' must name a directory " ++
                "inside the project root, and {s} is a symbolic link, which specrail does not " ++
                "follow [spec-root-symbolic-link]\n";
            const want = try arena.print(says, .{ c.spec_root, c.link });
            try testing.expectEqualStrings(want, o.stderr);
        }
    }
    try s.write("app/specrail.toml", "spec_root = \"real/specs\"\n");
    try testing.expectEqual(@as(u8, 0), (try s.runIn("app", &.{"check"}, .{})).code);
}

// specrail: verifies specs/config.spec.md § 2.2 Exclude patterns
test "check scans no file that exclude matches for references or citations" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(arena, &tmp);
    const toml_text = "spec_root = \"specs\"\nexclude   = [\"notes.md\", \"docs/**\"]\n";
    const set = (try parse(arena, testing.io, root, toml_text)).ok;
    try testing.expectEqual(@as(usize, 2), set.exclude.len);
    try testing.expectEqualStrings("notes.md", set.exclude[0]);
    try testing.expectEqualStrings("docs/**", set.exclude[1]);
    try expectErr(
        try parse(arena, testing.io, root, "spec_root = \"specs\"\nexclude = [1]"),
        "patterns must be strings",
    );
    // A dangling reference and a dangling citation, in files that the
    // patterns match and in one that they do not.
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.passing();
    try s.write("specrail.toml", toml_text);
    const dangling = "// specrail: verifies specs/nope.spec.md § 1 Gone\n\n" ++
        "// specrail: see specs/nope.spec.md § 1 Gone\n";
    try s.write("notes.md", dangling);
    try s.write("docs/guide/a.md", dangling);
    try s.write("src/notes.md", dangling);
    const o = try s.runAtRoot(&.{"check"});
    try testing.expectEqualStrings(
        "src/notes.md:1:4: error: dangling reference: there is no spec file specs/nope.spec.md " ++
            "[dangling-reference]\n" ++
            "src/notes.md:3:4: error: dangling citation: there is no spec file " ++
            "specs/nope.spec.md [dangling-citation]\n" ++
            "check: 2 errors, 0 warnings; 1/1 done leaves covered; 0 planned, 0 in progress, " ++
            "0 unverified\n",
        o.stdout,
    );
}

// specrail: verifies specs/config.spec.md § 2.5 Claim branch
test "claim_branch is read from specrail.toml, and is main when absent" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(arena, &tmp);
    const absent = (try parse(arena, testing.io, root, "spec_root = \"specs\"")).ok;
    try testing.expectEqualStrings("main", absent.claim_branch);
    const set = (try parse(arena, testing.io, root,
        \\spec_root    = "specs"
        \\claim_branch = "trunk"
    )).ok;
    try testing.expectEqualStrings("trunk", set.claim_branch);
    try expectErr(
        try parse(arena, testing.io, root, "spec_root = \"specs\"\nclaim_branch = 1"),
        "must be a string",
    );
}

// specrail: verifies specs/config.spec.md § 2.6 Claim remote
test "claim_remote is read from specrail.toml, and is origin when absent" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(arena, &tmp);
    const absent = (try parse(arena, testing.io, root, "spec_root = \"specs\"")).ok;
    try testing.expectEqualStrings("origin", absent.claim_remote);
    const set = (try parse(arena, testing.io, root,
        \\spec_root    = "specs"
        \\claim_remote = "upstream"
    )).ok;
    try testing.expectEqualStrings("upstream", set.claim_remote);
    try expectErr(
        try parse(arena, testing.io, root, "spec_root = \"specs\"\nclaim_remote = 1"),
        "must be a string",
    );
}

// specrail: verifies specs/config.spec.md § 2.3 Include patterns
test "include is absent, empty, or a list of patterns" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(arena, &tmp);
    const absent = (try parse(arena, testing.io, root, "spec_root = \"specs\"")).ok;
    try testing.expectEqual(@as(?[]const []const u8, null), absent.include);
    const empty = (try parse(arena, testing.io, root, "spec_root = \"specs\"\ninclude = []")).ok;
    try testing.expectEqual(@as(usize, 0), empty.include.?.len);
    const some = (try parse(arena, testing.io, root,
        \\spec_root = "specs"
        \\include   = ["src/**", "docs/manual-qa.md"]
    )).ok;
    try testing.expectEqualStrings("docs/manual-qa.md", some.include.?[1]);
    try expectErr(
        try parse(arena, testing.io, root, "spec_root = \"specs\"\ninclude = \"src/**\""),
        "'include' must be an array of glob patterns",
    );
    try expectErr(
        try parse(arena, testing.io, root, "spec_root = \"specs\"\ninclude = [true]"),
        "'include' patterns must be strings",
    );
}

// specrail: verifies specs/config.spec.md § 2.7 Maximum claim duration
test "claim_max_hours must be a positive integer" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(arena, &tmp);
    const absent = (try parse(arena, testing.io, root, "spec_root = \"specs\"")).ok;
    try testing.expectEqual(@as(?i64, null), absent.claim_max_hours);
    const set = (try parse(arena, testing.io, root,
        \\spec_root       = "specs"
        \\claim_max_hours = 8
    )).ok;
    try testing.expectEqual(@as(?i64, 8), set.claim_max_hours);
    try expectErr(
        try parse(arena, testing.io, root, "spec_root = \"specs\"\nclaim_max_hours = 0"),
        "positive integer",
    );
    try expectErr(
        try parse(arena, testing.io, root, "spec_root = \"specs\"\nclaim_max_hours = \"8\""),
        "positive integer",
    );
}

// specrail: verifies specs/config.spec.md § 2.8 Maximum references per test
test "max_verifies_per_test is absent, or a positive integer" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(arena, &tmp);
    const absent = (try parse(arena, testing.io, root, "spec_root = \"specs\"")).ok;
    try testing.expectEqual(@as(?i64, null), absent.verifies_per_test_max);
    const set = (try parse(arena, testing.io, root,
        \\spec_root             = "specs"
        \\max_verifies_per_test = 3
    )).ok;
    try testing.expectEqual(@as(?i64, 3), set.verifies_per_test_max);
    for ([_][]const u8{ "0", "-1", "\"3\"", "[3]" }) |value| {
        const text = try arena.print(
            "spec_root = \"specs\"\nmax_verifies_per_test = {s}",
            .{value},
        );
        try expectErr(
            try parse(arena, testing.io, root, text),
            "'max_verifies_per_test' must be a positive integer",
        );
    }
}

// specrail: verifies specs/config.spec.md § 2.10 Unknown keys
test "unknown keys in specrail.toml are errors" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(arena, &tmp);
    try expectErr(
        try parse(arena, testing.io, root, "spec_root = \"specs\"\nspecroot = \"specs\""),
        "unknown key 'specroot'",
    );
    try expectErr(
        try parseText(arena, "spec_root = \"specs\"\n[[suites]]\nname = \"ios\"\n"),
        "2:1: error: unknown table [[suites]]; the only array of tables is [[platforms]]",
    );
    try expectErr(
        try parseText(arena, "spec_root = \"specs\"\n[platforms]\nname = \"ios\"\n"),
        "only arrays of tables",
    );
}

// specrail: verifies specs/config.spec.md § 2.10 Unknown keys
test "with a key or an array of tables that no spec defines, commands exit 2 and name it" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.passing();
    // Every key that the specs define, and [[platforms]].
    const defined =
        \\spec_root             = "specs"
        \\include               = ["src/**"]
        \\exclude               = ["src/vendor/**"]
        \\claim_branch          = "main"
        \\claim_remote          = "origin"
        \\claim_max_hours       = 8
        \\max_verifies_per_test = 3
        \\markdown_flavor       = "github"
        \\judge_provider        = "gemini"
        \\judge_model           = "gemini-decision-1"
        \\judge_min_confidence  = 80
        \\judge_concurrency     = 8
        \\judge_include         = ["specs/**"]
        \\judge_exclude         = []
        \\judge_question        = "Do the tests verify {sentence}?"
        \\judge_yes             = "They do."
        \\judge_no              = "They do not."
        \\
        \\[[platforms]]
        \\name    = "ios"
        \\include = ["ios/**"]
        \\
    ;
    try s.write("specrail.toml", defined);
    const accepted = try s.runAtRoot(&.{"fmt"});
    try testing.expectEqualStrings("", accepted.stderr);
    try testing.expectEqual(@as(u8, 0), accepted.code);
    const cases = [_]struct { extra: []const u8, says: []const u8 }{
        .{ .extra = "specroot = \"specs\"\n", .says = "1:1: error: unknown key 'specroot'" },
        .{ .extra = "Include = []\n", .says = "1:1: error: unknown key 'Include'" },
        .{ .extra = "judge_prompt = \"\"\n", .says = "1:1: error: unknown key 'judge_prompt'" },
        .{ .extra = "platforms = []\n", .says = "1:1: error: unknown key 'platforms'" },
        .{
            .extra = "[[suites]]\nname = \"ios\"\n",
            .says = "error: unknown table [[suites]]; the only array of tables is [[platforms]]",
        },
    };
    for (cases) |c| {
        // Keys go first, and tables last, each beside all that is defined.
        const table = std.mem.startsWith(u8, c.extra, "[[");
        const parts = if (table) .{ defined, c.extra } else .{ c.extra, defined };
        try s.write("specrail.toml", try std.mem.concat(s.arena_state.allocator(), u8, &parts));
        for ([_][]const u8{ "check", "fmt" }) |command| {
            const o = try s.runAtRoot(&.{command});
            try testing.expectEqual(@as(u8, 2), o.code);
            try sandbox.expectContains(o.stderr, c.says);
        }
    }
}

// specrail: verifies specs/cli/judge.spec.md § 1.1.1 Using the judge
test "a project uses the judge when judge_provider names a provider, and not without one" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const without = (try parseText(arena, "spec_root = \"specs\"")).ok;
    try testing.expectEqual(@as(?Judge, null), without.judge);
    const off = (try parseText(arena, "spec_root = \"specs\"\njudge_provider = \"none\"")).ok;
    try testing.expectEqual(@as(?Judge, null), off.judge);
    const with = (try parseText(arena,
        \\spec_root      = "specs"
        \\judge_provider = "gemini"
        \\judge_model    = "gemini-decision-1"
    )).ok;
    try testing.expectEqual(Provider.gemini, with.judge.?.provider);
    try testing.expectEqualStrings("gemini-decision-1", with.judge.?.model);
    // A judge_provider that is not a string names no provider.
    try expectErr(
        try parseText(arena, "spec_root = \"specs\"\njudge_provider = 1\njudge_model = \"m\""),
        "'judge_provider' must be a string",
    );
}

// specrail: verifies specs/cli/judge.spec.md § 1.1.2 None
test "with judge_provider none, the other judge keys are ignored, whatever their values" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A supported model, a model no provider has, and a question that is
    // not even a string: none of them sets up a judge or is an error.
    const beside = [_][]const u8{
        "judge_model = \"gemini-decision-1\"\n",
        "judge_model = \"gemini-3-pro\"\n",
        "judge_question = 7\n",
    };
    for (beside) |line| {
        const off = "spec_root = \"specs\"\njudge_provider = \"none\"\n";
        const text = try std.mem.concat(arena, u8, &.{ off, line });
        try testing.expectEqual(@as(?Judge, null), (try parseText(arena, text)).ok.judge);
    }
}

// specrail: verifies specs/cli/judge.spec.md § 1.1.3 Provider and model
test "with a judge_provider and no judge_model, or the reverse, commands exit 2 and say why" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.passing();
    const Case = struct { toml: []const u8, says: []const u8 };
    const cases = [_]Case{
        .{
            .toml = "spec_root = \"specs\"\njudge_provider = \"gemini\"\n",
            .says = "2:1: error: 'judge_provider' needs 'judge_model'",
        },
        .{
            .toml = "spec_root = \"specs\"\njudge_model = \"gemini-decision-1\"\n",
            .says = "2:1: error: 'judge_model' needs 'judge_provider'",
        },
    };
    for (cases) |c| {
        try s.write("specrail.toml", c.toml);
        for ([_][]const u8{ "check", "fmt" }) |command| {
            const o = try s.runAtRoot(&.{command});
            try testing.expectEqual(@as(u8, 2), o.code);
            try sandbox.expectContains(o.stderr, c.says);
        }
    }
}

// specrail: verifies specs/cli/judge.spec.md § 1.2 Supported providers and models
test "the judge's provider and model are ones specrail supports" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectErr(try parseText(arena,
        \\spec_root      = "specs"
        \\judge_provider = "openai"
        \\judge_model    = "gemini-decision-1"
    ), "2:1: error: judge_provider 'openai' is not one specrail supports; it supports " ++
        "gemini, typesafe, or none for no judge");
    const jev = (try parseText(arena,
        \\spec_root      = "specs"
        \\judge_provider = "typesafe"
        \\judge_model    = "jev-1.14.0"
    )).ok.judge.?;
    try testing.expectEqual(Provider.typesafe, jev.provider);
    // Each of a provider's models can be named.
    for ([_][]const u8{ "gemini-decision-2", "gemini-decision-1" }) |model| {
        const text = try arena.print(
            "spec_root = \"specs\"\njudge_provider = \"gemini\"\njudge_model = \"{s}\"\n",
            .{model},
        );
        const judge = (try parseText(arena, text)).ok.judge.?;
        try testing.expectEqual(Provider.gemini, judge.provider);
        try testing.expectEqualStrings(model, judge.model);
    }
    try expectErr(try parseText(arena,
        \\spec_root      = "specs"
        \\judge_provider = "typesafe"
        \\judge_model    = "gemini-decision-1"
    ), "3:1: error: judge_model 'gemini-decision-1' is not one specrail supports from " ++
        "typesafe; it supports jev-1.14.0");
    try expectErr(try parseText(arena,
        \\spec_root      = "specs"
        \\judge_provider = "gemini"
        \\judge_model    = "gemini-3-pro"
    ), "3:1: error: judge_model 'gemini-3-pro' is not one specrail supports from gemini; " ++
        "it supports gemini-decision-2, gemini-decision-1");
}

// specrail: verifies specs/cli/judge.spec.md § 1.2 Supported providers and models
test "with a judge_provider or judge_model it does not know, specrail exits 2 and lists its own" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.passing();
    const arena = s.arena_state.allocator();
    const Case = struct { provider: []const u8, model: []const u8, says: []const u8 };
    const cases = [_]Case{
        .{
            .provider = "openai",
            .model = "gemini-decision-2",
            .says = "judge_provider 'openai' is not one specrail supports; it supports gemini, " ++
                "typesafe, or none for no judge",
        },
        .{
            .provider = "gemini",
            .model = "jev-1.14.0",
            .says = "judge_model 'jev-1.14.0' is not one specrail supports from gemini; it " ++
                "supports gemini-decision-2, gemini-decision-1",
        },
        .{
            .provider = "typesafe",
            .model = "gemini-decision-2",
            .says = "judge_model 'gemini-decision-2' is not one specrail supports from " ++
                "typesafe; it supports jev-1.14.0",
        },
    };
    for (cases) |c| {
        try s.write("specrail.toml", try arena.print(
            "spec_root = \"specs\"\njudge_provider = \"{s}\"\njudge_model = \"{s}\"\n",
            .{ c.provider, c.model },
        ));
        for ([_][]const u8{ "check", "judge" }) |command| {
            const o = try s.runAtRoot(&.{command});
            try testing.expectEqual(@as(u8, 2), o.code);
            try sandbox.expectContains(o.stderr, c.says);
        }
    }
}

// specrail: verifies specs/cli/judge.spec.md § 1.3 Minimum confidence
test "the minimum confidence is a whole percent, 80 unless set, for a project with a judge" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const judged = "spec_root = \"specs\"\njudge_provider = \"gemini\"\n" ++
        "judge_model = \"gemini-decision-1\"\n";
    try testing.expectEqual(@as(u8, 80), (try parseText(arena, judged)).ok.judge.?.confidence_min);
    const set = try std.mem.concat(arena, u8, &.{ judged, "judge_min_confidence = 95\n" });
    try testing.expectEqual(@as(u8, 95), (try parseText(arena, set)).ok.judge.?.confidence_min);
    for ([_][]const u8{ "0", "101", "-5", "\"80\"" }) |value| {
        const text = try arena.print("{s}judge_min_confidence = {s}\n", .{ judged, value });
        try expectErr(
            try parseText(arena, text),
            "4:1: error: 'judge_min_confidence' must be an integer from 1 to 100",
        );
    }
    try expectErr(
        try parseText(arena, "spec_root = \"specs\"\njudge_min_confidence = 90"),
        "2:1: error: 'judge_min_confidence' needs 'judge_provider'",
    );
    for ([_][]const u8{ "90", "500" }) |value| {
        const text = try arena.print(
            "spec_root = \"specs\"\njudge_provider = \"none\"\njudge_min_confidence = {s}\n",
            .{value},
        );
        try testing.expectEqual(@as(?Judge, null), (try parseText(arena, text)).ok.judge);
    }
}

// specrail: verifies specs/cli/judge.spec.md § 1.6.1 Absent words
test "each of the judge's words that specrail.toml leaves out is the provider's own" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const judged = "spec_root = \"specs\"\njudge_provider = \"gemini\"\n" ++
        "judge_model = \"gemini-decision-1\"\n";
    const own = Provider.gemini.wording();
    // Without any of the three, all the words are the provider's.
    const plain = (try parseText(arena, judged)).ok.judge.?;
    try testing.expectEqualDeep(own, plain.wording());
    // With the question and no worded, yes is still the provider's.
    const reworded = try std.mem.concat(arena, u8, &.{
        judged,
        "judge_question = \"Is {sentence} verified{on_platform}?\"\njudge_no = \"No.\"\n",
    });
    const w = (try parseText(arena, reworded)).ok.judge.?.wording();
    try testing.expectEqualStrings("Is {sentence} verified{on_platform}?", w.question);
    try testing.expectEqualStrings(own.yes_means, w.yes_means);
    try testing.expectEqualStrings("No.", w.no_means);
}

// specrail: verifies specs/cli/judge.spec.md § 1.6.4 Invalid wording
test "with words for the judge that cannot be used, commands exit 2 and say why" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.passing();
    const judged = "spec_root = \"specs\"\njudge_provider = \"gemini\"\n" ++
        "judge_model = \"gemini-decision-1\"\n";
    const Case = struct { toml: []const u8, says: []const u8 };
    const cases = [_]Case{
        .{
            .toml = "spec_root = \"specs\"\njudge_no = \"No.\"\n",
            .says = "2:1: error: 'judge_no' needs 'judge_provider'",
        },
        .{
            .toml = judged ++ "judge_yes = 1\n",
            .says = "4:1: error: 'judge_yes' must be a string",
        },
        .{
            .toml = judged ++ "judge_question = \"{sentence}{platform}\"\n",
            .says = "{platform} is not a placeholder",
        },
        .{
            .toml = judged ++ "judge_question = \"Is it verified?\"\n",
            .says = "4:1: error: 'judge_question' cannot word the question: it must quote " ++
                "the requirement's sentence, as {sentence}",
        },
    };
    for (cases) |c| {
        try s.write("specrail.toml", c.toml);
        for ([_][]const u8{ "check", "fmt" }) |command| {
            const o = try s.runAtRoot(&.{command});
            try testing.expectEqual(@as(u8, 2), o.code);
            try sandbox.expectContains(o.stderr, c.says);
        }
    }
}

// specrail: verifies specs/cli/judge.spec.md § 1.7 Concurrency
test "judge has the provider's number of requests in flight unless specrail.toml says" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const judged = "spec_root = \"specs\"\njudge_provider = \"gemini\"\n" ++
        "judge_model = \"gemini-decision-1\"\n";
    try testing.expectEqual(@as(u8, 16), (try parseText(arena, judged)).ok.judge.?.jobs());
    const jev = try std.mem.replaceOwned(u8, arena, judged, "\"gemini\"", "\"typesafe\"");
    const typesafe = try std.mem.replaceOwned(u8, arena, jev, "gemini-decision-1", "jev-1.14.0");
    try testing.expectEqual(@as(u8, 64), (try parseText(arena, typesafe)).ok.judge.?.jobs());
    const set = try std.mem.concat(arena, u8, &.{ judged, "judge_concurrency = 128\n" });
    try testing.expectEqual(@as(u8, 128), (try parseText(arena, set)).ok.judge.?.jobs());
    for ([_][]const u8{ "0", "129", "\"8\"" }) |value| {
        const text = try arena.print("{s}judge_concurrency = {s}\n", .{ judged, value });
        try expectErr(
            try parseText(arena, text),
            "4:1: error: 'judge_concurrency' must be an integer from 1 to 128",
        );
    }
    try expectErr(
        try parseText(arena, "spec_root = \"specs\"\njudge_concurrency = 8"),
        "2:1: error: 'judge_concurrency' needs 'judge_provider'",
    );
    const off = "spec_root = \"specs\"\njudge_provider = \"none\"\njudge_concurrency = 0\n";
    try testing.expectEqual(@as(?Judge, null), (try parseText(arena, off)).ok.judge);
}

// specrail: verifies specs/cli/judge.spec.md § 1.7 Concurrency
test "with a judge_concurrency that cannot be used, specrail exits 2, unless the judge is none" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.passing();
    const arena = s.arena_state.allocator();
    const root = "spec_root = \"specs\"\n";
    const judged = root ++ "judge_provider = \"gemini\"\njudge_model = \"gemini-decision-2\"\n";
    const needs = "'judge_concurrency' needs 'judge_provider'";
    const range = "'judge_concurrency' must be an integer from 1 to 128";
    const cases = [_]struct { toml: []const u8, says: []const u8 }{
        .{ .toml = root ++ "judge_concurrency = 8\n", .says = needs },
        .{ .toml = judged ++ "judge_concurrency = 0\n", .says = range },
        .{ .toml = judged ++ "judge_concurrency = 129\n", .says = range },
        .{ .toml = judged ++ "judge_concurrency = \"8\"\n", .says = range },
    };
    for (cases) |c| {
        try s.write("specrail.toml", c.toml);
        const o = try s.runAtRoot(&.{"check"});
        try testing.expectEqual(@as(u8, 2), o.code);
        try sandbox.expectContains(o.stderr, c.says);
    }
    for ([_][]const u8{ "8", "0", "129", "\"8\"" }) |value| {
        const none = root ++ "judge_provider = \"none\"\njudge_concurrency = {s}\n";
        try s.write("specrail.toml", try arena.print(none, .{value}));
        try testing.expectEqual(@as(u8, 0), (try s.runAtRoot(&.{"check"})).code);
    }
}

/// The `[[platforms]]` entries of `specrail.toml` text that declares them,
/// or the test fails.
fn platformsOf(arena: Allocator, entries: []const u8) ![]const Platform {
    const text = try std.mem.concat(arena, u8, &.{ "spec_root = \"specs\"\n", entries });
    return switch (try parseText(arena, text)) {
        .ok => |cfg| cfg.platforms,
        .err => |d| {
            std.debug.print("{s}\n", .{try diag.text(arena, d)});
            return error.TestUnexpectedResult;
        },
    };
}

/// The error `specrail.toml` text that declares `entries` gives.
fn platformsError(arena: Allocator, entries: []const u8) Allocator.Error!Result {
    const text = try std.mem.concat(arena, u8, &.{ "spec_root = \"specs\"\n", entries });
    return parseText(arena, text);
}

// specrail: verifies specs/config.spec.md § 2.9.1 Platforms and groups
test "a [[platforms]] entry with include is a platform, one with members a group, and no other" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A platform may also have exclude.
    const platforms = try platformsOf(arena,
        \\[[platforms]]
        \\name    = "android"
        \\include = ["clients/android/**"]
        \\
        \\[[platforms]]
        \\name    = "ios"
        \\include = ["clients/ios/**"]
        \\exclude = ["clients/ios/Fixtures/**"]
        \\
        \\[[platforms]]
        \\name    = "mobile"
        \\members = ["android", "ios"]
        \\
    );
    try testing.expectEqual(@as(usize, 3), platforms.len);
    try testing.expect(!platforms[0].isGroup());
    try testing.expectEqualStrings("clients/android/**", platforms[0].include[0]);
    try testing.expect(!platforms[1].isGroup());
    try testing.expectEqual(@as(u32, 6), platforms[1].line);
    try testing.expectEqualStrings("clients/ios/Fixtures/**", platforms[1].exclude[0]);
    try testing.expect(platforms[2].isGroup());
    // Any other entry makes specrail say why, and exit with status 2.
    const cases = [_]struct { entries: []const u8, needle: []const u8 }{
        .{
            .entries = "[[platforms]]\nname = \"a\"\ninclude = []\nmembers = [\"b\"]\n",
            .needle = "'a' has both 'include', which makes it a platform, and 'members'",
        },
        .{ .entries = "[[platforms]]\nname = \"a\"\n", .needle = "'a' needs 'include'" },
        .{
            .entries = "[[platforms]]\nname = \"a\"\nexclude = [\"x\"]\nmembers = [\"b\"]\n",
            .needle = "'a' has 'exclude' without 'include'",
        },
        .{
            .entries = "[[platforms]]\ninclude = [\"x\"]\n",
            .needle = "2:1: error: a [[platforms]] entry needs a 'name'",
        },
    };
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.passing();
    for (cases) |c| {
        try expectErr(try platformsError(arena, c.entries), c.needle);
        const text = try std.mem.concat(arena, u8, &.{ "spec_root = \"specs\"\n", c.entries });
        try s.write("specrail.toml", text);
        const o = try s.runAtRoot(&.{"check"});
        try testing.expectEqual(@as(u8, 2), o.code);
        try sandbox.expectContains(o.stderr, c.needle);
    }
}

// specrail: verifies specs/config.spec.md § 2.9.3 Group members
test "a group's members are platforms declared before or after it, and nothing else" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Phones is declared before its members, and mobile after them.
    const platforms = try platformsOf(arena,
        \\[[platforms]]
        \\name    = "phones"
        \\members = ["android", "ios"]
        \\
        \\[[platforms]]
        \\name    = "android"
        \\include = ["clients/android/**"]
        \\
        \\[[platforms]]
        \\name    = "ios"
        \\include = ["clients/ios/**"]
        \\
        \\[[platforms]]
        \\name    = "mobile"
        \\members = ["android", "ios"]
        \\
    );
    try testing.expectEqual(@as(usize, 4), platforms.len);
    // Each member is the index of the entry it names.
    try testing.expectEqualSlices(usize, &.{ 1, 2 }, platforms[0].members.?);
    try testing.expectEqualSlices(usize, &.{ 1, 2 }, platforms[3].members.?);
    // Any other members make specrail say why, and exit with status 2.
    const cases = [_]struct { entries: []const u8, needle: []const u8 }{
        .{
            .entries = "[[platforms]]\nname = \"g\"\nmembers = []\n",
            .needle = "the group 'g' must have at least one member",
        },
        .{
            .entries = "[[platforms]]\nname = \"g\"\nmembers = [\"ios\"]\n",
            .needle = "'ios', a member of 'g', is not declared in a [[platforms]] entry",
        },
        .{
            .entries = "[[platforms]]\nname = \"a\"\ninclude = [\"x\"]\n" ++
                "[[platforms]]\nname = \"g\"\nmembers = [\"a\"]\n" ++
                "[[platforms]]\nname = \"h\"\nmembers = [\"g\"]\n",
            .needle = "'g', a member of 'h', is a group; a group's members are platforms",
        },
        .{
            .entries = "[[platforms]]\nname = \"g\"\nmembers = \"a\"\n",
            .needle = "'members' must be an array of the names of platforms",
        },
    };
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.passing();
    for (cases) |c| {
        try expectErr(try platformsError(arena, c.entries), c.needle);
        const text = try std.mem.concat(arena, u8, &.{ "spec_root = \"specs\"\n", c.entries });
        try s.write("specrail.toml", text);
        const o = try s.runAtRoot(&.{"check"});
        try testing.expectEqual(@as(u8, 2), o.code);
        try sandbox.expectContains(o.stderr, c.needle);
    }
}

// specrail: verifies specs/config.spec.md § 2.9.2 Platform names
test "a platform name is lowercase letters, digits and '-', and declared once" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ok = try platformsOf(arena, "[[platforms]]\nname = \"apple-tv2\"\ninclude = []\n");
    try testing.expectEqualStrings("apple-tv2", ok[0].name);
    for ([_][]const u8{ "\"\"", "\"iOS\"", "\"mac_os\"", "\"a b\"", "1" }) |name| {
        const entries = try arena.print("[[platforms]]\nname = {s}\ninclude = []\n", .{name});
        const r = try platformsError(arena, entries);
        try testing.expect(r == .err);
    }
    try expectErr(
        try platformsError(arena, "[[platforms]]\nname = \"mac_os\"\ninclude = []\n"),
        "'mac_os' is not a platform name; use lowercase letters, digits and '-'",
    );
    try expectErr(try platformsError(arena,
        \\[[platforms]]
        \\name    = "ios"
        \\include = []
        \\[[platforms]]
        \\name    = "ios"
        \\members = ["ios"]
        \\
    ), "5:1: error: 'ios' is declared twice; the first [[platforms]] entry with that name " ++
        "is on line 2");
}

// specrail: verifies specs/config.spec.md § 2.9.6 Entry keys
test "a key after the first [[platforms]] belongs to its entry, and is an error there" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectErr(try platformsError(arena,
        \\[[platforms]]
        \\name    = "ios"
        \\include = []
        \\
        \\claim_branch = "trunk"
        \\
    ), "6:1: error: unknown key 'claim_branch' in a [[platforms]] entry, whose keys are " ++
        "name, include, exclude and members; the keys of specrail.toml itself go before its " ++
        "first [[platforms]]");
}

// specrail: verifies specs/config.spec.md § 2.9.6 Entry keys
test "with any other key in a [[platforms]] entry, commands exit 2 and say where keys go" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try s.passing();
    // The four keys an entry can have, in a platform's entry and a group's.
    const platform = "[[platforms]]\nname = \"ios\"\ninclude = [\"ios/**\"]\nexclude = []\n";
    const group = "[[platforms]]\nname = \"mobile\"\nmembers = [\"ios\"]\n";
    const entries = "spec_root = \"specs\"\n" ++ platform ++ group;
    try s.write("specrail.toml", entries);
    try testing.expectEqual(@as(u8, 0), (try s.runAtRoot(&.{"check"})).code);
    // A misspelled key, a key of specrail.toml itself, and one of a section.
    for ([_][]const u8{ "includes", "claim_branch", "spec_root", "status" }) |key| {
        const line = try arena.print("{s} = \"x\"\n", .{key});
        const in_platform = try std.mem.replaceOwned(u8, arena, entries, "exclude = []\n", line);
        const in_group = try std.mem.concat(arena, u8, &.{ entries, line });
        for ([_][]const u8{ in_platform, in_group }, [_]usize{ 5, 9 }) |text, at| {
            try s.write("specrail.toml", text);
            const says = try arena.print("specrail.toml:{d}:1: error: unknown key '{s}' in a " ++
                "[[platforms]] entry, whose keys are name, include, exclude and members; the " ++
                "keys of specrail.toml itself go before its first [[platforms]] " ++
                "[unknown-platform-entry-key]\n", .{ at, key });
            for ([_][]const u8{ "check", "fmt" }) |command| {
                const o = try s.runAtRoot(&.{command});
                try testing.expectEqual(@as(u8, 2), o.code);
                try testing.expectEqualStrings(says, o.stderr);
            }
        }
    }
}

// specrail: verifies specs/format/links.spec.md § 5.1 Default flavor
test "a project's Markdown flavor is github unless specrail.toml names another" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const absent = (try parseText(arena, "spec_root = \"specs\"")).ok;
    try testing.expectEqual(flavors.Flavor.github, absent.markdown_flavor);
    const named = (try parseText(arena, "spec_root = \"specs\"\nmarkdown_flavor = \"gitlab\"")).ok;
    try testing.expectEqual(flavors.Flavor.gitlab, named.markdown_flavor);
}

// specrail: verifies specs/format/links.spec.md § 5.2 Supported flavors
test "a markdown_flavor that names no supported flavor makes commands exit 2, listing them" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.passing();
    const values = [_][]const u8{ "\"bitbucket\"", "1", "\"GitHub\"" };
    for (values) |value| {
        const text = try std.mem.concat(s.arena_state.allocator(), u8, &.{
            "spec_root = \"specs\"\nmarkdown_flavor = ", value, "\n",
        });
        try s.write("specrail.toml", text);
        const o = try s.runAtRoot(&.{"check"});
        try testing.expectEqual(@as(u8, 2), o.code);
        try sandbox.expectContains(o.stderr, "2:1: error: 'markdown_flavor' must name a flavor " ++
            "specrail supports: github and gitlab");
    }
}

// specrail: verifies specs/cli.spec.md § 3.2.12 Configuration codes
test "check reports each problem of specrail.toml's keys under its code" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try s.write("specs/a.spec.md", "# § 1 One\n\nIt MUST work.\n");
    try s.write("a-file", "");
    try s.symlink("specs", "linked");
    const judge = "spec_root = \"specs\"\njudge_provider = \"gemini\"\n" ++
        "judge_model = \"gemini-decision-2\"\n";
    const ios = "[[platforms]]\nname = \"ios\"\ninclude = [\"ios/**\"]\n";
    // The text of specrail.toml, and the line of the error.
    const Case = struct { toml: []const u8, line: u32, code: diag.Code };
    const cases = [_]Case{
        .{ .toml = "spec_root = 3\n", .line = 1, .code = .wrong_config_type },
        .{
            .toml = "spec_root = \"specs\"\nowner = \"me\"\n",
            .line = 2,
            .code = .unknown_config_key,
        },
        .{
            .toml = "spec_root = \"specs\"\n[[suites]]\nname = \"x\"\n",
            .line = 2,
            .code = .unknown_config_table,
        },
        .{ .toml = "claim_branch = \"main\"\n", .line = 1, .code = .missing_spec_root },
        .{ .toml = "spec_root = \"../specs\"\n", .line = 1, .code = .spec_root_outside_project },
        .{ .toml = "spec_root = \"gone\"\n", .line = 1, .code = .spec_root_not_found },
        .{ .toml = "spec_root = \"a-file\"\n", .line = 1, .code = .spec_root_not_directory },
        .{ .toml = "spec_root = \"linked\"\n", .line = 1, .code = .spec_root_symbolic_link },
        .{
            .toml = "spec_root = \"specs\"\nclaim_max_hours = 0\n",
            .line = 2,
            .code = .invalid_claim_max_hours,
        },
        .{
            .toml = "spec_root = \"specs\"\nmax_verifies_per_test = 0\n",
            .line = 2,
            .code = .invalid_max_verifies_per_test,
        },
        .{
            .toml = judge ++ "judge_min_confidence = 101\n",
            .line = 4,
            .code = .invalid_judge_min_confidence,
        },
        .{
            .toml = judge ++ "judge_concurrency = 0\n",
            .line = 4,
            .code = .invalid_judge_concurrency,
        },
        .{
            .toml = "spec_root = \"specs\"\nmarkdown_flavor = \"bitbucket\"\n",
            .line = 2,
            .code = .unsupported_markdown_flavor,
        },
        .{
            .toml = "spec_root = \"specs\"\njudge_model = \"gemini-decision-2\"\n",
            .line = 2,
            .code = .judge_provider_missing,
        },
        .{
            .toml = "spec_root = \"specs\"\njudge_provider = \"gemini\"\n",
            .line = 2,
            .code = .judge_model_missing,
        },
        .{
            .toml = "spec_root = \"specs\"\njudge_provider = \"openai\"\njudge_model = \"x\"\n",
            .line = 2,
            .code = .unsupported_judge_provider,
        },
        .{
            .toml = "spec_root = \"specs\"\njudge_provider = \"gemini\"\n" ++
                "judge_model = \"gemini-9\"\n",
            .line = 3,
            .code = .unsupported_judge_model,
        },
        .{
            .toml = judge ++ "judge_question = \"Is {sentnce} verified?\"\n",
            .line = 4,
            .code = .unknown_question_placeholder,
        },
        .{
            .toml = judge ++ "judge_question = \"Is it verified?\"\n",
            .line = 4,
            .code = .question_without_sentence,
        },
        .{
            .toml = "spec_root = \"specs\"\n[[platforms]]\ninclude = [\"ios/**\"]\n",
            .line = 2,
            .code = .unnamed_platform_entry,
        },
        .{
            .toml = "spec_root = \"specs\"\n" ++ ios ++ "members = [\"ios\"]\n",
            .line = 2,
            .code = .platform_and_group,
        },
        .{
            .toml = "spec_root = \"specs\"\n[[platforms]]\nname = \"ios\"\n",
            .line = 2,
            .code = .neither_platform_nor_group,
        },
        .{
            .toml = "spec_root = \"specs\"\n[[platforms]]\nname = \"ios\"\nexclude = [\"ios/x\"]\n",
            .line = 2,
            .code = .exclude_without_include,
        },
        .{
            .toml = "spec_root = \"specs\"\n[[platforms]]\nname = \"iOS\"\n" ++
                "include = [\"ios/**\"]\n",
            .line = 3,
            .code = .invalid_platform_name,
        },
        .{
            .toml = "spec_root = \"specs\"\n" ++ ios ++ ios,
            .line = 5,
            .code = .duplicate_platform,
        },
        .{
            .toml = "spec_root = \"specs\"\n[[platforms]]\nname = \"mobile\"\nmembers = []\n",
            .line = 4,
            .code = .empty_group,
        },
        .{
            .toml = "spec_root = \"specs\"\n" ++ ios ++
                "[[platforms]]\nname = \"mobile\"\nmembers = [\"ios\"]\n" ++
                "[[platforms]]\nname = \"all\"\nmembers = [\"mobile\"]\n",
            .line = 10,
            .code = .group_in_group,
        },
        .{
            .toml = "spec_root = \"specs\"\n[[platforms]]\nname = \"mobile\"\n" ++
                "members = [\"web\"]\n",
            .line = 4,
            .code = .undeclared_group_member,
        },
        .{
            .toml = "spec_root = \"specs\"\n" ++ ios ++ "owner = \"me\"\n",
            .line = 5,
            .code = .unknown_platform_entry_key,
        },
        .{
            .toml = "spec_root = \"specs\"\nwarnings_as_errors = [\"uncovered-leaf\"]\n",
            .line = 2,
            .code = .unknown_warning_code,
        },
    };
    for (cases) |c| {
        errdefer std.debug.print("specrail.toml:\n{s}\n", .{c.toml});
        try s.write("specrail.toml", c.toml);
        const o = try s.runAtRoot(&.{"check"});
        try testing.expectEqual(@as(u8, 2), o.code);
        const at = try arena.print("specrail.toml:{d}", .{c.line});
        try sandbox.expectCoded(o.stderr, .{ .where = at, .code = c.code });
    }
}

// specrail: verifies specs/config.spec.md § 2.11 Warnings as errors
test "warnings_as_errors takes the codes of warnings, and nothing else" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try s.passing();
    // Codes of warnings, and none: each project runs.
    for ([_][]const u8{ "[\"broad-test\", \"kept-verdict\"]", "[]" }) |codes| {
        try s.write("specrail.toml", try arena.print("spec_root = \"specs\"\n" ++
            "warnings_as_errors = {s}\n", .{codes}));
        try testing.expectEqual(@as(u8, 0), (try s.runAtRoot(&.{"check"})).code);
    }
    // Not an array of strings, the code of an error, and no code at all.
    const all = "the codes of warnings are reference-in-no-platform, broad-test, " ++
        "leaf-without-requirement, platform-status-changes-nothing and kept-verdict";
    const Case = struct { value: []const u8, says: []const u8 };
    const cases = [_]Case{
        .{
            .value = "\"broad-test\"",
            .says = "'warnings_as_errors' must be an array of strings, not a string",
        },
        .{
            .value = "[1]",
            .says = "'warnings_as_errors' names warnings by their codes, as strings, not an " ++
                "integer",
        },
        .{ .value = "[\"uncovered-leaf\"]", .says = "'uncovered-leaf' is not the code of a " ++
            "warning; " ++ all },
        .{ .value = "[\"broad-tests\"]", .says = "'broad-tests' is not the code of a warning; " ++
            all },
    };
    for (cases) |c| {
        errdefer std.debug.print("warnings_as_errors = {s}\n", .{c.value});
        try s.write("specrail.toml", try arena.print("spec_root = \"specs\"\n" ++
            "warnings_as_errors = {s}\n", .{c.value}));
        const o = try s.runAtRoot(&.{"check"});
        try testing.expectEqual(@as(u8, 2), o.code);
        try sandbox.expectContains(o.stderr, c.says);
    }
}
