const std = @import("std");

const proto = @import("proto.zig");
const Torrent = @import("torrent.zig");

pieces: []State,

/// used to track if isEndgame
missing_count: usize,

completed_count: usize,

/// downloaded bytes, instead of iterating each time over "pieces", use this to check how many is
/// already downloaded
downloaded: usize,

buffers: std.hash_map.AutoHashMapUnmanaged(u32, *PieceBuf) = .empty,

buffers_pool: std.array_list.Aligned(*PieceBuf, null),

piece_len: u32,

const PieceManager = @This();

const State = enum(u2) {
    missing,
    downloading,
    have,
};

/// enable logging of "fetching/reseted/completed" piece
const VERY_VERBOSE = false;

const MAX_STALE_BUFFERS_COUNT = 32; // 32 stale piece buffers, should be plenty right ?

pub const PieceBuf = struct {
    index: u32,
    fetched: u32,
    received: std.bit_set.ArrayBitSet(usize, 1024),
    bytes: []u8,

    /// last piece is almost always smaller than rest, this means if we use `bytes` directly to
    /// write or verify piece, nothing will work. This function will return only what was downloaded
    pub fn written(self: *const PieceBuf) []u8 {
        return self.bytes[0..self.fetched];
    }

    pub fn hasBlock(self: *const PieceBuf, begin: u32) bool {
        const chunkIdx = begin / Torrent.BLOCK_SIZE;
        return self.received.isSet(chunkIdx);
    }

    pub fn markBlock(self: *PieceBuf, begin: u32) void {
        const chunkIdx = begin / Torrent.BLOCK_SIZE;
        self.received.set(chunkIdx);
    }

    pub fn deinit(self: *const PieceBuf, alloc: std.mem.Allocator) void {
        alloc.free(self.bytes);
    }
};

pub fn init(alloc: std.mem.Allocator, pieces: []const u8, piece_len: u32) !PieceManager {
    const number_of_pieces = pieces.len / 20;

    const arr = try alloc.alloc(State, number_of_pieces);
    errdefer alloc.free(arr);

    for (arr) |*piece| piece.* = .missing;

    return .{
        .pieces = arr,
        .missing_count = number_of_pieces,
        .completed_count = 0,
        .downloaded = 0,
        .buffers_pool = try .initCapacity(alloc, MAX_STALE_BUFFERS_COUNT),
        .piece_len = piece_len,
    };
}

pub fn fromBitset(alloc: std.mem.Allocator, torrent: *const Torrent, bitset: std.bit_set.DynamicBitSetUnmanaged) !PieceManager {
    const number_of_pieces = bitset.bit_length;

    const arr = try alloc.alloc(State, number_of_pieces);
    errdefer alloc.free(arr);

    var missing_count: usize = 0;
    var completed_count: usize = 0;
    var downloaded: usize = 0;

    for (arr, 0..) |*piece, i| {
        if (bitset.isSet(i)) {
            piece.* = .have;
            completed_count += 1;
            downloaded += torrent.getPieceSize(i);
        } else {
            piece.* = .missing;
            missing_count += 1;
        }
    }

    return .{
        .pieces = arr,
        .missing_count = missing_count,
        .completed_count = completed_count,
        .downloaded = downloaded,
        .buffers_pool = try .initCapacity(alloc, MAX_STALE_BUFFERS_COUNT),
        .piece_len = torrent.piece_len,
    };
}

pub fn deinit(self: *PieceManager, alloc: std.mem.Allocator) void {
    alloc.free(self.pieces);

    var iter = self.buffers.valueIterator();
    while (iter.next()) |buf| {
        buf.*.deinit(alloc);
        alloc.destroy(buf.*);
    }
    self.buffers.deinit(alloc);

    for (self.buffers_pool.items) |buf| {
        buf.deinit(alloc);
        alloc.destroy(buf);
    }
    self.buffers_pool.deinit(alloc);
}

pub fn writePiece(
    self: *PieceManager,
    alloc: std.mem.Allocator,
    piece: proto.Piece,
    pieceLen: u32,
    noalias bytes: []const u8,
) !?*PieceBuf {
    if (self.pieces[piece.index] == .have) {
        return null;
    }

    const buf = try self.getPieceBuf(alloc, piece.index);

    if (!buf.hasBlock(piece.begin)) {
        std.debug.assert(piece.len == bytes.len);

        @memcpy(buf.bytes[piece.begin .. piece.begin + piece.len], bytes);
        buf.markBlock(piece.begin);
        buf.fetched += piece.len;
    }

    if (buf.fetched < pieceLen) {
        return null;
    }

    const kv = self.buffers.fetchRemove(piece.index) orelse unreachable;
    return kv.value;
}

pub fn getPieceBuf(
    self: *PieceManager,
    alloc: std.mem.Allocator,
    index: u32,
) !*PieceBuf {
    const res = try self.buffers.getOrPut(alloc, index);

    if (!res.found_existing) {
        if (self.buffers_pool.pop()) |buf| {
            buf.index = index;
            res.value_ptr.* = buf;
        } else {
            const buf = try alloc.create(PieceBuf);
            errdefer alloc.destroy(buf);

            buf.* = .{
                .index = index,
                .bytes = try alloc.alloc(u8, self.piece_len),
                .received = .empty,
                .fetched = 0,
            };

            res.value_ptr.* = buf;
        }
    }

    return res.value_ptr.*;
}

pub fn consumePieceBuf(self: *PieceManager, alloc: std.mem.Allocator, piece: *PieceBuf) void {
    piece.fetched = 0;
    piece.received = .empty;

    self.buffers_pool.appendBounded(piece) catch {
        piece.deinit(alloc);
        alloc.destroy(piece);
    };
}

pub fn suggestPiece(self: *PieceManager) ?usize {
    if (self.missing_count == 0) {
        return null;
    }

    const maybeMissingPiece = self.pieces.len - self.missing_count;

    return switch (self.pieces[maybeMissingPiece]) {
        .missing => maybeMissingPiece,
        .have => null,
        .downloading => if (self.isEndgame()) maybeMissingPiece else null,
    };
}

/// This function only checks if current piece **can** be downloaded, the peer **must** also check
/// it's own "workingOn" to prevent downloading of the same piece by the same peer
pub fn canFetch(self: *PieceManager, index: usize) bool {
    return switch (self.pieces[index]) {
        .missing => true,
        .have => false,
        .downloading => self.isEndgame(),
    };
}

pub fn isEndgame(self: *const PieceManager) bool {
    return self.missing_count < 20;
}

pub fn isDownloadComplete(self: PieceManager) bool {
    return self.completed_count == self.pieces.len;
}

pub fn downloading(self: *PieceManager, index: u32) void {
    if (self.pieces[index] == .missing) {
        self.missing_count -= 1;
    }

    self.pieces[index] = .downloading;

    if (VERY_VERBOSE) std.log.debug("pieces: downloading {d}", .{index});
}

pub fn reset(self: *PieceManager, index: u32) void {
    if (self.pieces[index] != .downloading) return;

    self.pieces[index] = .missing;
    self.missing_count += 1;

    if (VERY_VERBOSE) std.log.debug("pieces: reseting {d}", .{index});
}

pub fn complete(self: *PieceManager, piece: *PieceBuf) void {
    if (self.pieces[piece.index] == .have) return;

    self.pieces[piece.index] = .have;
    self.completed_count += 1;
    self.downloaded += piece.fetched;
    if (self.pieces[piece.index] == .missing) self.missing_count -= 1;

    if (VERY_VERBOSE) std.log.debug("pieces: finished {d}", .{piece.index});
}

pub fn killPeer(self: *PieceManager, workingOn: ?std.DynamicBitSetUnmanaged) void {
    const bitfield = workingOn orelse return;

    var iter = bitfield.iterator(.{
        .direction = .forward,
        .kind = .set,
    });

    while (iter.next()) |index| {
        const idx: u32 = @intCast(index);
        if (self.pieces[idx] == .downloading) self.reset(idx);
    }
}

pub fn hasInterestingPiece(self: *PieceManager, bitfield: std.DynamicBitSetUnmanaged) bool {
    var iterator = bitfield.iterator(.{
        .direction = .forward,
        .kind = .set,
    });

    while (iterator.next()) |index| {
        if (index >= self.pieces.len) continue;

        if (self.pieces[index] == .missing) {
            return true;
        }
    }

    return false;
}

pub fn torrentBitfieldBytes(self: *PieceManager, alloc: std.mem.Allocator) ![]u8 {
    const byteLen = (self.pieces.len + 7) / 8;

    const bytes = try alloc.alloc(u8, byteLen);
    errdefer alloc.free(bytes);

    @memset(bytes, 0);

    for (self.pieces, 0..) |p, i| switch (p) {
        else => continue,
        .have => {
            const byteIdx = i / 8;
            const bitPos: u3 = @intCast(7 - (i % 8));
            bytes[byteIdx] |= (@as(u8, 1) << bitPos);
        },
    };

    return bytes;
}

pub fn bytesToBitfield(self: *PieceManager, alloc: std.mem.Allocator, bytes: []const u8) !std.bit_set.DynamicBitSetUnmanaged {
    // Round up pieces.len to the nearest byte
    const expectedBytes = (self.pieces.len + 7) / 8;

    if (bytes.len != expectedBytes) return error.CorruptBitfield;

    var bitfield: std.bit_set.DynamicBitSetUnmanaged = try .initEmpty(alloc, self.pieces.len);

    for (0..self.pieces.len) |i| {
        const byte_idx = i / 8;
        const bit_within_byte: u3 = @intCast(i % 8);

        // BitTorrent Spec: Index 0 is the high bit (0x80) of the first byte.
        // So we shift by (7 - bit_index).
        const shift_amount = 7 - bit_within_byte;
        const is_set = (bytes[byte_idx] >> shift_amount) & 1 != 0;

        bitfield.setValue(i, is_set);
    }

    return bitfield;
}
