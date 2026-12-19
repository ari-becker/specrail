//! Platforms in spec files. A section's scope is the set of platforms its
//! requirements must be verified on, worked out from the `platforms` keys and
//! exclusions on it and above it, with groups expanded by the `[[platforms]]`
//! entries of `specrail.toml`. Reading metadata needs no configuration; this
//! is where the names it holds meet the entries that declare them.

const std = @import("std");
const Allocator = std.mem.Allocator;

const config = @import("../config.zig");
const diag = @import("../diag.zig");
const files = @import("../files.zig");
const spec = @import("spec.zig");

/// A set of platforms, by index into the declared entries. It never holds a
/// group's index, since a group stands for its members.
pub const Set = std.bit_set.Dynamic;

/// Each section's scope, by the section's index in its file; null for a
/// section without a `platforms` key on it or above it.
pub const Scopes = []const ?Set;

/// Works out the scope of each section of `file`, and reports the names in
/// its metadata that `declared` does not let it use where they are written.
///
/// A section's scope starts from its parent's, or from every platform when
/// no section above it has one; a `platforms` key narrows it to the platforms
/// it names, and the section's exclusions take platforms out of it.
pub fn resolve(
    arena: Allocator,
    file: *const spec.SpecFile,
    declared: []const config.Platform,
    out: *diag.List,
) Allocator.Error!Scopes {
    var r: Resolver = .{ .arena = arena, .file = file, .declared = declared, .out = out };
    const scopes = try arena.alloc(?Set, file.sections.len);
    for (file.sections, 0..) |s, i| {
        const parent: ?Set = if (s.parent) |at| scopes[at] else null;
        const m = s.metadata orelse {
            scopes[i] = parent;
            continue;
        };
        r.quiet = false;
        // The scope before the section's own exclusions.
        const named = if (m.platforms) |names| try r.narrow(s, names, parent) else parent;
        const scope = try r.exclude(s, m.platform_keys, named);
        try r.checkKeys(s, m.platform_keys, scope);
        const emptied = if (scope) |set| set.count() == 0 else false;
        const was_empty = if (parent) |set| set.count() == 0 else false;
        if (emptied and !was_empty and !r.quiet) try r.report(
            .empty_scope,
            .{ .line = s.line, .column = 1 },
            "§ {s} {s} has no platform left in its scope; remove the section, or the key " ++
                "that narrows or excludes its last platforms",
            .{ s.number, s.title },
        );
        scopes[i] = scope;
    }
    return scopes;
}

/// A section's scope, worked out from its parent's: before its own
/// exclusions, and after them. Both are null for a section without a scope.
pub const Placed = struct {
    before: ?Set,
    scope: ?Set,
};

/// The scope a section with the metadata `m` gets under a parent whose scope
/// is `parent`, by the rules `resolve` follows: its `platforms` narrow the
/// parent's scope, each group standing for its members, and its exclusions
/// take platforms out. A name `resolve` reports counts for nothing.
pub fn scopeUnder(
    arena: Allocator,
    declared: []const config.Platform,
    parent: ?Set,
    m: ?spec.Metadata,
) Allocator.Error!Placed {
    const meta = m orelse return .{ .before = parent, .scope = parent };
    var before: ?Set = parent;
    if (meta.platforms) |names| {
        var set: Set = try .initEmpty(arena, declared.len);
        for (names) |n| {
            const i = indexOf(declared, n.name) orelse continue;
            var named: Set = try .initEmpty(arena, declared.len);
            if (declared[i].members) |members| {
                for (members) |x| named.set(x);
            } else named.set(i);
            if (parent) |above| named.setIntersection(above);
            set.setUnion(named);
        }
        before = set;
    }
    const from = before orelse return .{ .before = null, .scope = null };
    var scope = try from.clone(arena);
    for (meta.platform_keys) |k| {
        if (k.base != .excluded) continue;
        const i = indexOf(declared, k.platform) orelse continue;
        if (!declared[i].isGroup()) scope.unset(i);
    }
    return .{ .before = before, .scope = scope };
}

/// The platforms the entry at `i` of `declared` stands for: itself, or a
/// group's members.
pub fn expand(arena: Allocator, declared: []const config.Platform, i: usize) Allocator.Error!Set {
    var set: Set = try .initEmpty(arena, declared.len);
    if (declared[i].members) |members| {
        for (members) |m| set.set(m);
    } else set.set(i);
    return set;
}

/// The index of the entry named `name` among `declared`.
pub fn indexOf(declared: []const config.Platform, name: []const u8) ?usize {
    for (declared, 0..) |p, i| {
        if (std.mem.eql(u8, p.name, name)) return i;
    }
    return null;
}

/// The status of the cell of the section at `i` of `file` for the platform
/// `name`: the less finished of the section's effective status and its status
/// for that platform alone. An override can only hold a cell back.
pub fn cellStatus(file: *const spec.SpecFile, i: usize, name: []const u8) spec.Status {
    const own = spec.platformStatus(file.sections, i, name).status;
    return file.sections[i].effective.lessFinished(own);
}

/// The least finished of the cells of the section at `i` of `file`, whose
/// scope is `scope`; null when the scope is empty.
pub fn leastCell(
    file: *const spec.SpecFile,
    i: usize,
    scope: Set,
    declared: []const config.Platform,
) ?spec.Status {
    var least: ?spec.Status = null;
    var it = scope.iterator(.{});
    while (it.next()) |at| {
        const status = cellStatus(file, i, declared[at].name);
        least = if (least) |l| l.lessFinished(status) else status;
    }
    return least;
}

/// Whether any cell of the section at `i` of `file`, whose scope is
/// `scope`, is built: a section with a scope is in the product once it is on
/// one of its platforms.
pub fn anyBuilt(
    file: *const spec.SpecFile,
    i: usize,
    scope: Set,
    declared: []const config.Platform,
) bool {
    var it = scope.iterator(.{});
    while (it.next()) |at| {
        if (cellStatus(file, i, declared[at].name).isBuilt()) return true;
    }
    return false;
}

/// The status of the section at `i` of `file`, whose scope is `scope`, in
/// words: for a section without a scope, its effective status; for one with
/// a scope, `done` when each of its cells is done, and otherwise the status of
/// each cell that is not, with its platform, such as `planned on windows`.
pub fn describe(
    arena: Allocator,
    file: *const spec.SpecFile,
    i: usize,
    scope: ?Set,
    declared: []const config.Platform,
) Allocator.Error![]const u8 {
    const effective = file.sections[i].effective.name();
    const set = scope orelse return effective;
    if (set.count() == 0) return effective;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    var it = set.iterator(.{});
    while (it.next()) |at| {
        const status = cellStatus(file, i, declared[at].name);
        if (status == .done) continue;
        if (out.items.len > 0) try out.appendSlice(arena, ", ");
        try out.print(arena, "{s} on {s}", .{ status.name(), declared[at].name });
    }
    if (out.items.len == 0) return "done";
    return out.toOwnedSlice(arena);
}

/// The `excluded_<platform>` keys on the section at `i` of `file` and above
/// it, nearest first.
pub fn exclusions(
    arena: Allocator,
    file: *const spec.SpecFile,
    i: usize,
) Allocator.Error![]const spec.PlatformKey {
    var out: std.ArrayList(spec.PlatformKey) = .empty;
    errdefer out.deinit(arena);
    var at: ?usize = i;
    // Each step moves to a parent, which comes earlier in the file.
    while (at) |x| {
        if (file.sections[x].metadata) |m| {
            for (m.platform_keys) |k| {
                if (k.base == .excluded) try out.append(arena, k);
            }
        }
        at = file.sections[x].parent;
    }
    return out.toOwnedSlice(arena);
}

/// The names of the platforms in `set`, in the order they are declared,
/// joined by `, `.
pub fn nameList(
    arena: Allocator,
    set: Set,
    declared: []const config.Platform,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    var it = set.iterator(.{});
    while (it.next()) |at| {
        if (out.items.len > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, declared[at].name);
    }
    return out.toOwnedSlice(arena);
}

/// The platforms the file at `path` belongs to.
pub fn ofFile(
    arena: Allocator,
    path: []const u8,
    declared: []const config.Platform,
) Allocator.Error!Set {
    var set: Set = try .initEmpty(arena, declared.len);
    for (declared, 0..) |p, i| {
        if (try files.inPlatform(arena, path, p)) set.set(i);
    }
    return set;
}

/// The state of `resolve` for one file.
const Resolver = struct {
    arena: Allocator,
    file: *const spec.SpecFile,
    declared: []const config.Platform,
    out: *diag.List,
    /// A name in the section's `platforms` was reported, so an empty scope
    /// that follows from it is not reported again.
    quiet: bool = false,

    fn report(
        r: *Resolver,
        code: diag.Code,
        at: diag.Position,
        comptime format: []const u8,
        args: anytype,
    ) Allocator.Error!void {
        try r.out.append(r.arena, .{
            .path = r.file.path,
            .line = at.line,
            .column = at.column,
            .severity = .err,
            .code = code,
            .message = try r.arena.print(format, args),
        });
    }

    /// Warns at the `status_<platform>` key `k` of `s` when it is more
    /// finished than the section's effective status: a cell takes the less
    /// finished of the two, so it holds nothing back, and says nothing.
    fn warnNoEffect(r: *Resolver, s: spec.Section, k: spec.PlatformKey) Allocator.Error!void {
        if (k.base != .status) return;
        const own = k.value.status;
        if (own.progress() <= s.effective.progress()) return;
        try r.out.append(r.arena, .{
            .path = r.file.path,
            .line = k.line,
            .column = k.column,
            .severity = .warning,
            .code = .platform_status_changes_nothing,
            .message = try r.arena.print(
                "'status_{s}' is {s}, but § {s} {s} is {s}, and a cell takes the less finished " ++
                    "of the two: set the section's status to {s}, and the status of each " ++
                    "platform still behind",
                .{ k.platform, own.name(), s.number, s.title, s.effective.name(), own.name() },
            ),
        });
    }

    fn index(r: *const Resolver, name: []const u8) ?usize {
        for (r.declared, 0..) |p, i| {
            if (std.mem.eql(u8, p.name, name)) return i;
        }
        return null;
    }

    /// The platforms the entry at `i` stands for: itself, or a group's
    /// members.
    fn expand(r: *const Resolver, i: usize) Allocator.Error!Set {
        var set: Set = try .initEmpty(r.arena, r.declared.len);
        if (r.declared[i].members) |members| {
            for (members) |m| set.set(m);
        } else set.set(i);
        return set;
    }

    /// The scope a section's `platforms` key gives it under a parent whose
    /// scope is `parent`: the platforms it names, within the parent's.
    fn narrow(
        r: *Resolver,
        s: spec.Section,
        names: []const spec.Name,
        parent: ?Set,
    ) Allocator.Error!Set {
        var set: Set = try .initEmpty(r.arena, r.declared.len);
        for (names) |n| {
            const at: diag.Position = .{ .line = n.line, .column = n.column };
            const i = r.index(n.name) orelse {
                r.quiet = true;
                const msg = "'{s}' is not a platform or group declared in specrail.toml";
                try r.report(.undeclared_platform, at, msg, .{n.name});
                continue;
            };
            var named = try r.expand(i);
            if (parent) |above| {
                named.setIntersection(above);
                // A platform outside the parent's scope, or a group with no
                // member in it, narrows nothing.
                if (named.count() == 0) {
                    r.quiet = true;
                    try r.reportOutside(at, n.name, s);
                    continue;
                }
            }
            set.setUnion(named);
        }
        return set;
    }

    /// Reports `name`, written at `at` in the `platforms` of `s`, as naming
    /// nothing in the scope of the section's parent.
    fn reportOutside(
        r: *Resolver,
        at: diag.Position,
        name: []const u8,
        s: spec.Section,
    ) Allocator.Error!void {
        const parent = r.file.sections[s.parent.?];
        const kind = if (r.declared[r.index(name).?].isGroup()) "group" else "platform";
        try r.report(
            .platform_outside_parent_scope,
            at,
            "the {s} '{s}' is not in the scope of § {s} {s}, and a section can only narrow " ++
                "the scope above it",
            .{ kind, name, parent.number, parent.title },
        );
    }

    /// `named`, the scope of `s` before its own exclusions, without the
    /// platforms its `excluded_<platform>` keys take out.
    fn exclude(
        r: *Resolver,
        s: spec.Section,
        keys: []const spec.PlatformKey,
        named: ?Set,
    ) Allocator.Error!?Set {
        var scope = if (named) |set| try set.clone(r.arena) else null;
        for (keys) |k| {
            if (k.base != .excluded) continue;
            const i = try r.platformOf(k) orelse continue;
            if (scope) |*set| {
                if (named.?.isSet(i)) {
                    set.unset(i);
                    continue;
                }
            }
            try r.reportOutOfScope(k, s, .{
                .what = "it excludes",
                .code = .exclusion_outside_scope,
                .scoped = named != null,
            });
        }
        return scope;
    }

    /// Reports each per-platform key of `s`, other than an exclusion, that
    /// names a platform outside `scope`, the section's scope.
    fn checkKeys(
        r: *Resolver,
        s: spec.Section,
        keys: []const spec.PlatformKey,
        scope: ?Set,
    ) Allocator.Error!void {
        for (keys) |k| {
            if (k.base == .excluded) continue;
            const i = try r.platformOf(k) orelse continue;
            if (scope) |set| {
                if (set.isSet(i)) {
                    try r.warnNoEffect(s, k);
                    continue;
                }
            }
            try r.reportOutOfScope(k, s, .{
                .what = "it names",
                .code = .platform_key_outside_scope,
                .scoped = scope != null,
            });
        }
    }

    /// The index of the platform the key `k` names; null, once reported,
    /// when it names a group or nothing declared.
    fn platformOf(r: *Resolver, k: spec.PlatformKey) Allocator.Error!?usize {
        const at: diag.Position = .{ .line = k.line, .column = k.column };
        const key = try k.key(r.arena);
        const i = r.index(k.platform) orelse {
            const msg = "'{s}' names '{s}', which is not a platform declared in specrail.toml";
            try r.report(.undeclared_platform, at, msg, .{ key, k.platform });
            return null;
        };
        if (r.declared[i].isGroup()) {
            const msg = "'{s}' names the group '{s}', and a per-platform key names a platform";
            try r.report(.group_in_platform_key, at, msg, .{ key, k.platform });
            return null;
        }
        return i;
    }

    /// How a per-platform key falls outside a section's scope.
    const Outside = struct {
        /// What the key does with its platform, such as "it excludes".
        what: []const u8,
        /// The code of a key outside a scope that the section has.
        code: diag.Code,
        /// Whether the section has a scope at all.
        scoped: bool,
    };

    /// Reports the per-platform key `k` of `s` as naming a platform that is
    /// not in the section's scope.
    fn reportOutOfScope(
        r: *Resolver,
        k: spec.PlatformKey,
        s: spec.Section,
        outside: Outside,
    ) Allocator.Error!void {
        const at: diag.Position = .{ .line = k.line, .column = k.column };
        const key = try k.key(r.arena);
        if (!outside.scoped) return r.report(
            .platform_key_without_scope,
            at,
            "'{s}' needs a scope: name the platforms of § {s} {s} with a 'platforms' key on it " ++
                "or above it",
            .{ key, s.number, s.title },
        );
        try r.report(
            outside.code,
            at,
            "'{s}' is outside the scope of § {s} {s}: {s} {s}, which is not among its platforms",
            .{ key, s.number, s.title, outside.what, k.platform },
        );
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

const sandbox = @import("../testing/sandbox.zig");

/// Three platforms, then the groups `mobile`, of Android and iOS, and
/// `clients`, of all three.
const test_platforms = [_]config.Platform{
    .{ .name = "android", .line = 1, .include = &.{"android/**"} },
    .{ .name = "ios", .line = 4, .include = &.{"ios/**"} },
    .{ .name = "windows", .line = 7, .include = &.{"windows/**"} },
    .{ .name = "mobile", .line = 10, .members = &.{ 0, 1 } },
    .{ .name = "clients", .line = 13, .members = &.{ 0, 1, 2 } },
};

/// A spec file whose scopes are worked out, and the errors in them.
const Resolved = struct {
    arena: std.heap.ArenaAllocator,
    file: spec.SpecFile = undefined,
    scopes: Scopes = &.{},
    diags: diag.List = .empty,

    fn deinit(self: *Resolved) void {
        self.arena.deinit();
    }

    /// The names in the scope of the section at `i`, separated by spaces;
    /// "-" for a section without a scope.
    fn scopeOf(self: *Resolved, i: usize) ![]const u8 {
        const set = self.scopes[i] orelse return "-";
        var names: std.ArrayList([]const u8) = .empty;
        errdefer names.deinit(self.arena.allocator());
        var it = set.iterator(.{});
        while (it.next()) |at| try names.append(self.arena.allocator(), test_platforms[at].name);
        return std.mem.join(self.arena.allocator(), " ", names.items);
    }

    fn expect(self: *const Resolved, line: u32, needle: []const u8) !void {
        for (self.diags.items) |d| {
            if (d.line == line and std.mem.find(u8, d.message, needle) != null) return;
        }
        for (self.diags.items) |d| std.debug.print("  {d}: {s}\n", .{ d.line, d.message });
        std.debug.print("expected at line {d}: {s}\n", .{ line, needle });
        return error.TestUnexpectedResult;
    }
};

/// Parses `content`, which must parse cleanly, and works out its scopes.
fn resolveTest(content: []const u8) !Resolved {
    var r: Resolved = .{ .arena = .init(testing.allocator) };
    errdefer r.deinit();
    const arena = r.arena.allocator();
    var parsed: diag.List = .empty;
    errdefer parsed.deinit(arena);
    r.file = try spec.parse(arena, "specs/t.spec.md", content, .default, &parsed);
    for (parsed.items) |d| std.debug.print("  {d}: {s}\n", .{ d.line, d.message });
    try testing.expectEqual(@as(usize, 0), parsed.items.len);
    r.scopes = try resolve(arena, &r.file, &test_platforms, &r.diags);
    return r;
}

// specrail: verifies specs/format/platforms.spec.md § 1.1 Naming platforms
test "platforms gives a section and those below it a scope, each group standing for its members" {
    var r = try resolveTest(
        \\# § 1 Clients
        \\```toml
        \\platforms = ["mobile", "windows"]
        \\```
        \\## § 1.1 Sync
        \\It MUST sync.
        \\# § 2 Server
        \\## § 2.1 Up
        \\It MUST be up.
        \\# § 3 Typo
        \\```toml
        \\platforms = ["andriod"]
        \\```
        \\It MUST work.
        \\
    );
    defer r.deinit();
    try testing.expectEqualStrings("android ios windows", try r.scopeOf(0));
    try testing.expectEqualStrings("android ios windows", try r.scopeOf(1));
    try testing.expectEqualStrings("-", try r.scopeOf(2));
    try testing.expectEqualStrings("-", try r.scopeOf(3));
    try r.expect(12, "'andriod' is not a platform or group declared in specrail.toml");
    // The name is reported, so the scope it leaves empty is not.
    try testing.expectEqual(@as(usize, 1), r.diags.items.len);
}

// specrail: verifies specs/format/platforms.spec.md § 1.2 Narrowing
test "a section's platforms narrow its parent's scope, and never widen it" {
    var r = try resolveTest(
        \\# § 1 Mobile
        \\```toml
        \\platforms = ["mobile"]
        \\```
        \\## § 1.1 Android
        \\```toml
        \\platforms = ["android"]
        \\```
        \\It MUST work.
        \\## § 1.2 Clients
        \\```toml
        \\platforms = ["clients"]
        \\```
        \\It MUST work.
        \\## § 1.3 Windows
        \\```toml
        \\platforms = ["windows", "ios"]
        \\```
        \\It MUST work.
        \\# § 2 Windows only
        \\```toml
        \\platforms = ["windows"]
        \\```
        \\## § 2.1 Mobile
        \\```toml
        \\platforms = ["mobile"]
        \\```
        \\It MUST work.
        \\
    );
    defer r.deinit();
    try testing.expectEqualStrings("android ios", try r.scopeOf(0));
    try testing.expectEqualStrings("android", try r.scopeOf(1));
    // A group counts for the members it has in the parent's scope.
    try testing.expectEqualStrings("android ios", try r.scopeOf(2));
    try testing.expectEqualStrings("ios", try r.scopeOf(3));
    try r.expect(17, "the platform 'windows' is not in the scope of § 1 Mobile, and a section " ++
        "can only narrow the scope above it");
    try testing.expectEqualStrings("", try r.scopeOf(5));
    try r.expect(26, "the group 'mobile' is not in the scope of § 2 Windows only");
    try testing.expectEqual(@as(usize, 2), r.diags.items.len);
}

// specrail: verifies specs/format/platforms.spec.md § 1.3 Exclusions
test "an exclusion takes a platform out below it, and nothing brings it back" {
    var r = try resolveTest(
        \\# § 1 Clients
        \\```toml
        \\platforms        = ["clients"]
        \\excluded_android = "No menu bar"
        \\```
        \\## § 1.1 Menu
        \\It MUST work.
        \\## § 1.2 Android again
        \\```toml
        \\platforms        = ["android", "ios"]
        \\excluded_android = "Still none"
        \\```
        \\It MUST work.
        \\# § 2 Mobile
        \\```toml
        \\platforms        = ["mobile"]
        \\excluded_windows = "Not mobile"
        \\```
        \\It MUST work.
        \\# § 3 Unscoped
        \\```toml
        \\excluded_ios = "No scope"
        \\```
        \\It MUST work.
        \\
    );
    defer r.deinit();
    try testing.expectEqualStrings("ios windows", try r.scopeOf(0));
    try testing.expectEqualStrings("ios windows", try r.scopeOf(1));
    try testing.expectEqualStrings("ios", try r.scopeOf(2));
    try r.expect(10, "the platform 'android' is not in the scope of § 1 Clients");
    try r.expect(11, "'excluded_android' is outside the scope of § 1.2 Android again: it " ++
        "excludes android, which is not among its platforms");
    try testing.expectEqualStrings("android ios", try r.scopeOf(3));
    try r.expect(17, "'excluded_windows' is outside the scope of § 2 Mobile");
    try testing.expectEqualStrings("-", try r.scopeOf(4));
    try r.expect(22, "'excluded_ios' needs a scope: name the platforms of § 3 Unscoped with a " ++
        "'platforms' key on it or above it");
    try testing.expectEqual(@as(usize, 4), r.diags.items.len);
}

// specrail: verifies specs/format/platforms.spec.md § 1.4 Empty scope
test "a scope left empty is reported once, where it empties" {
    var r = try resolveTest(
        \\# § 1 Android
        \\```toml
        \\platforms        = ["android"]
        \\excluded_android = "Not after all"
        \\```
        \\## § 1.1 Below
        \\It MUST work.
        \\
    );
    defer r.deinit();
    try r.expect(1, "§ 1 Android has no platform left in its scope; remove the section, or the " ++
        "key that narrows or excludes its last platforms");
    try testing.expectEqual(@as(usize, 1), r.diags.items.len);
    try testing.expectEqualStrings("", try r.scopeOf(1));
}

// specrail: verifies specs/format/platforms.spec.md § 1.4 Empty scope
test "a scope is not reported empty where a name in its platforms is reported" {
    var r = try resolveTest(
        \\# § 1 Typo
        \\```toml
        \\platforms = ["andriod"]
        \\```
        \\It MUST work.
        \\# § 2 Android
        \\```toml
        \\platforms = ["android"]
        \\```
        \\## § 2.1 Outside its parent's scope
        \\```toml
        \\platforms = ["ios", "windows"]
        \\```
        \\It MUST work.
        \\
    );
    defer r.deinit();
    // Neither § 1 nor § 2.1 has a platform left, and only their names are
    // reported.
    try testing.expectEqualStrings("", try r.scopeOf(0));
    try testing.expectEqualStrings("", try r.scopeOf(2));
    try r.expect(3, "'andriod' is not a platform or group declared in specrail.toml");
    try r.expect(12, "the platform 'ios' is not in the scope of § 2 Android");
    try r.expect(12, "the platform 'windows' is not in the scope of § 2 Android");
    try testing.expectEqual(@as(usize, 3), r.diags.items.len);
}

// specrail: verifies specs/format/platforms.spec.md § 1.4 Empty scope
test "check fails at a section whose exclusions leave no platform, and not below it" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml",
        \\spec_root = "specs"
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
    try s.write("specs/a.spec.md",
        \\# § 1 Clients
        \\```toml
        \\platforms = ["ios", "android"]
        \\status    = "planned"
        \\```
        \\## § 1.1 Excluded
        \\```toml
        \\excluded_android = "No menu bar"
        \\excluded_ios     = "No menu bar"
        \\```
        \\### § 1.1.1 Below
        \\It MUST work.
        \\### § 1.1.2 Below, with metadata
        \\```toml
        \\status = "in-progress"
        \\```
        \\It MUST work.
        \\## § 1.2 Only iOS
        \\```toml
        \\excluded_android = "No menu bar"
        \\```
        \\It MUST work.
        \\
    );
    const o = try s.runAtRoot(&.{"check"});
    try testing.expectEqual(@as(u8, 1), o.code);
    try sandbox.expectContains(o.stdout, "specs/a.spec.md:6:1: error: § 1.1 Excluded has no " ++
        "platform left in its scope; remove the section, or the key that narrows or excludes " ++
        "its last platforms [empty-scope]\n");
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, o.stdout, ": error: "));
}

// specrail: verifies specs/format/platforms.spec.md § 1.5 Per-platform keys in scope
test "a per-platform key names a platform in the scope of the section that carries it" {
    var r = try resolveTest(
        \\# § 1 Clients
        \\```toml
        \\platforms      = ["clients"]
        \\status_windows = "planned"
        \\status_mobile  = "planned"
        \\status_iso     = "planned"
        \\```
        \\## § 1.1 Mobile
        \\```toml
        \\platforms    = ["mobile"]
        \\excluded_ios = "No"
        \\status_ios   = "planned"
        \\due_windows  = 2027-01-01
        \\```
        \\It MUST work.
        \\# § 2 Server
        \\```toml
        \\status_ios = "planned"
        \\```
        \\It MUST work.
        \\
    );
    defer r.deinit();
    // The parent's key on Windows is checked at the parent, which has
    // Windows, though the child narrows it away.
    try r.expect(5, "'status_mobile' names the group 'mobile', and a per-platform key names a " ++
        "platform");
    try r.expect(6, "'status_iso' names 'iso', which is not a platform declared in specrail.toml");
    try r.expect(12, "'status_ios' is outside the scope of § 1.1 Mobile: it names ios");
    try r.expect(13, "'due_windows' is outside the scope of § 1.1 Mobile: it names windows");
    try r.expect(18, "'status_ios' needs a scope");
    try testing.expectEqual(@as(usize, 5), r.diags.items.len);
}

// specrail: verifies specs/format/platforms.spec.md § 1.6 Keys without a scope
test "a per-platform key on a section without a scope is an error that says how to give it one" {
    var r = try resolveTest(
        \\# § 1 Unscoped
        \\```toml
        \\excluded_ios   = "No scope"
        \\status_android = "planned"
        \\```
        \\## § 1.1 Below
        \\```toml
        \\due_windows = 2027-01-01
        \\```
        \\It MUST work.
        \\# § 2 Scoped
        \\```toml
        \\platforms    = ["ios", "android"]
        \\excluded_ios = "Not yet"
        \\```
        \\It MUST work.
        \\
    );
    defer r.deinit();
    try r.expect(3, "'excluded_ios' needs a scope: name the platforms of § 1 Unscoped with a " ++
        "'platforms' key on it or above it");
    try r.expect(4, "'status_android' needs a scope");
    try r.expect(8, "'due_windows' needs a scope: name the platforms of § 1.1 Below with a " ++
        "'platforms' key on it or above it");
    try testing.expectEqual(@as(usize, 3), r.diags.items.len);
}

// specrail: verifies specs/format/platforms.spec.md § 2.1 Cell status
test "a cell takes the less finished of the section's status and its platform's" {
    var r = try resolveTest(
        \\# § 1 Clients
        \\```toml
        \\platforms  = ["clients"]
        \\status_ios = "planned"
        \\```
        \\## § 1.1 Unverified
        \\```toml
        \\status = "unverified"
        \\```
        \\It MUST work.
        \\## § 1.2 Released
        \\```toml
        \\status_ios = "done"
        \\```
        \\It MUST work.
        \\# § 2 Later
        \\```toml
        \\platforms = ["mobile"]
        \\status    = "planned"
        \\```
        \\## § 2.1 Shipped on Android
        \\```toml
        \\status     = "done"
        \\status_ios = "planned"
        \\```
        \\It MUST work.
        \\
    );
    defer r.deinit();
    const f = &r.file;
    // An override only holds a cell back: unverified does not release iOS.
    try testing.expectEqual(spec.Status.unverified, cellStatus(f, 1, "android"));
    try testing.expectEqual(spec.Status.planned, cellStatus(f, 1, "ios"));
    try testing.expectEqual(spec.Status.unverified, cellStatus(f, 1, "windows"));
    // An explicit done releases the platform, as it releases a section.
    try testing.expectEqual(spec.Status.done, cellStatus(f, 2, "ios"));
    try testing.expectEqual(spec.Status.done, cellStatus(f, 4, "android"));
    try testing.expectEqual(spec.Status.planned, cellStatus(f, 4, "ios"));
    try testing.expectEqual(spec.Status.planned, leastCell(f, 4, r.scopes[4].?, &test_platforms));
    try testing.expect(anyBuilt(f, 4, r.scopes[4].?, &test_platforms));
    try testing.expect(!anyBuilt(f, 3, r.scopes[3].?, &test_platforms));
}

// specrail: verifies specs/format/platforms.spec.md § 2.3 Platform statuses that change nothing
test "a platform status more finished than its section's is a warning" {
    var r = try resolveTest(
        \\# § 1 Clients
        \\```toml
        \\platforms      = ["clients"]
        \\status         = "planned"
        \\status_android = "done"
        \\```
        \\## § 1.1 Unverified
        \\```toml
        \\status     = "unverified"
        \\status_ios = "done"
        \\```
        \\It MUST work.
        \\## § 1.2 Shipped
        \\```toml
        \\status         = "done"
        \\status_android = "planned"
        \\```
        \\It MUST work.
        \\
    );
    defer r.deinit();
    try r.expect(5, "'status_android' is done, but § 1 Clients is planned, and a cell takes " ++
        "the less finished of the two: set the section's status to done, and the status of " ++
        "each platform still behind");
    try r.expect(10, "'status_ios' is done, but § 1.1 Unverified is unverified");
    try testing.expectEqual(@as(usize, 2), r.diags.items.len);
    for (r.diags.items) |d| try testing.expectEqual(diag.Severity.warning, d.severity);
}

// specrail: verifies specs/format/platforms.spec.md § 1.1 Naming platforms
test "check reads the platforms specrail.toml declares" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml",
        \\spec_root = "specs"
        \\
        \\[[platforms]]
        \\name    = "ios"
        \\include = ["ios/**"]
        \\
    );
    try s.write("specs/a.spec.md",
        \\# § 1 Clients
        \\```toml
        \\platforms     = ["ios"]
        \\status        = "planned"
        \\status_ios    = "planned"
        \\status_mobile = "planned"
        \\```
        \\It MUST work.
        \\
    );
    const o = try s.runAtRoot(&.{"check"});
    try testing.expectEqual(@as(u8, 1), o.code);
    try sandbox.expectContains(o.stdout, "specs/a.spec.md:6:1: error: 'status_mobile' names " ++
        "'mobile', which is not a platform declared in specrail.toml");
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, o.stdout, ": error: "));
}

// specrail: verifies specs/cli.spec.md § 3.2.7 Platform codes
test "check reports each problem of a section's platforms under its code" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try s.write("specrail.toml",
        \\spec_root = "specs"
        \\
        \\[[platforms]]
        \\name    = "ios"
        \\include = ["ios/**"]
        \\
        \\[[platforms]]
        \\name    = "android"
        \\include = ["android/**"]
        \\
        \\[[platforms]]
        \\name    = "mobile"
        \\members = ["ios", "android"]
        \\
    );
    // Each case is the metadata block of a leaf in a file of its own, whose
    // line 3 is the block's first, and whose heading is on line 1.
    const Case = struct {
        block: []const u8,
        line: u32 = 4,
        severity: diag.Severity = .err,
        code: diag.Code,
    };
    const cases = [_]Case{
        .{ .block = "platforms = [\"web\"]", .line = 3, .code = .undeclared_platform },
        .{
            .block = "platforms  = [\"ios\"]\nstatus_web = \"planned\"",
            .code = .undeclared_platform,
        },
        .{
            .block = "platforms        = [\"ios\"]\nexcluded_android = \"no menu bar\"",
            .code = .exclusion_outside_scope,
        },
        .{ .block = "status_ios = \"planned\"", .line = 3, .code = .platform_key_without_scope },
        .{
            .block = "platforms    = [\"ios\"]\nexcluded_ios = \"never\"",
            .line = 1,
            .code = .empty_scope,
        },
        .{
            .block = "platforms     = [\"mobile\"]\nstatus_mobile = \"planned\"",
            .code = .group_in_platform_key,
        },
        .{
            .block = "platforms      = [\"ios\"]\nstatus_android = \"planned\"",
            .code = .platform_key_outside_scope,
        },
        .{
            .block = "status     = \"planned\"\nplatforms  = [\"ios\"]\nstatus_ios = \"done\"",
            .line = 5,
            .severity = .warning,
            .code = .platform_status_changes_nothing,
        },
    };
    for (cases, 0..) |c, i| {
        const path = try arena.print("specs/case-{d}.spec.md", .{i});
        try s.write(path, try arena.print("# § 1 One\n```toml\n{s}\n```\nIt MUST work.\n", .{
            c.block,
        }));
    }
    // A platform in `platforms` outside the scope of the section above.
    try s.write("specs/narrow.spec.md", "# § 1 One\n```toml\nplatforms = [\"ios\"]\n```\n\n" ++
        "## § 1.1 Two\n```toml\nplatforms = [\"android\"]\n```\nIt MUST work.\n");
    const o = try s.runAtRoot(&.{"check"});
    for (cases, 0..) |c, i| {
        const at = try arena.print("specs/case-{d}.spec.md:{d}", .{ i, c.line });
        try sandbox.expectCoded(o.stdout, .{ .where = at, .severity = c.severity, .code = c.code });
    }
    const outside: sandbox.Coded = .{
        .where = "specs/narrow.spec.md:8",
        .code = .platform_outside_parent_scope,
    };
    try sandbox.expectCoded(o.stdout, outside);
}
