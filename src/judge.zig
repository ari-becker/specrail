//! `specrail judge`: asks a model whether the tests that verify a leaf prove
//! it. What it asks about are its subjects: built work that check already
//! counts as covered.

const std = @import("std");
const Allocator = std.mem.Allocator;

const check = @import("check.zig");
const platforms = @import("platforms.zig");

/// What the judge asks about: a done leaf without a scope that a reference
/// names, or a done cell that a reference covers, since a test on one
/// platform proves a requirement only there.
pub const Subject = struct {
    /// The index of the leaf's spec file among the analysis's spec files.
    file: usize,
    /// The index of the leaf among its file's sections.
    section: usize,
    /// For a cell, the index of its platform among the declared entries;
    /// null for a leaf without a scope.
    platform: ?usize = null,
};

/// The subjects of the project `an` analyzed, by file, then section, then
/// platform.
pub fn subjects(arena: Allocator, an: check.Analysis) Allocator.Error![]const Subject {
    var out: std.ArrayList(Subject) = .empty;
    errdefer out.deinit(arena);
    for (an.specs, an.scopes, 0..) |*sf, scopes, fi| {
        sections: for (sf.sections, scopes, 0..) |s, scope, si| {
            if (!s.is_leaf) continue :sections;
            const cells = scope orelse {
                if (s.effective == .done and s.references > 0) {
                    try out.append(arena, .{ .file = fi, .section = si });
                }
                continue :sections;
            };
            var it = cells.iterator(.{});
            while (it.next()) |p| {
                const done = platforms.cellStatus(sf, si, an.platforms[p].name) == .done;
                if (done and s.cell_references[p] > 0) {
                    try out.append(arena, .{ .file = fi, .section = si, .platform = p });
                }
            }
        }
    }
    return out.toOwnedSlice(arena);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const config = @import("config.zig");
const project = @import("project.zig");

// specrail: verifies specs/cli/judge.spec.md § 2.1 Subjects to judge
test "the judge asks about each done leaf a reference names, and each done cell one covers" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const spec_file: project.SourceFile = .{ .path = "specs/a.spec.md", .content =
        \\# § 1 Login
        \\## § 1.1 Password
        \\
        \\It MUST accept a password.
        \\
        \\## § 1.2 Google
        \\
        \\It MUST accept Google.
        \\
        \\## § 1.3 Apple
        \\```toml
        \\status = "planned"
        \\```
        \\It MUST accept Apple.
        \\
        \\# § 2 Clients
        \\```toml
        \\platforms = ["ios", "android"]
        \\```
        \\## § 2.1 Sync
        \\
        \\It MUST sync.
        \\
        \\## § 2.2 Menus
        \\```toml
        \\status_android = "planned"
        \\```
        \\It MUST show menus.
        \\
    };
    const verifies = "// specrail: verifies specs/a.spec.md § ";
    const sources = [_]project.SourceFile{
        .{ .path = "src/t.zig", .content = verifies ++ "1.1 Password\n\n" ++
            verifies ++ "1.3 Apple\n" },
        .{ .path = "ios/t.swift", .content = verifies ++ "2.1 Sync\n" ++
            verifies ++ "2.2 Menus\n" },
        .{ .path = "android/t.kt", .content = verifies ++ "2.2 Menus\n" },
    };
    const declared = [_]config.Platform{
        .{ .name = "ios", .line = 1, .include = &.{"ios/**"} },
        .{ .name = "android", .line = 4, .include = &.{"android/**"} },
    };
    const an = try check.analyze(arena, .{
        .spec_files = &.{spec_file},
        .source_files = &sources,
        .platforms = &declared,
    }, 0);
    // Not § 1.2 Google, which no test names, nor § 1.3 Apple, which is
    // planned; not Android's cell of § 2.1 Sync, which no test covers, nor
    // of § 2.2 Menus, which is planned there.
    try testing.expectEqualSlices(Subject, &.{
        .{ .file = 0, .section = 1 },
        .{ .file = 0, .section = 5, .platform = 0 },
        .{ .file = 0, .section = 6, .platform = 0 },
    }, try subjects(arena, an));
}
