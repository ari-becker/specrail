//! The test of `specs/cli/judge.spec.md` § 5.9 on Windows, where PowerShell
//! stands in for the API: it makes a self-signed certificate in the user's
//! own store, which Windows does not trust, and serves it with .NET's
//! `SslStream`, all of which Windows has without anything installed. Every
//! test file whose name ends in `_windows.zig` counts for the platform
//! `windows` alone.

const builtin = @import("builtin");
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

const ask = @import("ask.zig");

/// The API key the test sends.
const secret = "the-secret-key";

/// The server: it prints `PORT <port>` once it listens, then takes up to
/// three connections, and none after the first request it answers. Of each
/// it prints the lines of the request it reads, or `REFUSED` and why, on
/// one line, when the handshake fails, and answers what it read. It writes
/// the certificate, as PEM, to `cert.pem` for the client that trusts it,
/// and takes the certificate out of the store at the end.
const script =
    \\$ErrorActionPreference = 'Stop'
    \\$cert = New-SelfSignedCertificate -DnsName 'localhost' `
    \\    -CertStoreLocation 'Cert:\CurrentUser\My' -NotAfter (Get-Date).AddDays(1)
    \\try {
    \\    $pem = "-----BEGIN CERTIFICATE-----`n" +
    \\        [Convert]::ToBase64String($cert.RawData, 'InsertLineBreaks') +
    \\        "`n-----END CERTIFICATE-----`n"
    \\    [IO.File]::WriteAllText((Join-Path (Get-Location) 'cert.pem'), $pem)
    \\    # On 127.0.0.1 alone: Zig's client connects to every address of
    \\    # localhost at once, keeps the first and closes the others, and a
    \\    # server on ::1 as well would take those as connections of their own.
    \\    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    \\    $listener.Start()
    \\    [Console]::Out.WriteLine('PORT ' + $listener.LocalEndpoint.Port)
    \\    [Console]::Out.Flush()
    \\    $reply = [Text.Encoding]::ASCII.GetBytes(
    \\        "HTTP/1.1 200 OK`r`ncontent-length: 2`r`nconnection: close`r`n`r`n{}")
    \\    $served = $false
    \\    for ($i = 0; $i -lt 3 -and -not $served; $i++) {
    \\        $client = $listener.AcceptTcpClient()
    \\        $ssl = [Net.Security.SslStream]::new($client.GetStream(), $false)
    \\        try {
    \\            # TLS 1.2 or 1.3, which Zig's client speaks, whatever this
    \\            # PowerShell's .NET would choose by default.
    \\            $protocols = [Security.Authentication.SslProtocols]::Tls12 -bor 12288
    \\            $ssl.AuthenticateAsServer($cert, $false, $protocols, $false)
    \\            $reader = [IO.StreamReader]::new($ssl)
    \\            while (($line = $reader.ReadLine()) -ne $null -and $line -ne '') {
    \\                [Console]::Out.WriteLine($line)
    \\            }
    \\            [Console]::Out.Flush()
    \\            $ssl.Write($reply)
    \\            $ssl.Flush()
    \\            $served = $true
    \\        } catch {
    \\            $why = $_.Exception.GetBaseException().Message -replace '\s+', ' '
    \\            [Console]::Out.WriteLine('REFUSED ' + $why)
    \\            [Console]::Out.Flush()
    \\        } finally {
    \\            $ssl.Dispose()
    \\            $client.Close()
    \\        }
    \\    }
    \\    $listener.Stop()
    \\} finally {
    \\    Remove-Item -Path ('Cert:\CurrentUser\My\' + $cert.Thumbprint)
    \\}
    \\
;

/// A request as judge sends it, to the server on `port`.
fn requestTo(arena: Allocator, port: u16) Allocator.Error!ask.Request {
    return .{
        .url = try arena.print("https://localhost:{d}/v1beta/decisions", .{port}),
        .headers = &.{.{ .name = "x-goog-api-key", .value = secret }},
        .body = "{}",
    };
}

/// Opens a TLS session with the server on `port`, as judge's client does,
/// trusting `bundle`, and sends it a request it can answer; the error of
/// the TLS client when it cannot, and the alert it got, if any, printed.
fn handshake(io: Io, port: u16, bundle: *std.crypto.Certificate.Bundle, lock: *Io.RwLock) !void {
    const tls = std.crypto.tls;
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var buffers: [4][tls.Client.min_buffer_len]u8 = undefined;
    var reader = stream.reader(io, &buffers[0]);
    var writer = stream.writer(io, &buffers[1]);
    var entropy: [tls.Client.Options.entropy_len]u8 = undefined;
    io.random(&entropy);
    var alert: tls.Alert = undefined;
    var client = tls.Client.init(&reader.interface, &writer.interface, .{
        .host = .{ .explicit = "localhost" },
        .ca = .{ .bundle = .{
            .gpa = testing.allocator,
            .io = io,
            .lock = lock,
            .bundle = bundle,
        } },
        .read_buffer = &buffers[2],
        .write_buffer = &buffers[3],
        .entropy = &entropy,
        .realtime_now = Io.Clock.real.now(io),
        .allow_truncation_attacks = true,
        .alert = &alert,
    }) catch |err| {
        if (err == error.TlsAlert) {
            std.debug.print("the alert: {s}\n", .{@tagName(alert.description)});
        }
        return err;
    };
    try client.writer.writeAll("GET / HTTP/1.1\r\nhost: localhost\r\n\r\n");
    try client.writer.flush();
    try writer.interface.flush();
}

/// The next line the server prints, without its line ending.
fn nextLine(out: *Io.Reader) ![]const u8 {
    return std.mem.trimEnd(u8, try out.takeDelimiterInclusive('\n'), "\r\n");
}

// specrail: verifies specs/cli/judge.spec.md § 5.9 Certificates
test "judge refuses a server Windows does not trust, and sends no key to it" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.writeFile(io, .{ .sub_path = "server.ps1", .data = script });
    // A PowerShell 7 that runs the tests, as GitHub's runners do, puts its
    // own modules first in PSModulePath, and Windows PowerShell, inheriting
    // it, then fails to load the provider of the `Cert:` drive. Without the
    // variable, Windows PowerShell makes its own.
    var environ = try testing.environ.createMap(arena);
    _ = environ.swapRemove("PSModulePath");
    var server = try std.process.spawn(io, .{
        .argv = &.{
            "powershell", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
            "-File",      "server.ps1",
        },
        .cwd = .{ .path = dir },
        .environ_map = &environ,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer server.kill(io);
    var buf: [4096]u8 = undefined;
    var out = server.stdout.?.reader(io, &buf);
    const listening = nextLine(&out.interface) catch |err| {
        // The server ended before it listened: what PowerShell said of why.
        var err_buf: [4096]u8 = undefined;
        var said = server.stderr.?.reader(io, &err_buf);
        const why = said.interface.allocRemaining(arena, .limited(64 * 1024)) catch "";
        std.debug.print("the server ended before it listened:\n{s}\n", .{why});
        return err;
    };
    if (!std.mem.startsWith(u8, listening, "PORT ")) return error.TestUnexpectedResult;
    const port = try std.fmt.parseInt(u16, listening["PORT ".len..], 10);

    // Trusting what Windows trusts, judge refuses the server while it opens
    // the connection, before it sends anything. The client gives every
    // failed handshake this one name, so the trusted request below shows
    // that the certificate was what failed.
    var network: ask.Network = .init(testing.allocator, io);
    defer network.deinit();
    const plain = network.transport();
    const refused = try plain.vtable.post(plain.ptr, arena, try requestTo(arena, port));
    try testing.expectEqualStrings("TlsInitializationFailed", refused.failed);
    try testing.expect(std.mem.startsWith(u8, try nextLine(&out.interface), "REFUSED"));

    // The same server, once its certificate is trusted, gets the request,
    // key and all.
    var trusting: ask.Network = .init(testing.allocator, io);
    defer trusting.deinit();
    const now = Io.Clock.real.now(io);
    const bundle = &trusting.client.ca_bundle;
    try bundle.addCertsFromFilePath(testing.allocator, io, now, tmp.dir, "cert.pem");
    trusting.client.now = now;
    const trusted = trusting.transport();
    const sent = try trusted.vtable.post(trusted.ptr, arena, try requestTo(arena, port));
    if (sent == .failed) {
        // What the server saw of the handshake says why: the client gives
        // every failed one the same name.
        const seen = nextLine(&out.interface) catch "nothing";
        std.debug.print("the trusted request failed: {s}; the server: {s}\n", .{
            sent.failed,
            seen,
        });
        // The TLS client's own error, which the HTTP client does not pass on.
        const lock = &trusting.client.ca_bundle_lock;
        if (handshake(io, port, bundle, lock)) {
            std.debug.print("a handshake of its own succeeded\n", .{});
        } else |err| std.debug.print("a handshake of its own failed: {s}\n", .{@errorName(err)});
        return error.TestUnexpectedResult;
    }
    try testing.expectEqual(@as(u16, 200), sent.reply.status);
    for (0..64) |_| {
        const line = try nextLine(&out.interface);
        if (std.mem.find(u8, line, secret) != null) break;
    } else return error.TestUnexpectedResult;
    // The server is done, and has taken its certificate out of the store.
    _ = try server.wait(io);
}
