const std = @import("std");

pub fn hash(bytes: []const u8, out: *[std.crypto.hash.Sha1.digest_length]u8) void {
    std.crypto.hash.Sha1.hash(bytes, out, .{});
}
