//! The test of `specs/cli/judge.spec.md` § 5.9 on macOS and Linux, where
//! `openssl s_server` stands in for the API with a self-signed certificate,
//! which the operating system does not trust. Every test file whose name
//! ends in `_posix.zig` counts for the platform `posix` alone.

const builtin = @import("builtin");
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

const ask = @import("ask.zig");

/// What the server answers once a session opens: `s_server` sends on what
/// it reads from its standard input.
const reply = "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\n{}";

/// A request as judge sends it, to the server on `port`, with the API key
/// `key`.
fn requestTo(arena: Allocator, port: u16, key: []const u8) Allocator.Error!ask.Request {
    const header: std.http.Header = .{ .name = "x-goog-api-key", .value = key };
    return .{
        .url = try arena.print("https://localhost:{d}/v1beta/decisions", .{port}),
        .headers = try arena.dupe(std.http.Header, &.{header}),
        .body = "{}",
    };
}

/// A port that nothing listens on now.
fn freePort(io: Io) !u16 {
    const any: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var probe = try any.listen(io, .{});
    defer probe.deinit(io);
    return probe.socket.address.getPort();
}

/// Waits until something accepts connections on `port`.
fn awaitListening(io: Io, port: u16) !void {
    const at: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    for (0..200) |_| {
        if (at.connect(io, .{ .mode = .stream })) |stream| {
            stream.close(io);
            return;
        } else |_| try io.sleep(.fromMilliseconds(25), .awake);
    }
    return error.ServerNotListening;
}

/// What `serve` can fail with.
const ServeError = error{KeyNeverArrived} || Io.Reader.DelimiterError || Io.File.Writer.Error ||
    Allocator.Error;

/// Reads what `s_server` echoes of what it receives, from `stdout`, until
/// the line with `key`, and then gives it the reply to send, through
/// `stdin`: only now is its session with the trusting client open, as it
/// takes one at a time, and a reply written sooner could go to the refused
/// session, still closing, and be lost. Everything it echoed until then.
fn serve(
    io: Io,
    arena: Allocator,
    stdout: Io.File,
    stdin: Io.File,
    key: []const u8,
) ServeError![]const u8 {
    var buf: [4096]u8 = undefined;
    var out = stdout.reader(io, &buf);
    var received: std.ArrayList(u8) = .empty;
    errdefer received.deinit(arena);
    for (0..64) |_| {
        const line = try out.interface.takeDelimiterInclusive('\n');
        try received.appendSlice(arena, line);
        if (std.mem.find(u8, line, key) != null) break;
    } else return error.KeyNeverArrived;
    try stdin.writeStreamingAll(io, reply);
    return received.items;
}

/// Kills the process `pid` once `seconds` have passed, unless canceled
/// first: should the server never answer, the test fails, rather than
/// waits for ever.
fn killAfter(io: Io, pid: std.posix.pid_t, seconds: i64) void {
    io.sleep(.fromSeconds(seconds), .awake) catch |err| switch (err) {
        // The test is done in time.
        error.Canceled => return,
    };
    std.posix.kill(pid, std.posix.SIG.KILL) catch return;
}

/// Runs `openssl` with `argv` in `dir`, and fails unless it succeeds.
fn openssl(arena: Allocator, dir: []const u8, argv: []const []const u8) !void {
    const r = try std.process.run(arena, testing.io, .{ .argv = argv, .cwd = .{ .path = dir } });
    if (!r.term.success()) {
        std.debug.print("{s} failed: {s}\n", .{ argv[1], r.stderr });
        return error.OpensslFailed;
    }
}

// specrail: verifies specs/cli/judge.spec.md § 5.9 Certificates
test "judge refuses a server the operating system does not trust, and sends no key to it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try openssl(arena, dir, &.{
        "openssl",                                   "req",           "-x509",
        "-newkey",                                   "rsa:2048",      "-nodes",
        "-keyout",                                   "key.pem",       "-out",
        "cert.pem",                                  "-days",         "1",
        "-subj",                                     "/CN=localhost", "-addext",
        "subjectAltName=DNS:localhost,IP:127.0.0.1",
    });
    const port = try freePort(io);
    var server = try std.process.spawn(io, .{
        .argv = &.{
            "openssl",  "s_server",                      "-quiet",
            "-accept",  try arena.print("{d}", .{port}), "-cert",
            "cert.pem", "-key",                          "key.pem",
        },
        .cwd = .{ .path = dir },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer server.kill(io);
    try awaitListening(io, port);

    // Trusting what the operating system trusts, judge refuses the server
    // while it opens the connection, before it sends anything. The client
    // gives every failed handshake this one name, so the trusted request
    // below shows that the certificate was what failed.
    var network: ask.Network = .init(testing.allocator, io);
    defer network.deinit();
    const plain = network.transport();
    const refused = try plain.vtable.post(
        plain.ptr,
        arena,
        try requestTo(arena, port, "the-refused-key"),
    );
    try testing.expectEqualStrings("TlsInitializationFailed", refused.failed);

    // The same server, once its certificate is trusted, gets the request,
    // with the other key it carries, so it was the certificate that judge
    // refused. Another thread reads what the server receives, and gives it
    // its reply.
    var trusting: ask.Network = .init(testing.allocator, io);
    defer trusting.deinit();
    const now = Io.Clock.real.now(io);
    const bundle = &trusting.client.ca_bundle;
    try bundle.addCertsFromFilePath(testing.allocator, io, now, tmp.dir, "cert.pem");
    trusting.client.now = now;
    var watchdog = try io.concurrent(killAfter, .{ io, server.id.?, 30 });
    defer watchdog.cancel(io);
    const stdout, const stdin = .{ server.stdout.?, server.stdin.? };
    var serving = try io.concurrent(serve, .{ io, arena, stdout, stdin, "the-trusted-key" });
    const trusted = trusting.transport();
    const sent = try trusted.vtable.post(
        trusted.ptr,
        arena,
        try requestTo(arena, port, "the-trusted-key"),
    );
    // All that the server received, as it echoes it: one request, the
    // trusted one. Nothing of the refused one reached it, its key least of
    // all.
    const received = try serving.await(io);
    if (sent == .failed) std.debug.print("the trusted request failed: {s}\n", .{sent.failed});
    try testing.expectEqual(@as(u16, 200), sent.reply.status);
    try testing.expect(std.mem.find(u8, received, "the-trusted-key") != null);
    try testing.expect(std.mem.find(u8, received, "the-refused-key") == null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, received, "POST "));
}
