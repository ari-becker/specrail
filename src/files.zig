//! Which files belong to the project, and which of them hold specs or
//! references.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const config = @import("config.zig");
const Config = config.Config;

/// The project's files, without the files of nested projects.
pub const Listing = struct {
    /// The root of each nested project, relative to the project root.
    nested: []const []const u8,
    /// Relative to the project root.
    paths: []const []const u8,
};

/// The project's files, or the reason git could not list them.
pub const ListResult = union(enum) {
    err: []const u8,
    ok: Listing,
};

/// Lists tracked files and untracked files that are not ignored, as
/// `git ls-files --cached --others --exclude-standard` does, and leaves out
/// the files of nested projects.
pub fn list(
    arena: Allocator,
    io: Io,
    root: []const u8,
    env: ?*const std.process.Environ.Map,
) Allocator.Error!ListResult {
    const result = std.process.run(arena, io, .{
        .argv = &.{ "git", "ls-files", "--cached", "--others", "--exclude-standard", "-z" },
        .cwd = .{ .path = root },
        .environ_map = env,
    }) catch |e| return .{
        .err = try arena.print(
            "cannot run git ({s}); specrail needs git to list the project's files",
            .{@errorName(e)},
        ),
    };
    if (!result.term.success()) {
        const msg = std.mem.trim(u8, result.stderr, " \t\r\n");
        return .{
            .err = try arena.print(
                "git ls-files failed in {s}: {s}",
                .{ root, if (msg.len > 0) msg else "no message" },
            ),
        };
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(arena);
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(arena);
    var it = std.mem.splitScalar(u8, result.stdout, 0);
    while (it.next()) |path| {
        if (path.len == 0) continue;
        const gop = try seen.getOrPut(arena, path);
        if (!gop.found_existing) try out.append(arena, path);
    }
    return .{ .ok = try leaveOutNested(arena, try out.toOwnedSlice(arena)) };
}

/// Leaves out of `paths`, the listed files, every file of a nested project.
/// A directory below the project root that holds a listed `specrail.toml`
/// is the root of another project, whose references name spec files
/// relative to it. The paths alone decide; nothing is read from disk.
pub fn leaveOutNested(arena: Allocator, paths: []const []const u8) Allocator.Error!Listing {
    const suffix = "/" ++ config.file_name;
    var roots: std.StringHashMapUnmanaged(void) = .empty;
    defer roots.deinit(arena);
    var nested: std.ArrayList([]const u8) = .empty;
    errdefer nested.deinit(arena);
    for (paths) |p| {
        if (!std.mem.endsWith(u8, p, suffix)) continue;
        const dir = p[0 .. p.len - suffix.len];
        const gop = try roots.getOrPut(arena, dir);
        if (!gop.found_existing) try nested.append(arena, dir);
    }
    if (nested.items.len == 0) return .{ .nested = &.{}, .paths = paths };
    var kept: std.ArrayList([]const u8) = .empty;
    errdefer kept.deinit(arena);
    paths: for (paths) |p| {
        var start: usize = 0;
        while (std.mem.findScalarPos(u8, p, start, '/')) |slash| : (start = slash + 1) {
            if (roots.contains(p[0..slash])) continue :paths;
        }
        try kept.append(arena, p);
    }
    return .{ .nested = try nested.toOwnedSlice(arena), .paths = try kept.toOwnedSlice(arena) };
}

/// The root of the nested project that `path` lies in, if it lies in one.
pub fn nestedProject(path: []const u8, nested: []const []const u8) ?[]const u8 {
    for (nested) |root| if (isUnder(path, root)) return root;
    return null;
}

/// The first part of `path`, a project path, that is a symbolic link: for
/// `specs/linked/a.spec.md`, `specs/linked` when that is a link. Null when no
/// part is one. Parts that do not exist are not links, and neither is anything
/// below them.
pub fn symlinkOn(
    arena: Allocator,
    io: Io,
    root: []const u8,
    path: []const u8,
) Allocator.Error!?[]const u8 {
    var parts = std.mem.splitScalar(u8, path, '/');
    var end: usize = 0;
    while (parts.next()) |part| {
        end += part.len;
        const prefix = path[0..end];
        const at = try Io.Dir.path.join(arena, &.{ root, prefix });
        const options: Io.Dir.StatFileOptions = .{ .follow_symlinks = false };
        const st = Io.Dir.cwd().statFile(io, at, options) catch return null;
        if (st.kind == .sym_link) return prefix;
        // The separator before the next part.
        end += 1;
    }
    return null;
}

/// True when `path` is `dir` or below it. "" is the project root.
pub fn isUnder(path: []const u8, dir: []const u8) bool {
    if (dir.len == 0) return true;
    return std.mem.startsWith(u8, path, dir) and (path.len == dir.len or path[dir.len] == '/');
}

/// Whether `path` matches the glob `pattern` (`specs/config.spec.md`
/// § 2.4): `*` matches within one path segment and `**` across segments; a
/// `**/` that starts the pattern or follows a `/` matches any number of whole
/// directories, none included; `?` matches one character other than `/`.
///
/// It reads `path` once, keeping the places in `pattern` that the path read
/// so far can have reached, so it never backtracks: each byte of `path` takes
/// one pass over the pattern. Those places are kept on the stack, or in
/// `scratch` for a pattern too long for the stack's buffer.
pub fn globMatch(scratch: Allocator, pattern: []const u8, path: []const u8) Allocator.Error!bool {
    var buffer: [512]u8 = undefined;
    var first: std.heap.BufferFirstAllocator = .init(&buffer, scratch);
    const gpa = first.allocator();
    var now = try gpa.alloc(u8, pattern.len + 1);
    defer gpa.free(now);
    var next = try gpa.alloc(u8, pattern.len + 1);
    defer gpa.free(next);
    @memset(now, 0);
    now[0] = glob_reached;
    globSkipEmpty(pattern, now);
    for (path) |c| {
        @memset(next, 0);
        globStep(pattern, now, next, c);
        globSkipEmpty(pattern, next);
        std.mem.swap([]u8, &now, &next);
    }
    return now[pattern.len] & glob_reached != 0;
}

/// A mark on the byte of a pattern where a piece starts, or on the byte after
/// the pattern: the path read so far can be matched by the pattern before it.
const glob_reached: u8 = 1;
/// A mark on a `**/`: it has taken the end of the path read so far, but not
/// yet the `/` that would end one more directory.
const glob_within: u8 = 2;

/// One piece of a glob pattern, and the bytes of the pattern it takes.
const GlobPiece = struct {
    kind: enum { any_dirs, any_path, any_segment, literal, one },
    len: usize,
};

/// The piece of `pattern` that starts at byte `i`, where a piece starts. A
/// `**/` that starts the pattern or follows a `/` is one piece, `any_dirs`;
/// any other `**` is `any_path`.
fn globPiece(pattern: []const u8, i: usize) GlobPiece {
    switch (pattern[i]) {
        '?' => return .{ .kind = .one, .len = 1 },
        '*' => {},
        else => return .{ .kind = .literal, .len = 1 },
    }
    if (i + 1 == pattern.len or pattern[i + 1] != '*') return .{ .kind = .any_segment, .len = 1 };
    const after_slash = i == 0 or pattern[i - 1] == '/';
    const before_slash = i + 2 < pattern.len and pattern[i + 2] == '/';
    if (after_slash and before_slash) return .{ .kind = .any_dirs, .len = 3 };
    return .{ .kind = .any_path, .len = 2 };
}

/// Marks in `places` the pieces that a star reached in `places` reaches by
/// matching nothing: the piece after it. Earlier pieces go first, so a run of
/// stars passes the mark along.
fn globSkipEmpty(pattern: []const u8, places: []u8) void {
    var i: usize = 0;
    while (i < pattern.len) {
        const piece = globPiece(pattern, i);
        const star = piece.kind != .literal and piece.kind != .one;
        if (star and places[i] & glob_reached != 0) places[i + piece.len] |= glob_reached;
        i += piece.len;
    }
}

/// Marks in `next` the places that the places marked in `now` reach by
/// matching the path byte `c`.
fn globStep(pattern: []const u8, now: []const u8, next: []u8, c: u8) void {
    var i: usize = 0;
    while (i < pattern.len) {
        const piece = globPiece(pattern, i);
        const after = i + piece.len;
        const reached = now[i] & glob_reached != 0;
        switch (piece.kind) {
            .literal => if (reached and c == pattern[i]) {
                next[after] |= glob_reached;
            },
            .one => if (reached and c != '/') {
                next[after] |= glob_reached;
            },
            .any_segment => if (reached and c != '/') {
                next[i] |= glob_reached;
            },
            .any_path => if (reached) {
                next[i] |= glob_reached;
            },
            // A `**/` takes a run of bytes up to a `/`, which ends one more
            // directory it has matched, and it can go on to take more.
            .any_dirs => if (now[i] != 0) {
                next[i] |= glob_within;
                if (c == '/') next[after] |= glob_reached;
            },
        }
        i = after;
    }
}

/// True when `path` matches any of `patterns`, as `include` and `exclude`
/// hold them.
pub fn matchesAny(
    scratch: Allocator,
    path: []const u8,
    patterns: []const []const u8,
) Allocator.Error!bool {
    for (patterns) |p| if (try globMatch(scratch, p, path)) return true;
    return false;
}

/// Whether the file at `path` belongs to the platform `p`: its `include`
/// patterns match the path, and its `exclude` patterns do not. A group has no
/// files of its own.
pub fn inPlatform(scratch: Allocator, path: []const u8, p: config.Platform) Allocator.Error!bool {
    if (p.isGroup()) return false;
    return try matchesAny(scratch, path, p.include) and !try matchesAny(scratch, path, p.exclude);
}

/// What the project does with a listed file.
pub const Role = enum {
    /// Neither: a file under the spec root that is no spec file, or one that
    /// `include` or `exclude` leaves out.
    ignored,
    /// Scanned for references and citations.
    scanned,
    spec,
};

/// What the project does with the listed file at `path`, by its place and
/// by `cfg`'s `include` and `exclude` patterns.
pub fn roleOf(scratch: Allocator, path: []const u8, cfg: Config) Allocator.Error!Role {
    if (isUnder(path, cfg.spec_root)) {
        return if (std.mem.endsWith(u8, path, ".spec.md")) .spec else .ignored;
    }
    if (try matchesAny(scratch, path, cfg.exclude)) return .ignored;
    const included = if (cfg.include) |patterns| try matchesAny(scratch, path, patterns) else true;
    return if (included) .scanned else .ignored;
}

/// git's heuristic: a NUL byte in the first 8000 bytes.
pub fn isBinary(content: []const u8) bool {
    return std.mem.findScalar(u8, content[0..@min(content.len, 8000)], 0) != null;
}

/// The parent files above a spec file, outermost first: `root.spec.md` in the
/// spec root, then, for each directory between the spec root and the file, the
/// spec file named after that directory beside it. Only paths in `specs` count;
/// the file itself is left out, and each parent file is listed once.
pub fn ancestorFiles(
    arena: Allocator,
    spec_root: []const u8,
    path: []const u8,
    specs: *const std.StringHashMapUnmanaged(usize),
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(arena);
    if (!isUnder(path, spec_root)) return out.toOwnedSlice(arena);
    const prefix = if (spec_root.len == 0) "" else try arena.print("{s}/", .{spec_root});
    const ancestry: Ancestry = .{ .arena = arena, .out = &out, .specs = specs, .path = path };
    try ancestry.add(try arena.print("{s}root.spec.md", .{prefix}));
    const rel = path[prefix.len..];
    var start: usize = 0;
    while (std.mem.findScalarPos(u8, rel, start, '/')) |slash| {
        try ancestry.add(try arena.print("{s}{s}.spec.md", .{ prefix, rel[0..slash] }));
        start = slash + 1;
    }
    return out.toOwnedSlice(arena);
}

/// Collects the parent files of the spec file at `path`.
const Ancestry = struct {
    arena: Allocator,
    out: *std.ArrayList([]const u8),
    specs: *const std.StringHashMapUnmanaged(usize),
    path: []const u8,

    fn add(a: Ancestry, candidate: []const u8) Allocator.Error!void {
        if (std.mem.eql(u8, candidate, a.path) or !a.specs.contains(candidate)) return;
        for (a.out.items) |listed| {
            if (std.mem.eql(u8, listed, candidate)) return;
        }
        try a.out.append(a.arena, candidate);
    }
};

/// Listed files, split by what `check` does with them.
pub const Partition = struct {
    spec_paths: []const []const u8,
    source_paths: []const []const u8,
};

/// Splits listed files into spec files and files to scan for references.
pub fn partition(
    arena: Allocator,
    paths: []const []const u8,
    cfg: Config,
) Allocator.Error!Partition {
    var specs: std.ArrayList([]const u8) = .empty;
    errdefer specs.deinit(arena);
    var sources: std.ArrayList([]const u8) = .empty;
    errdefer sources.deinit(arena);
    for (paths) |p| {
        switch (try roleOf(arena, p, cfg)) {
            .ignored => {},
            .scanned => try sources.append(arena, p),
            .spec => try specs.append(arena, p),
        }
    }
    return .{
        .spec_paths = try specs.toOwnedSlice(arena),
        .source_paths = try sources.toOwnedSlice(arena),
    };
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

/// Whether `path` matches `pattern`, with the testing allocator, which fails
/// the test if the match leaks what it takes from it.
fn glob(pattern: []const u8, path: []const u8) !bool {
    return globMatch(testing.allocator, pattern, path);
}

// specrail: verifies specs/config.spec.md § 2.4 Glob syntax
test "glob patterns" {
    try testing.expect(try glob("notes.md", "notes.md"));
    try testing.expect(!try glob("notes.md", "a/notes.md"));
    try testing.expect(try glob("*.md", "notes.md"));
    try testing.expect(!try glob("*.md", "docs/notes.md"));
    try testing.expect(try glob("docs/**", "docs/a/b.md"));
    try testing.expect(try glob("**/*.md", "a/b/c.md"));
    try testing.expect(try glob("src/?.zig", "src/a.zig"));
    try testing.expect(!try glob("src/?.zig", "src/ab.zig"));
    try testing.expect(!try glob("a?b", "a/b"));
}

// specrail: verifies specs/config.spec.md § 2.4 Glob syntax
test "a leading **/ and a middle /**/ also match no directory" {
    try testing.expect(try glob("**/*.md", "notes.md"));
    try testing.expect(try glob("**/*.md", "a/b/notes.md"));
    try testing.expect(try glob("src/**/x.zig", "src/x.zig"));
    try testing.expect(try glob("src/**/x.zig", "src/a/b/x.zig"));
    // What stands for no directory is the whole `**/`, never part of a name.
    try testing.expect(!try glob("src/**/x.zig", "srcx.zig"));
    try testing.expect(!try glob("src/**/x.zig", "src/ax.zig"));
    try testing.expect(!try glob("**/*.md", "notes.mdx"));
}

// specrail: verifies specs/config.spec.md § 2.4 Glob syntax
test "a ** inside a name matches across directories" {
    try testing.expect(try glob("src/**_windows.zig", "src/a_windows.zig"));
    try testing.expect(try glob("src/**_windows.zig", "src/x/y/a_windows.zig"));
    try testing.expect(!try glob("src/**_windows.zig", "src/a_posix.zig"));
    // A `**/` that follows no `/` is a `**` like any other, then a `/`.
    try testing.expect(try glob("a**/b", "ax/y/b"));
    try testing.expect(!try glob("a**/b", "a/xb"));
    try testing.expect(!try glob("a**/b", "ab"));
}

// specrail: verifies specs/config.spec.md § 2.4 Glob syntax
test "characters other glob dialects give a meaning match only themselves" {
    // No brackets make a class, no braces a choice, and no `!` a negation.
    try testing.expect(try glob("[ab].md", "[ab].md"));
    try testing.expect(!try glob("[ab].md", "a.md"));
    try testing.expect(try glob("{a,b}.md", "{a,b}.md"));
    try testing.expect(!try glob("{a,b}.md", "a.md"));
    try testing.expect(try glob("!a.md", "!a.md"));
    try testing.expect(!try glob("!a.md", "b.md"));
    try testing.expect(try glob("+(a).md", "+(a).md"));
    try testing.expect(!try glob("+(a).md", "a.md"));
    // A `\` escapes nothing: the `*` after it is still a star.
    try testing.expect(try glob("a\\*.md", "a\\b.md"));
    try testing.expect(!try glob("a\\*.md", "a*.md"));
    try testing.expect(!try glob("a\\?", "a?"));
    // Letters match only themselves, in the same case.
    try testing.expect(!try glob("A.md", "a.md"));
}

/// `part` written `times` times over, then `end`, which the caller frees.
fn repeated(part: []const u8, times: u32, end: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    for (0..times) |_| try out.appendSlice(testing.allocator, part);
    try out.appendSlice(testing.allocator, end);
    return out.toOwnedSlice(testing.allocator);
}

// specrail: verifies specs/config.spec.md § 2.4 Glob syntax
test "a pattern of many stars that does not match fails at once" {
    // A backtracking matcher tries trillions of ways to place the stars
    // before it gives up; this one reads the path once.
    const stars = "**a**a**a**a**a**a**a**a**b";
    const as = try repeated("a", 100, "");
    defer testing.allocator.free(as);
    const as_then_b = try repeated("a", 100, "b");
    defer testing.allocator.free(as_then_b);
    try testing.expect(!try glob(stars, as));
    try testing.expect(try glob(stars, as_then_b));
    // A pattern too long for the matcher's stack buffer takes the allocator.
    const long = try repeated("**a", 200, "**b");
    defer testing.allocator.free(long);
    const dirs = try repeated("a/", 200, "b");
    defer testing.allocator.free(dirs);
    try testing.expect(!try glob(long, dirs[0 .. dirs.len - 1]));
    try testing.expect(try glob(long, dirs));
}

// specrail: verifies specs/config.spec.md § 2.9.4 Platform files
test "a file belongs to each platform that includes it and does not exclude it" {
    const android: config.Platform = .{
        .name = "android",
        .line = 1,
        .include = &.{ "clients/android/**", "clients/shared/**" },
    };
    const ios: config.Platform = .{
        .name = "ios",
        .line = 5,
        .include = &.{ "clients/ios/**", "clients/shared/**" },
        .exclude = &.{"clients/ios/Fixtures/**"},
    };
    const mobile: config.Platform = .{ .name = "mobile", .line = 9, .members = &.{ 0, 1 } };
    try testing.expect(try inPlatform(testing.allocator, "clients/android/LoginTest.kt", android));
    try testing.expect(!try inPlatform(testing.allocator, "clients/android/LoginTest.kt", ios));
    // A shared test belongs to both, a fixture to neither, and a group holds
    // no files of its own.
    try testing.expect(try inPlatform(testing.allocator, "clients/shared/SyncTest.kt", android));
    try testing.expect(try inPlatform(testing.allocator, "clients/shared/SyncTest.kt", ios));
    try testing.expect(!try inPlatform(testing.allocator, "clients/ios/Fixtures/a.swift", ios));
    try testing.expect(try inPlatform(testing.allocator, "clients/ios/LoginTests.swift", ios));
    try testing.expect(!try inPlatform(testing.allocator, "clients/ios/LoginTests.swift", mobile));
    try testing.expect(!try inPlatform(testing.allocator, "server/login_test.go", android));
}

// specrail: verifies specs/format/spec-files.spec.md § 1.1 Spec files
// specrail: verifies specs/format/spec-files.spec.md § 1.4 Other files under the spec root
// specrail: verifies specs/format/references.spec.md § 2.1 Scanned files
test "listed files split into spec files and files to scan" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const p = try partition(arena_state.allocator(), &.{
        "specs/root.spec.md",
        "specs/auth/login.spec.md",
        "specs/diagram.png",
        "specs/notes.md",
        "specsx/not-a-spec.spec.md",
        "elsewhere.spec.md",
        "src/main.zig",
        "notes.md",
        "docs/a/b.md",
    }, .{ .spec_root = "specs", .exclude = &.{ "notes.md", "docs/**" } });
    try testing.expectEqual(@as(usize, 2), p.spec_paths.len);
    try testing.expectEqualStrings("specs/auth/login.spec.md", p.spec_paths[1]);
    try testing.expectEqual(@as(usize, 3), p.source_paths.len);
    try testing.expectEqualStrings("specsx/not-a-spec.spec.md", p.source_paths[0]);
    try testing.expectEqualStrings("elsewhere.spec.md", p.source_paths[1]);
    try testing.expectEqualStrings("src/main.zig", p.source_paths[2]);
}

// specrail: verifies specs/config.spec.md § 3.2 Nested projects
test "the files of a nested project are left out, wherever it lies" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const listing = try leaveOutNested(arena_state.allocator(), &.{
        "specrail.toml",
        "specs/a.spec.md",
        "lib/pkg/specrail.toml",
        "lib/pkg/specs/a.spec.md",
        "lib/pkg/src/t.zig",
        "lib/pkgs/kept.zig",
        "specs/vendor/specrail.toml",
        "specs/vendor/specs/b.spec.md",
        "src/specrail.toml.zig",
        "src/t.zig",
    });
    try testing.expectEqual(@as(usize, 2), listing.nested.len);
    try testing.expectEqualStrings("lib/pkg", listing.nested[0]);
    try testing.expectEqualStrings("specs/vendor", listing.nested[1]);
    const kept = [_][]const u8{
        "specrail.toml",
        "specs/a.spec.md",
        "lib/pkgs/kept.zig",
        "src/specrail.toml.zig",
        "src/t.zig",
    };
    try testing.expectEqual(kept.len, listing.paths.len);
    for (kept, listing.paths) |want, got| try testing.expectEqualStrings(want, got);
    try testing.expectEqualStrings("lib/pkg", nestedProject("lib/pkg/x/y.zig", listing.nested).?);
    try testing.expectEqual(@as(?[]const u8, null), nestedProject("lib/pkgs", listing.nested));
}

// specrail: verifies specs/config.spec.md § 2.3 Include patterns
// specrail: verifies specs/format/references.spec.md § 2.1 Scanned files
test "include, when present, scans only what it matches and exclude leaves" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const listed = [_][]const u8{
        "specs/a.spec.md",
        "src/main.zig",
        "src/vendor/lib.zig",
        "docs/manual-qa.md",
        "docs/other.md",
        "README.md",
    };
    const everything = try partition(arena, &listed, .{ .spec_root = "specs" });
    try testing.expectEqual(@as(usize, 5), everything.source_paths.len);
    const nothing = try partition(arena, &listed, .{ .spec_root = "specs", .include = &.{} });
    try testing.expectEqual(@as(usize, 0), nothing.source_paths.len);
    try testing.expectEqual(@as(usize, 1), nothing.spec_paths.len);
    const some = try partition(arena, &listed, .{
        .spec_root = "specs",
        .include = &.{ "src/**", "docs/manual-qa.md", "specs/**" },
        .exclude = &.{"src/vendor/**"},
    });
    try testing.expectEqual(@as(usize, 2), some.source_paths.len);
    try testing.expectEqualStrings("src/main.zig", some.source_paths[0]);
    try testing.expectEqualStrings("docs/manual-qa.md", some.source_paths[1]);
    try testing.expectEqual(@as(usize, 1), some.spec_paths.len);
}

// specrail: verifies specs/format/references.spec.md § 2.2 Binary files
test "a NUL byte in the first 8000 bytes makes a file binary" {
    try testing.expect(isBinary("abc\x00def"));
    try testing.expect(!isBinary("plain text"));
    const late = @as([8000]u8, @splat('a')) ++ [_]u8{0};
    try testing.expect(!isBinary(&late));
}

fn specSet(arena: Allocator, paths: []const []const u8) !std.StringHashMapUnmanaged(usize) {
    var set: std.StringHashMapUnmanaged(usize) = .empty;
    errdefer set.deinit(arena);
    for (paths, 0..) |path, i| try set.put(arena, path, i);
    return set;
}

// specrail: verifies specs/format/spec-files.spec.md § 1.2 Parent files
// specrail: verifies specs/format/spec-files.spec.md § 1.3 Ancestor files
test "the ancestor files are the parent files of the directories above a spec" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const set = try specSet(arena, &.{
        "specs/root.spec.md",
        "specs/auth.spec.md",
        "specs/auth/login.spec.md",
        "specs/auth/oauth/google.spec.md",
        "specs/root/odd.spec.md",
    });
    const deep = try ancestorFiles(arena, "specs", "specs/auth/oauth/google.spec.md", &set);
    try testing.expectEqual(@as(usize, 2), deep.len);
    try testing.expectEqualStrings("specs/root.spec.md", deep[0]);
    try testing.expectEqualStrings("specs/auth.spec.md", deep[1]);
    const root = try ancestorFiles(arena, "specs", "specs/root.spec.md", &set);
    try testing.expectEqual(@as(usize, 0), root.len);
    const odd = try ancestorFiles(arena, "specs", "specs/root/odd.spec.md", &set);
    try testing.expectEqual(@as(usize, 1), odd.len);
    const top = try specSet(arena, &.{ "root.spec.md", "auth.spec.md", "auth/login.spec.md" });
    const at_top = try ancestorFiles(arena, "", "auth/login.spec.md", &top);
    try testing.expectEqualStrings("auth.spec.md", at_top[1]);
}

// ---------------------------------------------------------------- fuzz tests

const fuzzing = @import("fuzzing.zig");

/// One piece of a glob pattern.
const GlobToken = union(enum) {
    /// A `**/` at the start of the pattern or after a `/`: nothing, or any
    /// run that ends in `/`.
    any_dirs,
    any_path,
    any_segment,
    literal: u8,
    one,
};

/// Whether `pattern` matches `path`, worked out the long way: a table of
/// which pattern suffixes match which path suffixes, filled from the end.
/// It shares no code with `globMatch`, and fills its table backwards where
/// `globMatch` reads forwards, so the two check each other.
fn globByTable(arena: Allocator, pattern: []const u8, path: []const u8) !bool {
    var tokens: std.ArrayList(GlobToken) = .empty;
    errdefer tokens.deinit(arena);
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        const double = pattern[i] == '*' and i + 1 < pattern.len and pattern[i + 1] == '*';
        const starts_dir = i == 0 or pattern[i - 1] == '/';
        const dirs = double and starts_dir and i + 2 < pattern.len and pattern[i + 2] == '/';
        try tokens.append(arena, switch (pattern[i]) {
            '*' => if (dirs) .any_dirs else if (double) .any_path else .any_segment,
            '?' => .one,
            else => .{ .literal = pattern[i] },
        });
        if (double) i += 1;
        if (dirs) i += 1;
    }
    const width = path.len + 1;
    const table = try arena.alloc(bool, (tokens.items.len + 1) * width);
    @memset(table, false);
    table[tokens.items.len * width + path.len] = true;
    var t = tokens.items.len;
    // Each step fills the row of one shorter pattern suffix.
    while (t > 0) {
        t -= 1;
        // Whether a `/` at or after `p` ends a run after which the rest of
        // the pattern matches, for an `any_dirs` token.
        var slash_then_rest = false;
        var p = width;
        while (p > 0) {
            p -= 1;
            const rest = (t + 1) * width;
            const here = t * width;
            if (p < path.len and path[p] == '/' and table[rest + p + 1]) slash_then_rest = true;
            table[here + p] = switch (tokens.items[t]) {
                .any_dirs => table[rest + p] or slash_then_rest,
                .any_path => table[rest + p] or (p < path.len and table[here + p + 1]),
                .any_segment => table[rest + p] or
                    (p < path.len and path[p] != '/' and table[here + p + 1]),
                .one => p < path.len and path[p] != '/' and table[rest + p + 1],
                .literal => |c| p < path.len and path[p] == c and table[rest + p + 1],
            };
        }
    }
    return table[0];
}

fn globsAgree(_: void, smith: *testing.Smith) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const alphabet = "ab/*?.";
    var pattern_buf: [10]u8 = undefined;
    var path_buf: [12]u8 = undefined;
    const pattern = fuzzing.bytes(smith, &pattern_buf);
    const path = fuzzing.bytes(smith, &path_buf);
    // Bytes outside a small alphabet would only make matches rarer.
    for (pattern_buf[0..pattern.len]) |*c| c.* = alphabet[c.* % alphabet.len];
    for (path_buf[0..path.len]) |*c| c.* = alphabet[c.* % (alphabet.len - 2)];
    const expected = try globByTable(arena_state.allocator(), pattern, path);
    try testing.expectEqual(expected, try globMatch(testing.allocator, pattern, path));
}

// specrail: verifies specs/config.spec.md § 2.4 Glob syntax
test "fuzz: glob matching agrees with a table of what each piece matches" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const corpus = try fuzzing.seeds(arena_state.allocator(), &.{});
    try testing.fuzz({}, globsAgree, .{ .corpus = corpus });
}
