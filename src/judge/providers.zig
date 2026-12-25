//! The providers that can serve the judge, as `specs/cli/judge.spec.md` § 8
//! defines them. A provider is added by adding a tag to `Provider` and
//! filling in each switch on it that the compiler then points to.

const std = @import("std");
const testing = std.testing;

const gemini = @import("gemini.zig");
const typesafe = @import("typesafe.zig");
const Wording = @import("wording.zig").Wording;

/// The setting of `judge_provider` that turns the judge off, as leaving the
/// key out does. It names no provider.
pub const none = "none";

/// A service that judge can send its questions to.
pub const Provider = enum {
    gemini,
    typesafe,

    /// The provider that `judge_provider` names `setting`, or null when it
    /// names none that specrail supports.
    pub fn named(setting: []const u8) ?Provider {
        return std.meta.stringToEnum(Provider, setting);
    }

    /// The name that `judge_provider` gives the provider, which also goes
    /// into every verdict's key, so it never changes once a provider ships.
    pub fn name(p: Provider) []const u8 {
        return @tagName(p);
    }

    /// The models specrail supports from the provider, the newest first.
    pub fn models(p: Provider) []const []const u8 {
        return switch (p) {
            .gemini => &.{ "gemini-decision-2", "gemini-decision-1" },
            .typesafe => &.{ "jev-1.16.0", "jev-1.14.0" },
        };
    }

    /// Whether specrail supports the model `model` from the provider.
    pub fn serves(p: Provider, model: []const u8) bool {
        for (p.models()) |m| {
            if (std.mem.eql(u8, m, model)) return true;
        }
        return false;
    }

    /// How the provider words the judge's question, unless `specrail.toml`
    /// words it otherwise.
    pub fn wording(p: Provider) Wording {
        return switch (p) {
            .gemini => gemini.wording,
            .typesafe => typesafe.wording,
        };
    }

    /// How many requests judge has in flight at once with the provider,
    /// unless `specrail.toml` says otherwise: what its section under
    /// `specs/cli/judge.spec.md` § 8 found its limits allow, measured.
    pub fn concurrency(p: Provider) u8 {
        return switch (p) {
            // Within Tier 1's limits for subjects of up to about 1,700
            // tokens; the free tier's are below one request at a time.
            .gemini => 16,
            // Half of what one organization took without a request turned
            // away; Typesafe publishes no limits.
            .typesafe => 64,
        };
    }

    /// The environment variable that the provider's own tools read the API
    /// key from, and judge with them.
    pub fn keyVariable(p: Provider) []const u8 {
        return switch (p) {
            .gemini => "GEMINI_API_KEY",
            .typesafe => "TYPESAFE_API_KEY",
        };
    }
};

/// The names of the providers specrail supports, in the order `Provider`
/// declares them.
pub const names = all: {
    const tags = std.meta.tags(Provider);
    var all: [tags.len][]const u8 = undefined;
    for (tags, &all) |p, *n| n.* = p.name();
    const frozen = all;
    break :all &frozen;
};

test "gemini serves both its decision models, with its key in GEMINI_API_KEY" {
    const named = Provider.named("gemini").?;
    try testing.expectEqualStrings("gemini", named.name());
    try testing.expect(named.serves("gemini-decision-2"));
    try testing.expect(named.serves("gemini-decision-1"));
    try testing.expect(!named.serves("gemini-3-pro"));
    try testing.expectEqualStrings("GEMINI_API_KEY", named.keyVariable());
    try testing.expectEqual(@as(u8, 16), named.concurrency());
}

test "typesafe serves both its Jev models, with its key in TYPESAFE_API_KEY" {
    const named = Provider.named("typesafe").?;
    try testing.expectEqualStrings("typesafe", named.name());
    try testing.expect(named.serves("jev-1.16.0"));
    try testing.expect(named.serves("jev-1.14.0"));
    try testing.expect(!named.serves("jev-latest"));
    try testing.expectEqualStrings("TYPESAFE_API_KEY", named.keyVariable());
    try testing.expectEqual(@as(u8, 64), named.concurrency());
}

test "none names no provider" {
    try testing.expectEqual(@as(?Provider, null), Provider.named(none));
    for (names) |n| try testing.expect(!std.mem.eql(u8, n, none));
}
