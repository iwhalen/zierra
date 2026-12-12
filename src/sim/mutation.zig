const std = @import("std");
const testing = std.testing;
const instruction_module = @import("../core/instruction.zig");
const Instruction = instruction_module.Instruction;

pub const OpcodeBit = enum(u3) {
    bit_0,
    bit_1,
    bit_2,
    bit_3,
    bit_4,
};

pub const PointMutation = union(enum) {
    flip_bit: OpcodeBit,
    replace_opcode: Instruction, // Which instruction to replace with.
};

pub fn point_mutation(operation: PointMutation, instruction: Instruction) Instruction {
    switch (operation) {
        .flip_bit => |bit| {
            const mask = @as(u8, 1) << @intFromEnum(bit);
            return @enumFromInt(@intFromEnum(instruction) ^ mask);
        },
        .replace_opcode => |value| {
            return value;
        },
    }
}

pub fn choose_point_mutation(random: std.Random, bit_flip_fraction: f32) PointMutation {
    if (random.float(f32) < bit_flip_fraction) {
        return .{ .flip_bit = random.enumValue(OpcodeBit) };
    }

    return .{ .replace_opcode = random.enumValue(Instruction) };
}

pub fn cosmic_ray_mutation(random: std.Random, memory: []Instruction, rate: u32, bit_flip_fraction: f32) ?u16 {
    if (rate == 0) {
        return null;
    }

    const roll = random.uintLessThan(u32, rate);

    if (roll != 0) {
        return null;
    }

    const address = random.uintLessThan(usize, memory.len);
    memory[address] = point_mutation(choose_point_mutation(random, bit_flip_fraction), memory[address]);
    return @intCast(address);
}

//
// AI generated unit tests.
//

test "point mutation flips each of the five opcode bits" {
    const cases = [_]struct { bit: OpcodeBit, expected_opcode: u8 }{
        .{ .bit = .bit_0, .expected_opcode = 1 },
        .{ .bit = .bit_1, .expected_opcode = 2 },
        .{ .bit = .bit_2, .expected_opcode = 4 },
        .{ .bit = .bit_3, .expected_opcode = 8 },
        .{ .bit = .bit_4, .expected_opcode = 16 },
    };
    for (cases) |case| {
        const mutation: PointMutation = .{ .flip_bit = case.bit };
        const flipped = point_mutation(mutation, .nop_0);
        try testing.expectEqual(case.expected_opcode, @intFromEnum(flipped));
        try testing.expectEqual(Instruction.nop_0, point_mutation(mutation, flipped));
    }
}

test "point mutation preserves the other opcode bits" {
    // divide is opcode 31 (all five bits set); flipping bit 2 gives 27.
    const flipped = point_mutation(.{ .flip_bit = .bit_2 }, .divide);
    try testing.expectEqual(@as(u8, 27), @intFromEnum(flipped));
}

test "point mutation replaces the opcode, including with itself" {
    const mutation: PointMutation = .{ .replace_opcode = .divide };
    try testing.expectEqual(Instruction.divide, point_mutation(mutation, .nop_0));
    try testing.expectEqual(Instruction.divide, point_mutation(mutation, .divide));
}

const chooser_test_draws = 1000;

test "choose point mutation with fraction 0 never flips a bit" {
    var prng = std.Random.Xoshiro256.init(12345);
    const random = prng.random();
    for (0..chooser_test_draws) |_| {
        const mutation = choose_point_mutation(random, 0);
        try testing.expect(mutation == .replace_opcode);
    }
}

test "choose point mutation with fraction 1 always flips a bit" {
    var prng = std.Random.Xoshiro256.init(12345);
    const random = prng.random();
    for (0..chooser_test_draws) |_| {
        const mutation = choose_point_mutation(random, 1);
        try testing.expect(mutation == .flip_bit);
    }
}

test "choose point mutation with an interior fraction yields both kinds" {
    var prng = std.Random.Xoshiro256.init(12345);
    const random = prng.random();
    var flips: usize = 0;
    var replacements: usize = 0;
    for (0..chooser_test_draws) |_| {
        switch (choose_point_mutation(random, 0.2)) {
            .flip_bit => flips += 1,
            .replace_opcode => replacements += 1,
        }
    }
    try testing.expect(flips > 0);
    try testing.expect(replacements > 0);
    // Flips should be the minority at a 0.2 fraction.
    try testing.expect(flips < replacements);
}

test "choose point mutation can flip every opcode bit" {
    var prng = std.Random.Xoshiro256.init(12345);
    const random = prng.random();
    var seen = [_]bool{false} ** @typeInfo(OpcodeBit).@"enum".fields.len;
    for (0..chooser_test_draws) |_| {
        const mutation = choose_point_mutation(random, 1);
        seen[@intFromEnum(mutation.flip_bit)] = true;
    }
    for (seen) |was_seen| try testing.expect(was_seen);
}

test "choose point mutation can replace with every opcode, including nop_0 and divide" {
    var prng = std.Random.Xoshiro256.init(12345);
    const random = prng.random();
    var seen = [_]bool{false} ** @typeInfo(Instruction).@"enum".fields.len;
    for (0..chooser_test_draws) |_| {
        const mutation = choose_point_mutation(random, 0);
        seen[@intFromEnum(mutation.replace_opcode)] = true;
    }
    for (seen) |was_seen| try testing.expect(was_seen);
}

test "choose point mutation is reproducible from equal seeds" {
    var prng_a = std.Random.Xoshiro256.init(8675309);
    var prng_b = std.Random.Xoshiro256.init(8675309);
    const random_a = prng_a.random();
    const random_b = prng_b.random();
    for (0..chooser_test_draws) |_| {
        try testing.expectEqual(
            choose_point_mutation(random_a, 0.5),
            choose_point_mutation(random_b, 0.5),
        );
    }
    // Both generators must also have advanced identically.
    try testing.expectEqual(prng_a.s, prng_b.s);
}

test "choose point mutation draws only from the generator it is given" {
    var used = std.Random.Xoshiro256.init(42);
    const untouched = std.Random.Xoshiro256.init(42);
    const before = untouched.s;
    _ = choose_point_mutation(used.random(), 0.5);
    try testing.expect(!std.mem.eql(u64, &used.s, &before));
    try testing.expectEqual(before, untouched.s);
}

const cosmic_test_draws = 1000;

/// Counts cells that differ between two equally sized memories.
fn countChangedCells(before: []const Instruction, after: []const Instruction) usize {
    var changed: usize = 0;
    for (before, after) |old, new| {
        if (old != new) changed += 1;
    }
    return changed;
}

test "cosmic ray with rate 1 always mutates an in-bounds address and touches only that cell" {
    var prng = std.Random.Xoshiro256.init(12345);
    const random = prng.random();
    var memory = [_]Instruction{.nop_0} ** 16;
    for (0..cosmic_test_draws) |_| {
        const before = memory;
        const address = cosmic_ray_mutation(random, &memory, 1, 0.5) orelse
            return error.TestExpectedMutation;
        try testing.expect(address < memory.len);
        for (before, memory, 0..) |old, new, i| {
            if (i != address) try testing.expectEqual(old, new);
        }
    }
}

test "cosmic ray with rate 1 and fraction 1 flips exactly one bit of one cell" {
    var prng = std.Random.Xoshiro256.init(12345);
    const random = prng.random();
    var memory = [_]Instruction{.nop_0} ** 16;
    for (0..cosmic_test_draws) |_| {
        const before = memory;
        const address = cosmic_ray_mutation(random, &memory, 1, 1).?;
        try testing.expectEqual(@as(usize, 1), countChangedCells(&before, &memory));
        const diff = @intFromEnum(before[address]) ^ @intFromEnum(memory[address]);
        try testing.expectEqual(@as(u8, 1), @popCount(diff));
    }
}

test "cosmic ray can strike every address, including the first and last" {
    var prng = std.Random.Xoshiro256.init(12345);
    const random = prng.random();
    var memory = [_]Instruction{.nop_0} ** 8;
    var seen = [_]bool{false} ** memory.len;
    for (0..cosmic_test_draws) |_| {
        seen[cosmic_ray_mutation(random, &memory, 1, 0.5).?] = true;
    }
    for (seen) |was_seen| try testing.expect(was_seen);
}

test "cosmic ray on a single cell memory always strikes address 0" {
    var prng = std.Random.Xoshiro256.init(12345);
    const random = prng.random();
    var memory = [_]Instruction{.divide};
    for (0..cosmic_test_draws) |_| {
        try testing.expectEqual(@as(?u16, 0), cosmic_ray_mutation(random, &memory, 1, 0.5));
    }
}

test "cosmic ray that misses returns null and leaves memory unchanged" {
    var prng = std.Random.Xoshiro256.init(12345);
    const random = prng.random();
    var memory = [_]Instruction{ .nop_0, .inc_a, .divide, .jmp };
    var misses: usize = 0;
    for (0..cosmic_test_draws) |_| {
        const before = memory;
        if (cosmic_ray_mutation(random, &memory, 1_000_000, 0.5) == null) {
            misses += 1;
            try testing.expectEqualSlices(Instruction, &before, &memory);
        }
    }
    // A one in a million chance per call should essentially never hit.
    try testing.expect(misses >= cosmic_test_draws - 1);
}

test "cosmic ray strike frequency is roughly one per rate calls" {
    var prng = std.Random.Xoshiro256.init(12345);
    const random = prng.random();
    var memory = [_]Instruction{.nop_0} ** 16;
    const calls = 10_000;
    const rate = 10;
    var hits: usize = 0;
    for (0..calls) |_| {
        if (cosmic_ray_mutation(random, &memory, rate, 0.5) != null) hits += 1;
    }
    // Expected 1000 hits; allow a generous band so the test is not brittle.
    try testing.expect(hits > 800);
    try testing.expect(hits < 1200);
}

test "cosmic ray with rate 0 is disabled: no mutation and no draws" {
    var prng = std.Random.Xoshiro256.init(12345);
    const state_before = prng.s;
    var memory = [_]Instruction{.nop_0} ** 16;
    for (0..cosmic_test_draws) |_| {
        try testing.expectEqual(@as(?u16, null), cosmic_ray_mutation(prng.random(), &memory, 0, 0.5));
    }
    try testing.expectEqualSlices(Instruction, &([_]Instruction{.nop_0} ** 16), &memory);
    try testing.expectEqual(state_before, prng.s);
}

test "cosmic ray is reproducible from equal seeds" {
    var prng_a = std.Random.Xoshiro256.init(8675309);
    var prng_b = std.Random.Xoshiro256.init(8675309);
    var memory_a = [_]Instruction{.nop_0} ** 16;
    var memory_b = [_]Instruction{.nop_0} ** 16;
    for (0..cosmic_test_draws) |_| {
        try testing.expectEqual(
            cosmic_ray_mutation(prng_a.random(), &memory_a, 3, 0.5),
            cosmic_ray_mutation(prng_b.random(), &memory_b, 3, 0.5),
        );
    }
    try testing.expectEqualSlices(Instruction, &memory_a, &memory_b);
    try testing.expectEqual(prng_a.s, prng_b.s);
}
