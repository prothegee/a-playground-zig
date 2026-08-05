//! mini_gui_wayland - a small SDL-like window/widget toolkit for Wayland
//!
//! Speaks the Wayland wire protocol straight over the compositor's unix socket,
//! so nothing gets linked: no libwayland, no SDL, no GLFW, no font library, not
//! even libc. It parses a TrueType file and rasterizes the glyphs itself, then
//! hands pixels to the compositor through a shared memory buffer. Demo at the
//! bottom draws a label and a button, incrementing a counter on each click.
//!
//! Note:
//! - Every opcode below was taken from /usr/share/wayland/wayland.xml and
//!   /usr/share/wayland-protocols/stable/xdg-shell/xdg-shell.xml
//! - The window keeps a fixed size and ignores the size suggested by
//!   xdg_toplevel.configure, which keeps the demo small

const std = @import("std");
const linux = std.os.linux;

// Object ids are picked by the client, but they cannot be picked freely: the
// compositor grows its object table one slot at a time, so an id that skips
// ahead is rejected. They must be handed out one after another in the order
// the objects are created. Id 1 is always wl_display, the rest start at 2.
const display_object_id: u32 = 1;
const first_client_object_id: u32 = 2;

const request_op = struct {
    const display_sync: u16 = 0;
    const display_get_registry: u16 = 1;
    const registry_bind: u16 = 0;
    const compositor_create_surface: u16 = 0;
    const shm_create_pool: u16 = 0;
    const shm_pool_create_buffer: u16 = 0;
    const surface_attach: u16 = 1;
    const surface_damage: u16 = 2;
    const surface_commit: u16 = 6;
    const seat_get_pointer: u16 = 0;
    const xdg_wm_base_get_xdg_surface: u16 = 2;
    const xdg_wm_base_pong: u16 = 3;
    const xdg_surface_get_toplevel: u16 = 1;
    const xdg_surface_ack_configure: u16 = 4;
    const xdg_toplevel_set_title: u16 = 2;
    const xdg_toplevel_set_app_id: u16 = 3;
};

const event_op = struct {
    const display_error: u16 = 0;
    const callback_done: u16 = 0;
    const registry_global: u16 = 0;
    const seat_capabilities: u16 = 0;
    const pointer_enter: u16 = 0;
    const pointer_motion: u16 = 2;
    const pointer_button: u16 = 3;
    const xdg_wm_base_ping: u16 = 0;
    const xdg_surface_configure: u16 = 0;
    const xdg_toplevel_close: u16 = 1;
};

// Every global is bound at version 1: only version-1 requests are used here,
// and a compositor advertising a higher version must still accept version 1.
const bind_version: u32 = 1;

const shm_format_xrgb8888: u32 = 1;
const seat_capability_pointer: u32 = 1;
const pointer_button_left: u32 = 0x110;
const pointer_state_pressed: u32 = 1;

const socket_path_max: usize = 108;
const max_request_bytes: usize = 512;

// One SCM_RIGHTS control message carrying exactly one descriptor: the header
// plus the descriptor is what the kernel reads, the buffer around it is padded
// out to the header's alignment.
const control_len_bytes: usize = @sizeOf(linux.cmsghdr) + @sizeOf(linux.fd_t);
const control_space_bytes: usize = std.mem.alignForward(usize, control_len_bytes, @alignOf(linux.cmsghdr));

const read_buffer_bytes: usize = 8192;
const event_queue_capacity: usize = 32;

// --------------------------------------------------------- //

const Point = struct {
    x: f32,
    y: f32,
    on_curve: bool,
};

const Edge = struct {
    p0: Point,
    p1: Point,
};

pub const Color = struct {
    red: u8,
    green: u8,
    blue: u8,
};

// --------------------------------------------------------- //

/// readU16 - bytes: []const u8, offset: usize
/// big-endian 16-bit read at a byte offset
fn readU16(bytes: []const u8, offset: usize) u16 {
    return std.mem.readVarInt(u16, bytes[offset .. offset + 2], .big);
}

/// readI16 - bytes: []const u8, offset: usize
/// big-endian signed 16-bit read at a byte offset
fn readI16(bytes: []const u8, offset: usize) i16 {
    return std.mem.readVarInt(i16, bytes[offset .. offset + 2], .big);
}

/// readU32 - bytes: []const u8, offset: usize
/// big-endian 32-bit read at a byte offset
fn readU32(bytes: []const u8, offset: usize) u32 {
    return std.mem.readVarInt(u32, bytes[offset .. offset + 4], .big);
}

// --------------------------------------------------------- //

const TableEntry = struct {
    offset: u32,
    length: u32,
};

/// findTable - bytes: []const u8, num_tables: u16, tag: []const u8
/// scans the sfnt table directory for a table with the given 4-char tag
fn findTable(bytes: []const u8, num_tables: u16, tag: []const u8) ?TableEntry {
    var table_index: u16 = 0;

    while (table_index < num_tables) : (table_index += 1) {
        const record_offset = 12 + @as(usize, table_index) * 16;
        const record_tag = bytes[record_offset .. record_offset + 4];

        if (!std.mem.eql(u8, record_tag, tag)) continue;

        return .{
            .offset = readU32(bytes, record_offset + 8),
            .length = readU32(bytes, record_offset + 12),
        };
    }

    return null;
}

const CmapSegment = struct {
    start_code: u16,
    end_code: u16,
    id_delta: i16,
    id_range_offset: u16,
    id_range_offset_addr: u32,
};

/// findUnicodeCmapSubtable - bytes: []const u8, cmap_offset: u32
/// locates a format-4 unicode/windows-bmp subtable inside the cmap table
fn findUnicodeCmapSubtable(bytes: []const u8, cmap_offset: u32) !u32 {
    const num_subtables = readU16(bytes, cmap_offset + 2);

    var best_offset: ?u32 = null;
    var subtable_index: u16 = 0;

    while (subtable_index < num_subtables) : (subtable_index += 1) {
        const record_offset = cmap_offset + 4 + @as(u32, subtable_index) * 8;
        const platform_id = readU16(bytes, record_offset);
        const encoding_id = readU16(bytes, record_offset + 2);
        const subtable_offset = cmap_offset + readU32(bytes, record_offset + 4);

        const is_windows_unicode = platform_id == 3 and (encoding_id == 1 or encoding_id == 10);
        const is_unicode_platform = platform_id == 0;
        if (!is_windows_unicode and !is_unicode_platform) continue;

        if (readU16(bytes, subtable_offset) == 4) {
            best_offset = subtable_offset;
        }
    }

    return best_offset orelse error.UnsupportedCmapFormat;
}

/// parseCmapFormat4 - allocator: std.mem.Allocator, bytes: []const u8, subtable_offset: u32
/// reads the segment arrays of a format-4 cmap subtable
fn parseCmapFormat4(allocator: std.mem.Allocator, bytes: []const u8, subtable_offset: u32) ![]CmapSegment {
    const seg_count_x2 = readU16(bytes, subtable_offset + 6);
    const seg_count = seg_count_x2 / 2;

    const end_codes_offset = subtable_offset + 14;
    const start_codes_offset = end_codes_offset + @as(u32, seg_count_x2) + 2;
    const id_deltas_offset = start_codes_offset + seg_count_x2;
    const id_range_offsets_offset = id_deltas_offset + seg_count_x2;

    var segments = try allocator.alloc(CmapSegment, seg_count);

    var segment_index: u16 = 0;
    while (segment_index < seg_count) : (segment_index += 1) {
        const id_range_offset_addr = id_range_offsets_offset + @as(u32, segment_index) * 2;

        segments[segment_index] = .{
            .start_code = readU16(bytes, start_codes_offset + @as(u32, segment_index) * 2),
            .end_code = readU16(bytes, end_codes_offset + @as(u32, segment_index) * 2),
            .id_delta = readI16(bytes, id_deltas_offset + @as(u32, segment_index) * 2),
            .id_range_offset = readU16(bytes, id_range_offset_addr),
            .id_range_offset_addr = id_range_offset_addr,
        };
    }

    return segments;
}

// --------------------------------------------------------- //

pub const Glyph = struct {
    width: u32,
    height: u32,
    coverage: []u8,
    bearing_x: i32,
    bearing_y: i32,
    advance: i32,
};

pub const Font = struct {
    bytes: []const u8,
    units_per_em: u16,
    loca_offset: u32,
    loca_long: bool,
    glyf_offset: u32,
    hmtx_offset: u32,
    num_h_metrics: u16,
    cmap_segments: []CmapSegment,
    glyph_cache: std.AutoHashMap(u32, Glyph),

    /// load - allocator: std.mem.Allocator, io: std.Io, path: []const u8
    /// reads a .ttf file from disk and parses its tables
    ///
    /// Return:
    /// - Font, owning the raw file bytes and its glyph cache for the given allocator's lifetime
    pub fn load(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !Font {
        const cwd = std.Io.Dir.cwd();
        const file = try cwd.openFile(io, path, .{ .mode = .read_only });
        defer file.close(io);

        const file_stat = try file.stat(io);

        var read_buffer: [4096]u8 = undefined;
        var file_reader = file.reader(io, &read_buffer);
        const bytes = try file_reader.interface.readAlloc(allocator, file_stat.size);

        return try parse(allocator, bytes);
    }

    fn parse(allocator: std.mem.Allocator, bytes: []const u8) !Font {
        if (bytes.len < 12) return error.InvalidFont;

        const num_tables = readU16(bytes, 4);

        const head_entry = findTable(bytes, num_tables, "head") orelse return error.MissingHeadTable;
        const loca_entry = findTable(bytes, num_tables, "loca") orelse return error.MissingLocaTable;
        const glyf_entry = findTable(bytes, num_tables, "glyf") orelse return error.MissingGlyfTable;
        const cmap_entry = findTable(bytes, num_tables, "cmap") orelse return error.MissingCmapTable;
        const hhea_entry = findTable(bytes, num_tables, "hhea") orelse return error.MissingHheaTable;
        const hmtx_entry = findTable(bytes, num_tables, "hmtx") orelse return error.MissingHmtxTable;

        const units_per_em = readU16(bytes, head_entry.offset + 18);
        const index_to_loc_format = readI16(bytes, head_entry.offset + 50);
        const num_h_metrics = readU16(bytes, hhea_entry.offset + 34);

        const cmap_subtable_offset = try findUnicodeCmapSubtable(bytes, cmap_entry.offset);
        const cmap_segments = try parseCmapFormat4(allocator, bytes, cmap_subtable_offset);

        return .{
            .bytes = bytes,
            .units_per_em = units_per_em,
            .loca_offset = loca_entry.offset,
            .loca_long = index_to_loc_format == 1,
            .glyf_offset = glyf_entry.offset,
            .hmtx_offset = hmtx_entry.offset,
            .num_h_metrics = num_h_metrics,
            .cmap_segments = cmap_segments,
            .glyph_cache = std.AutoHashMap(u32, Glyph).init(allocator),
        };
    }

    /// glyphIndexForCodepoint - codepoint: u32
    /// maps a unicode codepoint to a glyph index via the cmap format-4 segments
    ///
    /// Return:
    /// - u16, 0 when the font has no glyph for the codepoint
    fn glyphIndexForCodepoint(self: *const Font, codepoint: u32) u16 {
        if (codepoint > 0xFFFF) return 0;

        const code: u16 = @intCast(codepoint);

        for (self.cmap_segments) |segment| {
            if (code < segment.start_code or code > segment.end_code) continue;

            const delta: u16 = @bitCast(segment.id_delta);

            if (segment.id_range_offset == 0) {
                return code +% delta;
            }

            const glyph_id_addr = segment.id_range_offset_addr + @as(u32, segment.id_range_offset) + @as(u32, code - segment.start_code) * 2;
            const raw_glyph_id = readU16(self.bytes, glyph_id_addr);
            if (raw_glyph_id == 0) return 0;

            return raw_glyph_id +% delta;
        }

        return 0;
    }

    fn glyphByteRange(self: *const Font, glyph_index: u16) struct { start: u32, end: u32 } {
        if (self.loca_long) {
            const start = readU32(self.bytes, self.loca_offset + @as(u32, glyph_index) * 4);
            const end = readU32(self.bytes, self.loca_offset + @as(u32, glyph_index) * 4 + 4);

            return .{ .start = self.glyf_offset + start, .end = self.glyf_offset + end };
        }

        const start = @as(u32, readU16(self.bytes, self.loca_offset + @as(u32, glyph_index) * 2)) * 2;
        const end = @as(u32, readU16(self.bytes, self.loca_offset + @as(u32, glyph_index) * 2 + 2)) * 2;

        return .{ .start = self.glyf_offset + start, .end = self.glyf_offset + end };
    }

    fn advanceWidth(self: *const Font, glyph_index: u16) u16 {
        const clamped_index = @min(glyph_index, self.num_h_metrics - 1);

        return readU16(self.bytes, self.hmtx_offset + @as(u32, clamped_index) * 4);
    }

    /// rasterizeGlyph - allocator: std.mem.Allocator, codepoint: u32, pixel_height: f32
    /// rasterizes (and caches) a glyph bitmap for the given codepoint at the given pixel size
    ///
    /// Return:
    /// - Glyph, an 8-bit alpha coverage bitmap plus placement metrics
    pub fn rasterizeGlyph(self: *Font, allocator: std.mem.Allocator, codepoint: u32, pixel_height: f32) !Glyph {
        if (self.glyph_cache.get(codepoint)) |cached| return cached;

        const glyph_index = self.glyphIndexForCodepoint(codepoint);
        const scale = pixel_height / @as(f32, @floatFromInt(self.units_per_em));
        const advance_pixels: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(self.advanceWidth(glyph_index))) * scale));

        const range = self.glyphByteRange(glyph_index);
        const glyph_length = range.end - range.start;

        if (glyph_length == 0) {
            const empty_glyph = Glyph{
                .width = 0,
                .height = 0,
                .coverage = try allocator.alloc(u8, 0),
                .bearing_x = 0,
                .bearing_y = 0,
                .advance = advance_pixels,
            };

            try self.glyph_cache.put(codepoint, empty_glyph);

            return empty_glyph;
        }

        const x_min = readI16(self.bytes, range.start + 2);
        const y_min = readI16(self.bytes, range.start + 4);
        const x_max = readI16(self.bytes, range.start + 6);
        const y_max = readI16(self.bytes, range.start + 8);

        const contours = try extractContours(allocator, self.bytes, range.start);

        const bitmap_width: u32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(x_max - x_min)) * scale) + 2.0);
        const bitmap_height: u32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(y_max - y_min)) * scale) + 2.0);

        var edges: std.ArrayList(Edge) = .empty;
        for (contours) |contour| {
            try appendContourEdges(allocator, &edges, contour, scale, x_min, y_max);
        }

        const coverage = try rasterizeEdges(allocator, edges.items, bitmap_width, bitmap_height);

        const glyph = Glyph{
            .width = bitmap_width,
            .height = bitmap_height,
            .coverage = coverage,
            .bearing_x = @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(x_min)) * scale))) - 1,
            .bearing_y = @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(y_max)) * scale))) + 1,
            .advance = advance_pixels,
        };

        try self.glyph_cache.put(codepoint, glyph);

        return glyph;
    }

    /// measureText - allocator: std.mem.Allocator, text: []const u8, pixel_height: f32
    /// sums glyph advances to get the pixel width text would occupy when drawn
    pub fn measureText(self: *Font, allocator: std.mem.Allocator, text: []const u8, pixel_height: f32) !i32 {
        var total_width: i32 = 0;

        for (text) |character| {
            const glyph = try self.rasterizeGlyph(allocator, character, pixel_height);
            total_width += glyph.advance;
        }

        return total_width;
    }
};

// --------------------------------------------------------- //

/// extractContours - allocator: std.mem.Allocator, bytes: []const u8, glyph_offset: u32
/// decodes a simple-glyph outline into per-contour point lists
///
/// Note:
/// - Composite glyphs (numberOfContours < 0) are not supported and render as empty
fn extractContours(allocator: std.mem.Allocator, bytes: []const u8, glyph_offset: u32) ![][]Point {
    const number_of_contours = readI16(bytes, glyph_offset);
    if (number_of_contours <= 0) return &[_][]Point{};

    const contour_count: usize = @intCast(number_of_contours);
    const end_pts_offset = glyph_offset + 10;

    var contours = try allocator.alloc([]Point, contour_count);

    var last_point_index: u16 = 0;
    var contour_index: usize = 0;
    while (contour_index < contour_count) : (contour_index += 1) {
        last_point_index = readU16(bytes, end_pts_offset + contour_index * 2);
    }
    const point_count: usize = @as(usize, last_point_index) + 1;

    const instruction_length_offset = end_pts_offset + contour_count * 2;
    const instruction_length = readU16(bytes, instruction_length_offset);
    var cursor = instruction_length_offset + 2 + instruction_length;

    var flags = try allocator.alloc(u8, point_count);
    {
        var point_index: usize = 0;
        while (point_index < point_count) {
            const flag = bytes[cursor];
            cursor += 1;
            flags[point_index] = flag;
            point_index += 1;

            if (flag & 0x08 == 0) continue;

            const repeat_count = bytes[cursor];
            cursor += 1;

            var repeat_index: u8 = 0;
            while (repeat_index < repeat_count and point_index < point_count) : (repeat_index += 1) {
                flags[point_index] = flag;
                point_index += 1;
            }
        }
    }

    var xs = try allocator.alloc(i32, point_count);
    {
        var current_x: i32 = 0;
        var point_index: usize = 0;
        while (point_index < point_count) : (point_index += 1) {
            const flag = flags[point_index];

            if (flag & 0x02 != 0) {
                const delta: i32 = bytes[cursor];
                cursor += 1;
                current_x += if (flag & 0x10 != 0) delta else -delta;
            } else if (flag & 0x10 == 0) {
                current_x += readI16(bytes, cursor);
                cursor += 2;
            }

            xs[point_index] = current_x;
        }
    }

    var ys = try allocator.alloc(i32, point_count);
    {
        var current_y: i32 = 0;
        var point_index: usize = 0;
        while (point_index < point_count) : (point_index += 1) {
            const flag = flags[point_index];

            if (flag & 0x04 != 0) {
                const delta: i32 = bytes[cursor];
                cursor += 1;
                current_y += if (flag & 0x20 != 0) delta else -delta;
            } else if (flag & 0x20 == 0) {
                current_y += readI16(bytes, cursor);
                cursor += 2;
            }

            ys[point_index] = current_y;
        }
    }

    var point_cursor: usize = 0;
    contour_index = 0;
    while (contour_index < contour_count) : (contour_index += 1) {
        const contour_end = readU16(bytes, end_pts_offset + contour_index * 2);
        const contour_point_count = @as(usize, contour_end) + 1 - point_cursor;

        var contour_points = try allocator.alloc(Point, contour_point_count);
        var local_index: usize = 0;
        while (local_index < contour_point_count) : (local_index += 1) {
            const point_index = point_cursor + local_index;
            contour_points[local_index] = .{
                .x = @floatFromInt(xs[point_index]),
                .y = @floatFromInt(ys[point_index]),
                .on_curve = flags[point_index] & 0x01 != 0,
            };
        }

        contours[contour_index] = contour_points;
        point_cursor += contour_point_count;
    }

    return contours;
}

fn midpoint(a: Point, b: Point) Point {
    return .{ .x = (a.x + b.x) / 2.0, .y = (a.y + b.y) / 2.0, .on_curve = true };
}

/// buildStartAlignedContour - allocator: std.mem.Allocator, points: []const Point
/// rotates (or synthesizes) the point list so it always starts on-curve
fn buildStartAlignedContour(allocator: std.mem.Allocator, points: []const Point) ![]Point {
    if (points[0].on_curve) {
        return try allocator.dupe(Point, points);
    }

    if (points[points.len - 1].on_curve) {
        var result = try allocator.alloc(Point, points.len);
        result[0] = points[points.len - 1];
        @memcpy(result[1..], points[0 .. points.len - 1]);

        return result;
    }

    var result = try allocator.alloc(Point, points.len + 1);
    result[0] = midpoint(points[points.len - 1], points[0]);
    @memcpy(result[1..], points);

    return result;
}

fn transformContour(allocator: std.mem.Allocator, contour: []const Point, scale: f32, x_min: i16, y_max: i16) ![]Point {
    var transformed = try allocator.alloc(Point, contour.len);

    const x_min_f: f32 = @floatFromInt(x_min);
    const y_max_f: f32 = @floatFromInt(y_max);

    for (contour, 0..) |point, point_index| {
        transformed[point_index] = .{
            .x = (point.x - x_min_f) * scale + 1.0,
            .y = (y_max_f - point.y) * scale + 1.0,
            .on_curve = point.on_curve,
        };
    }

    return transformed;
}

const quad_segments: usize = 8;

/// appendQuadFlattened - start/control/end: Point
/// subdivides one quadratic bezier segment into straight edges
fn appendQuadFlattened(allocator: std.mem.Allocator, edges: *std.ArrayList(Edge), start: Point, control: Point, end: Point) !void {
    var previous = start;

    var step: usize = 1;
    while (step <= quad_segments) : (step += 1) {
        const t = @as(f32, @floatFromInt(step)) / @as(f32, @floatFromInt(quad_segments));
        const one_minus_t = 1.0 - t;

        const point = Point{
            .x = one_minus_t * one_minus_t * start.x + 2.0 * one_minus_t * t * control.x + t * t * end.x,
            .y = one_minus_t * one_minus_t * start.y + 2.0 * one_minus_t * t * control.y + t * t * end.y,
            .on_curve = true,
        };

        try edges.append(allocator, .{ .p0 = previous, .p1 = point });
        previous = point;
    }
}

/// appendContourEdges - contour: []const Point, scale/x_min/y_max: glyph-to-pixel transform
/// walks one contour's on/off-curve points, expanding implied quadratics, into pixel-space edges
fn appendContourEdges(allocator: std.mem.Allocator, edges: *std.ArrayList(Edge), contour: []const Point, scale: f32, x_min: i16, y_max: i16) !void {
    if (contour.len == 0) return;

    const aligned = try buildStartAlignedContour(allocator, contour);
    const transformed = try transformContour(allocator, aligned, scale, x_min, y_max);

    var current = transformed[0];
    var index: usize = 1;

    while (index <= transformed.len) {
        const point = transformed[index % transformed.len];

        if (point.on_curve) {
            try edges.append(allocator, .{ .p0 = current, .p1 = point });
            current = point;
            index += 1;
            continue;
        }

        const next = transformed[(index + 1) % transformed.len];
        const end_point = if (next.on_curve) next else midpoint(point, next);

        try appendQuadFlattened(allocator, edges, current, point, end_point);
        current = end_point;
        index += if (next.on_curve) 2 else 1;
    }
}

// --------------------------------------------------------- //

const supersample_factor: u32 = 4;

const Crossing = struct {
    x: f32,
    winding: i32,
};

fn lessThanByX(context: void, lhs: Crossing, rhs: Crossing) bool {
    _ = context;

    return lhs.x < rhs.x;
}

/// addSpanCoverage - coverage: []f32, row: u32, x_start/x_end: f32, weight: f32
/// adds fractional horizontal coverage for one filled span on one sub-scanline
fn addSpanCoverage(coverage: []f32, width: u32, row: u32, x_start: f32, x_end: f32, weight: f32) void {
    if (x_end <= x_start) return;

    const width_f: f32 = @floatFromInt(width);
    const left = std.math.clamp(x_start, 0.0, width_f);
    const right = std.math.clamp(x_end, 0.0, width_f);
    if (right <= left) return;

    const first_pixel: i32 = @intFromFloat(@floor(left));
    const last_pixel: i32 = @intFromFloat(@ceil(right) - 1);

    var pixel = first_pixel;
    while (pixel <= last_pixel) : (pixel += 1) {
        if (pixel < 0 or pixel >= @as(i32, @intCast(width))) continue;

        const pixel_left: f32 = @floatFromInt(pixel);
        const pixel_right = pixel_left + 1.0;
        const overlap = @min(right, pixel_right) - @max(left, pixel_left);
        if (overlap <= 0) continue;

        coverage[row * width + @as(u32, @intCast(pixel))] += overlap * weight;
    }
}

/// rasterizeEdges - edges: []const Edge, width/height: bitmap size in pixels
/// supersampled scanline fill (nonzero winding rule) producing 8-bit alpha coverage
fn rasterizeEdges(allocator: std.mem.Allocator, edges: []const Edge, width: u32, height: u32) ![]u8 {
    const coverage = try allocator.alloc(f32, @as(usize, width) * height);
    @memset(coverage, 0);

    var crossings: std.ArrayList(Crossing) = .empty;

    var row: u32 = 0;
    while (row < height) : (row += 1) {
        var sub_sample: u32 = 0;
        while (sub_sample < supersample_factor) : (sub_sample += 1) {
            const sample_y = @as(f32, @floatFromInt(row)) +
                (@as(f32, @floatFromInt(sub_sample)) + 0.5) / @as(f32, @floatFromInt(supersample_factor));

            crossings.clearRetainingCapacity();

            for (edges) |edge| {
                const y0 = edge.p0.y;
                const y1 = edge.p1.y;
                if (y0 == y1) continue;

                const min_y = @min(y0, y1);
                const max_y = @max(y0, y1);
                if (sample_y < min_y or sample_y >= max_y) continue;

                const t = (sample_y - y0) / (y1 - y0);
                const x = edge.p0.x + (edge.p1.x - edge.p0.x) * t;
                const winding: i32 = if (y1 > y0) 1 else -1;

                try crossings.append(allocator, .{ .x = x, .winding = winding });
            }

            if (crossings.items.len == 0) continue;

            std.mem.sort(Crossing, crossings.items, {}, lessThanByX);

            var winding_sum: i32 = 0;
            var span_start: f32 = 0;

            for (crossings.items) |crossing| {
                const was_inside = winding_sum != 0;
                winding_sum += crossing.winding;
                const now_inside = winding_sum != 0;

                if (!was_inside and now_inside) {
                    span_start = crossing.x;
                } else if (was_inside and !now_inside) {
                    addSpanCoverage(coverage, width, row, span_start, crossing.x, 1.0 / @as(f32, @floatFromInt(supersample_factor)));
                }
            }
        }
    }

    var result = try allocator.alloc(u8, @as(usize, width) * height);
    for (coverage, 0..) |value, index| {
        const clamped = std.math.clamp(value, 0.0, 1.0);
        result[index] = @intFromFloat(clamped * 255.0);
    }

    return result;
}

// --------------------------------------------------------- //

fn mixChannel(background: u32, foreground: u32, alpha: u8) u32 {
    return (background * (255 - @as(u32, alpha)) + foreground * @as(u32, alpha)) / 255;
}

pub const Framebuffer = struct {
    pixels: []u32,
    width: u32,
    height: u32,
    red_shift: u5,
    green_shift: u5,
    blue_shift: u5,

    fn packColor(self: *const Framebuffer, color: Color) u32 {
        return (@as(u32, color.red) << self.red_shift) |
            (@as(u32, color.green) << self.green_shift) |
            (@as(u32, color.blue) << self.blue_shift);
    }

    fn blendPixel(self: *const Framebuffer, background: u32, foreground: u32, alpha: u8) u32 {
        const background_red = (background >> self.red_shift) & 0xFF;
        const background_green = (background >> self.green_shift) & 0xFF;
        const background_blue = (background >> self.blue_shift) & 0xFF;

        const foreground_red = (foreground >> self.red_shift) & 0xFF;
        const foreground_green = (foreground >> self.green_shift) & 0xFF;
        const foreground_blue = (foreground >> self.blue_shift) & 0xFF;

        const mixed_red = mixChannel(background_red, foreground_red, alpha);
        const mixed_green = mixChannel(background_green, foreground_green, alpha);
        const mixed_blue = mixChannel(background_blue, foreground_blue, alpha);

        return (mixed_red << self.red_shift) | (mixed_green << self.green_shift) | (mixed_blue << self.blue_shift);
    }

    pub fn fillRect(self: *Framebuffer, x: i32, y: i32, width: i32, height: i32, color: Color) void {
        const packed_color = self.packColor(color);

        var row = y;
        while (row < y + height) : (row += 1) {
            if (row < 0 or row >= @as(i32, @intCast(self.height))) continue;

            var col = x;
            while (col < x + width) : (col += 1) {
                if (col < 0 or col >= @as(i32, @intCast(self.width))) continue;

                self.pixels[@as(usize, @intCast(row)) * self.width + @as(usize, @intCast(col))] = packed_color;
            }
        }
    }

    pub fn drawRectOutline(self: *Framebuffer, x: i32, y: i32, width: i32, height: i32, thickness: i32, color: Color) void {
        self.fillRect(x, y, width, thickness, color);
        self.fillRect(x, y + height - thickness, width, thickness, color);
        self.fillRect(x, y, thickness, height, color);
        self.fillRect(x + width - thickness, y, thickness, height, color);
    }

    fn blendGlyph(self: *Framebuffer, glyph: Glyph, origin_x: i32, origin_y: i32, color: Color) void {
        if (glyph.width == 0 or glyph.height == 0) return;

        const packed_color = self.packColor(color);

        var row: u32 = 0;
        while (row < glyph.height) : (row += 1) {
            const dest_row = origin_y + @as(i32, @intCast(row));
            if (dest_row < 0 or dest_row >= @as(i32, @intCast(self.height))) continue;

            var col: u32 = 0;
            while (col < glyph.width) : (col += 1) {
                const dest_col = origin_x + @as(i32, @intCast(col));
                if (dest_col < 0 or dest_col >= @as(i32, @intCast(self.width))) continue;

                const coverage = glyph.coverage[row * glyph.width + col];
                if (coverage == 0) continue;

                const dest_index = @as(usize, @intCast(dest_row)) * self.width + @as(usize, @intCast(dest_col));

                self.pixels[dest_index] = if (coverage == 255)
                    packed_color
                else
                    self.blendPixel(self.pixels[dest_index], packed_color, coverage);
            }
        }
    }

    /// drawText - text: []const u8, origin_x/origin_y: baseline-left pen position
    /// rasterizes (via font's cache) and blends each character left to right
    pub fn drawText(
        self: *Framebuffer,
        font: *Font,
        allocator: std.mem.Allocator,
        text: []const u8,
        origin_x: i32,
        origin_y: i32,
        pixel_height: f32,
        color: Color,
    ) !void {
        var pen_x = origin_x;

        for (text) |character| {
            const glyph = try font.rasterizeGlyph(allocator, character, pixel_height);

            self.blendGlyph(glyph, pen_x + glyph.bearing_x, origin_y - glyph.bearing_y, color);
            pen_x += glyph.advance;
        }
    }
};

// --------------------------------------------------------- //

/// Request - one outgoing wayland message, built in place
///
/// Note:
/// - Wire layout is the target object id (u32), then a u32 holding the total
///   message size in the high 16 bits and the opcode in the low 16 bits,
///   followed by the arguments, each padded up to a 4-byte boundary
const Request = struct {
    bytes: [max_request_bytes]u8 = undefined,
    len: usize = 0,
    opcode: u16,

    fn begin(object_id: u32, request_opcode: u16) Request {
        var request = Request{ .opcode = request_opcode };
        request.putUint(object_id);
        request.putUint(0);

        return request;
    }

    fn putUint(self: *Request, value: u32) void {
        std.mem.writeInt(u32, self.bytes[self.len..][0..4], value, .little);
        self.len += 4;
    }

    fn putInt(self: *Request, value: i32) void {
        std.mem.writeInt(i32, self.bytes[self.len..][0..4], value, .little);
        self.len += 4;
    }

    fn putString(self: *Request, text: []const u8) void {
        const size_with_nul = text.len + 1;
        const padded_size = std.mem.alignForward(usize, size_with_nul, 4);

        self.putUint(@intCast(size_with_nul));
        @memset(self.bytes[self.len..][0..padded_size], 0);
        @memcpy(self.bytes[self.len..][0..text.len], text);
        self.len += padded_size;
    }

    /// finish - patches the size field now that the argument bytes are known
    fn finish(self: *Request) []const u8 {
        const header = (@as(u32, @intCast(self.len)) << 16) | @as(u32, self.opcode);
        std.mem.writeInt(u32, self.bytes[4..8], header, .little);

        return self.bytes[0..self.len];
    }
};

// --------------------------------------------------------- //

/// connectToCompositor - environ: *std.process.Environ.Map
/// opens the unix socket named by WAYLAND_DISPLAY inside XDG_RUNTIME_DIR
fn connectToCompositor(environ: *std.process.Environ.Map) !linux.fd_t {
    const runtime_dir = environ.get("XDG_RUNTIME_DIR") orelse return error.MissingRuntimeDir;
    const display_name = environ.get("WAYLAND_DISPLAY") orelse "wayland-0";

    var path_buffer: [socket_path_max]u8 = undefined;
    const path = if (display_name.len > 0 and display_name[0] == '/')
        display_name
    else
        try std.fmt.bufPrint(&path_buffer, "{s}/{s}", .{ runtime_dir, display_name });

    if (path.len >= socket_path_max) return error.SocketPathTooLong;

    var address = linux.sockaddr.un{ .path = undefined };
    @memset(&address.path, 0);
    @memcpy(address.path[0..path.len], path);

    const socket_result = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(socket_result) != .SUCCESS) return error.CannotCreateSocket;

    const socket_fd: linux.fd_t = @intCast(socket_result);
    const connect_result = linux.connect(socket_fd, &address, @sizeOf(linux.sockaddr.un));
    if (linux.errno(connect_result) != .SUCCESS) return error.CannotConnectToCompositor;

    return socket_fd;
}

/// sendRequest - socket_fd: compositor socket, bytes: a finished message
/// writes the whole message, retrying while the socket accepts it in pieces
fn sendRequest(socket_fd: linux.fd_t, bytes: []const u8) !void {
    var sent: usize = 0;

    while (sent < bytes.len) {
        const written = linux.write(socket_fd, bytes.ptr + sent, bytes.len - sent);
        if (linux.errno(written) != .SUCCESS) return error.SocketWriteFailed;
        if (written == 0) return error.CompositorClosed;

        sent += written;
    }
}

/// sendRequestWithFd - passed_fd: descriptor handed over to the compositor
/// sends one message plus an SCM_RIGHTS control payload, which is how
/// wl_shm.create_pool transfers the shared memory file
fn sendRequestWithFd(socket_fd: linux.fd_t, bytes: []const u8, passed_fd: linux.fd_t) !void {
    var control_buffer: [control_space_bytes]u8 align(@alignOf(linux.cmsghdr)) = undefined;
    @memset(&control_buffer, 0);

    const control_header: *linux.cmsghdr = @ptrCast(&control_buffer);
    control_header.* = .{
        .len = control_len_bytes,
        .level = linux.SOL.SOCKET,
        .type = linux.SCM.RIGHTS,
    };
    @memcpy(control_buffer[@sizeOf(linux.cmsghdr)..][0..@sizeOf(linux.fd_t)], std.mem.asBytes(&passed_fd));

    var payload = [_]std.posix.iovec_const{.{ .base = bytes.ptr, .len = bytes.len }};
    const message = linux.msghdr_const{
        .name = null,
        .namelen = 0,
        .iov = &payload,
        .iovlen = 1,
        .control = &control_buffer,
        .controllen = control_len_bytes,
        .flags = 0,
    };

    const sent = linux.sendmsg(socket_fd, &message, 0);
    if (linux.errno(sent) != .SUCCESS) return error.SocketWriteFailed;
    if (sent != bytes.len) return error.PartialRequestSent;
}

// --------------------------------------------------------- //

/// readWireUint - body: []const u8, offset: usize
/// little-endian 32-bit read of an event argument
fn readWireUint(body: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, body[offset..][0..4], .little);
}

/// readWireFixedAsInt - body: []const u8, offset: usize
/// reads a wayland 24.8 fixed-point argument and drops the fractional part
fn readWireFixedAsInt(body: []const u8, offset: usize) i32 {
    return std.mem.readInt(i32, body[offset..][0..4], .little) >> 8;
}

const WireString = struct {
    text: []const u8,
    next_offset: usize,
};

/// readWireString - body: []const u8, offset: usize
/// reads a length-prefixed, NUL-terminated, 4-byte-padded string argument
fn readWireString(body: []const u8, offset: usize) WireString {
    const size_with_nul: usize = readWireUint(body, offset);
    const text_start = offset + 4;

    return .{
        .text = body[text_start .. text_start + size_with_nul - 1],
        .next_offset = text_start + std.mem.alignForward(usize, size_with_nul, 4),
    };
}

// --------------------------------------------------------- //

pub const EventKind = enum { close, expose, mouse_down, mouse_up, other };

pub const Event = struct {
    kind: EventKind,
    x: i32 = 0,
    y: i32 = 0,
    button: u32 = 0,
};

pub const Window = struct {
    socket_fd: linux.fd_t,
    shm_fd: linux.fd_t,
    pool_pixels: []u32,
    buffer_pixel_count: usize,
    buffer_index: usize,
    width: u32,
    height: u32,
    framebuffer: Framebuffer,

    read_buffer: [read_buffer_bytes]u8,
    read_len: usize,

    // An id of 0 means the object does not exist yet.
    next_object_id: u32,
    registry_id: u32,
    sync_callback_id: u32,
    compositor_id: u32,
    shm_id: u32,
    xdg_wm_base_id: u32,
    seat_id: u32,
    pointer_id: u32,
    surface_id: u32,
    xdg_surface_id: u32,
    xdg_toplevel_id: u32,
    shm_pool_id: u32,
    frame_ids: [2]u32,

    globals_ready: bool,
    configured: bool,

    pointer_x: i32,
    pointer_y: i32,

    pending_events: [event_queue_capacity]Event,
    pending_count: usize,

    /// init - environ: process environment, title: window title, width/height: size in pixels
    /// connects to the compositor, binds the globals it needs, creates an
    /// xdg_toplevel and allocates two shared memory buffers for it
    pub fn init(environ: *std.process.Environ.Map, title: []const u8, width: u32, height: u32) !Window {
        var window = Window{
            .socket_fd = try connectToCompositor(environ),
            .shm_fd = -1,
            .pool_pixels = &[_]u32{},
            .buffer_pixel_count = @as(usize, width) * height,
            .buffer_index = 0,
            .width = width,
            .height = height,
            .framebuffer = .{
                .pixels = &[_]u32{},
                .width = width,
                .height = height,
                // xrgb8888 stores one pixel as a native-endian 0xXXRRGGBB word
                .red_shift = 16,
                .green_shift = 8,
                .blue_shift = 0,
            },
            .read_buffer = undefined,
            .read_len = 0,
            .next_object_id = first_client_object_id,
            .registry_id = 0,
            .sync_callback_id = 0,
            .compositor_id = 0,
            .shm_id = 0,
            .xdg_wm_base_id = 0,
            .seat_id = 0,
            .pointer_id = 0,
            .surface_id = 0,
            .xdg_surface_id = 0,
            .xdg_toplevel_id = 0,
            .shm_pool_id = 0,
            .frame_ids = .{ 0, 0 },
            .globals_ready = false,
            .configured = false,
            .pointer_x = 0,
            .pointer_y = 0,
            .pending_events = undefined,
            .pending_count = 0,
        };

        try window.bindGlobals();
        try window.createToplevel(title);
        try window.createSharedBuffers();

        return window;
    }

    pub fn deinit(self: *Window) void {
        if (self.pool_pixels.len > 0) {
            _ = linux.munmap(@ptrCast(self.pool_pixels.ptr), self.pool_pixels.len * @sizeOf(u32));
        }
        if (self.shm_fd >= 0) _ = linux.close(self.shm_fd);

        _ = linux.close(self.socket_fd);
    }

    /// allocateObjectId - takes the next free id, which must be used by the very
    /// next object-creating request so the compositor's table stays in step
    fn allocateObjectId(self: *Window) u32 {
        const object_id = self.next_object_id;
        self.next_object_id += 1;

        return object_id;
    }

    /// bindGlobals - asks for the registry, then blocks until the compositor
    /// has announced every global and answered the follow-up wl_display.sync
    fn bindGlobals(self: *Window) !void {
        self.registry_id = self.allocateObjectId();

        var registry_request = Request.begin(display_object_id, request_op.display_get_registry);
        registry_request.putUint(self.registry_id);
        try sendRequest(self.socket_fd, registry_request.finish());

        self.sync_callback_id = self.allocateObjectId();

        var sync_request = Request.begin(display_object_id, request_op.display_sync);
        sync_request.putUint(self.sync_callback_id);
        try sendRequest(self.socket_fd, sync_request.finish());

        while (!self.globals_ready) try self.pumpEvents();

        if (self.compositor_id == 0 or self.shm_id == 0 or self.xdg_wm_base_id == 0 or self.seat_id == 0) {
            return error.MissingWaylandGlobals;
        }
    }

    /// createToplevel - title: []const u8
    /// turns the surface into a normal application window, then blocks for the
    /// first xdg_surface.configure, which must be acked before any buffer is attached
    fn createToplevel(self: *Window, title: []const u8) !void {
        self.surface_id = self.allocateObjectId();

        var surface_request = Request.begin(self.compositor_id, request_op.compositor_create_surface);
        surface_request.putUint(self.surface_id);
        try sendRequest(self.socket_fd, surface_request.finish());

        self.xdg_surface_id = self.allocateObjectId();

        var xdg_surface_request = Request.begin(self.xdg_wm_base_id, request_op.xdg_wm_base_get_xdg_surface);
        xdg_surface_request.putUint(self.xdg_surface_id);
        xdg_surface_request.putUint(self.surface_id);
        try sendRequest(self.socket_fd, xdg_surface_request.finish());

        self.xdg_toplevel_id = self.allocateObjectId();

        var toplevel_request = Request.begin(self.xdg_surface_id, request_op.xdg_surface_get_toplevel);
        toplevel_request.putUint(self.xdg_toplevel_id);
        try sendRequest(self.socket_fd, toplevel_request.finish());

        var title_request = Request.begin(self.xdg_toplevel_id, request_op.xdg_toplevel_set_title);
        title_request.putString(title);
        try sendRequest(self.socket_fd, title_request.finish());

        var app_id_request = Request.begin(self.xdg_toplevel_id, request_op.xdg_toplevel_set_app_id);
        app_id_request.putString("mini_gui_wayland");
        try sendRequest(self.socket_fd, app_id_request.finish());

        var commit_request = Request.begin(self.surface_id, request_op.surface_commit);
        try sendRequest(self.socket_fd, commit_request.finish());

        while (!self.configured) try self.pumpEvents();
    }

    /// createSharedBuffers - backs the window with one memfd holding two frames
    ///
    /// Note:
    /// - Two frames are used so a redraw never writes into the frame the
    ///   compositor is currently showing
    fn createSharedBuffers(self: *Window) !void {
        const stride = self.width * 4;
        const frame_bytes = @as(usize, stride) * self.height;
        const pool_bytes = frame_bytes * 2;

        const memfd_result = linux.memfd_create("mini_gui_wayland", linux.MFD.CLOEXEC);
        if (linux.errno(memfd_result) != .SUCCESS) return error.CannotCreateSharedMemory;
        self.shm_fd = @intCast(memfd_result);

        const truncate_result = linux.ftruncate(self.shm_fd, @intCast(pool_bytes));
        if (linux.errno(truncate_result) != .SUCCESS) return error.CannotSizeSharedMemory;

        const map_result = linux.mmap(null, pool_bytes, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, self.shm_fd, 0);
        if (linux.errno(map_result) != .SUCCESS) return error.CannotMapSharedMemory;

        const mapped: [*]u32 = @ptrFromInt(map_result);
        self.pool_pixels = mapped[0 .. pool_bytes / @sizeOf(u32)];
        self.framebuffer.pixels = self.pool_pixels[0..self.buffer_pixel_count];

        self.shm_pool_id = self.allocateObjectId();

        var pool_request = Request.begin(self.shm_id, request_op.shm_create_pool);
        pool_request.putUint(self.shm_pool_id);
        pool_request.putInt(@intCast(pool_bytes));
        try sendRequestWithFd(self.socket_fd, pool_request.finish(), self.shm_fd);

        for (&self.frame_ids, 0..) |*buffer_id, frame_index| {
            buffer_id.* = self.allocateObjectId();

            var buffer_request = Request.begin(self.shm_pool_id, request_op.shm_pool_create_buffer);
            buffer_request.putUint(buffer_id.*);
            buffer_request.putInt(@intCast(frame_index * frame_bytes));
            buffer_request.putInt(@intCast(self.width));
            buffer_request.putInt(@intCast(self.height));
            buffer_request.putInt(@intCast(stride));
            buffer_request.putUint(shm_format_xrgb8888);
            try sendRequest(self.socket_fd, buffer_request.finish());
        }
    }

    /// present - hands the frame just drawn to the compositor and flips to the other frame
    pub fn present(self: *Window) !void {
        var attach_request = Request.begin(self.surface_id, request_op.surface_attach);
        attach_request.putUint(self.frame_ids[self.buffer_index]);
        attach_request.putInt(0);
        attach_request.putInt(0);
        try sendRequest(self.socket_fd, attach_request.finish());

        var damage_request = Request.begin(self.surface_id, request_op.surface_damage);
        damage_request.putInt(0);
        damage_request.putInt(0);
        damage_request.putInt(@intCast(self.width));
        damage_request.putInt(@intCast(self.height));
        try sendRequest(self.socket_fd, damage_request.finish());

        var commit_request = Request.begin(self.surface_id, request_op.surface_commit);
        try sendRequest(self.socket_fd, commit_request.finish());

        self.buffer_index = 1 - self.buffer_index;
        self.framebuffer.pixels = self.pool_pixels[self.buffer_index * self.buffer_pixel_count ..][0..self.buffer_pixel_count];
    }

    /// nextEvent - blocks until the compositor sends something the demo cares about
    pub fn nextEvent(self: *Window) !Event {
        while (self.pending_count == 0) try self.pumpEvents();

        const next_event = self.pending_events[0];
        self.pending_count -= 1;
        std.mem.copyForwards(Event, self.pending_events[0..self.pending_count], self.pending_events[1 .. self.pending_count + 1]);

        return next_event;
    }

    fn pushEvent(self: *Window, new_event: Event) void {
        if (self.pending_count == self.pending_events.len) return;

        self.pending_events[self.pending_count] = new_event;
        self.pending_count += 1;
    }

    /// pumpEvents - reads one batch from the socket and handles every complete
    /// message in it, keeping any trailing partial message for the next read
    fn pumpEvents(self: *Window) !void {
        const received = linux.read(self.socket_fd, self.read_buffer[self.read_len..].ptr, self.read_buffer.len - self.read_len);
        if (linux.errno(received) != .SUCCESS) return error.SocketReadFailed;
        if (received == 0) return error.CompositorClosed;

        self.read_len += received;

        var offset: usize = 0;
        while (self.read_len - offset >= 8) {
            const object_id = readWireUint(&self.read_buffer, offset);
            const header = readWireUint(&self.read_buffer, offset + 4);
            const message_size: usize = header >> 16;
            const message_opcode: u16 = @truncate(header);

            if (message_size < 8 or self.read_len - offset < message_size) break;

            try self.handleEvent(object_id, message_opcode, self.read_buffer[offset + 8 .. offset + message_size]);
            offset += message_size;
        }

        const leftover = self.read_len - offset;
        std.mem.copyForwards(u8, self.read_buffer[0..leftover], self.read_buffer[offset..self.read_len]);
        self.read_len = leftover;
    }

    /// handleEvent - object_id/message_opcode: which object sent what, body: argument bytes
    /// updates window state and queues the app-level events the demo loop reads
    ///
    /// Note:
    /// - Anything not listed here (wl_shm.format, wl_buffer.release, pointer
    ///   axis and frame events) is deliberately ignored
    fn handleEvent(self: *Window, object_id: u32, message_opcode: u16, body: []const u8) !void {
        if (object_id == display_object_id and message_opcode == event_op.display_error) {
            const failing_object = readWireUint(body, 0);
            const code = readWireUint(body, 4);
            const message = readWireString(body, 8);

            std.debug.print("[mini_gui_wayland] protocol error on object {d}, code {d}: {s}\n", .{ failing_object, code, message.text });

            return error.CompositorProtocolError;
        }

        if (object_id == self.registry_id and message_opcode == event_op.registry_global) {
            try self.bindIfWanted(body);
            return;
        }

        if (object_id == self.sync_callback_id and message_opcode == event_op.callback_done) {
            self.globals_ready = true;
            return;
        }

        if (object_id == self.xdg_wm_base_id and message_opcode == event_op.xdg_wm_base_ping) {
            var pong_request = Request.begin(self.xdg_wm_base_id, request_op.xdg_wm_base_pong);
            pong_request.putUint(readWireUint(body, 0));
            try sendRequest(self.socket_fd, pong_request.finish());

            return;
        }

        if (object_id == self.xdg_surface_id and message_opcode == event_op.xdg_surface_configure) {
            var ack_request = Request.begin(self.xdg_surface_id, request_op.xdg_surface_ack_configure);
            ack_request.putUint(readWireUint(body, 0));
            try sendRequest(self.socket_fd, ack_request.finish());

            self.configured = true;
            self.pushEvent(.{ .kind = .expose });

            return;
        }

        if (object_id == self.xdg_toplevel_id and message_opcode == event_op.xdg_toplevel_close) {
            self.pushEvent(.{ .kind = .close });
            return;
        }

        if (object_id == self.seat_id and message_opcode == event_op.seat_capabilities) {
            try self.createPointer(readWireUint(body, 0));
            return;
        }

        if (object_id == self.pointer_id) {
            self.handlePointerEvent(message_opcode, body);
            return;
        }
    }

    /// bindIfWanted - body: the arguments of one wl_registry.global event
    /// binds the four globals this toolkit needs and skips everything else
    ///
    /// Note:
    /// - A compositor may announce the same interface more than once, so an
    ///   interface already bound is left alone
    fn bindIfWanted(self: *Window, body: []const u8) !void {
        const name = readWireUint(body, 0);
        const interface = readWireString(body, 4);

        const target_id: *u32 = if (std.mem.eql(u8, interface.text, "wl_compositor"))
            &self.compositor_id
        else if (std.mem.eql(u8, interface.text, "wl_shm"))
            &self.shm_id
        else if (std.mem.eql(u8, interface.text, "xdg_wm_base"))
            &self.xdg_wm_base_id
        else if (std.mem.eql(u8, interface.text, "wl_seat"))
            &self.seat_id
        else
            return;

        if (target_id.* != 0) return;

        target_id.* = self.allocateObjectId();

        var bind_request = Request.begin(self.registry_id, request_op.registry_bind);
        bind_request.putUint(name);
        bind_request.putString(interface.text);
        bind_request.putUint(bind_version);
        bind_request.putUint(target_id.*);

        try sendRequest(self.socket_fd, bind_request.finish());
    }

    /// createPointer - capabilities: the bitmask from wl_seat.capabilities
    fn createPointer(self: *Window, capabilities: u32) !void {
        if (self.pointer_id != 0 or capabilities & seat_capability_pointer == 0) return;

        self.pointer_id = self.allocateObjectId();

        var pointer_request = Request.begin(self.seat_id, request_op.seat_get_pointer);
        pointer_request.putUint(self.pointer_id);
        try sendRequest(self.socket_fd, pointer_request.finish());
    }

    /// handlePointerEvent - message_opcode: which wl_pointer event, body: argument bytes
    /// tracks the cursor so a button event can be reported at the right spot
    fn handlePointerEvent(self: *Window, message_opcode: u16, body: []const u8) void {
        switch (message_opcode) {
            event_op.pointer_enter => {
                self.pointer_x = readWireFixedAsInt(body, 8);
                self.pointer_y = readWireFixedAsInt(body, 12);
            },
            event_op.pointer_motion => {
                self.pointer_x = readWireFixedAsInt(body, 4);
                self.pointer_y = readWireFixedAsInt(body, 8);
            },
            event_op.pointer_button => {
                const button = readWireUint(body, 8);
                const state = readWireUint(body, 12);
                if (button != pointer_button_left) return;

                self.pushEvent(.{
                    .kind = if (state == pointer_state_pressed) .mouse_down else .mouse_up,
                    .x = self.pointer_x,
                    .y = self.pointer_y,
                    .button = 1,
                });
            },
            else => {},
        }
    }
};

// --------------------------------------------------------- //

pub const Label = struct {
    x: i32,
    y: i32,
    text: []const u8,
    color: Color,
    pixel_height: f32,

    pub fn draw(self: Label, framebuffer: *Framebuffer, font: *Font, allocator: std.mem.Allocator) !void {
        try framebuffer.drawText(font, allocator, self.text, self.x, self.y, self.pixel_height, self.color);
    }
};

pub const Button = struct {
    x: i32,
    y: i32,
    width: i32,
    height: i32,
    text: []const u8,
    pixel_height: f32,

    pub fn containsPoint(self: Button, point_x: i32, point_y: i32) bool {
        return point_x >= self.x and point_x < self.x + self.width and
            point_y >= self.y and point_y < self.y + self.height;
    }

    pub fn draw(self: Button, framebuffer: *Framebuffer, font: *Font, allocator: std.mem.Allocator, pressed: bool) !void {
        const fill_color = if (pressed) Color{ .red = 180, .green = 180, .blue = 190 } else Color{ .red = 225, .green = 225, .blue = 230 };
        const border_color = Color{ .red = 90, .green = 90, .blue = 100 };
        const text_color = Color{ .red = 20, .green = 20, .blue = 20 };

        framebuffer.fillRect(self.x, self.y, self.width, self.height, fill_color);
        framebuffer.drawRectOutline(self.x, self.y, self.width, self.height, 2, border_color);

        const text_width = try font.measureText(allocator, self.text, self.pixel_height);
        const text_start_x = self.x + @divTrunc(self.width - text_width, 2);
        const text_baseline_y = self.y + self.height - @as(i32, @intFromFloat(self.pixel_height * 0.3));

        try framebuffer.drawText(font, allocator, self.text, text_start_x, text_baseline_y, self.pixel_height, text_color);
    }
};

// --------------------------------------------------------- //

const font_path_candidates = [_][]const u8{
    "/usr/share/fonts/liberation/LiberationSans-Regular.ttf",
    "/usr/share/fonts/TTF/DejaVuSans.ttf",
    "/usr/share/fonts/TTF/NotoSansNerdFont-Regular.ttf",
    "/usr/share/fonts/noto/NotoSans-Regular.ttf",
};

/// loadFirstAvailableFont - allocator: std.mem.Allocator, io: std.Io
/// tries a short list of common system font paths, returning the first that loads
fn loadFirstAvailableFont(allocator: std.mem.Allocator, io: std.Io) !Font {
    for (font_path_candidates) |path| {
        return Font.load(allocator, io, path) catch continue;
    }

    return error.NoFontFound;
}

// --------------------------------------------------------- //

// Run:
// zig run mini_gui_wayland.zig
// Compile it as exec:
// zig build-exe mini_gui_wayland.zig -femit-bin=mini_gui_wayland.exec
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const allocator = init.arena.allocator();

    var font = try loadFirstAvailableFont(allocator, io);

    const window_width: u32 = 400;
    const window_height: u32 = 220;

    var window = try Window.init(init.environ_map, "mini_gui counter", window_width, window_height);
    defer window.deinit();

    const button = Button{
        .x = 100,
        .y = 130,
        .width = 200,
        .height = 56,
        .text = "Increment",
        .pixel_height = 20,
    };

    var counter: u32 = 0;
    var button_pressed = false;
    var text_buffer: [64]u8 = undefined;

    while (true) {
        const label_text = try std.fmt.bufPrint(&text_buffer, "current value: {d}", .{counter});

        window.framebuffer.fillRect(0, 0, @intCast(window_width), @intCast(window_height), .{ .red = 235, .green = 235, .blue = 238 });

        const label = Label{
            .x = 32,
            .y = 70,
            .text = label_text,
            .color = .{ .red = 25, .green = 25, .blue = 28 },
            .pixel_height = 24,
        };
        try label.draw(&window.framebuffer, &font, allocator);
        try button.draw(&window.framebuffer, &font, allocator, button_pressed);

        try window.present();

        const app_event = try window.nextEvent();
        switch (app_event.kind) {
            .close => break,
            .mouse_down => {
                if (app_event.button == 1 and button.containsPoint(app_event.x, app_event.y)) button_pressed = true;
            },
            .mouse_up => {
                if (app_event.button == 1 and button_pressed and button.containsPoint(app_event.x, app_event.y)) counter += 1;
                button_pressed = false;
            },
            .expose, .other => {},
        }
    }
}

// --------------------------------------------------------- //
// --------------------------------------------------------- //

test "mini_gui wayland: request header, packs total size and opcode" {
    var request = Request.begin(7, request_op.surface_commit);
    const bytes = request.finish();

    try std.testing.expectEqual(@as(usize, 8), bytes.len);
    try std.testing.expectEqual(@as(u32, 7), std.mem.readInt(u32, bytes[0..4], .little));

    const header = std.mem.readInt(u32, bytes[4..8], .little);
    try std.testing.expectEqual(@as(u32, 8), header >> 16);
    try std.testing.expectEqual(request_op.surface_commit, @as(u16, @truncate(header)));
}

test "mini_gui wayland: request string argument, pads up to a 4-byte boundary" {
    var request = Request.begin(2, request_op.registry_bind);
    request.putString("wl_shm");
    const bytes = request.finish();

    // 8 header bytes, 4 length bytes, then 6 text bytes plus a NUL padded to 8
    try std.testing.expectEqual(@as(usize, 20), bytes.len);
    try std.testing.expectEqual(@as(u32, 7), std.mem.readInt(u32, bytes[8..12], .little));
    try std.testing.expectEqualStrings("wl_shm", bytes[12..18]);
    try std.testing.expectEqual(@as(u8, 0), bytes[18]);
    try std.testing.expectEqual(@as(u8, 0), bytes[19]);
}

test "mini_gui wayland: wire string, reports text and the next argument offset" {
    var body: [20]u8 = undefined;
    std.mem.writeInt(u32, body[0..4], 3, .little);
    std.mem.writeInt(u32, body[4..8], 7, .little);
    @memcpy(body[8..14], "wl_shm");
    body[14] = 0;
    body[15] = 0;
    std.mem.writeInt(u32, body[16..20], 1, .little);

    const parsed = readWireString(&body, 4);

    try std.testing.expectEqualStrings("wl_shm", parsed.text);
    try std.testing.expectEqual(@as(usize, 16), parsed.next_offset);
    try std.testing.expectEqual(@as(u32, 1), readWireUint(&body, parsed.next_offset));
}

test "mini_gui wayland: pointer coordinate, drops the 24.8 fraction" {
    var body: [8]u8 = undefined;
    std.mem.writeInt(i32, body[0..4], 200 * 256 + 128, .little);
    std.mem.writeInt(i32, body[4..8], -3 * 256, .little);

    try std.testing.expectEqual(@as(i32, 200), readWireFixedAsInt(&body, 0));
    try std.testing.expectEqual(@as(i32, -3), readWireFixedAsInt(&body, 4));
}

test "mini_gui wayland: button hit test, accepts inside and rejects the far edges" {
    const button = Button{
        .x = 100,
        .y = 130,
        .width = 200,
        .height = 56,
        .text = "Increment",
        .pixel_height = 20,
    };

    try std.testing.expect(button.containsPoint(100, 130));
    try std.testing.expect(button.containsPoint(200, 158));
    try std.testing.expect(!button.containsPoint(300, 158));
    try std.testing.expect(!button.containsPoint(200, 186));
    try std.testing.expect(!button.containsPoint(99, 158));
}

