const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    var out_buf: [512]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &out_buf);
    const stdout = &stdout_writer.interface;

    const input = "Hello, World! This is a base64 encode & decode example.";

    const enc_len = std.base64.standard.Encoder.calcSize(input.len);
    const enc_buf = try allocator.alloc(u8, enc_len);
    defer allocator.free(enc_buf);
    const encoded = std.base64.standard.Encoder.encode(enc_buf, input);

    const dec_len = try std.base64.standard.Decoder.calcSizeForSlice(encoded);
    const dec_buf = try allocator.alloc(u8, dec_len);
    defer allocator.free(dec_buf);
    try std.base64.standard.Decoder.decode(dec_buf, encoded);

    try stdout.print("[base64] input   : {s}\n", .{input});
    try stdout.print("[base64] encoded : {s}\n", .{encoded});
    try stdout.print("[base64] decoded : {s}\n", .{dec_buf});
    try stdout.flush();
}
