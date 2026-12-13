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

pub fn copy_error_mutation(random: std.Random, memory: []Instruction, address: u16, rate: u32, bit_flip_fraction: f32) bool {
    if (rate == 0) {
        return false;
    }

    const roll = random.uintLessThan(u32, rate);

    if (roll != 0) {
        return false;
    }

    memory[address] = point_mutation(choose_point_mutation(random, bit_flip_fraction), memory[address]);
    return true;
}

// Simple struct to hold rate and random generator to pass to CPU executions.
pub const FlawSource = struct {
    const Self = @This();

    flaw_interval: u32,
    random: std.Random,

    fn should_flaw(self: *Self) bool {
        if (self.flaw_interval == 0) {
            return false;
        }

        return self.random.uintLessThan(u32, self.flaw_interval) == 0;
    }

    // Applies to sub, inc, dec, or1, and shl operations.
    pub fn deviation(self: *Self) i2 {
        if (self.should_flaw()) {
            return if (self.random.boolean()) -1 else 1;
        }

        return 0;
    }
};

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

const copy_test_draws = 1000;

test "copy error with rate 0 is disabled: no mutation and no draws" {
    var prng = std.Random.Xoshiro256.init(12345);
    const state_before = prng.s;
    var memory = [_]Instruction{ .nop_0, .inc_a, .divide, .jmp };
    const original = memory;
    for (0..copy_test_draws) |i| {
        const address: u16 = @intCast(i % memory.len);
        try testing.expect(!copy_error_mutation(prng.random(), &memory, address, 0, 0.5));
    }
    try testing.expectEqualSlices(Instruction, &original, &memory);
    try testing.expectEqual(state_before, prng.s);
}

test "copy error with rate 1 always hits and touches only the given address" {
    var prng = std.Random.Xoshiro256.init(12345);
    const random = prng.random();
    var memory = [_]Instruction{.nop_0} ** 16;
    for (0..copy_test_draws) |i| {
        const address: u16 = @intCast(i % memory.len);
        const before = memory;
        try testing.expect(copy_error_mutation(random, &memory, address, 1, 0.5));
        for (before, memory, 0..) |old, new, j| {
            if (j != address) try testing.expectEqual(old, new);
        }
    }
}

test "copy error with rate 1 and fraction 1 flips exactly one bit of the given cell" {
    var prng = std.Random.Xoshiro256.init(12345);
    const random = prng.random();
    var memory = [_]Instruction{.nop_0} ** 16;
    for (0..copy_test_draws) |i| {
        const address: u16 = @intCast(i % memory.len);
        const before = memory;
        try testing.expect(copy_error_mutation(random, &memory, address, 1, 1));
        try testing.expectEqual(@as(usize, 1), countChangedCells(&before, &memory));
        const diff = @intFromEnum(before[address]) ^ @intFromEnum(memory[address]);
        try testing.expectEqual(@as(u8, 1), @popCount(diff));
    }
}

test "copy error can mutate the first and last cells" {
    var prng = std.Random.Xoshiro256.init(12345);
    const random = prng.random();
    var memory = [_]Instruction{.nop_0} ** 8;
    const last: u16 = memory.len - 1;

    try testing.expect(copy_error_mutation(random, &memory, 0, 1, 1));
    try testing.expect(memory[0] != .nop_0);
    try testing.expect(copy_error_mutation(random, &memory, last, 1, 1));
    try testing.expect(memory[last] != .nop_0);
    for (memory[1..last]) |cell| try testing.expectEqual(Instruction.nop_0, cell);
}

test "copy error that misses returns false and leaves memory unchanged" {
    var prng = std.Random.Xoshiro256.init(12345);
    const random = prng.random();
    var memory = [_]Instruction{ .nop_0, .inc_a, .divide, .jmp };
    var misses: usize = 0;
    for (0..copy_test_draws) |i| {
        const address: u16 = @intCast(i % memory.len);
        const before = memory;
        if (!copy_error_mutation(random, &memory, address, 1_000_000, 0.5)) {
            misses += 1;
            try testing.expectEqualSlices(Instruction, &before, &memory);
        }
    }
    // A one in a million chance per call should essentially never hit.
    try testing.expect(misses >= copy_test_draws - 1);
}

test "copy error hit frequency is roughly one per rate calls" {
    var prng = std.Random.Xoshiro256.init(12345);
    const random = prng.random();
    var memory = [_]Instruction{.nop_0} ** 16;
    const calls = 10_000;
    const rate = 10;
    var hits: usize = 0;
    for (0..calls) |i| {
        const address: u16 = @intCast(i % memory.len);
        if (copy_error_mutation(random, &memory, address, rate, 0.5)) hits += 1;
    }
    // Expected 1000 hits; allow a generous band so the test is not brittle.
    try testing.expect(hits > 800);
    try testing.expect(hits < 1200);
}

test "copy error draws the trial before choosing the mutation" {
    // Replay the documented draw order by hand on an identically seeded generator:
    // one trial draw in 0..rate-1, then choose_point_mutation, then apply it.
    var prng_helper = std.Random.Xoshiro256.init(2024);
    var prng_manual = std.Random.Xoshiro256.init(2024);
    const random_manual = prng_manual.random();

    var memory_helper = [_]Instruction{ .inc_a, .jmp, .divide, .nop_1 };
    var memory_manual = memory_helper;
    const rate: u32 = 3;
    const address: u16 = 2;

    for (0..copy_test_draws) |_| {
        const hit = copy_error_mutation(prng_helper.random(), &memory_helper, address, rate, 0.5);

        const expected_hit = random_manual.uintLessThan(u32, rate) == 0;
        if (expected_hit) {
            const mutation = choose_point_mutation(random_manual, 0.5);
            memory_manual[address] = point_mutation(mutation, memory_manual[address]);
        }

        try testing.expectEqual(expected_hit, hit);
        try testing.expectEqualSlices(Instruction, &memory_manual, &memory_helper);
        try testing.expectEqual(prng_manual.s, prng_helper.s);
    }
}

test "copy error is reproducible from equal seeds" {
    var prng_a = std.Random.Xoshiro256.init(8675309);
    var prng_b = std.Random.Xoshiro256.init(8675309);
    var memory_a = [_]Instruction{.nop_0} ** 16;
    var memory_b = [_]Instruction{.nop_0} ** 16;
    for (0..copy_test_draws) |i| {
        const address: u16 = @intCast(i % memory_a.len);
        try testing.expectEqual(
            copy_error_mutation(prng_a.random(), &memory_a, address, 3, 0.5),
            copy_error_mutation(prng_b.random(), &memory_b, address, 3, 0.5),
        );
    }
    try testing.expectEqualSlices(Instruction, &memory_a, &memory_b);
    try testing.expectEqual(prng_a.s, prng_b.s);
}

//
// M5 flaw source tests.
//

const flaw_test_draws = 1000;

test "flaw source with interval 0 is disabled: always 0 and no draws" {
    var prng = std.Random.Xoshiro256.init(12345);
    const state_before = prng.s;
    var source = FlawSource{ .flaw_interval = 0, .random = prng.random() };
    for (0..flaw_test_draws) |_| {
        try testing.expectEqual(@as(i2, 0), source.deviation());
    }
    try testing.expectEqual(state_before, prng.s);
}

test "flaw source with interval 1 flaws every request by exactly one" {
    var prng = std.Random.Xoshiro256.init(12345);
    var source = FlawSource{ .flaw_interval = 1, .random = prng.random() };
    var minus: usize = 0;
    var plus: usize = 0;
    for (0..flaw_test_draws) |_| {
        switch (source.deviation()) {
            -1 => minus += 1,
            1 => plus += 1,
            else => return error.TestUnexpectedResult,
        }
    }
    // Both directions occur; neither sign is favored by much.
    try testing.expect(minus > flaw_test_draws * 4 / 10);
    try testing.expect(plus > flaw_test_draws * 4 / 10);
}

test "flaw source hits roughly once per interval requests with balanced signs" {
    var prng = std.Random.Xoshiro256.init(12345);
    var source = FlawSource{ .flaw_interval = 10, .random = prng.random() };
    const calls = 10_000;
    var minus: usize = 0;
    var plus: usize = 0;
    for (0..calls) |_| {
        switch (source.deviation()) {
            -1 => minus += 1,
            0 => {},
            1 => plus += 1,
            else => return error.TestUnexpectedResult,
        }
    }
    // Expected 1000 hits; allow a generous band so the test is not brittle.
    const hits = minus + plus;
    try testing.expect(hits > 800);
    try testing.expect(hits < 1200);
    try testing.expect(minus > hits * 4 / 10);
    try testing.expect(plus > hits * 4 / 10);
}

test "flaw source runs a trial on every enabled request" {
    var prng = std.Random.Xoshiro256.init(12345);
    var source = FlawSource{ .flaw_interval = 3, .random = prng.random() };
    for (0..flaw_test_draws) |_| {
        const state_before = prng.s;
        _ = source.deviation();
        // Hit or miss, an enabled request always advances the generator.
        try testing.expect(!std.mem.eql(u64, &state_before, &prng.s));
    }
}

test "flaw source is reproducible from equal seeds" {
    var prng_a = std.Random.Xoshiro256.init(8675309);
    var prng_b = std.Random.Xoshiro256.init(8675309);
    var source_a = FlawSource{ .flaw_interval = 3, .random = prng_a.random() };
    var source_b = FlawSource{ .flaw_interval = 3, .random = prng_b.random() };
    for (0..flaw_test_draws) |_| {
        try testing.expectEqual(source_a.deviation(), source_b.deviation());
    }
    try testing.expectEqual(prng_a.s, prng_b.s);
}
