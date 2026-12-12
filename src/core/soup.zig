const std = @import("std");
const testing = std.testing;

const Instruction = @import("instruction.zig").Instruction;

pub const SoupError = error{
    PermissionError,
    NoFreeSoup,
    InvalidAllocation,
};

pub const Allocation = struct {
    start: u16,
    len: u16,
};

pub fn Soup(comptime size: u16) type {
    if (comptime size <= 0) {
        @compileError("Soup size must be positive.");
    }

    if (comptime size >= std.math.maxInt(u16)) {
        @compileError("Soup size must fit in u16.");
    }

    return struct {
        const Self = @This();

        memory: [size]Instruction = .{.nop_0} ** size,
        owner: [size]?u16 = .{null} ** size,
        comptime len: u16 = size,

        pub fn read(self: *const Self, address: u16) Instruction {
            return self.memory[address];
        }

        pub fn write(self: *Self, address: u16, instruction: Instruction, writer_id: u16) SoupError!void {
            if (self.owner[address] == writer_id) {
                self.memory[address] = instruction;
            } else {
                return SoupError.PermissionError;
            }
        }

        pub fn allocate(self: *Self, request_size: u16, requester: u16) SoupError!Allocation {
            if (request_size == 0 or request_size > self.len) {
                return SoupError.InvalidAllocation;
            }

            var run_start: u16 = 0;
            var run_len: u16 = 0;

            // Find a contiguous "run" of unallocated memory.
            for (self.owner, 0..) |owner, i| {
                if (owner == null) {
                    if (run_len == 0) {
                        run_start = @intCast(i);
                    }

                    run_len += 1;

                    if (run_len == request_size) {
                        // Assign memory in the allocation range.
                        for (run_start..run_start + request_size) |j| {
                            self.owner[j] = requester;
                        }

                        return Allocation{ .start = run_start, .len = request_size };
                    }
                } else {
                    run_len = 0;
                }
            }

            return SoupError.NoFreeSoup;
        }

        pub fn free(self: *Self, allocation: Allocation) SoupError!void {
            if (allocation.start +| allocation.len > self.memory.len or allocation.len <= 0) {
                return SoupError.InvalidAllocation;
            }

            for (allocation.start..allocation.start + allocation.len) |i| {
                self.owner[i] = null;
            }
        }

        pub fn inoculate(self: *Self, code: []const Instruction, address: u16, requester: u16) SoupError!Allocation {
            if (address +| code.len > self.memory.len or code.len == 0) {
                return SoupError.InvalidAllocation;
            }

            for (address..address + code.len) |i| {
                if (self.owner[i] != null) {
                    return SoupError.PermissionError;
                }
            }

            for (code, address..) |code_i, i| {
                self.owner[i] = requester;
                try self.write(@intCast(i), code_i, requester);
            }

            return Allocation{
                .start = address,
                .len = @intCast(code.len),
            };
        }
    };
}

test "test constructor" {
    const soup = Soup(1234){};
    try testing.expectEqual(1234, soup.len);
    try testing.expectEqual(1234, soup.memory.len);
    try testing.expectEqual(1234, soup.owner.len);
    try testing.expectEqual(Instruction.nop_0, soup.read(0));
    try testing.expectEqual(null, soup.owner[0]);
}

test "allocation, free round trip" {
    var soup = Soup(5){};

    soup.memory[0] = Instruction.inc_a;
    soup.owner[0] = 0x123;

    const allocation = try soup.allocate(2, 0x777);

    try testing.expectEqual(1, allocation.start);
    try testing.expectEqual(2, allocation.len);

    try testing.expectEqualSlices(Instruction, &[_]Instruction{ .inc_a, .nop_0, .nop_0, .nop_0, .nop_0 }, &soup.memory);
    try testing.expectEqualSlices(?u16, &[_]?u16{ 0x123, 0x777, 0x777, null, null }, &soup.owner);

    try soup.free(allocation);

    try testing.expectEqualSlices(Instruction, &[_]Instruction{ .inc_a, .nop_0, .nop_0, .nop_0, .nop_0 }, &soup.memory);
    try testing.expectEqualSlices(?u16, &[_]?u16{ 0x123, null, null, null, null }, &soup.owner);
}

test "allocation accepts an exact fit at the end of soup" {
    var soup = Soup(5){};
    soup.owner[0] = 0x123;
    const memory_before = soup.memory;

    const allocation = try soup.allocate(4, 0x777);

    try testing.expectEqual(1, allocation.start);
    try testing.expectEqual(4, allocation.len);
    try testing.expectEqualSlices(?u16, &[_]?u16{ 0x123, 0x777, 0x777, 0x777, 0x777 }, &soup.owner);
    try testing.expectEqualSlices(Instruction, &memory_before, &soup.memory);
}

test "allocation accepts an exact fit before an owned cell" {
    var soup = Soup(5){};
    soup.owner[4] = 0x123;

    const allocation = try soup.allocate(4, 0x777);

    try testing.expectEqual(0, allocation.start);
    try testing.expectEqual(4, allocation.len);
    try testing.expectEqualSlices(?u16, &[_]?u16{ 0x777, 0x777, 0x777, 0x777, 0x123 }, &soup.owner);
}

test "write permissions enforcement" {
    var soup = Soup(5){};
    soup.owner[0] = 0x123;
    try testing.expectError(SoupError.PermissionError, soup.write(0, Instruction.inc_a, 0x007));
}

test "inoculate" {
    const ancestor: [3]Instruction = .{ Instruction.nop_0, Instruction.divide, Instruction.jmp };
    var soup = Soup(5){};

    const allocation = try soup.inoculate(&ancestor, 1, 0x777);

    try testing.expectEqual(1, allocation.start);
    try testing.expectEqual(3, allocation.len);

    try testing.expectEqualSlices(Instruction, &[_]Instruction{ .nop_0, .nop_0, .divide, .jmp, .nop_0 }, &soup.memory);
}

/// Asserts that a rejected call left the soup exactly as `before`.
fn expectSoupUnchanged(before: anytype, after: anytype) !void {
    try testing.expectEqualSlices(Instruction, &before.memory, &after.memory);
    try testing.expectEqualSlices(?u16, &before.owner, &after.owner);
}

test "allocate rejects zero and oversized requests without scanning" {
    var soup = Soup(5){};
    soup.owner[0] = 0x123;
    const before = soup;

    try testing.expectError(SoupError.InvalidAllocation, soup.allocate(0, 0x777));
    try expectSoupUnchanged(before, soup);

    try testing.expectError(SoupError.InvalidAllocation, soup.allocate(6, 0x777));
    try expectSoupUnchanged(before, soup);
}

test "allocate accepts a request occupying the entire soup" {
    var soup = Soup(5){};

    const allocation = try soup.allocate(5, 0x777);

    try testing.expectEqual(Allocation{ .start = 0, .len = 5 }, allocation);
    try testing.expectEqualSlices(?u16, &[_]?u16{ 0x777, 0x777, 0x777, 0x777, 0x777 }, &soup.owner);
}

test "allocate reports fragmented free space as NoFreeSoup" {
    var soup = Soup(5){};
    soup.owner[2] = 0x123;
    const before = soup;

    // Four cells are free in total, but the longest run is two.
    try testing.expectError(SoupError.NoFreeSoup, soup.allocate(3, 0x777));
    try expectSoupUnchanged(before, soup);
}

test "free accepts a range ending at the last cell" {
    var soup = Soup(5){};
    soup.owner = .{ null, null, 0x777, 0x777, 0x777 };

    try soup.free(.{ .start = 2, .len = 3 });

    try testing.expectEqualSlices(?u16, &[_]?u16{ null, null, null, null, null }, &soup.owner);
}

test "free accepts the entire soup" {
    var soup = Soup(5){};
    soup.owner = .{0x777} ** 5;

    try soup.free(.{ .start = 0, .len = 5 });

    try testing.expectEqualSlices(?u16, &[_]?u16{ null, null, null, null, null }, &soup.owner);
}

test "free rejects invalid ranges and leaves owners unchanged" {
    const invalid = [_]Allocation{
        .{ .start = 1, .len = 0 }, // empty
        .{ .start = 5, .len = 1 }, // start equal to soup size
        .{ .start = 3, .len = 3 }, // one cell past the end
        .{ .start = 0xffff, .len = 0xffff }, // would overflow u16 arithmetic
    };

    for (invalid) |allocation| {
        var soup = Soup(5){};
        soup.owner = .{0x777} ** 5;
        const before = soup;

        try testing.expectError(SoupError.InvalidAllocation, soup.free(allocation));
        try expectSoupUnchanged(before, soup);
    }
}

test "inoculate accepts code ending at the last cell" {
    const code = [_]Instruction{ .inc_a, .divide };
    var soup = Soup(5){};

    const allocation = try soup.inoculate(&code, 3, 0x777);

    try testing.expectEqual(Allocation{ .start = 3, .len = 2 }, allocation);
    try testing.expectEqualSlices(Instruction, &[_]Instruction{ .nop_0, .nop_0, .nop_0, .inc_a, .divide }, &soup.memory);
    try testing.expectEqualSlices(?u16, &[_]?u16{ null, null, null, 0x777, 0x777 }, &soup.owner);
}

test "inoculate rejects invalid ranges and leaves the soup unchanged" {
    const two = [_]Instruction{ .inc_a, .divide };
    const six = [_]Instruction{.inc_a} ** 6;
    const cases = [_]struct { code: []const Instruction, address: u16 }{
        .{ .code = &.{}, .address = 0 }, // empty code
        .{ .code = &two, .address = 5 }, // start equal to soup size
        .{ .code = &two, .address = 4 }, // one cell past the end
        .{ .code = &six, .address = 0 }, // longer than the soup
        .{ .code = &two, .address = 0xffff }, // would overflow u16 arithmetic
    };

    for (cases) |case| {
        var soup = Soup(5){};
        const before = soup;

        try testing.expectError(SoupError.InvalidAllocation, soup.inoculate(case.code, case.address, 0x777));
        try expectSoupUnchanged(before, soup);
    }
}

test "inoculate onto owned memory fails without partial writes" {
    const code = [_]Instruction{ .inc_a, .inc_b, .divide };
    var soup = Soup(5){};
    soup.owner[3] = 0x123;
    const before = soup;

    try testing.expectError(SoupError.PermissionError, soup.inoculate(&code, 1, 0x777));
    try expectSoupUnchanged(before, soup);
}
