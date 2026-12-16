//! The tests of `specs/cli.spec.md` § 1.5 that only Windows can run: the
//! commands that take paths relative to the working directory resolve them
//! by the rules of the system they run on. Every test file whose name ends
//! in `_windows.zig` counts for the platform `windows` alone.

const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;

const sandbox = @import("testing/sandbox.zig");

// specrail: verifies specs/cli.spec.md § 1.5 Paths on Windows
test "check, fmt, diff and judge take paths from the working directory with either separator" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    for ([_][]const u8{ "\\", "/" }) |separator| {
        var s = try sandbox.Sandbox.init();
        defer s.deinit();
        const arena = s.arena_state.allocator();
        try s.write("specrail.toml", "spec_root = \"specs\"\njudge_provider = \"gemini\"\n" ++
            "judge_model = \"gemini-decision-2\"\n");
        // Both are numbered wrong, and neither has a requirement to judge.
        try s.write("specs/x/a.spec.md", "# § 2 One\n\nIt SHOULD work.\n");
        try s.write("specs/y/b.spec.md", "# § 2 Two\n\nIt SHOULD work.\n");
        try s.commitAll("specs");
        // From src/, the path of one of the two directories.
        try s.write("src/t.zig", "");
        const parts = [_][]const u8{ "..", "specs", "x" };
        const x = try std.mem.join(arena, separator, &parts);

        const checked = try s.runIn("src", &.{ "check", x }, .{});
        try testing.expectEqual(@as(u8, 1), checked.code);
        try sandbox.expectContains(checked.stdout, "specs/x/a.spec.md:1:1: error: ");
        try testing.expect(std.mem.find(u8, checked.stdout, "b.spec.md") == null);

        const judged = try s.runIn("src", &.{ "judge", x }, .{});
        try testing.expectEqual(@as(u8, 0), judged.code);

        const formatted = try s.runIn("src", &.{ "fmt", x }, .{});
        try testing.expectEqual(@as(u8, 0), formatted.code);
        try sandbox.expectContains(formatted.stdout, "specs/x/a.spec.md:1:1: note: formatted\n");
        try testing.expectEqualStrings(
            "# § 1 One\n\nIt SHOULD work.\n",
            try s.read("specs/x/a.spec.md"),
        );
        const untouched = "# § 2 Two\n\nIt SHOULD work.\n";
        try testing.expectEqualStrings(untouched, try s.read("specs/y/b.spec.md"));

        try s.write("specs/x/a.spec.md", "# § 1 One\n\nIt SHOULD rest.\n");
        try s.write("specs/y/b.spec.md", "# § 1 Two\n\nIt SHOULD rest.\n");
        const differs = try s.runIn("src", &.{ "diff", "HEAD", x }, .{});
        try testing.expectEqual(@as(u8, 0), differs.code);
        try testing.expectEqualStrings(
            "specs/x/a.spec.md § 1 One: renumbered from § 2, reworded\n",
            differs.stdout,
        );
    }
}
