//! Memory that is wiped before it is given back: overwritten with zeros, in
//! a way the compiler cannot leave out, so that no memory specrail frees
//! still holds the API key (`specs/cli/judge.spec.md` § 1.8).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

/// Memory from `child`, wiped before any of it goes back to `child`: when
/// it is freed, or shrunk in place. It is never moved, which would leave a
/// copy behind unwiped: a caller that would move it copies it to new memory
/// instead, and frees the old, which wipes it. It is as thread-safe as
/// `child` is.
pub const Wiping = struct {
    child: Allocator,

    /// The wiping memory, as an allocator.
    pub fn allocator(w: *Wiping) Allocator {
        return .{ .ptr = w, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    // Each takes its parameters as std.mem.Allocator.VTable has them.
    fn alloc(
        ptr: *anyopaque,
        len: usize,
        alignment: Alignment,
        ret_addr: usize,
    ) ?[*]u8 { // order: as VTable
        const w: *Wiping = @ptrCast(@alignCast(ptr));
        return w.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(
        ptr: *anyopaque,
        memory: []u8,
        alignment: Alignment,
        new_len: usize,
        ret_addr: usize,
    ) bool { // order: as VTable
        const w: *Wiping = @ptrCast(@alignCast(ptr));
        // What a shrink gives up is the caller's no longer, whether or not
        // the child can shrink it in place.
        if (new_len < memory.len) std.crypto.secureZero(u8, memory[new_len..]);
        return w.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(
        ptr: *anyopaque,
        memory: []u8,
        alignment: Alignment,
        new_len: usize,
        ret_addr: usize,
    ) ?[*]u8 { // order: as VTable
        return if (resize(ptr, memory, alignment, new_len, ret_addr)) memory.ptr else null;
    }

    fn free(ptr: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const w: *Wiping = @ptrCast(@alignCast(ptr));
        std.crypto.secureZero(u8, memory);
        w.child.rawFree(memory, alignment, ret_addr);
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

// specrail: verifies specs/cli/judge.spec.md § 1.8.2 Memory of the requests
test "memory is wiped before it is freed, or shrunk, and never moved" {
    // A child whose memory the test can still read once it is given back.
    var backing: [64]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&backing);
    var w: Wiping = .{ .child = fixed.allocator() };
    const a = w.allocator();

    const key = try a.alloc(u8, 16);
    @memcpy(key, "Bearer secret-ke");
    a.free(key);
    try testing.expectEqualSlices(u8, &@as([16]u8, @splat(0)), backing[0..16]);

    const shrunk = try a.alloc(u8, 16);
    @memcpy(shrunk, "Bearer secret-ke");
    try testing.expect(a.resize(shrunk, 6));
    try testing.expectEqualStrings("Bearer", backing[0..6]);
    try testing.expectEqualSlices(u8, &@as([10]u8, @splat(0)), backing[6..16]);
    a.free(shrunk[0..6]);

    // Memory that cannot grow in place is not moved by the allocator; the
    // caller copies it, and frees the old, which wipes it.
    const first = try a.alloc(u8, 8);
    @memcpy(first, "secret!!");
    const second = try a.alloc(u8, 8);
    try testing.expectEqual(@as(?[]u8, null), a.remap(first, 32));
    a.free(second);
    a.free(first);
    try testing.expectEqualSlices(u8, &@as([16]u8, @splat(0)), backing[0..16]);
}
