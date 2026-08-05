//! mini_gui - a small SDL-like window/widget toolkit for Linux
//!
//! Talks to the X server through libX11 (Xlib) and does all drawing itself
//! into a client-side pixel buffer, including its own TrueType parser and
//! glyph rasterizer, so there is no SDL, no GLFW, and no font library
//! involved. Demo at the bottom draws a label and a button, incrementing a
//! counter each time the button is clicked.

const std = @import("std");

const xlib = @cImport({
    @cInclude("X11/Xlib.h");
});

// X11 event/mask constants, hardcoded rather than relying on macro
// translation (X.h defines these as plain integer literals).
const event_mask_exposure: c_long = 1 << 15;
const event_mask_button_press: c_long = 1 << 2;
const event_mask_button_release: c_long = 1 << 3;
const event_mask_structure_notify: c_long = 1 << 17;

const event_type_expose: c_int = 12;
const event_type_button_press: c_int = 4;
const event_type_button_release: c_int = 5;
const event_type_client_message: c_int = 33;

const image_format_zpixmap: c_int = 2;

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
        const maxp_entry = findTable(bytes, num_tables, "maxp") orelse return error.MissingMaxpTable;
        const loca_entry = findTable(bytes, num_tables, "loca") orelse return error.MissingLocaTable;
        const glyf_entry = findTable(bytes, num_tables, "glyf") orelse return error.MissingGlyfTable;
        const cmap_entry = findTable(bytes, num_tables, "cmap") orelse return error.MissingCmapTable;
        const hhea_entry = findTable(bytes, num_tables, "hhea") orelse return error.MissingHheaTable;
        const hmtx_entry = findTable(bytes, num_tables, "hmtx") orelse return error.MissingHmtxTable;
        _ = maxp_entry;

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

pub const EventKind = enum { close, expose, mouse_down, mouse_up, other };

pub const Event = struct {
    kind: EventKind,
    x: i32 = 0,
    y: i32 = 0,
    button: u32 = 0,
};

pub const Window = struct {
    display: *xlib.Display,
    handle: xlib.Window,
    gc: xlib.GC,
    wm_delete_atom: xlib.Atom,
    width: u32,
    height: u32,
    image: *xlib.XImage,
    framebuffer: Framebuffer,

    /// init - title: [:0]const u8, width/height: window size in pixels
    /// opens the X display, creates a mapped window, and allocates a matching
    /// client-side ZPixmap framebuffer sized to the display's actual pixel format
    pub fn init(title: [:0]const u8, width: u32, height: u32) !Window {
        const display = xlib.XOpenDisplay(null) orelse return error.CannotOpenDisplay;

        const screen = xlib.XDefaultScreenOfDisplay(display);
        const visual: *xlib.Visual = xlib.XDefaultVisualOfScreen(screen);
        const depth = xlib.XDefaultDepthOfScreen(screen);
        const root = xlib.XRootWindowOfScreen(screen);

        var format_count: c_int = 0;
        const formats = xlib.XListPixmapFormats(display, &format_count) orelse return error.NoPixmapFormats;
        defer _ = xlib.XFree(formats);

        var bits_per_pixel: c_int = 0;
        var format_index: usize = 0;
        while (format_index < @as(usize, @intCast(format_count))) : (format_index += 1) {
            if (formats[format_index].depth == depth) {
                bits_per_pixel = formats[format_index].bits_per_pixel;
                break;
            }
        }
        if (bits_per_pixel != 32) return error.UnsupportedPixelFormat;

        const handle = xlib.XCreateSimpleWindow(display, root, 0, 0, width, height, 0, 0, 0);

        _ = xlib.XSelectInput(
            display,
            handle,
            event_mask_exposure | event_mask_button_press | event_mask_button_release | event_mask_structure_notify,
        );
        _ = xlib.XStoreName(display, handle, @constCast(title.ptr));

        var wm_delete_atom = xlib.XInternAtom(display, "WM_DELETE_WINDOW", 0);
        _ = xlib.XSetWMProtocols(display, handle, &wm_delete_atom, 1);

        _ = xlib.XMapWindow(display, handle);

        const gc = xlib.XCreateGC(display, handle, 0, null);

        const pixel_buffer = try std.heap.c_allocator.alloc(u32, @as(usize, width) * height);
        const image = xlib.XCreateImage(
            display,
            visual,
            @intCast(depth),
            image_format_zpixmap,
            0,
            @ptrCast(pixel_buffer.ptr),
            width,
            height,
            32,
            0,
        ) orelse return error.CannotCreateImage;

        return .{
            .display = display,
            .handle = handle,
            .gc = gc,
            .wm_delete_atom = wm_delete_atom,
            .width = width,
            .height = height,
            .image = image,
            .framebuffer = .{
                .pixels = pixel_buffer,
                .width = width,
                .height = height,
                .red_shift = @intCast(@ctz(visual.red_mask)),
                .green_shift = @intCast(@ctz(visual.green_mask)),
                .blue_shift = @intCast(@ctz(visual.blue_mask)),
            },
        };
    }

    pub fn deinit(self: *Window) void {
        _ = self.image.f.destroy_image.?(self.image);
        _ = xlib.XFreeGC(self.display, self.gc);
        _ = xlib.XDestroyWindow(self.display, self.handle);
        _ = xlib.XCloseDisplay(self.display);
    }

    pub fn present(self: *Window) void {
        _ = xlib.XPutImage(self.display, self.handle, self.gc, self.image, 0, 0, 0, 0, self.width, self.height);
        _ = xlib.XFlush(self.display);
    }

    pub fn nextEvent(self: *Window) Event {
        var raw_event: xlib.XEvent = undefined;
        _ = xlib.XNextEvent(self.display, &raw_event);

        return switch (raw_event.type) {
            event_type_expose => .{ .kind = .expose },
            event_type_button_press => .{
                .kind = .mouse_down,
                .x = raw_event.xbutton.x,
                .y = raw_event.xbutton.y,
                .button = raw_event.xbutton.button,
            },
            event_type_button_release => .{
                .kind = .mouse_up,
                .x = raw_event.xbutton.x,
                .y = raw_event.xbutton.y,
                .button = raw_event.xbutton.button,
            },
            event_type_client_message => blk: {
                const message_atom: xlib.Atom = @intCast(raw_event.xclient.data.l[0]);
                break :blk if (message_atom == self.wm_delete_atom) Event{ .kind = .close } else Event{ .kind = .other };
            },
            else => .{ .kind = .other },
        };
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

// Run:
// zig run mini_gui_x11.zig -lc -lX11 -lm -target x86_64-linux-gnu.2.40 -L/usr/lib -I/usr/include
// Compile it as exec:
// zig build-exe mini_gui_x11.zig -lc -lX11 -lm -target x86_64-linux-gnu.2.40 -L/usr/lib -I/usr/include -femit-bin=mini_gui_x11.exec
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const allocator = init.arena.allocator();

    var font = try loadFirstAvailableFont(allocator, io);

    const window_width: u32 = 400;
    const window_height: u32 = 220;

    var window = try Window.init("mini_gui counter", window_width, window_height);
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

        window.present();

        const event = window.nextEvent();
        switch (event.kind) {
            .close => break,
            .mouse_down => {
                if (event.button == 1 and button.containsPoint(event.x, event.y)) button_pressed = true;
            },
            .mouse_up => {
                if (event.button == 1 and button_pressed and button.containsPoint(event.x, event.y)) counter += 1;
                button_pressed = false;
            },
            .expose, .other => {},
        }
    }
}
