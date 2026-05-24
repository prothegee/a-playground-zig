const std = @import("std");
const argon2 = std.crypto.pwhash.argon2;

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    var out_buf: [512]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &out_buf);
    const stdout = &stdout_writer.interface;

    const password = "my_super_secret_password";

    // OWASP-recommended argon2id params: t=2, m=19456 KiB (~19 MiB), p=1
    // var params = argon2.Params.owasp_2id;
    var params = argon2.Params.sensitive_2id;
    params.t = 2;
    params.m = 1024 * (64+32);
    params.p = 1;

    try stdout.print("[argon2] mode     : argon2id\n", .{});
    try stdout.print("[argon2] t (iter) : {d}\n", .{params.t});
    try stdout.print("[argon2] m (KiB)  : {d}\n", .{params.m});
    try stdout.print("[argon2] p (lanes): {d}\n", .{params.p});
    try stdout.print("[argon2] password : {s}\n", .{password});

    // PHC format: $argon2id$v=19$m=19456,t=2,p=1$<b64salt>$<b64hash>
    // cross-language compatible with C++ libargon2 and Rust argon2 crate
    var hash_buf: [128]u8 = undefined;
    const hash_str = try argon2.strHash(
        password,
        .{
            .allocator = allocator,
            .params = params,
            .mode = .argon2id,
        },
        &hash_buf,
        io,
    );

    try stdout.print("[argon2] phc hash : {s}\n", .{hash_str});
    try stdout.flush();

    // verify correct password
    argon2.strVerify(hash_str, password, .{ .allocator = allocator }, io) catch |err| {
        try stdout.print("[argon2] verify   : FAIL ({s})\n", .{@errorName(err)});
        try stdout.flush();
        return;
    };
    try stdout.print("[argon2] verify   : OK (correct password accepted)\n", .{});

    // verify wrong password
    const wrong = "wrong_password";
    argon2.strVerify(hash_str, wrong, .{ .allocator = allocator }, io) catch |err| {
        try stdout.print("[argon2] verify   : OK (wrong password rejected - {s})\n", .{@errorName(err)});
        try stdout.flush();
        return;
    };
    try stdout.print("[argon2] verify   : FAIL (wrong password was accepted)\n", .{});
    try stdout.flush();
}
