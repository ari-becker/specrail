//! `specrail skill`: prints the agent skill compiled into the binary.

const std = @import("std");

const cli = @import("../cli.zig");
const refs = @import("../spec/refs.zig");

/// The skill, as agent skills are written: YAML front matter, then Markdown.
pub const text = @embedFile("skill.md");

/// Help text for `specrail skill --help`.
pub const usage =
    \\Usage: specrail skill
    \\
    \\Print the agent skill that teaches the specrail workflow, to install
    \\wherever an agent looks for skills, such as .claude/skills/specrail/SKILL.md.
    \\
    \\Options:
    \\  --help   Show this help
    \\
;

/// Runs `specrail skill` and returns its exit status.
pub fn run(ctx: *cli.Ctx) cli.Error!u8 {
    try ctx.stdout.writeAll(text);
    return 0;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const sandbox = @import("../testing/sandbox.zig");

fn expectSays(needle: []const u8) !void {
    if (std.mem.find(u8, text, needle) == null) {
        std.debug.print("the skill does not say '{s}'\n", .{needle});
        return error.TestUnexpectedResult;
    }
}

// specrail: verifies specs/cli/skill.spec.md § 1.1 Output
test "the skill starts with front matter that names it and says when to use it" {
    try testing.expect(std.mem.startsWith(u8, text, "---\nname: specrail\ndescription: "));
    const front_matter_end = std.mem.find(u8, text[4..], "\n---\n");
    try testing.expect(front_matter_end != null);
}

// specrail: verifies specs/cli/skill.spec.md § 1.2 Workflow
test "the skill covers references, citations and running check" {
    try expectSays("Run `specrail context <path> § <number>`");
    try expectSays("// specrail: verifies <path> § <number> <title>");
    try expectSays("write the\n   same line with `see` in place of `verifies`");
    try expectSays("Run `specrail check`");
    try expectSays("run `specrail fmt`");
    try expectSays("use `specrail mv`");
    try expectSays("`--before` or `--after`");
    try expectSays("use `specrail swap`");
    try expectSays("To remove a section, use `specrail rm`");
    try expectSays("rm refuses, listing them, while anything\noutside what it removes names");
    try expectSays("until it passes");
}

// specrail: verifies specs/cli/skill.spec.md § 1.3 When to claim
test "the skill says to claim only when SPECRAIL_ASSIGNEE is set or someone asks" {
    try expectSays("Claim sections only when the `SPECRAIL_ASSIGNEE` environment variable is set");
    try expectSays("or when your user or operator asks you to");
    try expectSays("Otherwise, do not claim at all.");
}

// specrail: verifies specs/cli/skill.spec.md § 1.4 How to claim
test "the skill says how to claim, renew, finish and give up" {
    try expectSays("Before working on a section, run\n   `specrail claim '<path>");
    try expectSays("Start your work branch from the commit that claim printed");
    try expectSays("Before the claim expires, run the same `specrail claim` again to renew it.");
    try expectSays("In the change that finishes the work, remove the section's `assigned`");
    try expectSays("If you give up instead, run\n   `specrail release");
}

// specrail: verifies specs/cli/skill.spec.md § 1.5 Claims held by others
test "the skill says what to do about a section someone else holds" {
    try expectSays("claim fails and names them: choose other work");
    try expectSays("point the claim out to your user before starting");
}

// specrail: verifies specs/cli/skill.spec.md § 1.6 Writing specs
test "the skill explains the spec format" {
    try expectSays("parent file");
    try expectSays("a line holding only `---`");
    try expectSays("`## § 1.1 Providers`");
    try expectSays("Requirements live only in leaves");
    try expectSays("uppercase keywords of RFC 2119");
    try expectSays("A metadata block is a fenced `toml` block");
}

// specrail: verifies specs/cli/skill.spec.md § 1.7 Tests that verify several sections
test "the skill says to keep a test's references together, and to split broad tests" {
    try expectSays("Put a test's reference\n   lines together, directly above it");
    try expectSays(
        "Before splitting, moving or removing a section, look at which other sections\n" ++
            "its tests also verify",
    );
    try expectSays("Split such a test into\ntests that each verify fewer sections");
    try expectSays("never separate its reference lines or\nremove references");
}

// specrail: verifies specs/cli/skill.spec.md § 1.9 Platforms
test "the skill explains platforms, their tests, their keys and their claims" {
    try expectSays("each platform in it needs its own test");
    try expectSays("whose test files, as `specrail.toml` declares them, include its file");
    try expectSays("remove its `status_<platform>` instead");
    try expectSays("`platforms` names the platforms, or groups of them");
    try expectSays("sets `status = \"done\"` and plans each platform still behind");
    try expectSays("claim only the platform you build it on, with\n`--platform <name>`");
}

// specrail: verifies specs/cli/skill.spec.md § 1.10 Stale references
test "the skill says to confirm what a stale reference's new heading requires" {
    try expectSays("A stale reference has not always just drifted. When a section is removed");
    try expectSays("read that section and make sure\nthe test proves it");
    try expectSays("If it does not, remove the reference, and the test too\n" ++
        "when it verifies nothing else.");
}

// specrail: verifies specs/cli/skill.spec.md § 1.11 The judge
test "the skill says to judge what changed, and to settle a doubt in a test or a sentence" {
    try expectSays("- `has no verdict`: the leaf, the specs above it, or its tests changed " ++
        "since\n  they were judged. Once your tests and specs are done, run\n" ++
        "  `specrail judge`, which asks only about what changed, and commit\n" ++
        "  `specrail.verdicts` with them.");
    try expectSays("`is in doubt`: the judge is not sure that the tests check that\n" ++
        "  requirement. Make a test check it plainly: in the test's own lines");
    try expectSays("and in a test of its own\n  when it was checked in passing among " ++
        "other requirements. Or, when the\n  requirement is hard to read, word it more " ++
        "clearly.");
}

// specrail: verifies specs/cli/skill.spec.md § 1.11 The judge
test "the skill says a kept verdict is a doubt, to settle when working on its leaf" {
    try expectSays("- `keeps the verdict that ... gave`: a warning. The project moved to\n" ++
        "  another model, which doubts the requirement, and the verdict of an older\n" ++
        "  one, which passed it, stands in for now. It is a doubt all the same:\n" ++
        "  settle it as one when you work on that leaf.");
}

// specrail: verifies specs/cli/skill.spec.md § 1.11 The judge
test "the skill leaves accepting a verdict and exempting a section to reviewers" {
    try expectSays("Never run `specrail judge --accept`, and never add `unjudged` to a " ++
        "section:\naccepting a verdict and exempting a section are for the people who " ++
        "review\nyour work.");
}

// specrail: verifies specs/cli/skill.spec.md § 1.8 Safe to install
test "no line of the skill reads as a reference or a citation" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const found = try refs.scanText(arena_state.allocator(), text);
    try testing.expectEqual(@as(usize, 0), found.len);
}

// specrail: verifies specs/cli/skill.spec.md § 1.1 Output
test "skill prints the embedded skill, with or without a project" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    const o = try s.runAtRoot(&.{"skill"});
    try testing.expectEqual(@as(u8, 0), o.code);
    // What it prints is the embedded skill.md, whole.
    try testing.expectEqualStrings(text, o.stdout);
    // It starts with the front matter agent skills use, with a name and a
    // description, and the Markdown follows it.
    try testing.expect(std.mem.startsWith(u8, o.stdout, "---\nname: specrail\ndescription: "));
    const body = std.mem.find(u8, o.stdout[4..], "\n---\n");
    try testing.expect(body != null);
    try testing.expect(std.mem.find(u8, o.stdout[4 + body.? ..], "\n# ") != null);
}

// specrail: verifies specs/format/links.spec.md § 7.12 Skill
test "the skill says to name sections and spec files in prose with links, targets left to fmt" {
    try expectSays("name a section with a link whose text is its number\n   and title");
    try expectSays("`[§ 1.2 Title]`");
    try expectSays("a spec\n   file with a link whose text is its path");
    try expectSays("Leave out the target");
    try expectSays("`specrail fmt` writes it");
}

// specrail: verifies specs/format/links.spec.md § 9.14 Skill
test "the skill says to name sections and spec files in reasons with links, without targets" {
    try expectSays("The reason that `excluded_<platform>` or `unjudged` gives in a\n" ++
        "   metadata block names sections and spec files the same way");
    try expectSays("its links\n   have no target, and fmt adds none");
}
