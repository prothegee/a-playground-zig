const std = @import("std");

/// Flipped by the SIGINT handler, polled by the main loop to start shutdown.
var interrupted = std.atomic.Value(bool).init(false);

// --------------------------------------------------------- //

/// Async-signal-safe: only stores the flag, no allocation or printing.
fn handleInterrupt(sig: std.posix.SIG) callconv(.c) void {
    _ = sig;
    interrupted.store(true, .seq_cst);
}

fn installInterruptHandler() void {
    const action = std.posix.Sigaction{
        .handler = .{ .handler = handleInterrupt },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };

    std.posix.sigaction(std.posix.SIG.INT, &action, null);
}

// --------------------------------------------------------- //

/// Owns the resources that must be released before the process exits.
const Worker = struct {
    allocator: std.mem.Allocator,
    buffer: []u8,
    ticks: usize,

    fn init(allocator: std.mem.Allocator) !Worker {
        const buffer = try allocator.alloc(u8, 4096);

        return .{
            .allocator = allocator,
            .buffer = buffer,
            .ticks = 0,
        };
    }

    fn deinit(self: *Worker) void {
        self.allocator.free(self.buffer);

        std.debug.print("cleanup done after {d} ticks\n", .{self.ticks});
    }

    fn step(self: *Worker) void {
        self.ticks += 1;

        std.debug.print("working... tick {d}\n", .{self.ticks});
    }
};

// --------------------------------------------------------- //

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const allocator = init.arena.allocator();

    installInterruptHandler();

    var worker = try Worker.init(allocator);
    defer worker.deinit();

    std.debug.print("running, press ctrl+c to stop\n", .{});

    while (!interrupted.load(.seq_cst)) {
        worker.step();
        io.sleep(.fromSeconds(1), .awake) catch {};
    }

    std.debug.print("\ninterrupt received, cleaning up\n", .{});
}
