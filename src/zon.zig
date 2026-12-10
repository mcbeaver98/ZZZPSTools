//! Reading single values out of `.zon` files whose layout ZZZPSTools doesn't control,
//! such as a server's `config.zon` or a `build.zig.zon`.

const std = @import("std");
const Zoir = std.zig.Zoir;

pub const Node = Zoir.Node.Index;

pub const Document = struct {
    source: [:0]u8,
    tree: std.zig.Ast,
    zoir: Zoir,

    /// Fails with `error.InvalidZon` when `text` isn't valid ZON.
    pub fn parse(allocator: std.mem.Allocator, text: []const u8) !Document {
        const source = try allocator.dupeSentinel(u8, text, 0);
        errdefer allocator.free(source);
        var tree = try std.zig.Ast.parse(allocator, source, .{ .mode = .zon });
        errdefer tree.deinit(allocator);
        const zoir = try std.zig.ZonGen.generate(allocator, tree, .{});
        if (zoir.hasCompileErrors()) {
            zoir.deinit(allocator);
            return error.InvalidZon;
        }
        return .{ .source = source, .tree = tree, .zoir = zoir };
    }

    pub fn deinit(self: *Document, allocator: std.mem.Allocator) void {
        self.zoir.deinit(allocator);
        self.tree.deinit(allocator);
        allocator.free(self.source);
    }

    /// The value of field `name` in the struct `node`, or null.
    pub fn field(self: *const Document, node: Node, name: []const u8) ?Node {
        switch (node.get(&self.zoir)) {
            .struct_literal => |fields| for (fields.names, 0..) |field_name, index| {
                if (std.mem.eql(u8, field_name.get(&self.zoir), name)) return fields.vals.at(@intCast(index));
            },
            else => {},
        }
        return null;
    }

    /// The field names of the struct `node`. Empty for `.{}` or anything else.
    pub fn fieldNames(self: *const Document, allocator: std.mem.Allocator, node: Node) ![]const []const u8 {
        switch (node.get(&self.zoir)) {
            .struct_literal => |fields| {
                const names = try allocator.alloc([]const u8, fields.names.len);
                for (fields.names, names) |name, *out| out.* = try allocator.dupe(u8, name.get(&self.zoir));
                return names;
            },
            else => return &.{},
        }
    }

    pub fn string(self: *const Document, node: Node) ?[]const u8 {
        return switch (node.get(&self.zoir)) {
            .string_literal => |text| text,
            else => null,
        };
    }

    pub fn integer(self: *const Document, node: Node) ?i64 {
        return switch (node.get(&self.zoir)) {
            .int_literal => |value| switch (value) {
                .small => |small| small,
                .big => |big| big.toInt(i64) catch null,
            },
            else => null,
        };
    }
};

test "fields, names, strings and integers can be read" {
    const allocator = std.testing.allocator;
    var doc = try Document.parse(allocator,
        \\.{
        \\    // a comment
        \\    .name = .demo,
        \\    .uid = 666,
        \\    .text = "hello",
        \\    .versions = .{ .@"CNBetaWin3.3.4" = .{ .x = 1 }, .@"OSPRODWin3.2.0" = .{} },
        \\}
    );
    defer doc.deinit(allocator);
    try std.testing.expectEqual(@as(?i64, 666), doc.integer(doc.field(.root, "uid").?));
    try std.testing.expectEqualStrings("hello", doc.string(doc.field(.root, "text").?).?);
    try std.testing.expect(doc.field(.root, "missing") == null);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const names = try doc.fieldNames(arena.allocator(), doc.field(.root, "versions").?);
    try std.testing.expectEqual(@as(usize, 2), names.len);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", names[0]);
    try std.testing.expectEqualStrings("OSPRODWin3.2.0", names[1]);
    try std.testing.expectError(error.InvalidZon, Document.parse(allocator, ".{ .broken = }"));
}
