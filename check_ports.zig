const std = @import("std");

// --------------------------------------------------------- //

/// checkAvailablePort - std.Io, port: u16
/// returns true if the port is free (not in use)
fn checkAvailablePort(io: std.Io, port: u16) bool {
    var address = std.Io.net.IpAddress.resolve(io, "127.0.0.1", port) catch return false;
    var server = address.listen(io, .{
        .mode = .stream,
        .protocol = .tcp,
    }) catch return false;
    server.deinit(io);
    return true;
}

// --------------------------------------------------------- //

pub fn main(process: std.process.Init) !void {
    const io = process.io;

    const ports = [_]u16{
        8080,
        12345,
        3000,
        4200,
        5432,
    };

    for (ports) |port| {
        const free = checkAvailablePort(io, port);
        std.debug.print("port {d}: {s}\n", .{ port, if (free) "free" else "in use" });
    }
}
