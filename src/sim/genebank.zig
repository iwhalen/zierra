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
    errors: u64,
    copies: u64,
};

pub const CensusEntry = struct {
    id: u64,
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

    pub fn record_birth(self: *Self, genome: []const Instruction, parent: ?GenotypeId, birth_time: u64) GenebankError!GenotypeId {
        var index: ?u16 = self.genome_to_genotype_idx.get(std.mem.sliceAsBytes(genome));

        if (index == null) {
            // New genome. Steps 2-4 can fail with OutOfMemory. If any step fails,
            // the genebank must leak nothing and give the same answers as before the
            // call, so pair each change with an `errdefer` to undo it on error.

            // TODO 1: Pick the name.
            //   - The label number is how many genotypes of this size already exist: the
            //     length of this size's list in `size_to_genotype_idx_list`, or 0 if it has
            //     no list. (It is not the genome's length. That is the `size` half of the ID.)
            //   - Turn the number into a code. If there is no code left, return
            //     GenotypeLabelsExhausted.
            //   - Build the GenotypeId from the size and the code.
            const idx_list = self.size_to_genotype_idx_list.get(@intCast(genome.len)) orelse .empty;
            const label_number: u16 = @intCast(idx_list.items.len);
            const code = code_from_number(label_number) orelse return GenebankError.GenotypeLabelsExhausted;

            const genotype_id = GenotypeId{
                .code = code,
                .size = genome.len,
            };

            // TODO 2: Copy the genome with `self.allocator`.
            //   - `genome` is only borrowed: the caller's memory will change later.
            //   - Add an `errdefer` to free the copy if a later step fails.
            const genome_copy = self.allocator.dupe(Instruction, genome) catch return GenebankError.OutOfMemory;
            errdefer self.allocator.free(genome_copy);

            // TODO 3: Append the new Genotype to `genotypes`.
            //   - Note its index first (the length of `genotypes` before appending).
            //   - `genome` is the copy from step 2. `parent` and `origin_time` come from
            //     the arguments.
            //   - All counts start at 0, including `live_count` and `births`. Step 5
            //     counts this birth. `breeds_true` is false, and there is no first
            //     replication yet.
            //   - Add an `errdefer` to pop it back off if a later step fails.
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

            self.genotypes.append(self.allocator, genotype) catch return GenebankError.OutOfMemory;
            errdefer _ = self.genotypes.pop();

            index = @as(u16, @intCast(self.genotypes.items.len)) - 1;

            // TODO 4: Make the record findable in both maps.
            //   - By content: put genome bytes -> index in `genome_to_genotype_idx`. The key
            //     must be the bytes of the copy from step 2, not of the caller's `genome`.
            //     Add an `errdefer` to remove this key if the next step fails.
            //   - By name: look up or insert an empty list for this size in
            //     `size_to_genotype_idx_list` (see `getOrPut`), then append the index to
            //     that list. Its position there is the label number from step 1.
            //   - Since appending to this size's list is the last step that can fail, it
            //     needs no `errdefer` (leaving an empty list in the map on failure is fine).
            const genome_bytes = std.mem.sliceAsBytes(genome_copy);
            try self.genome_to_genotype_idx.put(genome_bytes, index.?);
            errdefer _ = self.genome_to_genotype_idx.remove(genome_bytes);

            const entry = try self.size_to_genotype_idx_list.getOrPut(@intCast(genome.len));
            if (!entry.found_existing) {
                entry.value_ptr.* = .empty;
            }
            try entry.value_ptr.append(self.allocator, index.?);
        }

        // TODO 5: Count the birth. This runs for new and known genomes alike.
        //   - Get a pointer to the record. A plain `const record = genotypes.items[i]` is
        //     a copy, so changing it would not change the genebank.
        //   - Add 1 to `live_count` and to `births`.
        //   - Leave `parent` and `origin_time` alone: they describe the first birth only.
        const record = &self.genotypes.items[index.?];
        record.live_count += 1;
        record.births += 1;

        // TODO 6: Return the record's ID.
        return record.id;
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
