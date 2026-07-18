//! Zig has no move constructor, no std::move, no rvalue references. A move here
//! is a convention: copy the value, then invalidate the source so only one owner
//! ever frees the resource. This file shows the practical ways to deliver it.

const std = @import("std");

/// Owns a heap slice, the resource that a move transfers.
const Buffer = struct {
    allocator: std.mem.Allocator,
    bytes: []u8,

    fn init(allocator: std.mem.Allocator, text: []const u8) !Buffer {
        const bytes = try allocator.dupe(u8, text);

        return .{ .allocator = allocator, .bytes = bytes };
    }

    /// Safe after a move: an emptied buffer owns nothing, so free is a no-op.
    fn deinit(self: *Buffer) void {
        self.allocator.free(self.bytes);
        self.bytes.len = 0;
    }

    /// Option 1: copy the value, empty the source (the std::move analog).
    fn move(self: *Buffer) Buffer {
        const moved = self.*;
        self.bytes.len = 0;

        return moved;
    }

    /// Option 2: hand out only the owned slice, keep the empty shell.
    fn take(self: *Buffer) []u8 {
        const owned = self.bytes;
        self.bytes.len = 0;

        return owned;
    }
};

// --------------------------------------------------------- //

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();

    // Option 1: move the whole value, source is left empty.
    {
        var source = try Buffer.init(allocator, "payload-1");
        defer source.deinit();

        var target = source.move();
        defer target.deinit();

        std.debug.print("1 move : target='{s}' source.len={d}\n", .{ target.bytes, source.bytes.len });
    }

    // Option 2: take the owned slice, new owner frees it.
    {
        var source = try Buffer.init(allocator, "payload-2");
        defer source.deinit();

        const owned = source.take();
        defer allocator.free(owned);

        std.debug.print("2 take : owned='{s}' source.len={d}\n", .{ owned, source.bytes.len });
    }

    // Option 3: swap two owners in place, no source is emptied.
    {
        var first = try Buffer.init(allocator, "left");
        defer first.deinit();

        var second = try Buffer.init(allocator, "right");
        defer second.deinit();

        std.mem.swap(Buffer, &first, &second);

        std.debug.print("3 swap : first='{s}' second='{s}'\n", .{ first.bytes, second.bytes });
    }

    // Option 4: optional ownership, the moved-from source becomes null.
    {
        var maybe: ?Buffer = try Buffer.init(allocator, "payload-4");

        var target = maybe.?;
        defer target.deinit();
        maybe = null;

        std.debug.print("4 opt  : target='{s}' source_null={}\n", .{ target.bytes, maybe == null });
    }
}
