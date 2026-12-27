const std = @import("std");
const testing = std.testing;
const GenotypeId = @import("../core/creature.zig").GenotypeId;
const Instruction = @import("../core/instruction.zig").Instruction;

pub fn code_from_number(label_number: u16) ?[3]u8 {
    if (label_number >= 17576) {
        return null;
    }

    var out: [3]u8 = .{ 0, 0, 0 };

    const offset: u16 = 'a';

    var remainder = label_number;
    for (0..3) |i| {
        out[2 - i] = @intCast(offset + @mod(remainder, 26));
        remainder /= 26;
    }

    return out;
}

pub fn number_from_code(code: [3]u8) u16 {
    var out: u16 = 0;

    for (code) |c| {
        out = out * 26 + (c - 97);
    }

    return out;
}

pub fn genotype_id_less_than(left: GenotypeId, right: GenotypeId) bool {
    if (left.size < right.size) {
        return true;
    } else if (left.size > right.size) {
        return false;
    }

    return number_from_code(left.code) < number_from_code(right.code);
}

pub const Genotype = struct {
    id: GenotypeId,
    genome: []Instruction,
    parent: ?GenotypeId,
    origin_time: u64,
    live_count: u16,
    births: u16,
    replications: u16,
    breeds_true: bool,
    first_replication: ?ReplicationMetrics,
};

pub const ReplicationMetrics = struct {
    instructions: u64,
    errors: u32,
    copies: u16,
};

pub const CensusEntry = struct {
    id: GenotypeId,
    live_count: u16,
};

pub const GenebankError = error{ GenotypeLabelsExhausted, OutOfMemory };

pub const Genebank = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    genotypes: std.ArrayList(Genotype),
    genome_to_genotype_idx: std.StringHashMap(u16),
    size_to_genotype_idx_list: std.AutoHashMap(u16, std.ArrayList(u16)),

    pub fn init(self: *Self, allocator: std.mem.Allocator) void {
        self.allocator = allocator;
        self.genotypes = .empty;
        self.genome_to_genotype_idx = .init(allocator);
        self.size_to_genotype_idx_list = .init(allocator);
    }

    pub fn deinit(self: *Self) void {
        for (self.genotypes.items) |record| {
            self.allocator.free(record.genome);
        }

        var size_class_lists = self.size_to_genotype_idx_list.valueIterator();
        while (size_class_lists.next()) |list| {
            list.deinit(self.allocator);
        }

        self.genotypes.deinit(self.allocator);
        self.genome_to_genotype_idx.deinit();
        self.size_to_genotype_idx_list.deinit();

        self.* = undefined;
    }

    pub fn lookup_index(self: *const Self, genotype_id: GenotypeId) ?u16 {
        const index_list = self.size_to_genotype_idx_list.get(genotype_id.size) orelse return null;
        const label_idx = number_from_code(genotype_id.code);
        if (label_idx >= index_list.items.len) {
            return null;
        }
        return index_list.items[label_idx];
    }

    pub fn record_birth(self: *Self, genome: []const Instruction, parent: ?GenotypeId, birth_time: u64) GenebankError!GenotypeId {
        var index: ?u16 = self.genome_to_genotype_idx.get(std.mem.sliceAsBytes(genome));

        if (index == null) {
            const idx_list: std.ArrayList(u16) = self.size_to_genotype_idx_list.get(@intCast(genome.len)) orelse .empty;
            const label_number: u16 = @intCast(idx_list.items.len);
            const code = code_from_number(label_number) orelse return GenebankError.GenotypeLabelsExhausted;

            const genotype_id = GenotypeId{
                .code = code,
                .size = @intCast(genome.len),
            };

            const genome_copy = self.allocator.dupe(Instruction, genome) catch return GenebankError.OutOfMemory;
            errdefer self.allocator.free(genome_copy);

            const genotype = Genotype{
                .id = genotype_id,
                .genome = genome_copy,
                .parent = parent,
                .origin_time = birth_time,
                .live_count = 0,
                .births = 0,
                .replications = 0,
                .breeds_true = false,
                .first_replication = null,
            };

            index = @as(u16, @intCast(self.genotypes.items.len));
            self.genotypes.append(self.allocator, genotype) catch return GenebankError.OutOfMemory;
            errdefer _ = self.genotypes.pop();

            const genome_bytes = std.mem.sliceAsBytes(genome_copy);
            try self.genome_to_genotype_idx.put(genome_bytes, index.?);
            errdefer _ = self.genome_to_genotype_idx.remove(genome_bytes);

            const entry = try self.size_to_genotype_idx_list.getOrPut(@intCast(genome.len));
            if (!entry.found_existing) {
                entry.value_ptr.* = .empty;
            }
            try entry.value_ptr.append(self.allocator, index.?);
        }

        const record = &self.genotypes.items[index.?];
        record.live_count += 1;
        record.births += 1;

        return record.id;
    }

    pub fn record_death(self: *Self, departed: GenotypeId) void {
        const index = self.lookup_index(departed).?;
        self.genotypes.items[index].live_count -|= 1;
    }

    pub fn record_replication(self: *Self, mother: GenotypeId, daughter: GenotypeId, metrics: ReplicationMetrics) void {
        const mother_index = self.lookup_index(mother).?;
        var mother_record = &self.genotypes.items[mother_index];
        mother_record.replications +|= 1;

        const daughter_index = self.lookup_index(daughter).?;

        if (mother_record.first_replication == null) {
            mother_record.first_replication = metrics;
        }

        if (mother_index == daughter_index) {
            mother_record.breeds_true = true;
        }
    }

    pub fn census(self: *const Self, allocator: std.mem.Allocator) GenebankError!std.ArrayList(CensusEntry) {
        var out = std.ArrayList(CensusEntry).empty;
        errdefer out.deinit(allocator);
        for (self.genotypes.items) |genotype| {
            if (genotype.live_count > 0) {
                out.append(allocator, .{
                    .id = genotype.id,
                    .live_count = genotype.live_count,
                }) catch return GenebankError.OutOfMemory;
            }
        }

        std.sort.pdq(CensusEntry, out.items, {}, struct {
            fn lessThan(_: void, lhs: CensusEntry, rhs: CensusEntry) bool {
                return genotype_id_less_than(lhs.id, rhs.id);
            }
        }.lessThan);

        return out;
    }
};

//
// AI generated unit tests.
//

test "code_from_number counts in base 26 with the last letter changing fastest" {
    const cases = [_]struct { number: u16, expected: *const [3]u8 }{
        .{ .number = 0, .expected = "aaa" },
        .{ .number = 1, .expected = "aab" },
        .{ .number = 25, .expected = "aaz" },
        // Carry into the middle letter.
        .{ .number = 26, .expected = "aba" },
        .{ .number = 675, .expected = "azz" },
        // Carry into the first letter.
        .{ .number = 676, .expected = "baa" },
        // Three different letters, so a reversed order is caught.
        .{ .number = 731, .expected = "bcd" },
        .{ .number = 17575, .expected = "zzz" },
    };

    for (cases) |case| {
        const code = code_from_number(case.number) orelse return error.UnexpectedNull;
        try testing.expectEqualStrings(case.expected, &code);
    }
}

test "code_from_number returns null when three letters cannot hold the number" {
    try testing.expectEqual(null, code_from_number(17576));
    try testing.expectEqual(null, code_from_number(std.math.maxInt(u16)));
}

test "code_from_number gives every valid number a code that decodes back to it" {
    for (0..17576) |number| {
        const code = code_from_number(@intCast(number)) orelse return error.UnexpectedNull;

        var decoded: usize = 0;
        for (code) |letter| {
            try testing.expect(std.ascii.isLower(letter));
            decoded = decoded * 26 + (letter - 'a');
        }
        try testing.expectEqual(number, decoded);
    }
}

test "number_from_code reads the code as base 26 with the last letter worth the least" {
    const cases = [_]struct { code: *const [3]u8, expected: u16 }{
        .{ .code = "aaa", .expected = 0 },
        // One letter at a time, so each place value is checked alone.
        .{ .code = "aab", .expected = 1 },
        .{ .code = "aba", .expected = 26 },
        .{ .code = "baa", .expected = 676 },
        // A digit above 1 must be multiplied by its place value.
        .{ .code = "aaz", .expected = 25 },
        .{ .code = "aza", .expected = 650 },
        .{ .code = "zaa", .expected = 16900 },
        // Three different letters, so a reversed order is caught.
        .{ .code = "bcd", .expected = 731 },
        .{ .code = "zzz", .expected = 17575 },
    };

    for (cases) |case| {
        try testing.expectEqual(case.expected, number_from_code(case.code.*));
    }
}

test "number_from_code undoes code_from_number for every valid number" {
    for (0..17576) |i| {
        const number: u16 = @intCast(i);
        const code = code_from_number(number) orelse return error.UnexpectedNull;
        try testing.expectEqual(number, number_from_code(code));
    }
}

test "genotype_id_less_than sorts the smaller size first whatever the codes are" {
    const cases = [_]struct { smaller: GenotypeId, larger: GenotypeId }{
        .{ .smaller = .{ .size = 45, .code = "aaa".* }, .larger = .{ .size = 80, .code = "aaa".* } },
        .{ .smaller = .{ .size = 45, .code = "aaa".* }, .larger = .{ .size = 80, .code = "zzz".* } },
        // The smaller size has the later code, so size must win in both directions.
        .{ .smaller = .{ .size = 79, .code = "zzz".* }, .larger = .{ .size = 80, .code = "aaa".* } },
        // Sorting the formatted text would put "10000aaa" before "9999aaa".
        .{ .smaller = .{ .size = 9999, .code = "aaa".* }, .larger = .{ .size = 10000, .code = "aaa".* } },
    };

    for (cases) |case| {
        try testing.expect(genotype_id_less_than(case.smaller, case.larger));
        try testing.expect(!genotype_id_less_than(case.larger, case.smaller));
    }
}

test "genotype_id_less_than sorts equal sizes by code" {
    // In order, with the deciding letter in a different position each time.
    const codes = [_]*const [3]u8{ "aaa", "aab", "aaz", "aba", "azz", "baa", "zzz" };

    for (codes, 0..) |left_code, i| {
        for (codes, 0..) |right_code, j| {
            const left: GenotypeId = .{ .size = 80, .code = left_code.* };
            const right: GenotypeId = .{ .size = 80, .code = right_code.* };
            // When i == j the IDs are equal, and neither sorts before the other.
            try testing.expectEqual(i < j, genotype_id_less_than(left, right));
        }
    }
}

test "init gives an empty genebank" {
    var genebank: Genebank = undefined;
    genebank.init(testing.allocator);
    defer genebank.deinit();

    try testing.expectEqual(0, genebank.genotypes.items.len);
    try testing.expectEqual(0, genebank.genome_to_genotype_idx.count());
    try testing.expectEqual(0, genebank.size_to_genotype_idx_list.count());
}

test "init and deinit of an empty genebank need no memory" {
    // This allocator fails every request. `init` returns void, so it has no way to
    // report that, and should leave allocating to the first birth.
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });

    var genebank: Genebank = undefined;
    genebank.init(failing.allocator());
    genebank.deinit();

    try testing.expect(!failing.has_induced_failure);
}

// The next two tests fill the collections by hand, so they do not need `record_birth`.
// `testing.allocator` fails a test that leaks memory, and panics on a double free.

test "deinit frees the genome owned by each record" {
    const allocator = testing.allocator;

    var genebank: Genebank = undefined;
    genebank.init(allocator);

    // Two records, so freeing only the first or last one is caught.
    for ([_]u16{ 2, 3 }, 0..) |size, index| {
        const genome = try allocator.alloc(Instruction, size);
        @memset(genome, .nop_0);

        try genebank.genotypes.append(allocator, .{
            .id = .{ .size = size, .code = "aaa".* },
            .genome = genome,
            .parent = null,
            .origin_time = 0,
            .live_count = 1,
            .births = 1,
            .replications = 0,
            .breeds_true = false,
            .first_replication = null,
        });
        // The key borrows the record's genome, so `deinit` must not free it twice.
        try genebank.genome_to_genotype_idx.put(std.mem.sliceAsBytes(genome), @intCast(index));
    }

    genebank.deinit();
}

test "deinit frees the list owned by each size class" {
    const allocator = testing.allocator;

    var genebank: Genebank = undefined;
    genebank.init(allocator);

    for ([_]u16{ 2, 3 }, 0..) |size, index| {
        try genebank.size_to_genotype_idx_list.put(size, .empty);
        try genebank.size_to_genotype_idx_list.getPtr(size).?.append(allocator, @intCast(index));
    }

    genebank.deinit();
}

fn genome_from_index(index: usize) [3]Instruction {
    return .{
        @enumFromInt(@as(u8, @intCast(index % 32))),
        @enumFromInt(@as(u8, @intCast((index / 32) % 32))),
        @enumFromInt(@as(u8, @intCast((index / 1024) % 32))),
    };
}

test "record_birth stores a new genome with initial counts and metadata" {
    var genebank: Genebank = undefined;
    genebank.init(testing.allocator);
    defer genebank.deinit();

    const genome = [_]Instruction{ .nop_0, .nop_1, .inc_a };
    const parent = GenotypeId{ .size = 80, .code = "aaa".* };

    const id = try genebank.record_birth(&genome, parent, 42);

    const expected_id = GenotypeId{ .size = 3, .code = "aaa".* };
    try testing.expectEqual(expected_id, id);
    try testing.expectEqual(1, genebank.genotypes.items.len);
    try testing.expectEqual(1, genebank.genome_to_genotype_idx.count());

    const record = genebank.genotypes.items[0];
    try testing.expectEqual(expected_id, record.id);
    try testing.expectEqualSlices(Instruction, &genome, record.genome);
    try testing.expectEqual(@as(?GenotypeId, parent), record.parent);
    try testing.expectEqual(42, record.origin_time);
    try testing.expectEqual(1, record.live_count);
    try testing.expectEqual(1, record.births);
    try testing.expectEqual(0, record.replications);
    try testing.expect(!record.breeds_true);
    try testing.expectEqual(null, record.first_replication);

    try testing.expectEqual(@as(?u16, 0), genebank.genome_to_genotype_idx.get(std.mem.sliceAsBytes(&genome)));
    const size_list = genebank.size_to_genotype_idx_list.get(3) orelse return error.UnexpectedNull;
    try testing.expectEqualSlices(u16, &.{0}, size_list.items);
}

test "record_birth deduplicates an identical genome and counts each birth" {
    var genebank: Genebank = undefined;
    genebank.init(testing.allocator);
    defer genebank.deinit();

    const genome = [_]Instruction{ .zero, .or1, .shl };

    const first_id = try genebank.record_birth(&genome, null, 10);
    const second_id = try genebank.record_birth(&genome, null, 20);

    try testing.expectEqual(first_id, second_id);
    try testing.expectEqual(1, genebank.genotypes.items.len);
    try testing.expectEqual(1, genebank.genome_to_genotype_idx.count());

    const size_list = genebank.size_to_genotype_idx_list.get(3) orelse return error.UnexpectedNull;
    try testing.expectEqualSlices(u16, &.{0}, size_list.items);

    const record = genebank.genotypes.items[0];
    try testing.expectEqual(2, record.live_count);
    try testing.expectEqual(2, record.births);
    try testing.expectEqual(0, record.replications);
    try testing.expect(!record.breeds_true);
    try testing.expectEqual(null, record.first_replication);
}

test "record_birth keeps the first parent and origin time on repeat births" {
    var genebank: Genebank = undefined;
    genebank.init(testing.allocator);
    defer genebank.deinit();

    const first_parent = GenotypeId{ .size = 80, .code = "aaa".* };
    const second_parent = GenotypeId{ .size = 79, .code = "aab".* };

    // Null first parent must stay null when a later birth has a parent.
    const inoculated = [_]Instruction{ .nop_0, .nop_1 };
    _ = try genebank.record_birth(&inoculated, null, 0);
    _ = try genebank.record_birth(&inoculated, first_parent, 500);

    try testing.expectEqual(null, genebank.genotypes.items[0].parent);
    try testing.expectEqual(0, genebank.genotypes.items[0].origin_time);
    try testing.expectEqual(2, genebank.genotypes.items[0].live_count);
    try testing.expectEqual(2, genebank.genotypes.items[0].births);

    // Non-null first parent must not be overwritten by a different later parent.
    const mutant = [_]Instruction{ .nop_1, .nop_0 };
    _ = try genebank.record_birth(&mutant, first_parent, 123);
    _ = try genebank.record_birth(&mutant, second_parent, 999);

    try testing.expectEqual(@as(?GenotypeId, first_parent), genebank.genotypes.items[1].parent);
    try testing.expectEqual(123, genebank.genotypes.items[1].origin_time);
    try testing.expectEqual(2, genebank.genotypes.items[1].live_count);
    try testing.expectEqual(2, genebank.genotypes.items[1].births);
}

test "record_birth assigns sequential codes within each size class independently" {
    var genebank: Genebank = undefined;
    genebank.init(testing.allocator);
    defer genebank.deinit();

    const g3_a = [_]Instruction{ .nop_0, .nop_1, .inc_a };
    const g3_b = [_]Instruction{ .nop_0, .nop_1, .inc_b };
    const g4_a = [_]Instruction{ .nop_0, .nop_1, .inc_a, .inc_b };
    const g2_a = [_]Instruction{ .nop_0, .nop_1 };
    const g3_c = [_]Instruction{ .nop_0, .nop_1, .inc_c };

    try testing.expectEqual(GenotypeId{ .size = 3, .code = "aaa".* }, try genebank.record_birth(&g3_a, null, 1));
    try testing.expectEqual(GenotypeId{ .size = 3, .code = "aab".* }, try genebank.record_birth(&g3_b, null, 2));
    try testing.expectEqual(GenotypeId{ .size = 4, .code = "aaa".* }, try genebank.record_birth(&g4_a, null, 3));
    try testing.expectEqual(GenotypeId{ .size = 2, .code = "aaa".* }, try genebank.record_birth(&g2_a, null, 4));
    try testing.expectEqual(GenotypeId{ .size = 3, .code = "aac".* }, try genebank.record_birth(&g3_c, null, 5));

    try testing.expectEqual(5, genebank.genotypes.items.len);
    try testing.expectEqualSlices(u16, &.{ 0, 1, 4 }, genebank.size_to_genotype_idx_list.get(3).?.items);
    try testing.expectEqualSlices(u16, &.{2}, genebank.size_to_genotype_idx_list.get(4).?.items);
    try testing.expectEqualSlices(u16, &.{3}, genebank.size_to_genotype_idx_list.get(2).?.items);
}

test "record_birth copies the genome so caller buffer changes do not affect it" {
    var genebank: Genebank = undefined;
    genebank.init(testing.allocator);
    defer genebank.deinit();

    var caller_buf = [_]Instruction{ .nop_0, .nop_1, .inc_a };
    const original = caller_buf;

    const first_id = try genebank.record_birth(&caller_buf, null, 1);
    try testing.expectEqual(GenotypeId{ .size = 3, .code = "aaa".* }, first_id);

    // Overwrite the caller's buffer after the call.
    caller_buf[1] = .dec_c;

    // The stored genome must be unchanged.
    try testing.expectEqualSlices(Instruction, &original, genebank.genotypes.items[0].genome);

    // Looking up the original sequence must still match the first record (proving the
    // map key points to the genebank's owned copy, not `caller_buf`).
    const repeat_id = try genebank.record_birth(&original, null, 2);
    try testing.expectEqual(first_id, repeat_id);
    try testing.expectEqual(1, genebank.genotypes.items.len);
    try testing.expectEqual(2, genebank.genotypes.items[0].live_count);
    try testing.expectEqual(2, genebank.genotypes.items[0].births);

    // The mutated buffer is now a distinct genome.
    const second_id = try genebank.record_birth(&caller_buf, null, 3);
    try testing.expectEqual(GenotypeId{ .size = 3, .code = "aab".* }, second_id);
    try testing.expectEqual(2, genebank.genotypes.items.len);
}

test "record_birth still finds earlier records after collections grow" {
    var genebank: Genebank = undefined;
    genebank.init(testing.allocator);
    defer genebank.deinit();

    const count = 200;
    var expected_ids: [count]GenotypeId = undefined;

    for (0..count) |i| {
        const genome = genome_from_index(i);
        expected_ids[i] = try genebank.record_birth(&genome, null, i);
    }

    try testing.expectEqual(count, genebank.genotypes.items.len);

    // Re-record genomes from the start, middle, and end after multiple reallocations.
    for ([_]usize{ 0, count / 2, count - 1 }) |i| {
        const genome = genome_from_index(i);
        const id = try genebank.record_birth(&genome, null, count + i);
        try testing.expectEqual(expected_ids[i], id);
        try testing.expectEqual(2, genebank.genotypes.items[i].live_count);
        try testing.expectEqual(2, genebank.genotypes.items[i].births);
    }

    try testing.expectEqual(count, genebank.genotypes.items.len);
    try testing.expectEqual(1, genebank.genotypes.items[1].live_count);
    try testing.expectEqual(1, genebank.genotypes.items[1].births);
}

test "record_birth rejects new genomes once a size class exhausts 17576 labels" {
    var genebank: Genebank = undefined;
    genebank.init(testing.allocator);
    defer genebank.deinit();

    const max_labels = 17576;

    for (0..max_labels) |i| {
        const genome = genome_from_index(i);
        const id = try genebank.record_birth(&genome, null, i);
        if (i == 0) {
            try testing.expectEqual(GenotypeId{ .size = 3, .code = "aaa".* }, id);
        } else if (i == max_labels - 1) {
            try testing.expectEqual(GenotypeId{ .size = 3, .code = "zzz".* }, id);
        }
    }

    // One more distinct genome of the full size class must fail and change nothing.
    const overflow_genome = genome_from_index(max_labels);
    try testing.expectError(
        GenebankError.GenotypeLabelsExhausted,
        genebank.record_birth(&overflow_genome, null, max_labels),
    );
    try testing.expectEqual(max_labels, genebank.genotypes.items.len);
    try testing.expectEqual(max_labels, genebank.genome_to_genotype_idx.count());
    try testing.expectEqual(max_labels, genebank.size_to_genotype_idx_list.get(3).?.items.len);

    // A known genome of the full size class still succeeds.
    const known_genome = genome_from_index(0);
    const repeat_id = try genebank.record_birth(&known_genome, null, max_labels + 1);
    try testing.expectEqual(GenotypeId{ .size = 3, .code = "aaa".* }, repeat_id);
    try testing.expectEqual(2, genebank.genotypes.items[0].live_count);
    try testing.expectEqual(2, genebank.genotypes.items[0].births);

    // A new genome of a different size class still succeeds.
    const other_size = [_]Instruction{ .nop_0, .nop_1 };
    const other_id = try genebank.record_birth(&other_size, null, max_labels + 2);
    try testing.expectEqual(GenotypeId{ .size = 2, .code = "aaa".* }, other_id);
    try testing.expectEqual(max_labels + 1, genebank.genotypes.items.len);
}

test "record_birth leaks nothing on any allocation failure" {
    const scenario = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var genebank: Genebank = undefined;
            genebank.init(allocator);
            defer genebank.deinit();

            const first = genome_from_index(0);
            const first_id = try genebank.record_birth(&first, null, 1);
            // Repeat birth (no new record).
            _ = try genebank.record_birth(&first, first_id, 2);

            // More genomes of the same size to exercise list and map growth.
            for (1..10) |i| {
                const g = genome_from_index(i);
                _ = try genebank.record_birth(&g, first_id, 2 + i);
            }

            // A second size class.
            const other = [_]Instruction{ .nop_0, .nop_1, .inc_a, .inc_b };
            _ = try genebank.record_birth(&other, first_id, 20);
        }
    }.run;

    try testing.checkAllAllocationFailures(testing.allocator, scenario, .{});
}

test "record_birth leaves state consistent after an allocation failure" {
    const existing = [_]Instruction{ .nop_0, .nop_1 };
    const candidate = [_]Instruction{ .inc_a, .inc_b, .inc_c };

    // Case 1: fail at each allocation point of the very first birth (covers dupe,
    // genotypes append, both hash maps, and the new size list).
    {
        var failures_tested: usize = 0;
        var fail_index: usize = 0;
        while (true) : (fail_index += 1) {
            var failing = testing.FailingAllocator.init(testing.allocator, .{
                .fail_index = fail_index,
            });
            var genebank: Genebank = undefined;
            genebank.init(failing.allocator());
            defer genebank.deinit();

            if (genebank.record_birth(&candidate, null, 10)) |id| {
                try testing.expectEqual(GenotypeId{ .size = 3, .code = "aaa".* }, id);
                break;
            } else |err| {
                try testing.expectEqual(GenebankError.OutOfMemory, err);
                failures_tested += 1;

                try testing.expectEqual(0, genebank.genotypes.items.len);
                try testing.expectEqual(0, genebank.genome_to_genotype_idx.count());
                if (genebank.size_to_genotype_idx_list.get(3)) |list| {
                    try testing.expectEqual(0, list.items.len);
                }

                // Once memory is available again, retrying must still receive `aaa`.
                failing.fail_index = std.math.maxInt(usize);
                const retry_id = try genebank.record_birth(&candidate, null, 10);
                try testing.expectEqual(GenotypeId{ .size = 3, .code = "aaa".* }, retry_id);
                try testing.expectEqual(1, genebank.genotypes.items.len);
            }
        }
        try testing.expect(failures_tested >= 4);
    }

    // Case 2: fail during a later birth while an earlier record already exists.
    {
        var failures_tested: usize = 0;
        var fail_offset: usize = 0;
        while (true) : (fail_offset += 1) {
            var failing = testing.FailingAllocator.init(testing.allocator, .{});
            var genebank: Genebank = undefined;
            genebank.init(failing.allocator());
            defer genebank.deinit();

            const existing_id = try genebank.record_birth(&existing, null, 5);
            failing.fail_index = failing.alloc_index + fail_offset;

            if (genebank.record_birth(&candidate, existing_id, 20)) |id| {
                try testing.expectEqual(GenotypeId{ .size = 3, .code = "aaa".* }, id);
                break;
            } else |err| {
                try testing.expectEqual(GenebankError.OutOfMemory, err);
                failures_tested += 1;

                // Prior state must be untouched and still usable without allocating.
                try testing.expectEqual(1, genebank.genotypes.items.len);
                try testing.expectEqual(1, genebank.genome_to_genotype_idx.count());
                try testing.expectEqual(null, genebank.genome_to_genotype_idx.get(std.mem.sliceAsBytes(&candidate)));
                try testing.expectEqual(1, genebank.genotypes.items[0].live_count);
                try testing.expectEqual(1, genebank.genotypes.items[0].births);

                const repeat_id = try genebank.record_birth(&existing, existing_id, 25);
                try testing.expectEqual(existing_id, repeat_id);
                try testing.expectEqual(2, genebank.genotypes.items[0].live_count);
                try testing.expectEqual(2, genebank.genotypes.items[0].births);

                // Retrying the failed birth after lifting the failure gets the first label.
                failing.fail_index = std.math.maxInt(usize);
                const retry_id = try genebank.record_birth(&candidate, existing_id, 30);
                try testing.expectEqual(GenotypeId{ .size = 3, .code = "aaa".* }, retry_id);
                try testing.expectEqual(2, genebank.genotypes.items.len);
            }
        }
        try testing.expect(failures_tested > 0);
    }
}

test "lookup_index finds registered genotypes and returns null for unknown IDs" {
    var genebank: Genebank = undefined;
    genebank.init(testing.allocator);
    defer genebank.deinit();

    // Empty genebank has no IDs.
    try testing.expectEqual(null, genebank.lookup_index(.{ .size = 3, .code = "aaa".* }));

    const g3_a = [_]Instruction{ .nop_0, .nop_1, .inc_a };
    const g3_b = [_]Instruction{ .nop_0, .nop_1, .inc_b };
    const g4_a = [_]Instruction{ .nop_0, .nop_1, .inc_a, .inc_b };
    const g3_c = [_]Instruction{ .nop_0, .nop_1, .inc_c };

    const id3_a = try genebank.record_birth(&g3_a, null, 1);
    const id3_b = try genebank.record_birth(&g3_b, null, 2);
    const id4_a = try genebank.record_birth(&g4_a, null, 3);
    const id3_c = try genebank.record_birth(&g3_c, null, 4);

    try testing.expectEqual(@as(?u16, 0), genebank.lookup_index(id3_a));
    try testing.expectEqual(@as(?u16, 1), genebank.lookup_index(id3_b));
    try testing.expectEqual(@as(?u16, 2), genebank.lookup_index(id4_a));
    try testing.expectEqual(@as(?u16, 3), genebank.lookup_index(id3_c));

    // Unknown size class.
    try testing.expectEqual(null, genebank.lookup_index(.{ .size = 5, .code = "aaa".* }));
    // Unknown codes within existing size classes must return null instead of panicking.
    try testing.expectEqual(null, genebank.lookup_index(.{ .size = 3, .code = "aad".* }));
    try testing.expectEqual(null, genebank.lookup_index(.{ .size = 3, .code = "zzz".* }));
    try testing.expectEqual(null, genebank.lookup_index(.{ .size = 4, .code = "aab".* }));
}

test "record_death decrements live_count without altering births or other records" {
    var genebank: Genebank = undefined;
    genebank.init(testing.allocator);
    defer genebank.deinit();

    const g3_a = [_]Instruction{ .nop_0, .nop_1, .inc_a };
    const g3_b = [_]Instruction{ .nop_0, .nop_1, .inc_b };
    const g4_a = [_]Instruction{ .nop_0, .nop_1, .inc_a, .inc_b };
    const parent = GenotypeId{ .size = 80, .code = "aaa".* };

    const id3_a = try genebank.record_birth(&g3_a, parent, 10);
    _ = try genebank.record_birth(&g3_a, parent, 20);
    const id3_b = try genebank.record_birth(&g3_b, id3_a, 30);
    const id4_a = try genebank.record_birth(&g4_a, id3_a, 40);

    genebank.record_death(id3_a);

    const record_a = genebank.genotypes.items[genebank.lookup_index(id3_a).?];
    try testing.expectEqual(id3_a, record_a.id);
    try testing.expectEqualSlices(Instruction, &g3_a, record_a.genome);
    try testing.expectEqual(@as(?GenotypeId, parent), record_a.parent);
    try testing.expectEqual(10, record_a.origin_time);
    try testing.expectEqual(1, record_a.live_count);
    try testing.expectEqual(2, record_a.births);
    try testing.expectEqual(0, record_a.replications);
    try testing.expect(!record_a.breeds_true);
    try testing.expectEqual(null, record_a.first_replication);

    // Other records in the same and different size classes are untouched.
    const record_b = genebank.genotypes.items[genebank.lookup_index(id3_b).?];
    try testing.expectEqual(1, record_b.live_count);
    try testing.expectEqual(1, record_b.births);

    const record_c = genebank.genotypes.items[genebank.lookup_index(id4_a).?];
    try testing.expectEqual(1, record_c.live_count);
    try testing.expectEqual(1, record_c.births);
}

test "record_death keeps extinct records so rebirth reuses the same name" {
    var genebank: Genebank = undefined;
    genebank.init(testing.allocator);
    defer genebank.deinit();

    const genome = [_]Instruction{ .zero, .or1, .shl };
    const other = [_]Instruction{ .zero, .or1, .inc_a };
    const first_parent = GenotypeId{ .size = 80, .code = "aaa".* };
    const later_parent = GenotypeId{ .size = 79, .code = "aab".* };

    const first_id = try genebank.record_birth(&genome, first_parent, 100);
    genebank.record_death(first_id);

    // Extinct record remains stored and indexed.
    try testing.expectEqual(1, genebank.genotypes.items.len);
    try testing.expectEqual(@as(?u16, 0), genebank.lookup_index(first_id));
    try testing.expectEqual(0, genebank.genotypes.items[0].live_count);
    try testing.expectEqual(1, genebank.genotypes.items[0].births);

    // A distinct genome of the same size gets the next label, not the extinct one.
    const other_id = try genebank.record_birth(&other, first_parent, 150);
    try testing.expectEqual(GenotypeId{ .size = 3, .code = "aab".* }, other_id);

    // Rebirth of the extinct genome reuses its name and keeps its original metadata.
    const rebirth_id = try genebank.record_birth(&genome, later_parent, 200);
    try testing.expectEqual(first_id, rebirth_id);
    try testing.expectEqual(2, genebank.genotypes.items.len);
    try testing.expectEqual(1, genebank.genotypes.items[0].live_count);
    try testing.expectEqual(2, genebank.genotypes.items[0].births);
    try testing.expectEqual(@as(?GenotypeId, first_parent), genebank.genotypes.items[0].parent);
    try testing.expectEqual(100, genebank.genotypes.items[0].origin_time);
}

test "record_death saturates live_count at zero when already extinct" {
    var genebank: Genebank = undefined;
    genebank.init(testing.allocator);
    defer genebank.deinit();

    const genome = [_]Instruction{ .nop_0, .nop_1, .inc_a };
    const id = try genebank.record_birth(&genome, null, 5);

    genebank.record_death(id);
    try testing.expectEqual(0, genebank.genotypes.items[0].live_count);

    // Extra deaths clamp at zero rather than underflowing.
    genebank.record_death(id);
    try testing.expectEqual(0, genebank.genotypes.items[0].live_count);
    try testing.expectEqual(1, genebank.genotypes.items[0].births);

    // A later rebirth still increments cleanly from zero.
    const rebirth_id = try genebank.record_birth(&genome, null, 15);
    try testing.expectEqual(id, rebirth_id);
    try testing.expectEqual(1, genebank.genotypes.items[0].live_count);
    try testing.expectEqual(2, genebank.genotypes.items[0].births);
}

test "record_replication updates mother record for an identical daughter" {
    var genebank: Genebank = undefined;
    genebank.init(testing.allocator);
    defer genebank.deinit();

    const g_mother = [_]Instruction{ .nop_0, .nop_1, .inc_a };
    const g_other = [_]Instruction{ .nop_0, .nop_1, .inc_b };
    const parent = GenotypeId{ .size = 80, .code = "aaa".* };

    const mother_id = try genebank.record_birth(&g_mother, parent, 10);
    const other_id = try genebank.record_birth(&g_other, parent, 20);
    const daughter_id = try genebank.record_birth(&g_mother, mother_id, 30);

    const metrics = ReplicationMetrics{
        .instructions = 839,
        .errors = 2,
        .copies = 80,
    };
    genebank.record_replication(mother_id, daughter_id, metrics);

    const mother_record = genebank.genotypes.items[genebank.lookup_index(mother_id).?];
    try testing.expectEqual(mother_id, mother_record.id);
    try testing.expectEqualSlices(Instruction, &g_mother, mother_record.genome);
    try testing.expectEqual(@as(?GenotypeId, parent), mother_record.parent);
    try testing.expectEqual(10, mother_record.origin_time);
    try testing.expectEqual(2, mother_record.live_count);
    try testing.expectEqual(2, mother_record.births);
    try testing.expectEqual(1, mother_record.replications);
    try testing.expect(mother_record.breeds_true);
    try testing.expectEqual(@as(?ReplicationMetrics, metrics), mother_record.first_replication);

    // Unrelated genotypes are untouched.
    const other_record = genebank.genotypes.items[genebank.lookup_index(other_id).?];
    try testing.expectEqual(1, other_record.live_count);
    try testing.expectEqual(1, other_record.births);
    try testing.expectEqual(0, other_record.replications);
    try testing.expect(!other_record.breeds_true);
    try testing.expectEqual(null, other_record.first_replication);
}

test "record_replication updates only the mother when the daughter is mutated" {
    var genebank: Genebank = undefined;
    genebank.init(testing.allocator);
    defer genebank.deinit();

    const g_mother = [_]Instruction{ .nop_0, .nop_1, .inc_a };
    const g_same_size = [_]Instruction{ .nop_0, .nop_1, .inc_b };
    const g_other_size = [_]Instruction{ .nop_0, .nop_1, .inc_a, .inc_b };

    const mother_id = try genebank.record_birth(&g_mother, null, 10);
    const same_size_id = try genebank.record_birth(&g_same_size, mother_id, 20);
    const other_size_id = try genebank.record_birth(&g_other_size, mother_id, 30);

    const first_metrics = ReplicationMetrics{
        .instructions = 500,
        .errors = 1,
        .copies = 3,
    };
    const second_metrics = ReplicationMetrics{
        .instructions = 600,
        .errors = 4,
        .copies = 4,
    };

    genebank.record_replication(mother_id, same_size_id, first_metrics);

    const mother_after_first = genebank.genotypes.items[genebank.lookup_index(mother_id).?];
    try testing.expectEqual(1, mother_after_first.replications);
    try testing.expect(!mother_after_first.breeds_true);
    try testing.expectEqual(@as(?ReplicationMetrics, first_metrics), mother_after_first.first_replication);

    const same_size_record = genebank.genotypes.items[genebank.lookup_index(same_size_id).?];
    try testing.expectEqual(1, same_size_record.live_count);
    try testing.expectEqual(1, same_size_record.births);
    try testing.expectEqual(0, same_size_record.replications);
    try testing.expect(!same_size_record.breeds_true);
    try testing.expectEqual(null, same_size_record.first_replication);

    genebank.record_replication(mother_id, other_size_id, second_metrics);

    const mother_after_second = genebank.genotypes.items[genebank.lookup_index(mother_id).?];
    try testing.expectEqual(2, mother_after_second.replications);
    try testing.expect(!mother_after_second.breeds_true);
    try testing.expectEqual(@as(?ReplicationMetrics, first_metrics), mother_after_second.first_replication);

    const other_size_record = genebank.genotypes.items[genebank.lookup_index(other_size_id).?];
    try testing.expectEqual(1, other_size_record.live_count);
    try testing.expectEqual(1, other_size_record.births);
    try testing.expectEqual(0, other_size_record.replications);
    try testing.expect(!other_size_record.breeds_true);
    try testing.expectEqual(null, other_size_record.first_replication);
}

test "record_replication keeps first_replication metrics across later replications" {
    var genebank: Genebank = undefined;
    genebank.init(testing.allocator);
    defer genebank.deinit();

    const genome = [_]Instruction{ .zero, .or1, .shl };
    const id = try genebank.record_birth(&genome, null, 0);

    const first_metrics = ReplicationMetrics{
        .instructions = 100,
        .errors = 0,
        .copies = 3,
    };
    const second_metrics = ReplicationMetrics{
        .instructions = 250,
        .errors = 5,
        .copies = 6,
    };
    const third_metrics = ReplicationMetrics{
        .instructions = 400,
        .errors = 9,
        .copies = 9,
    };

    genebank.record_replication(id, id, first_metrics);
    genebank.record_replication(id, id, second_metrics);
    genebank.record_replication(id, id, third_metrics);

    const record = genebank.genotypes.items[genebank.lookup_index(id).?];
    try testing.expectEqual(3, record.replications);
    try testing.expect(record.breeds_true);
    try testing.expectEqual(@as(?ReplicationMetrics, first_metrics), record.first_replication);
}

test "record_replication sets breeds_true on an identical daughter and never clears it" {
    var genebank: Genebank = undefined;
    genebank.init(testing.allocator);
    defer genebank.deinit();

    const g_mother = [_]Instruction{ .nop_0, .nop_1, .inc_a };
    const g_mutant = [_]Instruction{ .nop_0, .nop_1, .dec_c };

    const mother_id = try genebank.record_birth(&g_mother, null, 1);
    const mutant_id = try genebank.record_birth(&g_mutant, mother_id, 2);

    const m1 = ReplicationMetrics{ .instructions = 111, .errors = 1, .copies = 3 };
    const m2 = ReplicationMetrics{ .instructions = 222, .errors = 0, .copies = 3 };
    const m3 = ReplicationMetrics{ .instructions = 333, .errors = 2, .copies = 3 };

    // First offspring is mutated: records first_replication, but does not breed true.
    genebank.record_replication(mother_id, mutant_id, m1);
    {
        const record = genebank.genotypes.items[genebank.lookup_index(mother_id).?];
        try testing.expectEqual(1, record.replications);
        try testing.expect(!record.breeds_true);
        try testing.expectEqual(@as(?ReplicationMetrics, m1), record.first_replication);
    }

    // Second offspring is identical: sets breeds_true, keeps first replication's metrics.
    genebank.record_replication(mother_id, mother_id, m2);
    {
        const record = genebank.genotypes.items[genebank.lookup_index(mother_id).?];
        try testing.expectEqual(2, record.replications);
        try testing.expect(record.breeds_true);
        try testing.expectEqual(@as(?ReplicationMetrics, m1), record.first_replication);
    }

    // Third offspring is mutated again: breeds_true remains true.
    genebank.record_replication(mother_id, mutant_id, m3);
    {
        const record = genebank.genotypes.items[genebank.lookup_index(mother_id).?];
        try testing.expectEqual(3, record.replications);
        try testing.expect(record.breeds_true);
        try testing.expectEqual(@as(?ReplicationMetrics, m1), record.first_replication);
    }

    // The mutated daughter's record was never modified by the mother's replications.
    const mutant_record = genebank.genotypes.items[genebank.lookup_index(mutant_id).?];
    try testing.expectEqual(0, mutant_record.replications);
    try testing.expect(!mutant_record.breeds_true);
    try testing.expectEqual(null, mutant_record.first_replication);
}

test "census returns an empty list for an empty genebank" {
    var genebank: Genebank = undefined;
    genebank.init(testing.allocator);
    defer genebank.deinit();

    var entries = try genebank.census(testing.allocator);
    defer entries.deinit(testing.allocator);

    try testing.expectEqual(0, entries.items.len);
}

test "census omits extinct genotypes and includes reborn ones" {
    var genebank: Genebank = undefined;
    genebank.init(testing.allocator);
    defer genebank.deinit();

    const g_a = [_]Instruction{ .nop_0, .nop_1, .inc_a };
    const g_b = [_]Instruction{ .nop_0, .nop_1, .inc_b };
    const g_c = [_]Instruction{ .nop_0, .nop_1, .inc_c };

    const id_a = try genebank.record_birth(&g_a, null, 1);
    _ = try genebank.record_birth(&g_a, id_a, 2);
    const id_b = try genebank.record_birth(&g_b, id_a, 3);
    const id_c = try genebank.record_birth(&g_c, id_a, 4);

    // Make id_b extinct and kill then rebirth id_c.
    genebank.record_death(id_b);
    genebank.record_death(id_c);
    _ = try genebank.record_birth(&g_c, id_a, 5);

    {
        var entries = try genebank.census(testing.allocator);
        defer entries.deinit(testing.allocator);

        const expected = [_]CensusEntry{
            .{ .id = id_a, .live_count = 2 },
            .{ .id = id_c, .live_count = 1 },
        };
        try testing.expectEqualSlices(CensusEntry, &expected, entries.items);
    }

    // Once every remaining creature dies, the census is empty.
    genebank.record_death(id_a);
    genebank.record_death(id_a);
    genebank.record_death(id_c);

    {
        var entries = try genebank.census(testing.allocator);
        defer entries.deinit(testing.allocator);

        try testing.expectEqual(0, entries.items.len);
    }
}

test "census sorts entries by genotype_id_less_than regardless of birth order" {
    var genebank: Genebank = undefined;
    genebank.init(testing.allocator);
    defer genebank.deinit();

    const g_10000: [10000]Instruction = @splat(.nop_0);
    const g_9999: [9999]Instruction = @splat(.nop_0);
    const g4_a = [_]Instruction{ .nop_0, .nop_1, .inc_a, .inc_b };
    const g3_a = [_]Instruction{ .nop_0, .nop_1, .inc_a };
    const g3_b = [_]Instruction{ .nop_0, .nop_1, .inc_b };
    const g2_a = [_]Instruction{ .nop_0, .nop_1 };
    const g2_b = [_]Instruction{ .nop_1, .nop_0 };

    // Register sizes and codes out of sorted order.
    const id_10000 = try genebank.record_birth(&g_10000, null, 1);
    const id4_a = try genebank.record_birth(&g4_a, null, 2);
    const id3_a = try genebank.record_birth(&g3_a, null, 3);
    const id_9999 = try genebank.record_birth(&g_9999, null, 4);
    const id2_a = try genebank.record_birth(&g2_a, null, 5);
    const id3_b = try genebank.record_birth(&g3_b, null, 6);
    const id2_b = try genebank.record_birth(&g2_b, null, 7);
    _ = try genebank.record_birth(&g2_b, id2_b, 8);
    _ = try genebank.record_birth(&g4_a, id4_a, 9);

    var entries = try genebank.census(testing.allocator);
    defer entries.deinit(testing.allocator);

    const expected = [_]CensusEntry{
        .{ .id = id2_a, .live_count = 1 },
        .{ .id = id2_b, .live_count = 2 },
        .{ .id = id3_a, .live_count = 1 },
        .{ .id = id3_b, .live_count = 1 },
        .{ .id = id4_a, .live_count = 2 },
        .{ .id = id_9999, .live_count = 1 },
        .{ .id = id_10000, .live_count = 1 },
    };
    try testing.expectEqualSlices(CensusEntry, &expected, entries.items);
}

test "census matches a sequence of births, replications, and deaths" {
    var genebank: Genebank = undefined;
    genebank.init(testing.allocator);
    defer genebank.deinit();

    const ancestor = [_]Instruction{ .nop_0, .nop_1, .inc_a, .divide };
    const mutant_same_size = [_]Instruction{ .nop_0, .nop_1, .inc_b, .divide };
    const parasite = [_]Instruction{ .nop_0, .nop_1 };

    const ancestor_id = try genebank.record_birth(&ancestor, null, 0);

    // Ancestor replicates faithfully twice.
    const daughter1 = try genebank.record_birth(&ancestor, ancestor_id, 100);
    genebank.record_replication(ancestor_id, daughter1, .{ .instructions = 100, .errors = 0, .copies = 4 });
    const daughter2 = try genebank.record_birth(&ancestor, ancestor_id, 200);
    genebank.record_replication(ancestor_id, daughter2, .{ .instructions = 100, .errors = 0, .copies = 4 });

    // Ancestor produces a same-size mutant and a smaller parasite.
    const mutant_id = try genebank.record_birth(&mutant_same_size, ancestor_id, 300);
    genebank.record_replication(ancestor_id, mutant_id, .{ .instructions = 105, .errors = 1, .copies = 4 });
    const parasite_id = try genebank.record_birth(&parasite, ancestor_id, 400);
    genebank.record_replication(ancestor_id, parasite_id, .{ .instructions = 90, .errors = 2, .copies = 2 });

    // Parasite reproduces once, mutant dies out, and one ancestor dies.
    const parasite_child = try genebank.record_birth(&parasite, parasite_id, 500);
    genebank.record_replication(parasite_id, parasite_child, .{ .instructions = 50, .errors = 0, .copies = 2 });
    genebank.record_death(mutant_id);
    genebank.record_death(ancestor_id);

    const expected = [_]CensusEntry{
        .{ .id = parasite_id, .live_count = 2 },
        .{ .id = ancestor_id, .live_count = 2 },
    };

    // Calling census twice gives the same sorted result without mutating state.
    for (0..2) |_| {
        var entries = try genebank.census(testing.allocator);
        defer entries.deinit(testing.allocator);

        try testing.expectEqualSlices(CensusEntry, &expected, entries.items);
    }
}

test "census leaks nothing on any allocation failure" {
    var genebank: Genebank = undefined;
    genebank.init(testing.allocator);
    defer genebank.deinit();

    // Populate enough living genotypes to force multiple ArrayList growths,
    // plus a couple of extinct ones that should be skipped.
    for (0..22) |i| {
        const g = genome_from_index(i);
        const id = try genebank.record_birth(&g, null, i);
        if (i == 3 or i == 15) {
            genebank.record_death(id);
        }
    }

    const scenario = struct {
        fn run(allocator: std.mem.Allocator, gb: *const Genebank) !void {
            var entries = try gb.census(allocator);
            defer entries.deinit(allocator);
            try testing.expectEqual(20, entries.items.len);
        }
    }.run;

    try testing.checkAllAllocationFailures(testing.allocator, scenario, .{&genebank});
}
