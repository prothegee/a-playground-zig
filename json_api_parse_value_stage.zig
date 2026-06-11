//! Two-stage parse: the envelope is parsed once with `data` deferred
//! as a std.json.Value, then the value tree is resolved into the
//! typed variant selected by `status`.
//!
//! Pros:
//! - Order independent: works with any field order on the wire.
//! - Produces one common ApiResult union, easy to return from a
//!   library function and pass around.
//! - Scales with variants: inline else dispatch, a new status only
//!   needs an enum value and a union field.
//!
//! Cons:
//! - Builds a dynamic Value tree for `data` (one allocation per node
//!   plus duplicated strings), then walks it a second time. Heaviest
//!   option on large payloads.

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

/// Concrete `data` payload, tagged by Status.
///
/// Note:
/// - std.json cannot parse this union directly from the wire format.
///   A tagged union is expected as `{"OK": {...}}`, not as a tag
///   living in a sibling field (that is the error.UnexpectedToken).
const ApiResult = union(Status) {
    OK: ResultData,
    FAILED: FailureData,
};

const ApiResponse = struct {
    ok: bool,
    status: Status,
    message: []const u8,
    data: ?std.json.Value,
};

/// Second stage parse: resolve the raw `data` of an already parsed
/// response into the result type selected by `response.status`.
///
/// Param:
/// allocator - std.mem.Allocator (owns the result, pass an arena)
/// response - ApiResponse (already parsed outer object)
///
/// Return:
/// - ApiResult variant matching `response.status`
/// - error.MissingField when `data` is null
/// - If error, the inner object did not match the expected variant struct
fn parseResult(allocator: std.mem.Allocator, response: ApiResponse) !ApiResult {
    const raw_data = response.data orelse return error.MissingField;

    switch (response.status) {
        inline else => |status_tag| return @unionInit(
            ApiResult,
            @tagName(status_tag),
            try std.json.parseFromValueLeaky(
                @FieldType(ApiResult, @tagName(status_tag)),
                allocator,
                raw_data,
                .{},
            ),
        ),
    }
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
        const response = try std.json.parseFromSliceLeaky(ApiResponse, arena, response_text, .{});
        const result = try parseResult(arena, response);

        std.debug.print("status={s} message={s}\n", .{ @tagName(response.status), response.message });
        switch (result) {
            .OK => |result_data| std.debug.print(
                "  resource={s} count={d}\n",
                .{ result_data.resource, result_data.count },
            ),
            .FAILED => |failure_data| std.debug.print(
                "  reason={s} retryable={}\n",
                .{ failure_data.reason, failure_data.retryable },
            ),
        }
    }
}
