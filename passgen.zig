const std = @import("std");

const min_mode: u8 = 1;
const max_mode: u8 = 3;
const default_mode: u8 = 2;

const min_length: usize = 1;
const max_length: usize = 256;
const default_length: usize = 16;

const charset_alphanumeric = "abcdefghijklmnopqrstuvwxyz0123456789";
const charset_alphanumeric_upper = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
const charset_alphanumeric_symbol = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!@#$%^&*()-_=+[]{}";

const ParamError = error{
    MissingValue,
    InvalidMode,
    InvalidLength,
    UnknownArgument,
};

const Params = struct {
    mode: u8,
    length: usize,
    help: bool,
};

// --------------------------------------------------------- //

/// parseParams - std.process.Args
/// reads --mode and --length from argv, falls back to defaults when absent
fn parseParams(args: std.process.Args) ParamError!Params {
    var mode: u8 = default_mode;
    var length: usize = default_length;

    var iter = std.process.Args.iterate(args);
    _ = iter.next(); // argv[0] is the executable path, skip it

    while (iter.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return .{ .mode = mode, .length = length, .help = true };
        } else if (std.mem.eql(u8, arg, "--mode")) {
            const value = iter.next() orelse return ParamError.MissingValue;

            mode = std.fmt.parseInt(u8, value, 10) catch return ParamError.InvalidMode;
            if (mode < min_mode or mode > max_mode) return ParamError.InvalidMode;
        } else if (std.mem.eql(u8, arg, "--length")) {
            const value = iter.next() orelse return ParamError.MissingValue;

            length = std.fmt.parseInt(usize, value, 10) catch return ParamError.InvalidLength;
            if (length < min_length or length > max_length) return ParamError.InvalidLength;
        } else {
            return ParamError.UnknownArgument;
        }
    }

    return .{ .mode = mode, .length = length, .help = false };
}

// --------------------------------------------------------- //

/// printUsage - *std.Io.Writer
/// prints the --mode and --length flags along with their allowed ranges
fn printUsage(stdout: *std.Io.Writer) !void {
    try stdout.print("passgen - generate a random password\n\n", .{});
    try stdout.print("Usage:\n", .{});
    try stdout.print("  passgen [--mode 1-3] [--length 1-256]\n\n", .{});
    try stdout.print("Params:\n", .{});
    try stdout.print("  --mode    1: alphanumeric, 2: alphanumeric + uppercase, 3: alphanumeric + symbols (default 2)\n", .{});
    try stdout.print("  --length  password length, 1-256 (default 16)\n", .{});
    try stdout.print("  --help    show this message\n", .{});
}

// --------------------------------------------------------- //

/// charsetForMode - u8
/// maps mode 1-3 to its character set
fn charsetForMode(mode: u8) []const u8 {
    return switch (mode) {
        1 => charset_alphanumeric,
        2 => charset_alphanumeric_upper,
        3 => charset_alphanumeric_symbol,
        else => unreachable,
    };
}

/// generatePassword - std.Io, output: []u8, mode: u8
/// fills output with random characters drawn from the mode's charset
fn generatePassword(io: std.Io, output: []u8, mode: u8) void {
    const charset = charsetForMode(mode);

    var random_bytes: [max_length]u8 = undefined;
    io.random(random_bytes[0..output.len]);

    for (output, 0..) |*char, index| {
        char.* = charset[random_bytes[index] % charset.len];
    }
}

// --------------------------------------------------------- //

pub fn main(init: std.process.Init) !void {
    const io = init.io;

    var out_buf: [512]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &out_buf);
    const stdout = &stdout_writer.interface;

    const params = parseParams(init.minimal.args) catch |err| {
        try stdout.print("[passgen] error  : {s}\n", .{@errorName(err)});
        try stdout.flush();
        return;
    };

    if (params.help) {
        try printUsage(stdout);
        try stdout.flush();
        return;
    }

    var password_buffer: [max_length]u8 = undefined;
    const password = password_buffer[0..params.length];
    generatePassword(io, password, params.mode);

    try stdout.print("[passgen] mode   : {d}\n", .{params.mode});
    try stdout.print("[passgen] length : {d}\n", .{params.length});
    try stdout.print("[passgen] output : {s}\n", .{password});
    try stdout.flush();
}
