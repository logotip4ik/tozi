const std = @import("std");
const builtin = @import("builtin");

const utils = @import("utils.zig");
const Socket = @import("socket.zig");
const tracker_utils = @import("tracker-utils.zig");

state: State,

socket: *Socket,
socketPosix: ?Socket.Posix = null,

buffer: std.Io.Writer.Allocating,

connectionId: u64,
transactionId: u32,

lastUseTime: u64,

const TrackerUdp = @This();

const State = enum {
    prepare_connect,
    send_connect,
    read_connect,
    prepare_announce,
    send_announce,
    read_announce,
};

const Action = enum(u32) {
    connect = 0,
    announce = 1,
};

const Event = enum(u32) {
    none = 0,
    started = 1,
    stopped = 2,
    completed = 3,
};

const MAGIC = 0x41727101980;

pub fn init(
    self: *TrackerUdp,
    alloc: std.mem.Allocator,
    io: std.Io,
    opts: struct {
        seed: ?u64 = null,
        socket: ?*Socket = null,
        url: ?[]const u8 = null,
    },
) !void {
    const lastUseTime: u64 = @intCast(@max(0, std.Io.Clock.real.now(io).toMilliseconds()));
    const transactionId = generateTransactionId(opts.seed orelse lastUseTime);

    if (opts.socket) |socket| {
        self.* = TrackerUdp{
            .state = .prepare_connect,
            .lastUseTime = lastUseTime,
            .connectionId = undefined,
            .transactionId = transactionId,
            .socket = socket,
            .buffer = try .initCapacity(alloc, 32),
        };
        return;
    }

    const url = opts.url orelse unreachable;
    std.debug.assert(utils.isUdp(url));

    const uri: std.Uri = try .parse(url);
    const port: u16 = uri.port orelse return error.MissingPort;

    var host_buffer: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = try std.Io.net.HostName.fromUri(uri, &host_buffer);

    var elem_buf: [16]std.Io.net.HostName.LookupResult = undefined;
    var queue: std.Io.Queue(std.Io.net.HostName.LookupResult) = .init(&elem_buf);

    var lookup = io.async(std.Io.net.HostName.lookup, .{
        host,
        io,
        &queue,
        .{ .port = port },
    });
    defer lookup.cancel(io) catch {};

    const socket: std.posix.fd_t = while (queue.getOne(io)) |result| {
        switch (result) {
            .address => |addr| {
                break try tracker_utils.connectToAddress(&addr, .udp);
            },
            .canonical_name => {},
        }
    } else |err| return err;
    errdefer std.Io.Threaded.closeFd(socket);

    self.* = TrackerUdp{
        .state = .prepare_connect,
        .lastUseTime = lastUseTime,
        .connectionId = undefined,
        .transactionId = transactionId,
        .socketPosix = .init(socket),
        .socket = undefined,
        .buffer = try .initCapacity(alloc, 32),
    };
    errdefer self.buffer.deinit();

    self.socket = &self.socketPosix.?.interface;
}

pub fn deinit(self: *TrackerUdp, _: std.mem.Allocator) void {
    self.buffer.deinit();

    if (self.socketPosix) |x| std.Io.Threaded.closeFd(x.fd);
}

pub fn prepareConnect(self: *TrackerUdp) !void {
    std.debug.assert(self.state == .prepare_connect);

    const w = &self.buffer.writer;
    _ = w.consumeAll();

    try w.writeInt(u64, MAGIC, .big);
    try w.writeInt(u32, @intFromEnum(Action.connect), .big);
    try w.writeInt(u32, self.transactionId, .big);

    self.state = .send_connect;
}

pub fn sendConnect(self: *TrackerUdp) !?void {
    std.debug.assert(self.state == .send_connect);

    const wrote = try self.socket.write(self.buffer.written()) orelse return null;
    _ = self.buffer.writer.consume(wrote);

    if (self.buffer.writer.end != 0) return error.FailedSendingPacket;

    self.state = .read_connect;
}

pub fn readConnect(self: *TrackerUdp) !?void {
    std.debug.assert(self.state == .read_connect);

    const message_len = 16;
    try self.buffer.ensureTotalCapacity(message_len);

    const count = try self.socket.read(self.buffer.writer.unusedCapacitySlice()[0..message_len]) orelse return null;
    self.buffer.writer.end += count;

    if (count != message_len) return error.FailedReadingPackat;
    defer _ = self.buffer.writer.consumeAll();

    var r: std.Io.Reader = .fixed(self.buffer.written());

    const action = try r.takeInt(u32, .big);
    const transactionId = try r.takeInt(u32, .big);

    if (transactionId != self.transactionId) {
        return error.InvalidTransactionId;
    }

    switch (action) {
        0 => {
            const connectionId = try r.takeInt(u64, .big);
            self.connectionId = connectionId;
            self.state = .prepare_announce;
        },
        else => return error.UnexpectedAction,
    }
}

pub fn prepareAnnounce(self: *TrackerUdp, stats: *const tracker_utils.Stats) !void {
    std.debug.assert(self.state == .prepare_announce);

    const w = &self.buffer.writer;
    _ = w.consumeAll();

    const key = std.mem.readInt(u32, stats.peer_id[16..20], .big);

    // TODO: maybe we need to update `lastUseTime`
    self.transactionId = generateTransactionId(self.lastUseTime);

    try w.writeInt(u64, self.connectionId, .big);
    try w.writeInt(u32, @intFromEnum(Action.announce), .big);
    try w.writeInt(u32, self.transactionId, .big);

    try w.writeAll(&stats.info_hash);
    try w.writeAll(&stats.peer_id);
    try w.writeInt(u64, stats.downloaded, .big);
    try w.writeInt(u64, stats.left, .big);
    try w.writeInt(u64, stats.uploaded, .big);
    try w.writeInt(u32, @intFromEnum(stats.event), .big);

    try w.writeInt(u32, 0, .big); // 84: IP address (0 = use source)
    try w.writeInt(u32, key, .big); // 88: Key (unique per client)
    try w.writeInt(i32, @intCast(stats.num_want), .big); // 92: num_want
    try w.writeInt(u16, stats.port, .big); // 96: port

    self.state = .send_announce;
}

pub fn sendAnnounce(self: *TrackerUdp) !?void {
    std.debug.assert(self.state == .send_announce);

    const wrote = try self.socket.write(self.buffer.written()) orelse return null;
    _ = self.buffer.writer.consume(wrote);

    if (self.buffer.writer.end != 0) return error.FailedSendingPacket;

    self.state = .read_announce;
}

pub fn readAnnounce(self: *TrackerUdp, alloc: std.mem.Allocator, announce: *tracker_utils.AnnounceResponse) !?void {
    std.debug.assert(self.state == .read_announce);

    const max_message_len = 4 * 1024;
    try self.buffer.ensureTotalCapacity(max_message_len);

    const count = try self.socket.read(self.buffer.writer.unusedCapacitySlice()[0..max_message_len]) orelse return null;
    self.buffer.writer.end += count;

    if (count < 8) return error.PacketTooSmall;

    var r: std.Io.Reader = .fixed(self.buffer.written());

    const action = try r.takeInt(u32, .big);
    const transactionId = try r.takeInt(u32, .big);

    if (transactionId != self.transactionId) {
        return error.InvalidTransactionId;
    }

    switch (action) {
        1 => {
            if (count < 20) return error.AnnounceTooSmall;

            announce.interval = try r.takeInt(u32, .big);
            announce.incomplete = try r.takeInt(u32, .big);
            announce.complete = try r.takeInt(u32, .big);

            const peersLen = count - 20;
            if (@rem(peersLen, 6) != 0) {
                return error.InvalidPeers;
            }

            while (r.take(6) catch null) |peerString| {
                try announce.peers.append(
                    alloc,
                    utils.parseCompactAddress(peerString[0..6].*),
                );
            }
        },
        3 => {
            std.log.err("failed announce with {s}", .{r.buffered()});
            return error.Error;
        },
        else => return error.UnexpectedAction,
    }
}

fn generateTransactionId(seed: u64) u32 {
    var prng: std.Random.DefaultPrng = .init(seed);
    const rand = prng.random();
    return rand.int(u32);
}

test "prepareConnect" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var socket: Socket.Allocating = .init(alloc, 16);
    defer socket.deinit();

    var t: TrackerUdp = undefined;
    try t.init(alloc, io, .{
        .seed = 1,
        .socket = &socket.interface,
    });
    defer t.deinit(alloc);

    try t.prepareConnect();

    try std.testing.expectEqual(.send_connect, t.state);

    const written = t.buffer.written();
    try std.testing.expectEqual(16, written.len);

    var r: std.Io.Reader = .fixed(written);

    const protocolId = try r.takeInt(u64, .big);
    try std.testing.expectEqual(0x41727101980, protocolId);

    const action = try r.takeInt(u32, .big);
    try std.testing.expectEqual(0, action);

    const transactionId = try r.takeInt(u32, .big);
    try std.testing.expect(t.transactionId == transactionId);
}

test "prepareAnnounce" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var socket: Socket.Allocating = .init(alloc, 1024);
    defer socket.deinit();

    var t: TrackerUdp = undefined;
    try t.init(alloc, io, .{
        .seed = 1,
        .socket = &socket.interface,
    });
    defer t.deinit(alloc);

    t.connectionId = 0x123456789ABCDEF0;
    t.state = .prepare_announce;

    const infoHash: [20]u8 = @splat(1);
    const peerId: [20]u8 = @splat(2);

    const stats: tracker_utils.Stats = .{
        .info_hash = infoHash,
        .peer_id = peerId,
        .port = 6881,
        .downloaded = 100,
        .uploaded = 50,
        .left = 200,
        .num_want = 50,
        .event = .started,
    };

    try t.prepareAnnounce(&stats);

    try std.testing.expectEqual(.send_announce, t.state);

    const written = t.buffer.written();
    try std.testing.expectEqual(98, written.len);

    var reader: std.Io.Reader = .fixed(written);
    reader.toss(16);

    const expectedInfoHashOut: [20]u8 = @splat(1);
    const infoHashOut = reader.take(20) catch unreachable;
    try std.testing.expectEqualSlices(u8, &expectedInfoHashOut, infoHashOut);

    const expectedPeerIdOut: [20]u8 = @splat(2);
    const peerIdOut = reader.take(20) catch unreachable;
    try std.testing.expectEqualSlices(u8, &expectedPeerIdOut, peerIdOut);

    const downloaded = reader.takeInt(u64, .big);
    try std.testing.expectEqual(@as(u64, 100), downloaded);

    const left = reader.takeInt(u64, .big);
    try std.testing.expectEqual(@as(u64, 200), left);

    const uploaded = reader.takeInt(u64, .big);
    try std.testing.expectEqual(@as(u64, 50), uploaded);

    const event = reader.takeInt(u32, .big);
    try std.testing.expectEqual(@as(u32, 2), event);
}

test "readConnect response" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var socket: Socket.Allocating = .init(alloc, 16);
    defer socket.deinit();

    var t: TrackerUdp = undefined;
    try t.init(alloc, io, .{
        .seed = 1,
        .socket = &socket.interface,
    });
    defer t.deinit(alloc);

    t.state = .read_connect;

    const expectedTransactionId = t.transactionId;
    const connection_id = 0x123456789ABCDEF0;

    var response: [16]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&response);

    writer.writeInt(u32, 0, .big) catch unreachable;
    writer.writeInt(u32, expectedTransactionId, .big) catch unreachable;
    writer.writeInt(u64, connection_id, .big) catch unreachable;

    try socket.addInBytes(&response);

    try t.readConnect() orelse unreachable;

    try std.testing.expectEqual(connection_id, t.connectionId);
    try std.testing.expectEqual(.prepare_announce, t.state);
}

test "readAnnounce response" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var socket: Socket.Allocating = .init(alloc, 1024);
    defer socket.deinit();

    var t: TrackerUdp = undefined;
    try t.init(alloc, io, .{
        .seed = 1,
        .socket = &socket.interface,
    });
    defer t.deinit(alloc);

    t.state = .read_announce;
    t.transactionId = 1;

    var response: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&response);

    writer.writeInt(u32, 1, .big) catch unreachable;
    writer.writeInt(u32, 1, .big) catch unreachable;
    writer.writeInt(u32, 300, .big) catch unreachable;
    writer.writeInt(u32, 10, .big) catch unreachable;
    writer.writeInt(u32, 5, .big) catch unreachable;
    writer.writeAll(&[_]u8{ 192, 168, 1, 1, 0x1A, 0xE1 }) catch unreachable;
    writer.writeAll(&[_]u8{ 192, 168, 1, 2, 0x1A, 0xE2 }) catch unreachable;

    try socket.addInBytes(&response);

    var announce: tracker_utils.AnnounceResponse = .{ .interval = 0 };
    defer announce.deinit(alloc);

    _ = try t.readAnnounce(alloc, &announce);

    try std.testing.expectEqual(2, announce.peers.items.len);
    try std.testing.expectEqual(300, announce.interval);
    try std.testing.expectEqual(10, announce.incomplete.?);
    try std.testing.expectEqual(5, announce.complete.?);

    {
        const expected = std.Io.net.Ip4Address.parse("192.168.1.1", 6881) catch unreachable;
        try std.testing.expectEqualDeep(expected, announce.peers.items[0].ip4);
    }

    {
        const expected = std.Io.net.Ip4Address.parse("192.168.1.2", 6882) catch unreachable;
        try std.testing.expectEqualDeep(expected, announce.peers.items[1].ip4);
    }
}
