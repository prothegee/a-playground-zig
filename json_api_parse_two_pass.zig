//! Two-pass parse: pass 1 reads only `status` (ignore_unknown_fields
//! skips everything else), pass 2 reparses the whole slice into a
//! fully typed envelope selected by that status.
//!
//! Pros:
//! - Simplest code: plain structs and a plain switch, no json.Value,
//!   no comptime dispatch.
//! - No intermediate tree, single allocation pass into the final
//!   struct. Best fit for large payloads.
//! - Order independent: both passes use the std struct parser.
//!
//! Cons:
//! - Tokenizes the input text twice.
//! - Each status produces a different envelope type, so each case
//!   must be handled where it is parsed (returning one common value
//!   reintroduces a union).
//! - Needs the full text in memory, cannot run on a stream.

const std = @import("std");

// --------------------------------------------------------- //

const Status = enum(u8) {
    OK,
    FAILED,
};

const ResultData = struct {
    resource: []const u8,
    count: u32,
};

const FailureData = struct {
    reason: []const u8,
    retryable: bool,
};

/// First pass target: only the discriminator field, everything else
/// is skipped via `ignore_unknown_fields`.
const StatusOnly = struct {
    status: Status,
};

/// Response envelope, generic over the concrete `data` type.
fn ApiResponse(comptime DataType: type) type {
    return struct {
        ok: bool,
        status: Status,
        message: []const u8,
        data: DataType,
    };
}

// --------------------------------------------------------- //

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();

    const response_ok_text =
        \\{"ok": true, "status": 0, "message": "all good", "data": {"resource": "users/42", "count": 3}}
    ;
    const response_failed_text =
        \\{"ok": false, "status": 1, "message": "boom", "data": {"reason": "db down", "retryable": true}}
    ;

    for ([_][]const u8{ response_ok_text, response_failed_text }) |response_text| {
        const header = try std.json.parseFromSliceLeaky(
            StatusOnly,
            arena,
            response_text,
            .{ .ignore_unknown_fields = true },
        );

        switch (header.status) {
            .OK => {
                const response = try std.json.parseFromSliceLeaky(ApiResponse(ResultData), arena, response_text, .{});

                std.debug.print("status={s} message={s}\n", .{ @tagName(response.status), response.message });
                std.debug.print("  resource={s} count={d}\n", .{ response.data.resource, response.data.count });
            },
            .FAILED => {
                const response = try std.json.parseFromSliceLeaky(ApiResponse(FailureData), arena, response_text, .{});

                std.debug.print("status={s} message={s}\n", .{ @tagName(response.status), response.message });
                std.debug.print("  reason={s} retryable={}\n", .{ response.data.reason, response.data.retryable });
            },
        }
    }
}
