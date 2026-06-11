//! Single-pass custom jsonParse, as suggested in the thread: read
//! object_begin, skip the first key, read the tag number, skip the
//! second key, parse the variant typed, expect object_end.
//!
//! Pros:
//! - Fastest: one pass, no intermediate tree, no reparse.
//! - Plugs into parseFromSlice directly and can be embedded as a
//!   field of a larger struct.
//!
//! Cons:
//! - Field order is load-bearing: the tag must come first or parsing
//!   fails with error.UnexpectedToken (JSON objects are unordered by
//!   spec, token streams cannot rewind).
//! - Key names are skipped, not validated: any two keys are accepted.
//! - Only the .number token variant is handled, correct for a Scanner
//!   over a complete slice but not for a streaming Reader.
//! - Magic numbers 0 and 1 duplicate the Status enum.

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

/// Single-pass custom parser, as suggested in the thread.
///
/// Note:
/// - Wire format is exactly two fields and the tag must come first:
///   `{"status": 0, "data": {...}}`. Any other field order fails with
///   error.UnexpectedToken (token streams cannot rewind).
/// - Key names are skipped, not validated.
/// - Only the `.number` token variant is handled, so this is correct
///   for a Scanner over a complete slice, not a streaming Reader.
const ApiResult = union(Status) {
    OK: ResultData,
    FAILED: FailureData,

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !ApiResult {
        if (try source.next() != .object_begin) return error.UnexpectedToken;

        _ = try source.next();
        const tag_number = switch (try source.next()) {
            .number => |number_slice| try std.fmt.parseInt(u8, number_slice, 10),
            else => return error.UnexpectedToken,
        };

        _ = try source.next();
        const result: ApiResult = switch (tag_number) {
            0 => .{ .OK = try std.json.innerParse(ResultData, allocator, source, options) },
            1 => .{ .FAILED = try std.json.innerParse(FailureData, allocator, source, options) },
            else => return error.UnexpectedToken,
        };

        if (try source.next() != .object_end) return error.UnexpectedToken;

        return result;
    }
};

// --------------------------------------------------------- //

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();

    const tag_first =
        \\{"status": 1, "data": {"reason": "db down", "retryable": true}}
    ;
    const data_first =
        \\{"data": {"reason": "db down", "retryable": true}, "status": 1}
    ;
    const wrong_keys =
        \\{"banana": 0, "apple": {"resource": "users/42", "count": 3}}
    ;

    const parsed_tag_first = std.json.parseFromSliceLeaky(ApiResult, arena, tag_first, .{});
    std.debug.print("tag first: {any}\n", .{parsed_tag_first});

    const parsed_data_first = std.json.parseFromSliceLeaky(ApiResult, arena, data_first, .{});
    std.debug.print("data first: {any}\n", .{parsed_data_first});

    const parsed_wrong_keys = std.json.parseFromSliceLeaky(ApiResult, arena, wrong_keys, .{});
    std.debug.print("wrong keys: {any}\n", .{parsed_wrong_keys});
}
