//! Zig has no varargs for its own functions. The `...` syntax exists only for the
//! C ABI. What Zig gives instead is a comptime tuple passed as `anytype`, which is
//! exactly what std.debug.print takes. This file shows every practical way to accept
//! a variable number of arguments, and when each one fits.
//!
//! Note:
//! - Tuple (`anytype`): mixed types, count fixed at compile time.
//! - Slice: one type, count decided at run time.
//! - C ABI (`...`): interop only, no type safety.

const std = @import("std");

/// Way 1: accept a tuple, ask how many fields it carries.
///
/// Note:
/// - A tuple is a struct with numbered fields, so `.len` is comptime known.
///
/// Param:
/// args - anytype (an anonymous tuple, e.g. `.{ 1, "two", 3.0 }`)
///
/// Return:
/// - usize
fn countArgs(args: anytype) usize {
    return args.len;
}

/// Comptime helper: is this field printable as text with `{s}`?
///
/// Note:
/// - Covers a string literal (pointer to a u8 array) and a `[]const u8` slice.
///
/// Param:
/// Field - type (the type of one tuple field)
///
/// Return:
/// - bool
fn isTextLike(comptime Field: type) bool {
    return switch (@typeInfo(Field)) {
        .pointer => |pointer| switch (pointer.size) {
            .one => switch (@typeInfo(pointer.child)) {
                .array => |array| array.child == u8,
                else => false,
            },
            .slice => pointer.child == u8,
            else => false,
        },
        else => false,
    };
}

/// Way 2: walk a mixed tuple with `inline for`, one loop body per field.
///
/// Note:
/// - `inline for` is required: each field may have a different type, so the loop
///   is unrolled at compile time instead of iterating at run time.
/// - Because the body is unrolled, the `{s}` or `{any}` choice is decided per
///   field at compile time, which a run time loop could never do.
///
/// Param:
/// args - anytype (an anonymous tuple)
///
/// Return:
/// - void
fn describeArgs(args: anytype) void {
    inline for (args, 0..) |arg, index| {
        const Field = @TypeOf(arg);

        if (comptime isTextLike(Field)) {
            std.debug.print("    [{d}] {s} = {s}\n", .{ index, @typeName(Field), arg });
        } else {
            std.debug.print("    [{d}] {s} = {any}\n", .{ index, @typeName(Field), arg });
        }
    }
}

/// Way 2 with a type check: sum a tuple that mixes integers and floats.
///
/// Note:
/// - A non number field fails the build with a clear message, so the tuple stays
///   type safe even though its shape is free.
///
/// Param:
/// args - anytype (an anonymous tuple of numbers)
///
/// Return:
/// - f64
fn sumNumbers(args: anytype) f64 {
    var total: f64 = 0;

    inline for (args) |arg| {
        const value: f64 = switch (@typeInfo(@TypeOf(arg))) {
            .int, .comptime_int => @floatFromInt(arg),
            .float, .comptime_float => arg,
            else => @compileError("sumNumbers wants numbers, got " ++ @typeName(@TypeOf(arg))),
        };

        total += value;
    }

    return total;
}

/// Way 2 in practice: render a whole tuple into one owned string.
///
/// Note:
/// - This is the pattern behind any printf-like helper: unroll the tuple, format
///   each field, append to one writer.
/// - Caller owns the returned slice.
///
/// Param:
/// allocator - std.mem.Allocator (owns the returned bytes)
/// separator - []const u8 (placed between fields, not before the first one)
/// args - anytype (an anonymous tuple)
///
/// Return:
/// - []u8
/// - error.OutOfMemory if the allocator runs dry
fn joinArgs(allocator: std.mem.Allocator, separator: []const u8, args: anytype) ![]u8 {
    var allocating: std.Io.Writer.Allocating = .init(allocator);
    errdefer allocating.deinit();

    const writer = &allocating.writer;

    inline for (args, 0..) |arg, index| {
        if (index > 0) try writer.writeAll(separator);

        if (comptime isTextLike(@TypeOf(arg))) {
            try writer.print("{s}", .{arg});
        } else {
            try writer.print("{any}", .{arg});
        }
    }

    return allocating.toOwnedSlice();
}

/// Way 3: a slice, when every value has the same type and the count is only known
/// at run time.
///
/// Note:
/// - Call it with an array literal address: `sumIntegers(&.{ 1, 2, 3 })`.
/// - Unlike a tuple, the length here can come from user input or a file.
///
/// Param:
/// values - []const i64 (borrowed, not freed here)
///
/// Return:
/// - i64
fn sumIntegers(values: []const i64) i64 {
    var total: i64 = 0;

    for (values) |value| total += value;

    return total;
}

/// A fixed arity function, the target of the forwarding demo below.
fn addThree(first: i64, second: i64, third: i64) i64 {
    return first + second + third;
}

/// Way 4: forward a collected tuple into a fixed arity function.
///
/// Note:
/// - `@call` spreads the tuple fields into positional parameters, so a wrapper can
///   collect arguments once and pass them along untouched.
///
/// Param:
/// args - anytype (a tuple matching addThree's parameters)
///
/// Return:
/// - i64
fn forwardToAddThree(args: anytype) i64 {
    return @call(.auto, addThree, args);
}

/// Way 5: a real C ABI variadic function, for interop only.
///
/// Note:
/// - `callconv(.c)` plus `...` is the only place `...` is legal in Zig.
/// - Nothing checks the arguments: the count comes from `count`, the type comes
///   from the `@cVaArg` call. A wrong guess is undefined behavior.
/// - C promotes anything smaller than c_int, so reading a u8 here would be wrong.
/// - Prefer a tuple unless a C header forces this shape.
///
/// Param:
/// count - c_int (how many c_int values follow)
///
/// Return:
/// - c_int
fn sumCVariadic(count: c_int, ...) callconv(.c) c_int {
    var arg_list = @cVaStart();
    defer @cVaEnd(&arg_list);

    var total: c_int = 0;
    var index: c_int = 0;

    while (index < count) : (index += 1) {
        total += @cVaArg(&arg_list, c_int);
    }

    return total;
}

// --------------------------------------------------------- //
// --------------------------------------------------------- //

test "playground variadic: countArgs, empty and mixed tuple" {
    try std.testing.expectEqual(@as(usize, 0), countArgs(.{}));
    try std.testing.expectEqual(@as(usize, 3), countArgs(.{ 1, "two", 3.0 }));
}

test "playground variadic: sumNumbers, integers and floats in one tuple" {
    try std.testing.expectEqual(@as(f64, 0), sumNumbers(.{}));
    try std.testing.expectEqual(@as(f64, 6.5), sumNumbers(.{ 1, 2, 3.5 }));
    try std.testing.expectEqual(@as(f64, 3), sumNumbers(.{ @as(i32, 4), @as(f32, -1) }));
}

test "playground variadic: isTextLike, literal and slice against other types" {
    const slice: []const u8 = "runtime";

    try std.testing.expect(isTextLike(@TypeOf("literal")));
    try std.testing.expect(isTextLike(@TypeOf(slice)));
    try std.testing.expect(!isTextLike(u8));
    try std.testing.expect(!isTextLike(@TypeOf(&@as(i64, 1))));
}

test "playground variadic: joinArgs, mixed tuple into one string" {
    const joined = try joinArgs(std.testing.allocator, ", ", .{ 1, true, @as(f64, 2.5) });
    defer std.testing.allocator.free(joined);

    try std.testing.expectEqualStrings("1, true, 2.5", joined);
}

test "playground variadic: joinArgs, text fields stay readable" {
    const slice: []const u8 = "slice";
    const joined = try joinArgs(std.testing.allocator, "-", .{ "literal", slice, 7 });
    defer std.testing.allocator.free(joined);

    try std.testing.expectEqualStrings("literal-slice-7", joined);
}

test "playground variadic: joinArgs, empty tuple gives empty string" {
    const joined = try joinArgs(std.testing.allocator, ", ", .{});
    defer std.testing.allocator.free(joined);

    try std.testing.expectEqualStrings("", joined);
}

test "playground variadic: sumIntegers, run time length" {
    var values: [4]i64 = .{ 10, 20, 30, 40 };
    const length = values.len - 1;

    try std.testing.expectEqual(@as(i64, 0), sumIntegers(&.{}));
    try std.testing.expectEqual(@as(i64, 60), sumIntegers(values[0..length]));
}

test "playground variadic: forwardToAddThree, tuple spread into parameters" {
    try std.testing.expectEqual(@as(i64, 6), forwardToAddThree(.{ 1, 2, 3 }));
    try std.testing.expectEqual(@as(i64, -1), forwardToAddThree(.{ @as(i64, 2), @as(i64, -5), @as(i64, 2) }));
}

test "playground variadic: sumCVariadic, c abi call" {
    try std.testing.expectEqual(@as(c_int, 0), sumCVariadic(0));
    try std.testing.expectEqual(@as(c_int, 6), sumCVariadic(3, @as(c_int, 1), @as(c_int, 2), @as(c_int, 3)));
}

// --------------------------------------------------------- //

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();

    std.debug.print("# variadic_function.zig\n", .{});

    // Way 1 and 2: one tuple, counted then unrolled field by field.
    {
        const args = .{ 42, "text", 3.14, true };

        std.debug.print("1 tuple  : count={d}\n", .{countArgs(args)});
        describeArgs(args);
    }

    // Way 2: comptime type check turns a free shape back into a typed sum.
    {
        const total = sumNumbers(.{ 1, 2, 3.5, @as(u8, 4) });

        std.debug.print("2 sum    : mixed tuple total={d}\n", .{total});
    }

    // Way 2: the printf-like use, a tuple rendered into one line.
    {
        const joined = try joinArgs(allocator, " | ", .{ 1, "two", 3.0, false });

        std.debug.print("3 join   : {s}\n", .{joined});
    }

    // Way 3: same type, length decided at run time.
    {
        const values: [5]i64 = .{ 1, 2, 3, 4, 5 };
        const taken = values[0..3];

        std.debug.print("4 slice  : all={d} first3={d}\n", .{ sumIntegers(&values), sumIntegers(taken) });
    }

    // Way 4: collect once, spread into a fixed arity function.
    {
        std.debug.print("5 forward: addThree={d}\n", .{forwardToAddThree(.{ 10, 20, 30 })});
    }

    // Way 5: the C ABI shape, count carried by hand.
    {
        const total = sumCVariadic(4, @as(c_int, 5), @as(c_int, 10), @as(c_int, 15), @as(c_int, 20));

        std.debug.print("6 c abi  : sum={d}\n", .{total});
    }
}
