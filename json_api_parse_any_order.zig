//! Single-pass custom jsonParse, improved over the tag-first version:
//! keys are matched by name in any order. When `status` is known
//! before `data`, the result is parsed typed straight from the token
//! stream (fast path). When `data` arrives first, it is buffered as a
//! std.json.Value and resolved once `status` is known (fallback).
//!
//! Pros:
//! - Order independent while keeping single-pass speed on the common
//!   tag-first order.
//! - Validated keys and std.json error semantics: MissingField,
//!   DuplicateField, UnknownField, ignore_unknown_fields respected.
//! - Streaming safe: keys go through nextAllocMax like the std struct
//!   parser, so a json.Reader source works too.
//!
//! Cons:
//! - Most code to maintain of the four approaches.
//! - Field names are string literals inside jsonParse, renaming a
//!   struct field means updating the parser by hand.
//! - Still pays the Value tree cost when `data` precedes `status`.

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
const ApiResult = union(Status) {
    OK: ResultData,
    FAILED: FailureData,
};

/// Response envelope with a custom single-pass parser that fixes the
/// thread suggestion: any field order, validated key names, and
/// std-style token handling (safe for Scanner and streaming Reader).
const ApiResponse = struct {
    ok: bool,
    status: Status,
    message: []const u8,
    data: ApiResult,

    /// Note:
    /// - Fast path: when `status` arrives before `data`, the result
    ///   is parsed typed straight from the token stream.
    /// - Fallback: when `data` arrives first, it is buffered as a
    ///   std.json.Value and resolved once `status` is known.
    ///
    /// Param:
    /// allocator - std.mem.Allocator (parse arena when called via parseFromSlice)
    /// source - anytype (std.json Scanner or Reader)
    /// options - std.json.ParseOptions (max_value_len must be set, parseFromSlice sets it)
    ///
    /// Return:
    /// - ApiResponse with `data` resolved by `status`
    /// - error.MissingField when a required field is absent
    /// - error.DuplicateField / error.UnknownField per std.json conventions
    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !ApiResponse {
        if (try source.next() != .object_begin) return error.UnexpectedToken;

        var ok_value: ?bool = null;
        var status_value: ?Status = null;
        var message_value: ?[]const u8 = null;
        var result_value: ?ApiResult = null;
        var buffered_data: ?std.json.Value = null;

        while (true) {
            const name_token = try source.nextAllocMax(allocator, .alloc_if_needed, options.max_value_len.?);
            defer freeKeyToken(allocator, name_token);

            const field_name = switch (name_token) {
                inline .string, .allocated_string => |slice| slice,
                .object_end => break,
                else => return error.UnexpectedToken,
            };

            if (std.mem.eql(u8, field_name, "ok")) {
                if (ok_value != null) return error.DuplicateField;

                ok_value = try std.json.innerParse(bool, allocator, source, options);
            } else if (std.mem.eql(u8, field_name, "status")) {
                if (status_value != null) return error.DuplicateField;

                status_value = try std.json.innerParse(Status, allocator, source, options);
            } else if (std.mem.eql(u8, field_name, "message")) {
                if (message_value != null) return error.DuplicateField;

                message_value = try std.json.innerParse([]const u8, allocator, source, options);
            } else if (std.mem.eql(u8, field_name, "data")) {
                if (result_value != null or buffered_data != null) return error.DuplicateField;

                if (status_value) |status| {
                    result_value = try resultFromStream(status, allocator, source, options);
                } else {
                    buffered_data = try std.json.innerParse(std.json.Value, allocator, source, options);
                }
            } else {
                if (!options.ignore_unknown_fields) return error.UnknownField;

                try source.skipValue();
            }
        }

        const status = status_value orelse return error.MissingField;
        if (result_value == null) {
            const raw_data = buffered_data orelse return error.MissingField;

            result_value = try resultFromValue(status, allocator, raw_data, options);
        }

        return .{
            .ok = ok_value orelse return error.MissingField,
            .status = status,
            .message = message_value orelse return error.MissingField,
            .data = result_value.?,
        };
    }
};

/// Parse the result variant selected by `status` directly from the
/// token stream (fast path, no intermediate tree).
fn resultFromStream(status: Status, allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !ApiResult {
    switch (status) {
        inline else => |status_tag| return @unionInit(
            ApiResult,
            @tagName(status_tag),
            try std.json.innerParse(@FieldType(ApiResult, @tagName(status_tag)), allocator, source, options),
        ),
    }
}

/// Resolve a buffered std.json.Value into the result variant
/// selected by `status` (fallback path when `data` arrived first).
fn resultFromValue(status: Status, allocator: std.mem.Allocator, raw_data: std.json.Value, options: std.json.ParseOptions) !ApiResult {
    switch (status) {
        inline else => |status_tag| return @unionInit(
            ApiResult,
            @tagName(status_tag),
            try std.json.parseFromValueLeaky(@FieldType(ApiResult, @tagName(status_tag)), allocator, raw_data, options),
        ),
    }
}

/// Free a key token when the source had to allocate it, mirroring
/// std.json internal freeAllocated.
fn freeKeyToken(allocator: std.mem.Allocator, token: std.json.Token) void {
    switch (token) {
        .allocated_string, .allocated_number => |slice| allocator.free(slice),
        else => {},
    }
}

// --------------------------------------------------------- //

fn printResponse(label: []const u8, response: ApiResponse) void {
    std.debug.print("{s}: status={s} message={s}\n", .{ label, @tagName(response.status), response.message });

    switch (response.data) {
        .OK => |result_data| std.debug.print("  resource={s} count={d}\n", .{ result_data.resource, result_data.count }),
        .FAILED => |failure_data| std.debug.print("  reason={s} retryable={}\n", .{ failure_data.reason, failure_data.retryable }),
    }
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();

    const status_first_text =
        \\{"ok": true, "status": 0, "message": "all good", "data": {"resource": "users/42", "count": 3}}
    ;
    const data_first_text =
        \\{"data": {"reason": "db down", "retryable": true}, "ok": false, "message": "boom", "status": 1}
    ;
    const unknown_key_text =
        \\{"ok": true, "status": 0, "message": "extra", "banana": 9, "data": {"resource": "users/42", "count": 3}}
    ;
    const missing_data_text =
        \\{"ok": true, "status": 0, "message": "no data"}
    ;

    const status_first = try std.json.parseFromSliceLeaky(ApiResponse, arena, status_first_text, .{});
    printResponse("status first", status_first);

    const data_first = try std.json.parseFromSliceLeaky(ApiResponse, arena, data_first_text, .{});
    printResponse("data first", data_first);

    const unknown_strict = std.json.parseFromSliceLeaky(ApiResponse, arena, unknown_key_text, .{});
    std.debug.print("unknown strict: {any}\n", .{unknown_strict});

    const unknown_relaxed = try std.json.parseFromSliceLeaky(ApiResponse, arena, unknown_key_text, .{ .ignore_unknown_fields = true });
    printResponse("unknown relaxed", unknown_relaxed);

    const missing_data = std.json.parseFromSliceLeaky(ApiResponse, arena, missing_data_text, .{});
    std.debug.print("missing data: {any}\n", .{missing_data});
}
