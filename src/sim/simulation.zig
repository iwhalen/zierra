const std = @import("std");

const cpu_module = @import("../core/cpu.zig");
const ExecResult = cpu_module.ExecResult;
const CPU = cpu_module.CPU;
const creature_module = @import("../core/creature.zig");
const Creature = @import("../core/creature.zig").Creature;
const Instruction = @import("../core/instruction.zig").Instruction;
const soup_module = @import("../core/soup.zig");
const Soup = soup_module.Soup;
const Allocation = soup_module.Allocation;
const SoupError = soup_module.SoupError;
const Scheduler = @import("./scheduler.zig").Scheduler;
const mutation_module = @import("./mutation.zig");
const cosmic_ray_mutation = mutation_module.cosmic_ray_mutation;
const copy_error_mutation = mutation_module.copy_error_mutation;
const FlawSource = mutation_module.FlawSource;
const wrap_increment = @import("../core/template.zig").wrap_increment;
const genebank_module = @import("./genebank.zig");
const Genebank = genebank_module.Genebank;
const GenebankError = genebank_module.GenebankError;
const ReplicationMetrics = genebank_module.ReplicationMetrics;

pub const SimulationError = error{ NoFreeSlots, OrganismIdExhausted, InoculationFailure, PermissionError, InvalidAllocation, InstructionLimitReached } || GenebankError;

pub const global_max_instructions = std.math.maxInt(u64);

pub fn Simulation(comptime config: anytype) type {
    const SoupType = Soup(config.soup_size);
    const CPUType = CPU(config.stack_depth, config.search_limit);
    const CreatureType = Creature(CPUType);
    const SchedulerType = Scheduler(CreatureType);

    return struct {
        const Self = @This();

        soup: SoupType,
        scheduler: SchedulerType,

        creatures: [config.soup_size]?CreatureType,
        free_slots_buffer: [config.soup_size]u16,
        free_slots: std.ArrayList(u16),
        occupied_cells: u16,
        instructions_executed: u64,
        next_organism_id: u64,
        slice_remaining: u64,
        occupied_limit: u16,

        rng: std.Random.Xoshiro256,

        genebank: *Genebank,

        pub fn init(self: *Self, genebank: *Genebank) void {
            self.rng = std.Random.Xoshiro256.init(config.rng_seed);
            self.genebank = genebank;

            const random = self.rng.random();
            self.soup = SoupType{};
            for (0..self.soup.len) |i| {
                self.soup.memory[i] = random.enumValue(Instruction);
            }

            self.scheduler = SchedulerType{};

            self.creatures = .{null} ** self.soup.len;

            self.free_slots = .initBuffer(&self.free_slots_buffer);
            for (0..self.soup.len) |i| {
                self.free_slots.appendAssumeCapacity(@intCast(self.soup.len - i - 1));
            }

            self.occupied_cells = 0;
            self.instructions_executed = 0;
            self.next_organism_id = 0;
            self.slice_remaining = 0;

            self.occupied_limit = @intFromFloat(@floor(@as(f64, config.reaper_threshold) * @as(f64, @floatFromInt(self.soup.len))));
        }

        fn generate_next_organism_id(self: *Self) u64 {
            const temp = self.next_organism_id;
            self.next_organism_id += 1;
            return temp;
        }

        pub fn inoculate(self: *Self, code: []const Instruction, address: u16) SimulationError!u16 {
            if (code.len == 0 or address >= self.soup.len or code.len > self.soup.len - address) {
                return SimulationError.InoculationFailure;
            }

            if (self.next_organism_id == std.math.maxInt(u64)) {
                return SimulationError.OrganismIdExhausted;
            }

            if (self.free_slots.items.len == 0) {
                return SimulationError.NoFreeSlots;
            }

            for (address..address + @as(u16, @intCast(code.len))) |i| {
                if (self.soup.owner[i] != null) {
                    return SimulationError.InoculationFailure;
                }
            }

            const genotype_id = try self.genebank.record_birth(code, null, self.instructions_executed);

            const id = self.free_slots.pop().?;
            const allocation = self.soup.inoculate(code, address, id) catch unreachable;

            const creature = CreatureType{
                .slot_id = id,
                .organism_id = self.generate_next_organism_id(),
                .cpu = CPUType{ .ip = address },
                .mother_alloc = allocation,
                .daughter_alloc = null,
                .birth_genotype = genotype_id,
                .parent_genotype = null,
                .origin_time = self.instructions_executed,
            };

            self.creatures[id] = creature;
            self.occupied_cells += allocation.len;

            self.scheduler.add_initial(&self.creatures[id].?);

            return id;
        }

        pub fn mal_request(self: *Self, size: u16, creature: *CreatureType) void {
            if (size < config.min_creature_size or creature.daughter_alloc != null) {
                creature.cpu.fl = 1;
                self.scheduler.on_error(creature);
                return;
            }

            const allocation = self.soup.allocate(size, creature.slot_id) catch {
                creature.cpu.fl = 1;
                self.scheduler.on_error(creature);
                return;
            };

            creature.daughter_alloc = allocation;
            creature.daughter_copies = 0;
            creature.cpu.ax = allocation.start;
            self.occupied_cells += allocation.len;

            self.scheduler.on_hard_success(creature);
        }

        pub fn divide(self: *Self, creature: *CreatureType) SimulationError!void {
            if (!valid_allocation(creature.daughter_alloc, self.soup.len)) {
                creature.cpu.fl = 1;
                self.scheduler.on_error(creature);
                return;
            }

            if (!disjoint_allocations(&creature.mother_alloc, &creature.daughter_alloc.?)) {
                creature.cpu.fl = 1;
                self.scheduler.on_error(creature);
                return;
            }

            // Check that the mother owns all the daughter allocation cells.
            var address: u16 = undefined;
            for (creature.daughter_alloc.?.start..creature.daughter_alloc.?.start + creature.daughter_alloc.?.len) |i| {
                address = wrap_increment(@intCast(i), 0, self.soup.len);

                if (self.soup.owner[address] != creature.slot_id) {
                    creature.cpu.fl = 1;
                    self.scheduler.on_error(creature);
                    return;
                }
            }

            // Check there are IDs left to assign.
            if (self.next_organism_id == std.math.maxInt(u64)) {
                creature.cpu.fl = 1;
                self.scheduler.on_error(creature);
                return;
            }

            // Check that the mother copied enough into the daughter to divide.
            const required: u16 = @intFromFloat(@floor(@as(f32, @floatFromInt(creature.daughter_alloc.?.len)) * config.min_copied_fraction));
            if (creature.daughter_copies < required) {
                creature.cpu.fl = 1;
                self.scheduler.on_error(creature);
                return;
            }

            // Check there are slots left to hand out. If not, error.
            if (self.free_slots.items.len == 0) {
                creature.cpu.fl = 1;
                self.scheduler.on_error(creature);
                return;
            }

            const metrics = ReplicationMetrics{
                .copies = creature.daughter_copies,
                .errors = creature.errors,
                .instructions = creature.instructions_executed,
            };

            const genome_start = creature.daughter_alloc.?.start;
            const genome_end = creature.daughter_alloc.?.start + creature.daughter_alloc.?.len;
            const genome: []const Instruction = self.soup.memory[genome_start..genome_end];
            const genotype = try self.genebank.record_birth(genome, creature.birth_genotype, self.instructions_executed);

            const daughter_id: u16 = self.free_slots.pop().?;
            const daughter = CreatureType{
                .slot_id = daughter_id,
                .organism_id = self.generate_next_organism_id(),
                .cpu = CPUType{ .ip = creature.daughter_alloc.?.start },
                .mother_alloc = creature.daughter_alloc.?,
                .daughter_alloc = null,
                .birth_genotype = genotype,
                .parent_genotype = creature.birth_genotype,
                .origin_time = self.instructions_executed,
            };

            self.creatures[daughter_id] = daughter;
            creature.daughter_alloc = null;
            creature.daughter_copies = 0;

            self.scheduler.add_child(creature, &self.creatures[daughter_id].?);

            for (daughter.mother_alloc.start..daughter.mother_alloc.start + daughter.mother_alloc.len) |i| {
                address = wrap_increment(@intCast(i), 0, self.soup.len);
                self.soup.owner[address] = daughter_id;
            }

            self.genebank.record_replication(creature.birth_genotype, genotype, metrics);
        }

        pub fn kill(self: *Self, creature: *CreatureType) SimulationError!void {
            if (creature.slot_id >= self.creatures.len or self.creatures[creature.slot_id] == null) {
                return SimulationError.InvalidAllocation;
            }

            if (&self.creatures[creature.slot_id].? != creature) {
                return SimulationError.PermissionError;
            }

            if (!valid_allocation(creature.mother_alloc, self.soup.len)) {
                return SimulationError.InvalidAllocation;
            }

            if (creature.daughter_alloc != null and !valid_allocation(creature.daughter_alloc, self.soup.len)) {
                return SimulationError.InvalidAllocation;
            }

            if (creature.daughter_alloc != null and !disjoint_allocations(&creature.mother_alloc, &creature.daughter_alloc.?)) {
                return SimulationError.InvalidAllocation;
            }

            var address: u16 = undefined;
            for (creature.mother_alloc.start..creature.mother_alloc.start + creature.mother_alloc.len) |i| {
                address = wrap_increment(@intCast(i), 0, self.soup.len);

                if (self.soup.owner[address] != creature.slot_id) {
                    return SimulationError.PermissionError;
                }
            }

            if (creature.daughter_alloc != null) {
                for (creature.daughter_alloc.?.start..creature.daughter_alloc.?.start + creature.daughter_alloc.?.len) |i| {
                    address = wrap_increment(@intCast(i), 0, self.soup.len);

                    if (self.soup.owner[address] != creature.slot_id) {
                        return SimulationError.PermissionError;
                    }
                }
            }

            self.soup.free(creature.mother_alloc) catch {
                return SimulationError.InvalidAllocation;
            };
            self.occupied_cells -= creature.mother_alloc.len;

            if (creature.daughter_alloc != null) {
                self.soup.free(creature.daughter_alloc.?) catch {
                    return SimulationError.InvalidAllocation;
                };
                self.occupied_cells -= creature.daughter_alloc.?.len;
            }

            if (self.scheduler.slicer_current == &creature.slicer_node) {
                self.slice_remaining = 0;
            }

            self.scheduler.remove(creature);

            self.genebank.record_death(creature.birth_genotype);

            const slot_id = creature.slot_id;
            self.creatures[slot_id] = null;
            self.free_slots.appendAssumeCapacity(slot_id);
        }

        pub fn step(self: *Self) SimulationError!bool {
            // All slots are free, our population is empty.
            if (self.free_slots.items.len == self.creatures.len) {
                return false;
            }

            if (self.instructions_executed >= global_max_instructions) {
                return SimulationError.InstructionLimitReached;
            }

            const creature = self.scheduler.current_creature() orelse return false;

            if (self.slice_remaining == 0) {
                const power_result: f64 = std.math.pow(f64, @floatFromInt(creature.mother_alloc.len), config.slicer_power);

                var slice: u64 = undefined;
                if (power_result < 1) {
                    slice = 1;
                } else if (power_result >= @as(f64, @floatFromInt(std.math.maxInt(u64)))) {
                    slice = std.math.maxInt(u64);
                } else {
                    slice = @intFromFloat(@floor(power_result));
                }

                self.slice_remaining = slice;
            }

            const random = self.rng.random();
            var flaw_source = FlawSource{ .random = random, .flaw_interval = config.flaw_interval };

            const result = creature.cpu.step(&self.soup, creature, &flaw_source);
            self.instructions_executed += 1;

            switch (result) {
                .none => {},
                .error_condition => {
                    self.scheduler.on_error(creature);
                },
                .divide => {
                    try self.divide(creature);
                },
                .mal_request => |size| {
                    self.mal_request(size, creature);
                },
                .hard_instruction_success => {
                    self.scheduler.on_hard_success(creature);
                },
                .copied => |address| {
                    const d_alloc = creature.daughter_alloc;
                    if (d_alloc != null and d_alloc.?.start <= address and address < d_alloc.?.start + d_alloc.?.len) {
                        creature.daughter_copies +|= 1;
                    }
                    _ = copy_error_mutation(random, &self.soup.memory, address, config.copy_error_rate, config.mutation_bit_flip_fraction);
                },
            }

            _ = cosmic_ray_mutation(random, &self.soup.memory, config.cosmic_rate, config.mutation_bit_flip_fraction);

            self.slice_remaining -= 1;

            if (self.slice_remaining == 0) {
                self.scheduler.advance();

                while (self.occupied_cells > self.occupied_limit) {
                    const victim = self.scheduler.next_victim() orelse break;
                    try self.kill(victim);
                }
            }

            return true;
        }

        pub fn run(self: *Self, max_instructions: u64) SimulationError!u64 {
            var instructions_executed: u64 = 0;
            var step_ok: bool = undefined;

            while (instructions_executed < max_instructions) : (instructions_executed += 1) {
                step_ok = try self.step();

                if (!step_ok) {
                    break;
                }
            }

            return instructions_executed;
        }
    };
}

fn valid_allocation(maybe_alloc: ?Allocation, soup_len: u16) bool {
    const alloc = maybe_alloc orelse return false;
    return alloc.len > 0 and alloc.start < soup_len and alloc.len <= soup_len - alloc.start;
}

fn disjoint_allocations(a: *Allocation, b: *Allocation) bool {
    const a_start = @as(u32, a.start);
    const a_end = @as(u32, a_start + a.len);

    const b_start = @as(u32, b.start);
    const b_end = @as(u32, b_start + b.len);

    return a_start >= b_end or b_start >= a_end;
}

//
// AI generated unit tests.
//

test "valid_allocation handles optional values and null" {
    const valid: ?Allocation = .{ .start = 4, .len = 5 };
    const invalid: ?Allocation = .{ .start = 15, .len = 2 };

    try std.testing.expect(valid_allocation(valid, 16));
    try std.testing.expect(!valid_allocation(invalid, 16));
    try std.testing.expect(!valid_allocation(null, 0));
    try std.testing.expect(!valid_allocation(null, 16));
    try std.testing.expect(!valid_allocation(null, std.math.maxInt(u16)));
}

test "valid_allocation accepts contained ranges and exact fits" {
    const allocations = [_]Allocation{
        .{ .start = 0, .len = 16 },
        .{ .start = 4, .len = 5 },
        .{ .start = 15, .len = 1 },
        .{ .start = 12, .len = 4 },
    };

    for (allocations) |allocation| {
        try std.testing.expect(valid_allocation(allocation, 16));
    }
}

test "valid_allocation rejects empty ranges and empty soup" {
    try std.testing.expect(!valid_allocation(.{ .start = 0, .len = 0 }, 16));
    try std.testing.expect(!valid_allocation(.{ .start = 8, .len = 0 }, 16));
    try std.testing.expect(!valid_allocation(.{ .start = 0, .len = 0 }, 0));
    try std.testing.expect(!valid_allocation(.{ .start = 0, .len = 1 }, 0));
}

test "valid_allocation rejects starts and ends outside soup" {
    const allocations = [_]Allocation{
        .{ .start = 16, .len = 1 },
        .{ .start = 17, .len = 1 },
        .{ .start = 15, .len = 2 },
        .{ .start = 1, .len = 16 },
        .{ .start = 0, .len = 17 },
    };

    for (allocations) |allocation| {
        try std.testing.expect(!valid_allocation(allocation, 16));
    }
}

test "valid_allocation handles u16 boundaries without overflow" {
    const maximum = std.math.maxInt(u16);
    const soup_len = maximum - 1;

    try std.testing.expect(valid_allocation(.{ .start = 0, .len = soup_len }, soup_len));
    try std.testing.expect(valid_allocation(.{ .start = soup_len - 1, .len = 1 }, soup_len));
    try std.testing.expect(!valid_allocation(.{ .start = soup_len - 1, .len = 4 }, soup_len));
    try std.testing.expect(!valid_allocation(.{ .start = 1, .len = maximum }, soup_len));
    try std.testing.expect(!valid_allocation(.{ .start = maximum, .len = maximum }, soup_len));
}

const SimulationTestConfig = struct {
    soup_size: u16 = 16,
    stack_depth: u16 = 4,
    search_limit: u16 = 16,
    rng_seed: u64 = 12345,
    reaper_threshold: f32 = 0.6,
    slicer_power: f32 = 1,
    cosmic_rate: u32 = 0,
    mutation_bit_flip_fraction: f32 = 0.2,
    copy_error_rate: u32 = 0,
    flaw_rate: f32 = 0,
    display_enabled: bool = false,
    lineage_enabled: bool = false,
    snapshot_interval: u64 = 0,
    flaw_interval: u32 = 0,
    min_creature_size: u16 = 0,
    min_copied_fraction: f32 = 0,
};
const simulation_test_config: SimulationTestConfig = .{};

// Production derives flaw_interval from copy_error_rate and flaw_rate in config.zig.
// Test configs set those inputs directly, so derive the interval the same way.
fn withDerivedFlawInterval(comptime config: SimulationTestConfig) SimulationTestConfig {
    var derived = config;
    derived.flaw_interval = @import("../config.zig").compute_flaw_interval(config.copy_error_rate, config.flaw_rate);
    return derived;
}
const TestSimulation = Simulation(simulation_test_config);

fn SimulationTestState(comptime Sim: type) type {
    const count = @typeInfo(@FieldType(Sim, "creatures")).array.len;
    const CreatureType = @typeInfo(@typeInfo(@FieldType(Sim, "creatures")).array.child).optional.child;
    const CpuType = @FieldType(CreatureType, "cpu");
    return struct {
        const Payload = struct {
            slot_id: u16,
            organism_id: u64,
            registers: [4]u16,
            fl: u8,
            ip: u16,
            sp: u16,
            // Only stack[0..sp] is meaningful. The rest is canonicalized to zero.
            stack: @FieldType(CpuType, "stack"),
            mother: Allocation,
            daughter: ?Allocation,
            daughter_copies: u16,
            errors: u32,
            executed: u64,
            copied: u64,
            birth: creature_module.GenotypeId,
            parent: ?creature_module.GenotypeId,
            origin: u64,
        };
        memory: @FieldType(Soup(count), "memory"),
        owners: [count]?u16,
        creatures: [count]?Payload = .{null} ** count,
        free_slots: [count]?u16 = .{null} ** count,
        slicer: [count]?u16,
        reaper: [count]?u16,
        current: ?u16,
        occupied: u16,
        time: u64,
        next_identity: u64,
        remaining: u64,
        limit: u16,
    };
}

fn simulationTestQueue(sim: anytype, comptime field: []const u8) ![@typeInfo(@FieldType(@TypeOf(sim.*), "creatures")).array.len]?u16 {
    const count = sim.creatures.len;
    const CreatureType = @typeInfo(@typeInfo(@FieldType(@TypeOf(sim.*), "creatures")).array.child).optional.child;
    const queue = if (comptime std.mem.eql(u8, field, "slicer_node")) &sim.scheduler.slicer else &sim.scheduler.reaper;
    var result: [count]?u16 = .{null} ** count;
    var seen = [_]bool{false} ** count;
    var node = queue.first;
    var previous: ?*std.DoublyLinkedList.Node = null;
    var index: usize = 0;
    while (node) |current| {
        try std.testing.expect(index < count);
        try std.testing.expectEqual(previous, current.prev);
        const creature: *CreatureType = @fieldParentPtr(field, current);
        try std.testing.expect(creature.slot_id < count);
        const id = creature.slot_id;
        try std.testing.expect(sim.creatures[id] != null);
        try std.testing.expectEqual(&@field(sim.creatures[id].?, field), current);
        try std.testing.expect(!seen[id]);
        seen[id] = true;
        result[index] = id;
        index += 1;
        previous = current;
        node = current.next;
    }
    try std.testing.expectEqual(previous, queue.last);
    for (sim.creatures, 0..) |maybe_creature, id| {
        try std.testing.expectEqual(maybe_creature != null, seen[id]);
    }
    return result;
}

fn simulationTestSnapshot(sim: anytype) !SimulationTestState(@TypeOf(sim.*)) {
    var result: SimulationTestState(@TypeOf(sim.*)) = .{
        .memory = sim.soup.memory,
        .owners = sim.soup.owner,
        .slicer = try simulationTestQueue(sim, "slicer_node"),
        .reaper = try simulationTestQueue(sim, "reaper_node"),
        .current = if (sim.scheduler.current_creature()) |creature| creature.slot_id else null,
        .occupied = sim.occupied_cells,
        .time = sim.instructions_executed,
        .next_identity = sim.next_organism_id,
        .remaining = sim.slice_remaining,
        .limit = sim.occupied_limit,
    };
    for (sim.free_slots.items, 0..) |id, i| result.free_slots[i] = id;
    for (&sim.creatures, 0..) |*maybe_creature, i| {
        if (maybe_creature.*) |*creature| {
            var stack: @TypeOf(creature.cpu.stack) = @splat(0);
            @memcpy(stack[0..creature.cpu.sp], creature.cpu.stack[0..creature.cpu.sp]);
            result.creatures[i] = .{
                .slot_id = creature.slot_id,
                .organism_id = creature.organism_id,
                .registers = .{ creature.cpu.ax, creature.cpu.bx, creature.cpu.cx, creature.cpu.dx },
                .fl = creature.cpu.fl,
                .ip = creature.cpu.ip,
                .sp = creature.cpu.sp,
                .stack = stack,
                .mother = creature.mother_alloc,
                .daughter = creature.daughter_alloc,
                .daughter_copies = creature.daughter_copies,
                .errors = creature.errors,
                .executed = creature.instructions_executed,
                .copied = creature.instructions_copied,
                .birth = creature.birth_genotype,
                .parent = creature.parent_genotype,
                .origin = creature.origin_time,
            };
        }
    }
    return result;
}

fn simulationTestPopulation(sim: anytype) !void {
    _ = try simulationTestQueue(sim, "slicer_node");
    _ = try simulationTestQueue(sim, "reaper_node");
    var free = [_]bool{false} ** sim.creatures.len;
    for (sim.free_slots.items) |id| {
        try std.testing.expect(id < sim.creatures.len);
        try std.testing.expect(!free[id]);
        try std.testing.expect(sim.creatures[id] == null);
        free[id] = true;
    }
    var expected_owners: @TypeOf(sim.soup.owner) = @splat(null);
    var occupied: usize = 0;
    var live: usize = 0;
    for (&sim.creatures, 0..) |*maybe_creature, id| {
        try std.testing.expectEqual(maybe_creature.* == null, free[id]);
        if (maybe_creature.*) |*creature| {
            live += 1;
            try std.testing.expectEqual(id, creature.slot_id);
            const allocations = [_]?Allocation{ creature.mother_alloc, creature.daughter_alloc };
            for (allocations) |maybe_alloc| {
                if (maybe_alloc) |alloc| {
                    try std.testing.expect(valid_allocation(alloc, sim.soup.len));
                    const end = @as(usize, alloc.start) + alloc.len;
                    for (alloc.start..end) |address| {
                        try std.testing.expectEqual(null, expected_owners[address]);
                        expected_owners[address] = creature.slot_id;
                        occupied += 1;
                    }
                }
            }
        }
    }
    try std.testing.expectEqualSlices(?u16, &expected_owners, &sim.soup.owner);
    try std.testing.expectEqual(occupied, sim.occupied_cells);
    if (live == 0) {
        try std.testing.expectEqual(null, sim.scheduler.slicer_current);
    } else {
        const current = sim.scheduler.current_creature() orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(&sim.creatures[current.slot_id].?, current);
    }
}

fn simulationTestCensus(sim: anytype) !void {
    var entries = try sim.genebank.census(std.testing.allocator);
    defer entries.deinit(std.testing.allocator);

    const matched = try std.testing.allocator.alloc(u16, entries.items.len);
    defer std.testing.allocator.free(matched);
    @memset(matched, 0);

    var live_creatures: usize = 0;
    for (&sim.creatures) |*maybe_creature| {
        if (maybe_creature.*) |*creature| {
            live_creatures += 1;
            try std.testing.expect(sim.genebank.lookup_index(creature.birth_genotype) != null);
            var found = false;
            for (entries.items, 0..) |entry, idx| {
                if (std.meta.eql(creature.birth_genotype, entry.id)) {
                    matched[idx] += 1;
                    found = true;
                    break;
                }
            }
            try std.testing.expect(found);
        }
    }

    var census_total: usize = 0;
    for (entries.items, 0..) |entry, i| {
        try std.testing.expect(entry.live_count > 0);
        if (i > 0) {
            try std.testing.expect(genebank_module.genotype_id_less_than(entries.items[i - 1].id, entry.id));
        }
        try std.testing.expectEqual(matched[i], entry.live_count);
        const record_index = sim.genebank.lookup_index(entry.id) orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(entry.live_count, sim.genebank.genotypes.items[record_index].live_count);
        census_total += entry.live_count;
    }

    try std.testing.expectEqual(live_creatures, census_total);
}

fn simulationTestEqualCensus(a: *const Genebank, b: *const Genebank) !void {
    var census_a = try a.census(std.testing.allocator);
    defer census_a.deinit(std.testing.allocator);
    var census_b = try b.census(std.testing.allocator);
    defer census_b.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(genebank_module.CensusEntry, census_a.items, census_b.items);
}

fn simulationTestOrder(sim: anytype, comptime field: []const u8, expected: []const u16) !void {
    const actual = try simulationTestQueue(sim, field);
    for (expected, 0..) |id, i| try std.testing.expectEqual(@as(?u16, id), actual[i]);
    for (actual[expected.len..]) |id| try std.testing.expectEqual(null, id);
}

fn simulationTestNewborn(creature: anytype, slot: u16, identity: u64, allocation: Allocation, parent_genotype: ?creature_module.GenotypeId, time: u64) !void {
    try std.testing.expectEqual(slot, creature.slot_id);
    try std.testing.expectEqual(identity, creature.organism_id);
    try std.testing.expectEqualDeep(allocation, creature.mother_alloc);
    try std.testing.expectEqual(null, creature.daughter_alloc);
    try std.testing.expectEqual(parent_genotype, creature.parent_genotype);
    try std.testing.expectEqual(time, creature.origin_time);
    try std.testing.expectEqual(@as(u64, 0), creature.instructions_executed);
    try std.testing.expectEqual(@as(u64, 0), creature.instructions_copied);
    try std.testing.expectEqual(@as(u16, 0), creature.daughter_copies);
    try std.testing.expectEqual(@as(u32, 0), creature.errors);
    try std.testing.expectEqual(allocation.start, creature.cpu.ip);
    try std.testing.expectEqual(@as(u16, 0), creature.cpu.ax);
    try std.testing.expectEqual(@as(u16, 0), creature.cpu.bx);
    try std.testing.expectEqual(@as(u16, 0), creature.cpu.cx);
    try std.testing.expectEqual(@as(u16, 0), creature.cpu.dx);
    try std.testing.expectEqual(@as(u16, 0), creature.cpu.sp);
    try std.testing.expectEqual(@as(u8, 0), creature.cpu.fl);
}

test "simulation: empty initialization and seeded reproducibility" {
    var genebank_a: Genebank = undefined;
    genebank_a.init(std.testing.allocator);
    defer genebank_a.deinit();
    var genebank_b: Genebank = undefined;
    genebank_b.init(std.testing.allocator);
    defer genebank_b.deinit();
    var a: TestSimulation = undefined;
    var b: TestSimulation = undefined;
    a.init(&genebank_a);
    b.init(&genebank_b);
    try std.testing.expectEqualSlices(Instruction, &a.soup.memory, &b.soup.memory);
    for (a.soup.memory) |instruction| try std.testing.expect(@intFromEnum(instruction) < 32);
    for (a.soup.owner) |owner| try std.testing.expectEqual(null, owner);
    for (a.creatures) |creature| try std.testing.expectEqual(null, creature);
    try std.testing.expectEqual(@as(usize, 16), a.free_slots.items.len);
    for (a.free_slots.items, 0..) |id, i| try std.testing.expectEqual(15 - i, id);
    try std.testing.expectEqual(@as(u16, 0), a.occupied_cells);
    try std.testing.expectEqual(@as(u64, 0), a.instructions_executed);
    try std.testing.expectEqual(@as(u64, 0), a.next_organism_id);
    try std.testing.expectEqual(@as(u64, 0), a.slice_remaining);
    try std.testing.expectEqual(@as(u16, 9), a.occupied_limit);
    try simulationTestPopulation(&a);
    try std.testing.expectEqualDeep(try simulationTestSnapshot(&a), try simulationTestSnapshot(&b));
}

test "simulation: equal seeds give equal generator states and matching later draws" {
    var genebank_a: Genebank = undefined;
    genebank_a.init(std.testing.allocator);
    defer genebank_a.deinit();
    var genebank_b: Genebank = undefined;
    genebank_b.init(std.testing.allocator);
    defer genebank_b.deinit();
    var a: TestSimulation = undefined;
    var b: TestSimulation = undefined;
    a.init(&genebank_a);
    b.init(&genebank_b);
    try std.testing.expectEqual(a.rng.s, b.rng.s);
    for (0..100) |_| {
        try std.testing.expectEqual(a.rng.random().int(u64), b.rng.random().int(u64));
    }
}

test "simulation: generator survives a move of the simulation" {
    // The generator state lives inside the simulation, so copying the struct
    // must copy the state, not leave a pointer into the original.
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var a: TestSimulation = undefined;
    a.init(&genebank);
    var b = a;
    for (0..100) |_| {
        try std.testing.expectEqual(a.rng.random().int(u64), b.rng.random().int(u64));
    }
}

test "simulation: init seeds from rng_seed and fills the soup with exactly soup_size draws" {
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: TestSimulation = undefined;
    sim.init(&genebank);
    var expected = std.Random.Xoshiro256.init(simulation_test_config.rng_seed);
    for (0..simulation_test_config.soup_size) |_| _ = expected.next();
    try std.testing.expectEqual(expected.s, sim.rng.s);
}

test "simulation: different seeds give different generator states" {
    const OtherSimulation = Simulation(SimulationTestConfig{ .rng_seed = simulation_test_config.rng_seed + 1 });
    var genebank_a: Genebank = undefined;
    genebank_a.init(std.testing.allocator);
    defer genebank_a.deinit();
    var genebank_b: Genebank = undefined;
    genebank_b.init(std.testing.allocator);
    defer genebank_b.deinit();
    var a: TestSimulation = undefined;
    var b: OtherSimulation = undefined;
    a.init(&genebank_a);
    b.init(&genebank_b);
    try std.testing.expect(!std.mem.eql(u64, &a.rng.s, &b.rng.s));
}

test "simulation: disabled cosmic rays leave the soup and generator untouched" {
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: TestSimulation = undefined;
    sim.init(&genebank);
    _ = try sim.inoculate(&.{ .nop_0, .nop_0 }, 0);
    @memset(&sim.soup.memory, .nop_0);
    const rng_before = sim.rng.s;
    try std.testing.expectEqual(@as(u64, 50), try sim.run(50));
    try std.testing.expectEqualSlices(Instruction, &([_]Instruction{.nop_0} ** simulation_test_config.soup_size), &sim.soup.memory);
    try std.testing.expectEqual(rng_before, sim.rng.s);
}

test "simulation: an empty population step draws no cosmic ray" {
    const config = comptime blk: {
        var config = simulation_test_config;
        config.cosmic_rate = 1;
        break :blk config;
    };
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: Simulation(config) = undefined;
    sim.init(&genebank);
    const memory_before = sim.soup.memory;
    const rng_before = sim.rng.s;
    try std.testing.expect(!try sim.step());
    try std.testing.expectEqualSlices(Instruction, &memory_before, &sim.soup.memory);
    try std.testing.expectEqual(rng_before, sim.rng.s);
}

test "simulation: each step applies exactly the cosmic ray its generator dictates" {
    // Rate 1 strikes every step; fraction 1 makes every strike a single bit flip.
    const config = comptime blk: {
        var config = simulation_test_config;
        config.cosmic_rate = 1;
        config.mutation_bit_flip_fraction = 1;
        break :blk config;
    };
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: Simulation(config) = undefined;
    sim.init(&genebank);
    _ = try sim.inoculate(&.{ .nop_0, .nop_0 }, 0);
    @memset(&sim.soup.memory, .nop_0);
    for (0..8) |_| {
        // Replay the step's mutation on copies of the generator and the soup.
        var expected_rng = sim.rng;
        var expected_memory = sim.soup.memory;
        const address = cosmic_ray_mutation(expected_rng.random(), &expected_memory, config.cosmic_rate, config.mutation_bit_flip_fraction).?;
        const before = sim.soup.memory[address];

        try std.testing.expect(try sim.step());

        try std.testing.expectEqualSlices(Instruction, &expected_memory, &sim.soup.memory);
        try std.testing.expectEqual(expected_rng.s, sim.rng.s);
        try std.testing.expectEqual(@as(u8, 1), @popCount(@intFromEnum(before) ^ @intFromEnum(sim.soup.memory[address])));
    }
    try simulationTestPopulation(&sim);
}

test "simulation: cosmic rays are reproducible from equal seeds" {
    const config = comptime blk: {
        var config = simulation_test_config;
        config.cosmic_rate = 2;
        break :blk config;
    };
    var genebank_a: Genebank = undefined;
    genebank_a.init(std.testing.allocator);
    defer genebank_a.deinit();
    var genebank_b: Genebank = undefined;
    genebank_b.init(std.testing.allocator);
    defer genebank_b.deinit();
    var a: Simulation(config) = undefined;
    var b: Simulation(config) = undefined;
    a.init(&genebank_a);
    b.init(&genebank_b);
    _ = try a.inoculate(&.{ .nop_0, .nop_0 }, 0);
    _ = try b.inoculate(&.{ .nop_0, .nop_0 }, 0);
    try std.testing.expectEqual(try a.run(100), try b.run(100));
    try std.testing.expectEqualSlices(Instruction, &a.soup.memory, &b.soup.memory);
    try std.testing.expectEqual(a.rng.s, b.rng.s);
}

test "simulation: cosmic rays never change soup ownership" {
    // Rate 1 strikes on every step, so any owner write by the cosmic ray would show up.
    const config = comptime blk: {
        var config = simulation_test_config;
        config.cosmic_rate = 1;
        break :blk config;
    };
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: Simulation(config) = undefined;
    sim.init(&genebank);
    _ = try sim.inoculate(&.{ .inc_a, .inc_b, .nop_0 }, 0);
    _ = try sim.inoculate(&.{ .nop_1, .nop_1 }, 8);

    var strict_checks: usize = 0;
    for (0..500) |_| {
        const creature = sim.scheduler.current_creature() orelse break;
        const executed = sim.soup.memory[creature.cpu.ip];
        const owners_before = sim.soup.owner;
        const free_before = sim.free_slots.items.len;

        if (!try sim.step()) break;

        // Owners must always mirror the live creatures' allocations exactly.
        try simulationTestPopulation(&sim);

        // Only allocation, division, and reaping may change ownership. Any other
        // step, cosmic ray included, must leave every owner as it was.
        if (executed != .mal and executed != .divide and sim.free_slots.items.len == free_before) {
            try std.testing.expectEqualSlices(?u16, &owners_before, &sim.soup.owner);
            strict_checks += 1;
        }
    }
    // Make sure the strict comparison was actually exercised.
    try std.testing.expect(strict_checks > 0);
}

test "simulation: split run budgets match one run with cosmic rays enabled" {
    const config = comptime blk: {
        var config = simulation_test_config;
        config.cosmic_rate = 1;
        config.reaper_threshold = 0.5;
        break :blk config;
    };
    const total: u64 = 60;
    for ([_]u64{ 0, 1, 7, 30, 59, 60 }) |first| {
        var genebank_a: Genebank = undefined;
        genebank_a.init(std.testing.allocator);
        defer genebank_a.deinit();
        var genebank_b: Genebank = undefined;
        genebank_b.init(std.testing.allocator);
        defer genebank_b.deinit();
        var a: Simulation(config) = undefined;
        var b: Simulation(config) = undefined;
        a.init(&genebank_a);
        b.init(&genebank_b);
        for ([_]*Simulation(config){ &a, &b }) |sim| {
            _ = try sim.inoculate(&.{ .inc_a, .inc_b, .nop_0 }, 0);
            _ = try sim.inoculate(&.{ .nop_1, .nop_1 }, 8);
        }

        const whole = try a.run(total);
        const head = try b.run(first);
        const tail = try b.run(total - first);

        try std.testing.expectEqual(whole, head + tail);
        try std.testing.expectEqualDeep(try simulationTestSnapshot(&a), try simulationTestSnapshot(&b));
        try std.testing.expectEqual(a.rng.s, b.rng.s);
        try simulationTestPopulation(&a);
        try simulationTestPopulation(&b);
        try simulationTestCensus(&a);
        try simulationTestEqualCensus(&genebank_a, &genebank_b);
    }
}

test "simulation: inoculation initializes live fields and queues with ascending slots" {
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: TestSimulation = undefined;
    sim.init(&genebank);
    const original = sim.soup.memory;
    const a = try sim.inoculate(&.{ .inc_a, .inc_b }, 4);
    const b = try sim.inoculate(&.{.zero}, 15);
    try std.testing.expectEqual(@as(u16, 0), a);
    try std.testing.expectEqual(@as(u16, 1), b);
    try simulationTestNewborn(&sim.creatures[a].?, a, 0, .{ .start = 4, .len = 2 }, null, 0);
    try simulationTestNewborn(&sim.creatures[b].?, b, 1, .{ .start = 15, .len = 1 }, null, 0);
    for (sim.soup.memory, 0..) |instruction, i| {
        const expected = switch (i) {
            4 => Instruction.inc_a,
            5 => Instruction.inc_b,
            15 => Instruction.zero,
            else => original[i],
        };
        try std.testing.expectEqual(expected, instruction);
    }
    try std.testing.expectEqual(@as(u64, 2), sim.next_organism_id);
    try std.testing.expectEqual(@as(u16, 0), sim.scheduler.current_creature().?.slot_id);
    try simulationTestOrder(&sim, "slicer_node", &.{ 0, 1 });
    try simulationTestOrder(&sim, "reaper_node", &.{ 0, 1 });
    try simulationTestPopulation(&sim);
}

test "simulation: invalid and occupied inoculations are atomic" {
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: TestSimulation = undefined;
    sim.init(&genebank);
    _ = try sim.inoculate(&.{.zero}, 5);
    const before = try simulationTestSnapshot(&sim);
    const attempts = [_]struct { code: []const Instruction, address: u16 }{
        .{ .code = &.{}, .address = 0 },
        .{ .code = &.{.inc_a}, .address = 16 },
        .{ .code = &.{.inc_a}, .address = std.math.maxInt(u16) },
        .{ .code = &.{ .inc_a, .inc_b }, .address = 15 },
        // The first two cells are free: encountering the occupied last cell
        // must not leave a partially written inoculation or consume a slot.
        .{ .code = &.{ .inc_a, .inc_b, .nop_0 }, .address = 3 },
    };
    for (attempts) |attempt| {
        try std.testing.expectError(error.InoculationFailure, sim.inoculate(attempt.code, attempt.address));
        try std.testing.expectEqualDeep(before, try simulationTestSnapshot(&sim));
    }
    const too_long = [_]Instruction{.nop_0} ** 17;
    try std.testing.expectError(error.InoculationFailure, sim.inoculate(&too_long, 0));
    try std.testing.expectEqualDeep(before, try simulationTestSnapshot(&sim));
}

test "simulation: inoculation resource exhaustion is atomic and identity never wraps" {
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: TestSimulation = undefined;
    sim.init(&genebank);
    // A synthetic resource boundary isolates the slot check from soup fullness.
    sim.free_slots.items.len = 0;
    const no_slots = try simulationTestSnapshot(&sim);
    try std.testing.expectError(error.NoFreeSlots, sim.inoculate(&.{.zero}, 0));
    try std.testing.expectEqualDeep(no_slots, try simulationTestSnapshot(&sim));

    sim.init(&genebank);
    sim.next_organism_id = std.math.maxInt(u64) - 1;
    const id = try sim.inoculate(&.{.zero}, 0);
    try std.testing.expectEqual(std.math.maxInt(u64) - 1, sim.creatures[id].?.organism_id);
    const exhausted = try simulationTestSnapshot(&sim);
    try std.testing.expectError(error.OrganismIdExhausted, sim.inoculate(&.{.zero}, 1));
    try std.testing.expectEqualDeep(exhausted, try simulationTestSnapshot(&sim));
    try simulationTestPopulation(&sim);
}

test "simulation: rejected inoculations leave the genebank unchanged and consume no labels" {
    const existing_genome = [_]Instruction{ .zero, .inc_a };
    const new_genome = [_]Instruction{ .inc_a, .inc_b };

    // Invalid ranges and occupied targets.
    {
        var genebank: Genebank = undefined;
        genebank.init(std.testing.allocator);
        defer genebank.deinit();
        var sim: TestSimulation = undefined;
        sim.init(&genebank);

        const existing_id = try sim.inoculate(&existing_genome, 5);
        const existing_genotype = sim.creatures[existing_id].?.birth_genotype;
        const record_before = genebank.genotypes.items[genebank.lookup_index(existing_genotype).?];

        const attempts = [_]struct { code: []const Instruction, address: u16 }{
            .{ .code = &.{}, .address = 0 },
            .{ .code = &new_genome, .address = 16 },
            .{ .code = &new_genome, .address = 15 },
            // Overlaps occupied cell 5 after free cell 4.
            .{ .code = &new_genome, .address = 4 },
            // Already-registered genome overlapping occupied cell 5.
            .{ .code = &existing_genome, .address = 4 },
        };
        for (attempts) |attempt| {
            try std.testing.expectError(error.InoculationFailure, sim.inoculate(attempt.code, attempt.address));
            try std.testing.expectEqual(@as(usize, 1), genebank.genotypes.items.len);
            try std.testing.expectEqual(record_before, genebank.genotypes.items[genebank.lookup_index(existing_genotype).?]);
            try simulationTestCensus(&sim);
        }

        // No label was consumed by the rejected new_genome attempts, so it still gets `aab`.
        const later_slot = try sim.inoculate(&new_genome, 0);
        try std.testing.expectEqual(creature_module.GenotypeId{ .size = 2, .code = "aab".* }, sim.creatures[later_slot].?.birth_genotype);
        try simulationTestCensus(&sim);
    }

    // Resource exhaustion: NoFreeSlots and OrganismIdExhausted.
    {
        var genebank: Genebank = undefined;
        genebank.init(std.testing.allocator);
        defer genebank.deinit();
        var sim: TestSimulation = undefined;
        sim.init(&genebank);

        const existing_slot = try sim.inoculate(&existing_genome, 0);
        const existing_genotype = sim.creatures[existing_slot].?.birth_genotype;
        const record_before = genebank.genotypes.items[genebank.lookup_index(existing_genotype).?];

        sim.free_slots.items.len = 0;
        try std.testing.expectError(error.NoFreeSlots, sim.inoculate(&new_genome, 4));
        try std.testing.expectError(error.NoFreeSlots, sim.inoculate(&existing_genome, 4));
        try std.testing.expectEqual(@as(usize, 1), genebank.genotypes.items.len);
        try std.testing.expectEqual(record_before, genebank.genotypes.items[genebank.lookup_index(existing_genotype).?]);
        try simulationTestCensus(&sim);

        sim.free_slots.appendAssumeCapacity(1);
        sim.next_organism_id = std.math.maxInt(u64);
        try std.testing.expectError(error.OrganismIdExhausted, sim.inoculate(&new_genome, 4));
        try std.testing.expectError(error.OrganismIdExhausted, sim.inoculate(&existing_genome, 4));
        try std.testing.expectEqual(@as(usize, 1), genebank.genotypes.items.len);
        try std.testing.expectEqual(record_before, genebank.genotypes.items[genebank.lookup_index(existing_genotype).?]);
        try simulationTestCensus(&sim);

        // Lifting the exhaustion still awards the next unused label `aab`.
        sim.next_organism_id = 1;
        const later_slot = try sim.inoculate(&new_genome, 4);
        try std.testing.expectEqual(creature_module.GenotypeId{ .size = 2, .code = "aab".* }, sim.creatures[later_slot].?.birth_genotype);
        try simulationTestCensus(&sim);
    }
}

test "simulation: inoculate is atomic on genebank OutOfMemory without losing slot or identity" {
    const candidate = [_]Instruction{ .inc_a, .inc_b, .inc_c };

    // Case 1: fail at every allocation point of record_birth in an empty simulation.
    {
        var failures_tested: usize = 0;
        var fail_index: usize = 0;
        while (true) : (fail_index += 1) {
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
                .fail_index = fail_index,
            });
            var genebank: Genebank = undefined;
            genebank.init(failing.allocator());
            defer genebank.deinit();
            var sim: TestSimulation = undefined;
            sim.init(&genebank);

            const before = try simulationTestSnapshot(&sim);
            if (sim.inoculate(&candidate, 2)) |slot| {
                try std.testing.expectEqual(@as(u16, 0), slot);
                try std.testing.expectEqual(creature_module.GenotypeId{ .size = 3, .code = "aaa".* }, sim.creatures[slot].?.birth_genotype);
                try simulationTestPopulation(&sim);
                try simulationTestCensus(&sim);
                break;
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                failures_tested += 1;

                // Soup memory/owners, slots, identities, queues, and genebank are unchanged.
                try std.testing.expectEqualDeep(before, try simulationTestSnapshot(&sim));
                try std.testing.expectEqual(@as(usize, 0), genebank.genotypes.items.len);

                // Retrying after lifting the failure gets slot 0, identity 0, and label `aaa`.
                failing.fail_index = std.math.maxInt(usize);
                const slot = try sim.inoculate(&candidate, 2);
                try std.testing.expectEqual(@as(u16, 0), slot);
                try std.testing.expectEqual(@as(u64, 0), sim.creatures[slot].?.organism_id);
                try std.testing.expectEqual(creature_module.GenotypeId{ .size = 3, .code = "aaa".* }, sim.creatures[slot].?.birth_genotype);
                try simulationTestPopulation(&sim);
                try simulationTestCensus(&sim);
            }
        }
        try std.testing.expect(failures_tested >= 4);
    }

    // Case 2: fail during a second inoculation while an earlier creature is already live.
    {
        var failures_tested: usize = 0;
        var fail_offset: usize = 0;
        while (true) : (fail_offset += 1) {
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
            var genebank: Genebank = undefined;
            genebank.init(failing.allocator());
            defer genebank.deinit();
            var sim: TestSimulation = undefined;
            sim.init(&genebank);

            const first_slot = try sim.inoculate(&.{ .nop_0, .nop_1 }, 0);
            const before = try simulationTestSnapshot(&sim);
            const first_record_before = genebank.genotypes.items[0];

            failing.fail_index = failing.alloc_index + fail_offset;
            if (sim.inoculate(&candidate, 6)) |slot| {
                try std.testing.expectEqual(@as(u16, 1), slot);
                try std.testing.expectEqual(creature_module.GenotypeId{ .size = 3, .code = "aaa".* }, sim.creatures[slot].?.birth_genotype);
                try simulationTestPopulation(&sim);
                try simulationTestCensus(&sim);
                break;
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                failures_tested += 1;

                // No VM error on the existing creature, no state change, genebank untouched.
                try std.testing.expectEqual(@as(u8, 0), sim.creatures[first_slot].?.cpu.fl);
                try std.testing.expectEqual(@as(u32, 0), sim.creatures[first_slot].?.errors);
                try std.testing.expectEqualDeep(before, try simulationTestSnapshot(&sim));
                try std.testing.expectEqual(@as(usize, 1), genebank.genotypes.items.len);
                try std.testing.expectEqual(first_record_before, genebank.genotypes.items[0]);

                failing.fail_index = std.math.maxInt(usize);
                const slot = try sim.inoculate(&candidate, 6);
                try std.testing.expectEqual(@as(u16, 1), slot);
                try std.testing.expectEqual(@as(u64, 1), sim.creatures[slot].?.organism_id);
                try std.testing.expectEqual(creature_module.GenotypeId{ .size = 3, .code = "aaa".* }, sim.creatures[slot].?.birth_genotype);
                try simulationTestPopulation(&sim);
                try simulationTestCensus(&sim);
            }
        }
        try std.testing.expect(failures_tested >= 2);
    }
}

test "simulation: inoculate is atomic on GenotypeLabelsExhausted and still accepts known genomes" {
    const genomeFromIndex = struct {
        fn build(index: usize) [3]Instruction {
            return .{
                @enumFromInt(@as(u8, @intCast(index % 32))),
                @enumFromInt(@as(u8, @intCast((index / 32) % 32))),
                @enumFromInt(@as(u8, @intCast((index / 1024) % 32))),
            };
        }
    }.build;

    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: TestSimulation = undefined;
    sim.init(&genebank);

    const max_labels = 17576;
    for (0..max_labels) |i| {
        const g = genomeFromIndex(i);
        _ = try genebank.record_birth(&g, null, i);
    }

    const before = try simulationTestSnapshot(&sim);
    const overflow_genome = genomeFromIndex(max_labels);
    try std.testing.expectError(error.GenotypeLabelsExhausted, sim.inoculate(&overflow_genome, 0));
    try std.testing.expectEqualDeep(before, try simulationTestSnapshot(&sim));
    try std.testing.expectEqual(@as(usize, max_labels), genebank.genotypes.items.len);

    // An already-registered genome in the full size class still inoculates cleanly.
    const known_genome = genomeFromIndex(0);
    const slot = try sim.inoculate(&known_genome, 0);
    const known_id = creature_module.GenotypeId{ .size = 3, .code = "aaa".* };
    try std.testing.expectEqual(@as(u16, 0), slot);
    try std.testing.expectEqual(known_id, sim.creatures[slot].?.birth_genotype);
    try std.testing.expectEqual(null, sim.creatures[slot].?.parent_genotype);
    try std.testing.expectEqual(@as(u16, 2), genebank.genotypes.items[genebank.lookup_index(known_id).?].live_count);
    try std.testing.expectEqual(@as(u16, 2), genebank.genotypes.items[genebank.lookup_index(known_id).?].births);
    try simulationTestPopulation(&sim);
}

test "simulation: released slots are reused first with new identity and clean nodes" {
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: TestSimulation = undefined;
    sim.init(&genebank);
    const a = try sim.inoculate(&.{.inc_a}, 0);
    const b = try sim.inoculate(&.{.inc_b}, 1);
    const creature = &sim.creatures[a].?;
    creature.cpu.ax = 99;
    creature.cpu.fl = 1;
    creature.cpu.stack[0] = 77;
    creature.cpu.sp = 1;
    creature.errors = 5;
    creature.instructions_executed = 7;
    creature.instructions_copied = 3;
    creature.parent_genotype = .{ .size = 1, .code = .{ 'a', 'b', 'c' } };
    try sim.kill(creature);
    const reused = try sim.inoculate(&.{.zero}, 2);
    const fresh = try sim.inoculate(&.{.zero}, 3);
    try std.testing.expectEqual(a, reused);
    try std.testing.expectEqual(@as(u16, 2), fresh);
    try simulationTestNewborn(&sim.creatures[reused].?, reused, 2, .{ .start = 2, .len = 1 }, null, 0);
    try simulationTestOrder(&sim, "slicer_node", &.{ b, reused, fresh });
    try simulationTestOrder(&sim, "reaper_node", &.{ b, reused, fresh });
    try simulationTestPopulation(&sim);
}

test "simulation: mal reserves first fit without clearing code and rewards exactly once" {
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: TestSimulation = undefined;
    sim.init(&genebank);
    const a = try sim.inoculate(&.{ .mal, .inc_a }, 4);
    _ = try sim.inoculate(&.{.nop_0}, 8);
    _ = try sim.inoculate(&.{.nop_0}, 10);
    const mother = &sim.creatures[a].?;
    mother.cpu.cx = 3;
    mother.cpu.fl = 1;
    const memory = sim.soup.memory;
    try std.testing.expect(try sim.step());
    try std.testing.expectEqualDeep(@as(?Allocation, .{ .start = 0, .len = 3 }), mother.daughter_alloc);
    try std.testing.expectEqual(@as(u16, 0), mother.cpu.ax);
    try std.testing.expectEqual(@as(u8, 0), mother.cpu.fl);
    try std.testing.expectEqual(@as(u32, 0), mother.errors);
    try std.testing.expectEqual(@as(u16, 7), sim.occupied_cells);
    try std.testing.expectEqual(@as(u64, 1), sim.instructions_executed);
    try std.testing.expectEqual(@as(u64, 1), mother.instructions_executed);
    try std.testing.expectEqual(@as(u16, 5), mother.cpu.ip);
    try std.testing.expectEqualSlices(Instruction, &memory, &sim.soup.memory);
    try simulationTestOrder(&sim, "reaper_node", &.{ 1, 0, 2 });
    try simulationTestPopulation(&sim);
}

test "simulation: rejected mal requests preserve lifecycle and record one error" {
    const Case = enum { zero, oversized, duplicate, full, fragmented };
    inline for (std.meta.tags(Case)) |case| {
        var genebank: Genebank = undefined;
        genebank.init(std.testing.allocator);
        defer genebank.deinit();
        var sim: TestSimulation = undefined;
        sim.init(&genebank);
        const a = try sim.inoculate(&.{.nop_0}, 0);
        var size: u16 = 2;
        switch (case) {
            .zero => size = 0,
            .oversized => size = 17,
            .duplicate => sim.mal_request(2, &sim.creatures[a].?),
            .full => {
                _ = try sim.inoculate(&(@as([15]Instruction, @splat(.nop_0))), 1);
            },
            .fragmented => {
                for (1..8) |i| _ = try sim.inoculate(&.{.nop_0}, @intCast(i * 2));
            },
        }
        const mother = &sim.creatures[a].?;
        mother.cpu.ax = 123;
        const before = try simulationTestSnapshot(&sim);
        sim.mal_request(size, mother);
        var expected = before;
        expected.creatures[a].?.fl = 1;
        expected.creatures[a].?.errors += 1;
        try std.testing.expectEqualDeep(expected, try simulationTestSnapshot(&sim));
        try simulationTestPopulation(&sim);
    }
}

test "simulation: division creates a reset child at updated time and preserves mother slice" {
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: TestSimulation = undefined;
    sim.init(&genebank);
    const a = try sim.inoculate(&.{ .divide, .nop_0, .nop_0, .nop_0 }, 0);
    _ = try sim.inoculate(&.{.nop_0}, 10);
    const mother = &sim.creatures[a].?;
    sim.mal_request(3, mother);
    mother.cpu.ax = 42;
    mother.cpu.bx = 43;
    mother.cpu.cx = 44;
    mother.cpu.dx = 45;
    mother.cpu.fl = 1;
    mother.cpu.stack[0] = 7;
    mother.cpu.sp = 1;
    mother.errors = 4;
    mother.instructions_executed = 11;
    mother.instructions_copied = 3;
    const alloc = mother.daughter_alloc.?;
    const bytes = sim.soup.memory;
    const occupied = sim.occupied_cells;
    sim.instructions_executed = 40;
    sim.slice_remaining = 3;
    const identity = sim.next_organism_id;
    const child_slot = sim.free_slots.getLast();
    try std.testing.expect(try sim.step());
    const child = &sim.creatures[child_slot].?;
    const expected_child_genotype = creature_module.GenotypeId{ .size = alloc.len, .code = "aaa".* };
    try simulationTestNewborn(child, child_slot, identity, alloc, mother.birth_genotype, 41);
    try std.testing.expectEqual(expected_child_genotype, child.birth_genotype);
    const child_record = genebank.genotypes.items[genebank.lookup_index(child.birth_genotype).?];
    try std.testing.expectEqualSlices(Instruction, bytes[alloc.start .. alloc.start + alloc.len], child_record.genome);
    try std.testing.expectEqual(@as(?creature_module.GenotypeId, mother.birth_genotype), child_record.parent);
    try std.testing.expectEqual(@as(u64, 41), child_record.origin_time);
    try std.testing.expectEqual(@as(u16, 1), child_record.live_count);
    try std.testing.expectEqual(@as(u16, 1), child_record.births);
    const mother_record = genebank.genotypes.items[genebank.lookup_index(mother.birth_genotype).?];
    try std.testing.expectEqual(@as(u16, 1), mother_record.replications);
    try std.testing.expect(!mother_record.breeds_true);
    try std.testing.expectEqual(@as(?ReplicationMetrics, .{ .instructions = 12, .errors = 4, .copies = 0 }), mother_record.first_replication);
    try std.testing.expectEqual(null, mother.daughter_alloc);
    try std.testing.expectEqual(@as(u64, 2), sim.slice_remaining);
    try std.testing.expectEqual(a, sim.scheduler.current_creature().?.slot_id);
    try std.testing.expectEqual(@as(u16, 1), mother.cpu.ip);
    try std.testing.expectEqual(@as(u8, 0), mother.cpu.fl);
    try std.testing.expectEqualDeep([4]u16{ 42, 43, 44, 45 }, [4]u16{ mother.cpu.ax, mother.cpu.bx, mother.cpu.cx, mother.cpu.dx });
    try std.testing.expectEqual(@as(u16, 1), mother.cpu.sp);
    try std.testing.expectEqual(@as(u16, 7), mother.cpu.stack[0]);
    try std.testing.expectEqual(@as(u32, 4), mother.errors);
    try std.testing.expectEqual(@as(u64, 12), mother.instructions_executed);
    try std.testing.expectEqual(@as(u64, 3), mother.instructions_copied);
    try std.testing.expectEqual(@as(u64, 41), sim.instructions_executed);
    try std.testing.expectEqual(identity + 1, sim.next_organism_id);
    try std.testing.expectEqual(occupied, sim.occupied_cells);
    try std.testing.expectEqualSlices(Instruction, &bytes, &sim.soup.memory);
    try simulationTestOrder(&sim, "slicer_node", &.{ child_slot, a, 1 });
    try simulationTestOrder(&sim, "reaper_node", &.{ 1, a, child_slot });
    try simulationTestPopulation(&sim);
    // The mother completes her existing slice before another creature runs.
    try std.testing.expectEqual(@as(u64, 2), try sim.run(2));
    try std.testing.expectEqual(@as(u16, 1), sim.scheduler.current_creature().?.slot_id);
    try std.testing.expectEqual(@as(u64, 0), sim.creatures[child_slot].?.instructions_executed);
    try std.testing.expect(try sim.step());
    try std.testing.expectEqual(child_slot, sim.scheduler.current_creature().?.slot_id);
}

test "simulation: rejected divisions are atomic apart from one VM error" {
    const Case = enum { missing, empty, outside, over_end, overlap, wrong_owner, no_slots, no_identity };
    inline for (std.meta.tags(Case)) |case| {
        var genebank: Genebank = undefined;
        genebank.init(std.testing.allocator);
        defer genebank.deinit();
        var sim: TestSimulation = undefined;
        sim.init(&genebank);
        const a = try sim.inoculate(&.{ .nop_0, .nop_0 }, 0);
        const mother = &sim.creatures[a].?;
        sim.mal_request(3, mother);
        switch (case) {
            .missing => mother.daughter_alloc = null,
            .empty => mother.daughter_alloc = .{ .start = 2, .len = 0 },
            .outside => mother.daughter_alloc = .{ .start = 16, .len = 1 },
            .over_end => mother.daughter_alloc = .{ .start = 15, .len = 2 },
            .overlap => mother.daughter_alloc = .{ .start = 1, .len = 3 },
            .wrong_owner => sim.soup.owner[4] = 7,
            .no_slots => sim.free_slots.items.len = 0,
            .no_identity => sim.next_organism_id = std.math.maxInt(u64),
        }
        const before = try simulationTestSnapshot(&sim);
        const genotypes_before = genebank.genotypes.items.len;
        const mother_record_before = genebank.genotypes.items[genebank.lookup_index(mother.birth_genotype).?];
        try sim.divide(mother);
        var expected = before;
        expected.creatures[a].?.fl = 1;
        expected.creatures[a].?.errors = 1;
        try std.testing.expectEqualDeep(expected, try simulationTestSnapshot(&sim));
        try std.testing.expectEqual(genotypes_before, genebank.genotypes.items.len);
        try std.testing.expectEqual(mother_record_before, genebank.genotypes.items[genebank.lookup_index(mother.birth_genotype).?]);
    }
}

test "simulation: divide deduplicates identical daughters, marks breeds_true, and keeps first replication metrics" {
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: TestSimulation = undefined;
    sim.init(&genebank);

    const mother_genome = [_]Instruction{ .nop_0, .inc_a, .inc_b, .divide };
    const mother_slot = try sim.inoculate(&mother_genome, 0);
    const mother = &sim.creatures[mother_slot].?;
    const mother_id = creature_module.GenotypeId{ .size = 4, .code = "aaa".* };
    try std.testing.expectEqual(mother_id, mother.birth_genotype);

    // First division produces an exact copy of the mother's genome.
    sim.mal_request(4, mother);
    const first_alloc = mother.daughter_alloc.?;
    @memcpy(sim.soup.memory[first_alloc.start .. first_alloc.start + first_alloc.len], &mother_genome);
    mother.daughter_copies = 4;
    mother.errors = 2;
    mother.instructions_executed = 55;
    sim.instructions_executed = 100;

    const first_child_slot = sim.free_slots.getLast();
    try sim.divide(mother);

    const first_child = &sim.creatures[first_child_slot].?;
    try std.testing.expectEqual(mother_id, first_child.birth_genotype);
    try std.testing.expectEqual(@as(?creature_module.GenotypeId, mother_id), first_child.parent_genotype);
    try std.testing.expectEqual(@as(u16, 0), mother.daughter_copies);
    try std.testing.expectEqual(@as(usize, 1), genebank.genotypes.items.len);

    const first_metrics = ReplicationMetrics{ .instructions = 55, .errors = 2, .copies = 4 };
    var mother_record = genebank.genotypes.items[genebank.lookup_index(mother_id).?];
    try std.testing.expectEqual(@as(u16, 2), mother_record.live_count);
    try std.testing.expectEqual(@as(u16, 2), mother_record.births);
    try std.testing.expectEqual(@as(u16, 1), mother_record.replications);
    try std.testing.expect(mother_record.breeds_true);
    try std.testing.expectEqual(@as(?ReplicationMetrics, first_metrics), mother_record.first_replication);

    // Second division produces a mutated daughter with different counters.
    sim.mal_request(4, mother);
    const second_alloc = mother.daughter_alloc.?;
    var mutant_genome = mother_genome;
    mutant_genome[3] = .zero;
    @memcpy(sim.soup.memory[second_alloc.start .. second_alloc.start + second_alloc.len], &mutant_genome);
    mother.daughter_copies = 7;
    mother.errors = 9;
    mother.instructions_executed = 120;
    sim.instructions_executed = 200;

    const second_child_slot = sim.free_slots.getLast();
    try sim.divide(mother);

    const mutant_id = creature_module.GenotypeId{ .size = 4, .code = "aab".* };
    const second_child = &sim.creatures[second_child_slot].?;
    try std.testing.expectEqual(mutant_id, second_child.birth_genotype);
    try std.testing.expectEqual(@as(?creature_module.GenotypeId, mother_id), second_child.parent_genotype);
    try std.testing.expectEqual(@as(usize, 2), genebank.genotypes.items.len);

    // Mother keeps breeds_true and her first replication metrics.
    mother_record = genebank.genotypes.items[genebank.lookup_index(mother_id).?];
    try std.testing.expectEqual(@as(u16, 2), mother_record.live_count);
    try std.testing.expectEqual(@as(u16, 2), mother_record.births);
    try std.testing.expectEqual(@as(u16, 2), mother_record.replications);
    try std.testing.expect(mother_record.breeds_true);
    try std.testing.expectEqual(@as(?ReplicationMetrics, first_metrics), mother_record.first_replication);

    const mutant_record = genebank.genotypes.items[genebank.lookup_index(mutant_id).?];
    try std.testing.expectEqualSlices(Instruction, &mutant_genome, mutant_record.genome);
    try std.testing.expectEqual(@as(?creature_module.GenotypeId, mother_id), mutant_record.parent);
    try std.testing.expectEqual(@as(u64, 200), mutant_record.origin_time);
    try std.testing.expectEqual(@as(u16, 1), mutant_record.live_count);
    try std.testing.expectEqual(@as(u16, 1), mutant_record.births);
    try std.testing.expectEqual(@as(u16, 0), mutant_record.replications);
    try std.testing.expect(!mutant_record.breeds_true);
    try std.testing.expectEqual(null, mutant_record.first_replication);
    try simulationTestPopulation(&sim);
}

test "simulation: divide records mutated daughter against mother's birth genotype even if mother's code changed" {
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: TestSimulation = undefined;
    sim.init(&genebank);

    const original_genome = [_]Instruction{ .nop_0, .inc_a, .inc_b, .divide };
    const mother_slot = try sim.inoculate(&original_genome, 0);
    const mother = &sim.creatures[mother_slot].?;
    const mother_id = creature_module.GenotypeId{ .size = 4, .code = "aaa".* };

    // Alter the mother's live memory after birth; her birth genotype must not change.
    sim.soup.memory[0] = .zero;
    sim.mal_request(4, mother);
    const daughter_alloc = mother.daughter_alloc.?;
    const mutated_genome = [_]Instruction{ .zero, .inc_a, .inc_b, .divide };
    @memcpy(sim.soup.memory[daughter_alloc.start .. daughter_alloc.start + daughter_alloc.len], &mutated_genome);
    mother.daughter_copies = 4;
    mother.errors = 1;
    mother.instructions_executed = 30;
    sim.instructions_executed = 75;

    const child_slot = sim.free_slots.getLast();
    try sim.divide(mother);

    const child_id = creature_module.GenotypeId{ .size = 4, .code = "aab".* };
    const child = &sim.creatures[child_slot].?;
    try std.testing.expectEqual(mother_id, mother.birth_genotype);
    try std.testing.expectEqual(child_id, child.birth_genotype);
    try std.testing.expectEqual(@as(?creature_module.GenotypeId, mother_id), child.parent_genotype);
    try std.testing.expectEqual(@as(usize, 2), genebank.genotypes.items.len);

    const mother_record = genebank.genotypes.items[genebank.lookup_index(mother_id).?];
    try std.testing.expectEqual(@as(u16, 1), mother_record.replications);
    try std.testing.expect(!mother_record.breeds_true);
    try std.testing.expectEqual(@as(?ReplicationMetrics, .{ .instructions = 30, .errors = 1, .copies = 4 }), mother_record.first_replication);

    const child_record = genebank.genotypes.items[genebank.lookup_index(child_id).?];
    try std.testing.expectEqualSlices(Instruction, &mutated_genome, child_record.genome);
    try std.testing.expectEqual(@as(?creature_module.GenotypeId, mother_id), child_record.parent);
    try std.testing.expectEqual(@as(u64, 75), child_record.origin_time);
    try std.testing.expectEqual(@as(u16, 1), child_record.live_count);
    try std.testing.expectEqual(@as(u16, 1), child_record.births);
    try simulationTestPopulation(&sim);
}

test "simulation: divide records daughter genome before the same step's cosmic ray" {
    const config = comptime blk: {
        var config = simulation_test_config;
        config.cosmic_rate = 1;
        config.mutation_bit_flip_fraction = 1;
        config.reaper_threshold = 0.99;
        break :blk config;
    };
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: Simulation(config) = undefined;
    sim.init(&genebank);

    const mother_slot = try sim.inoculate(&.{ .divide, .nop_0 }, 0);
    const mother = &sim.creatures[mother_slot].?;
    sim.mal_request(14, mother);
    const alloc = mother.daughter_alloc.?;

    // Pick a deterministic generator state whose cosmic ray strikes inside the daughter.
    var hit_address: u16 = 0;
    var seed: u64 = 1;
    while (true) : (seed += 1) {
        sim.rng = std.Random.Xoshiro256.init(seed);
        var probe_rng = sim.rng;
        var probe_memory = sim.soup.memory;
        hit_address = cosmic_ray_mutation(probe_rng.random(), &probe_memory, config.cosmic_rate, config.mutation_bit_flip_fraction).?;
        if (hit_address >= alloc.start and hit_address < alloc.start + alloc.len) break;
    }

    var pre_cosmic_genome: [14]Instruction = undefined;
    @memcpy(&pre_cosmic_genome, sim.soup.memory[alloc.start .. alloc.start + alloc.len]);

    const child_slot = sim.free_slots.getLast();
    try std.testing.expect(try sim.step());

    // The cosmic ray did mutate the daughter's cell in the soup...
    try std.testing.expect(sim.soup.memory[hit_address] != pre_cosmic_genome[hit_address - alloc.start]);

    // ...but the genebank captured the daughter's pre-cosmic genome.
    const child = &sim.creatures[child_slot].?;
    const child_record = genebank.genotypes.items[genebank.lookup_index(child.birth_genotype).?];
    try std.testing.expectEqualSlices(Instruction, &pre_cosmic_genome, child_record.genome);
    try simulationTestPopulation(&sim);
}

test "simulation: divide is atomic on genebank OutOfMemory without VM error or lost slot" {
    // Case 1: fail at every allocation point of record_birth during a direct divide call.
    {
        var failures_tested: usize = 0;
        var fail_offset: usize = 0;
        while (true) : (fail_offset += 1) {
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
            var genebank: Genebank = undefined;
            genebank.init(failing.allocator());
            defer genebank.deinit();
            var sim: TestSimulation = undefined;
            sim.init(&genebank);

            const mother_slot = try sim.inoculate(&.{ .nop_0, .nop_0 }, 0);
            const mother = &sim.creatures[mother_slot].?;
            sim.mal_request(3, mother);
            mother.daughter_copies = 3;

            const before = try simulationTestSnapshot(&sim);
            const genotypes_before = genebank.genotypes.items.len;
            const mother_record_before = genebank.genotypes.items[genebank.lookup_index(mother.birth_genotype).?];

            failing.fail_index = failing.alloc_index + fail_offset;
            if (sim.divide(mother)) |_| {
                try std.testing.expectEqual(@as(usize, 2), genebank.genotypes.items.len);
                try simulationTestPopulation(&sim);
                break;
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                failures_tested += 1;

                // No VM error, no lost slot or identity, daughter kept, genebank unchanged.
                try std.testing.expectEqualDeep(before, try simulationTestSnapshot(&sim));
                try std.testing.expectEqual(genotypes_before, genebank.genotypes.items.len);
                try std.testing.expectEqual(mother_record_before, genebank.genotypes.items[genebank.lookup_index(mother.birth_genotype).?]);

                // Once memory is available again, retrying succeeds with the first label.
                failing.fail_index = std.math.maxInt(usize);
                const child_slot = sim.free_slots.getLast();
                try sim.divide(mother);
                try std.testing.expectEqual(creature_module.GenotypeId{ .size = 3, .code = "aaa".* }, sim.creatures[child_slot].?.birth_genotype);
                try simulationTestPopulation(&sim);
            }
        }
        // At least the genome copy and the new size-class list allocate here
        // (the top-level collections already have capacity from inoculate).
        try std.testing.expect(failures_tested >= 2);
    }

    // Case 2: OutOfMemory during step() propagates out without recording a VM error or losing state.
    {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var genebank: Genebank = undefined;
        genebank.init(failing.allocator());
        defer genebank.deinit();
        var sim: TestSimulation = undefined;
        sim.init(&genebank);

        const mother_slot = try sim.inoculate(&.{ .divide, .nop_0 }, 0);
        const mother = &sim.creatures[mother_slot].?;
        sim.mal_request(3, mother);
        mother.daughter_copies = 3;
        const daughter_alloc = mother.daughter_alloc;
        const free_slots_before = sim.free_slots.items.len;
        const next_id_before = sim.next_organism_id;
        const owners_before = sim.soup.owner;
        const genotypes_before = genebank.genotypes.items.len;

        failing.fail_index = failing.alloc_index;
        try std.testing.expectError(error.OutOfMemory, sim.step());

        try std.testing.expectEqual(@as(u8, 0), mother.cpu.fl);
        try std.testing.expectEqual(@as(u32, 0), mother.errors);
        try std.testing.expectEqualDeep(daughter_alloc, mother.daughter_alloc);
        try std.testing.expectEqual(@as(u16, 3), mother.daughter_copies);
        try std.testing.expectEqual(free_slots_before, sim.free_slots.items.len);
        try std.testing.expectEqual(next_id_before, sim.next_organism_id);
        try std.testing.expectEqualSlices(?u16, &owners_before, &sim.soup.owner);
        try std.testing.expectEqual(genotypes_before, genebank.genotypes.items.len);
        try std.testing.expectEqual(@as(u16, 0), genebank.genotypes.items[genebank.lookup_index(mother.birth_genotype).?].replications);
        try simulationTestPopulation(&sim);
    }
}

test "simulation: divide is atomic on GenotypeLabelsExhausted and still accepts known genomes" {
    const genomeFromIndex = struct {
        fn build(index: usize) [3]Instruction {
            return .{
                @enumFromInt(@as(u8, @intCast(index % 32))),
                @enumFromInt(@as(u8, @intCast((index / 32) % 32))),
                @enumFromInt(@as(u8, @intCast((index / 1024) % 32))),
            };
        }
    }.build;

    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: TestSimulation = undefined;
    sim.init(&genebank);

    const mother_slot = try sim.inoculate(&.{ .nop_0, .nop_0 }, 0);
    const mother = &sim.creatures[mother_slot].?;

    const max_labels = 17576;
    for (0..max_labels) |i| {
        const g = genomeFromIndex(i);
        _ = try genebank.record_birth(&g, null, i);
    }

    sim.mal_request(3, mother);
    const alloc = mother.daughter_alloc.?;
    const overflow_genome = genomeFromIndex(max_labels);
    @memcpy(sim.soup.memory[alloc.start .. alloc.start + alloc.len], &overflow_genome);

    const before = try simulationTestSnapshot(&sim);
    try std.testing.expectError(error.GenotypeLabelsExhausted, sim.divide(mother));
    try std.testing.expectEqualDeep(before, try simulationTestSnapshot(&sim));
    try std.testing.expectEqual(@as(usize, 1 + max_labels), genebank.genotypes.items.len);

    // An already-registered genome in the full size class still divides cleanly.
    const known_genome = genomeFromIndex(0);
    @memcpy(sim.soup.memory[alloc.start .. alloc.start + alloc.len], &known_genome);
    const child_slot = sim.free_slots.getLast();
    try sim.divide(mother);

    const known_id = creature_module.GenotypeId{ .size = 3, .code = "aaa".* };
    const child = &sim.creatures[child_slot].?;
    try std.testing.expectEqual(known_id, child.birth_genotype);
    try std.testing.expectEqual(@as(?creature_module.GenotypeId, mother.birth_genotype), child.parent_genotype);
    const known_record = genebank.genotypes.items[genebank.lookup_index(known_id).?];
    try std.testing.expectEqual(@as(u16, 2), known_record.live_count);
    try std.testing.expectEqual(@as(u16, 2), known_record.births);
    try simulationTestPopulation(&sim);
}

test "simulation: death frees both allocations preserves code and handles current budget" {
    inline for (.{ false, true }) |kill_current| {
        var genebank: Genebank = undefined;
        genebank.init(std.testing.allocator);
        defer genebank.deinit();
        var sim: TestSimulation = undefined;
        sim.init(&genebank);
        const a = try sim.inoculate(&.{ .inc_a, .inc_b }, 0);
        const b = try sim.inoculate(&.{.zero}, 8);
        const victim = if (kill_current) a else b;
        const victim_genotype = sim.creatures[victim].?.birth_genotype;
        sim.mal_request(3, &sim.creatures[victim].?);
        const memory = sim.soup.memory;
        sim.slice_remaining = 7;
        const time = sim.instructions_executed;
        const next_identity = sim.next_organism_id;
        try sim.kill(&sim.creatures[victim].?);
        try std.testing.expectEqualSlices(Instruction, &memory, &sim.soup.memory);
        try std.testing.expectEqual(@as(u16, if (kill_current) 1 else 2), sim.occupied_cells);
        try std.testing.expectEqual(@as(u64, if (kill_current) 0 else 7), sim.slice_remaining);
        try std.testing.expectEqual(time, sim.instructions_executed);
        try std.testing.expectEqual(next_identity, sim.next_organism_id);
        try std.testing.expectEqual(victim, sim.free_slots.getLast());
        const survivor = if (kill_current) b else a;
        try std.testing.expectEqual(@as(u16, 0), genebank.genotypes.items[genebank.lookup_index(victim_genotype).?].live_count);
        try std.testing.expectEqual(@as(u16, 1), genebank.genotypes.items[genebank.lookup_index(sim.creatures[survivor].?.birth_genotype).?].live_count);
        try simulationTestOrder(&sim, "slicer_node", &.{survivor});
        try simulationTestOrder(&sim, "reaper_node", &.{survivor});
        try std.testing.expectEqual(survivor, sim.scheduler.current_creature().?.slot_id);
        try simulationTestPopulation(&sim);
        try simulationTestCensus(&sim);
    }
}

test "simulation: mutating a living creature's code does not change its genotype and death counts against birth genotype" {
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: TestSimulation = undefined;
    sim.init(&genebank);

    const genome_a = [_]Instruction{ .nop_0, .inc_a, .inc_b };
    const genome_b = [_]Instruction{ .nop_1, .inc_a, .inc_b };
    const unseen_genome = [_]Instruction{ .zero, .or1, .shl };

    const slot_a = try sim.inoculate(&genome_a, 0);
    const slot_b = try sim.inoculate(&genome_b, 6);
    const id_a = creature_module.GenotypeId{ .size = 3, .code = "aaa".* };
    const id_b = creature_module.GenotypeId{ .size = 3, .code = "aab".* };
    try std.testing.expectEqual(id_a, sim.creatures[slot_a].?.birth_genotype);
    try std.testing.expectEqual(id_b, sim.creatures[slot_b].?.birth_genotype);
    try simulationTestCensus(&sim);

    // Overwrite creature A's live memory with creature B's genome.
    // A's birth genotype must stay 0003aaa and killing A must decrement 0003aaa, not 0003aab.
    @memcpy(sim.soup.memory[0..3], &genome_b);
    try std.testing.expectEqual(id_a, sim.creatures[slot_a].?.birth_genotype);
    try std.testing.expectEqualSlices(Instruction, &genome_a, genebank.genotypes.items[genebank.lookup_index(id_a).?].genome);
    try simulationTestCensus(&sim);

    try sim.kill(&sim.creatures[slot_a].?);
    try std.testing.expectEqual(@as(usize, 2), genebank.genotypes.items.len);
    try std.testing.expectEqual(@as(u16, 0), genebank.genotypes.items[genebank.lookup_index(id_a).?].live_count);
    try std.testing.expectEqual(@as(u16, 1), genebank.genotypes.items[genebank.lookup_index(id_a).?].births);
    try std.testing.expectEqual(@as(u16, 1), genebank.genotypes.items[genebank.lookup_index(id_b).?].live_count);
    try simulationTestCensus(&sim);

    // Overwrite creature B's live memory with an unseen genome; killing B must decrement 0003aab
    // and must not register the unseen genome.
    @memcpy(sim.soup.memory[6..9], &unseen_genome);
    try std.testing.expectEqual(id_b, sim.creatures[slot_b].?.birth_genotype);
    try sim.kill(&sim.creatures[slot_b].?);
    try std.testing.expectEqual(@as(usize, 2), genebank.genotypes.items.len);
    try std.testing.expectEqual(@as(u16, 0), genebank.genotypes.items[genebank.lookup_index(id_b).?].live_count);
    try simulationTestCensus(&sim);

    // A later birth of genome A reuses its original name 0003aaa.
    const reborn = try sim.inoculate(&genome_a, 0);
    try std.testing.expectEqual(id_a, sim.creatures[reborn].?.birth_genotype);
    try std.testing.expectEqual(@as(u16, 1), genebank.genotypes.items[genebank.lookup_index(id_a).?].live_count);
    try std.testing.expectEqual(@as(u16, 2), genebank.genotypes.items[genebank.lookup_index(id_a).?].births);
    try simulationTestCensus(&sim);
}

test "simulation: a new creature in a reused slot gets its own genotype" {
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: TestSimulation = undefined;
    sim.init(&genebank);

    const genome_a = [_]Instruction{ .nop_0, .inc_a };
    const genome_b = [_]Instruction{ .nop_0, .inc_b };
    const genome_c = [_]Instruction{ .nop_0, .inc_c };
    const genome_d = [_]Instruction{ .nop_0, .dec_c };

    const slot_a = try sim.inoculate(&genome_a, 0);
    const slot_b = try sim.inoculate(&genome_b, 4);
    const id_a = creature_module.GenotypeId{ .size = 2, .code = "aaa".* };
    const id_b = creature_module.GenotypeId{ .size = 2, .code = "aab".* };
    const id_c = creature_module.GenotypeId{ .size = 2, .code = "aac".* };
    const id_d = creature_module.GenotypeId{ .size = 2, .code = "aad".* };

    // Free slot_a and reuse it through inoculate with a distinct genome.
    try sim.kill(&sim.creatures[slot_a].?);
    const reused_inoc = try sim.inoculate(&genome_c, 0);
    try std.testing.expectEqual(slot_a, reused_inoc);
    try std.testing.expectEqual(id_c, sim.creatures[reused_inoc].?.birth_genotype);
    try std.testing.expectEqual(null, sim.creatures[reused_inoc].?.parent_genotype);
    try std.testing.expectEqual(@as(u16, 0), genebank.genotypes.items[genebank.lookup_index(id_a).?].live_count);
    try std.testing.expectEqual(@as(u16, 1), genebank.genotypes.items[genebank.lookup_index(id_c).?].live_count);
    try simulationTestCensus(&sim);

    // Free slot_a again and reuse it through divide with another distinct genome.
    try sim.kill(&sim.creatures[reused_inoc].?);
    const mother = &sim.creatures[slot_b].?;
    sim.mal_request(2, mother);
    const alloc = mother.daughter_alloc.?;
    @memcpy(sim.soup.memory[alloc.start .. alloc.start + alloc.len], &genome_d);
    try sim.divide(mother);

    const daughter = &sim.creatures[slot_a].?;
    try std.testing.expectEqual(slot_a, daughter.slot_id);
    try std.testing.expectEqual(id_d, daughter.birth_genotype);
    try std.testing.expectEqual(@as(?creature_module.GenotypeId, id_b), daughter.parent_genotype);
    try std.testing.expectEqual(@as(u16, 0), genebank.genotypes.items[genebank.lookup_index(id_a).?].live_count);
    try std.testing.expectEqual(@as(u16, 0), genebank.genotypes.items[genebank.lookup_index(id_c).?].live_count);
    try std.testing.expectEqual(@as(u16, 1), genebank.genotypes.items[genebank.lookup_index(id_d).?].live_count);
    try simulationTestCensus(&sim);

    // Killing the reused slot decrements its own birth genotype, not an earlier occupant's.
    try sim.kill(daughter);
    try std.testing.expectEqual(@as(u16, 0), genebank.genotypes.items[genebank.lookup_index(id_d).?].live_count);
    try std.testing.expectEqual(@as(u16, 1), genebank.genotypes.items[genebank.lookup_index(id_b).?].live_count);
    try simulationTestCensus(&sim);
}

test "simulation: changing one ancestor daughter cell before divide gives 0080aab with parent 0080aaa" {
    const ancestor = @import("ancestor.zig").ancestor_genome;
    const config = comptime blk: {
        var config = simulation_test_config;
        config.soup_size = 256;
        config.reaper_threshold = 0.9;
        config.min_creature_size = 12;
        config.min_copied_fraction = 0.5;
        break :blk config;
    };
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: Simulation(config) = undefined;
    sim.init(&genebank);

    const mother_slot = try sim.inoculate(&ancestor, 0);
    const mother = &sim.creatures[mother_slot].?;
    const ancestor_id = creature_module.GenotypeId{ .size = 80, .code = "aaa".* };
    const mutant_id = creature_module.GenotypeId{ .size = 80, .code = "aab".* };
    try std.testing.expectEqual(ancestor_id, mother.birth_genotype);
    try std.testing.expectEqual(null, mother.parent_genotype);

    sim.mal_request(80, mother);
    const alloc = mother.daughter_alloc.?;
    var mutated = ancestor;
    mutated[0] = if (ancestor[0] == .nop_0) .nop_1 else .nop_0;
    @memcpy(sim.soup.memory[alloc.start .. alloc.start + alloc.len], &mutated);
    mother.daughter_copies = 80;

    const child_slot = sim.free_slots.getLast();
    try sim.divide(mother);

    const child = &sim.creatures[child_slot].?;
    try std.testing.expectEqual(mutant_id, child.birth_genotype);
    try std.testing.expectEqual(@as(?creature_module.GenotypeId, ancestor_id), child.parent_genotype);

    const mother_record = genebank.genotypes.items[genebank.lookup_index(ancestor_id).?];
    try std.testing.expectEqual(@as(u16, 1), mother_record.live_count);
    try std.testing.expectEqual(@as(u16, 1), mother_record.replications);
    try std.testing.expect(!mother_record.breeds_true);
    try std.testing.expectEqual(@as(u16, 80), mother_record.first_replication.?.copies);

    const mutant_record = genebank.genotypes.items[genebank.lookup_index(mutant_id).?];
    try std.testing.expectEqualSlices(Instruction, &mutated, mutant_record.genome);
    try std.testing.expectEqual(@as(?creature_module.GenotypeId, ancestor_id), mutant_record.parent);
    try std.testing.expectEqual(@as(u16, 1), mutant_record.live_count);
    try std.testing.expectEqual(@as(u16, 1), mutant_record.births);

    var entries = try genebank.census(std.testing.allocator);
    defer entries.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(genebank_module.CensusEntry, &.{
        .{ .id = ancestor_id, .live_count = 1 },
        .{ .id = mutant_id, .live_count = 1 },
    }, entries.items);
    try simulationTestPopulation(&sim);
    try simulationTestCensus(&sim);
}

test "simulation: invalid deaths validate all memory before changing state" {
    const Case = enum { empty_mother, outside_mother, over_end_mother, empty_daughter, outside_daughter, over_end_daughter, overlap, foreign_mother, foreign_daughter };
    inline for (std.meta.tags(Case)) |case| {
        var genebank: Genebank = undefined;
        genebank.init(std.testing.allocator);
        defer genebank.deinit();
        var sim: TestSimulation = undefined;
        sim.init(&genebank);
        const a = try sim.inoculate(&.{ .nop_0, .nop_0 }, 0);
        const victim = &sim.creatures[a].?;
        sim.mal_request(3, victim);
        switch (case) {
            .empty_mother => victim.mother_alloc.len = 0,
            .outside_mother => victim.mother_alloc = .{ .start = 16, .len = 1 },
            .over_end_mother => victim.mother_alloc = .{ .start = 15, .len = 2 },
            .empty_daughter => victim.daughter_alloc.?.len = 0,
            .outside_daughter => victim.daughter_alloc = .{ .start = 16, .len = 1 },
            .over_end_daughter => victim.daughter_alloc = .{ .start = 15, .len = 2 },
            .overlap => victim.daughter_alloc = .{ .start = 1, .len = 2 },
            .foreign_mother => sim.soup.owner[1] = 7,
            .foreign_daughter => sim.soup.owner[4] = 7,
        }
        const before = try simulationTestSnapshot(&sim);
        const record_before = genebank.genotypes.items[genebank.lookup_index(victim.birth_genotype).?];
        const expected_error = switch (case) {
            .foreign_mother, .foreign_daughter => error.PermissionError,
            else => error.InvalidAllocation,
        };
        try std.testing.expectError(expected_error, sim.kill(victim));
        try std.testing.expectEqualDeep(before, try simulationTestSnapshot(&sim));
        try std.testing.expectEqual(record_before, genebank.genotypes.items[genebank.lookup_index(victim.birth_genotype).?]);
    }
}

test "simulation: death rejects detached inactive and out of range creature pointers" {
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: TestSimulation = undefined;
    sim.init(&genebank);
    const id = try sim.inoculate(&.{.zero}, 0);
    // Construct a detached value without copying an unused CPU stack.
    var detached: @TypeOf(sim.creatures[id].?) = .{
        .slot_id = id,
        .organism_id = 0,
        .cpu = .{},
        .mother_alloc = .{ .start = 0, .len = 1 },
        .daughter_alloc = null,
        .birth_genotype = .{ .size = 1, .code = "aaa".* },
        .parent_genotype = null,
        .origin_time = 0,
    };
    const before = try simulationTestSnapshot(&sim);
    const record_before = genebank.genotypes.items[0];
    try std.testing.expectError(error.PermissionError, sim.kill(&detached));
    try std.testing.expectEqualDeep(before, try simulationTestSnapshot(&sim));
    try std.testing.expectEqual(record_before, genebank.genotypes.items[0]);
    detached.slot_id = 1;
    try std.testing.expectError(error.InvalidAllocation, sim.kill(&detached));
    try std.testing.expectEqualDeep(before, try simulationTestSnapshot(&sim));
    try std.testing.expectEqual(record_before, genebank.genotypes.items[0]);
    detached.slot_id = 16;
    try std.testing.expectError(error.InvalidAllocation, sim.kill(&detached));
    try std.testing.expectEqualDeep(before, try simulationTestSnapshot(&sim));
    try std.testing.expectEqual(record_before, genebank.genotypes.items[0]);
    try simulationTestCensus(&sim);
}

test "simulation: CPU faults and lifecycle failures count once and next success clears flag" {
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: TestSimulation = undefined;
    sim.init(&genebank);
    _ = try sim.inoculate(&.{.nop_0}, 8);
    _ = try sim.inoculate(&.{.nop_0}, 10);
    const id = try sim.inoculate(&.{ .pop_ax, .inc_a, .mal, .divide }, 0);
    sim.scheduler.advance();
    sim.scheduler.advance();
    sim.slice_remaining = 4;
    sim.instructions_executed = 10;
    const creature = &sim.creatures[id].?;
    creature.cpu.ax = 17;
    try std.testing.expect(try sim.step());
    try std.testing.expectEqual(@as(u16, 17), creature.cpu.ax);
    try std.testing.expectEqual(@as(u16, 0), creature.cpu.sp);
    try std.testing.expectEqual(@as(u8, 1), creature.cpu.fl);
    try std.testing.expectEqual(@as(u32, 1), creature.errors);
    try std.testing.expectEqual(@as(u16, 1), creature.cpu.ip);
    try std.testing.expectEqual(@as(u64, 1), creature.instructions_executed);
    try std.testing.expectEqual(@as(u64, 11), sim.instructions_executed);
    try simulationTestOrder(&sim, "reaper_node", &.{ 0, 2, 1 });
    try std.testing.expect(try sim.step());
    try std.testing.expectEqual(@as(u16, 18), creature.cpu.ax);
    try std.testing.expectEqual(@as(u8, 0), creature.cpu.fl);
    try std.testing.expectEqual(@as(u32, 1), creature.errors);
    try std.testing.expectEqual(@as(u16, 2), creature.cpu.ip);
    // cx is zero: CPU requests mal, then the simulation rejects it once.
    try std.testing.expect(try sim.step());
    try std.testing.expectEqual(@as(u32, 2), creature.errors);
    try std.testing.expectEqual(@as(u8, 1), creature.cpu.fl);
    try std.testing.expectEqual(@as(u16, 3), creature.cpu.ip);
    try std.testing.expectEqual(null, creature.daughter_alloc);
    try simulationTestOrder(&sim, "reaper_node", &.{ 2, 0, 1 });
    // Missing daughter is rejected by the CPU, without a second lifecycle error.
    try std.testing.expect(try sim.step());
    try std.testing.expectEqual(@as(u32, 3), creature.errors);
    try std.testing.expectEqual(@as(u8, 1), creature.cpu.fl);
    try std.testing.expectEqual(@as(u16, 4), creature.cpu.ip);
    try std.testing.expectEqual(@as(u64, 4), creature.instructions_executed);
    try std.testing.expectEqual(@as(u64, 14), sim.instructions_executed);
    try simulationTestPopulation(&sim);
}

test "simulation: simulation rejected divide advances and records exactly one error" {
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: TestSimulation = undefined;
    sim.init(&genebank);
    const id = try sim.inoculate(&.{ .divide, .inc_a }, 0);
    const creature = &sim.creatures[id].?;
    // Non-null means CPU forwards this to the simulation for validation.
    creature.daughter_alloc = .{ .start = 15, .len = 2 };
    var expected = try simulationTestSnapshot(&sim);
    expected.time = 1;
    expected.remaining = 1;
    expected.creatures[id].?.ip = 1;
    expected.creatures[id].?.fl = 1;
    expected.creatures[id].?.errors = 1;
    expected.creatures[id].?.executed = 1;
    const genotypes_before = genebank.genotypes.items.len;
    const mother_record_before = genebank.genotypes.items[genebank.lookup_index(creature.birth_genotype).?];
    try std.testing.expect(try sim.step());
    try std.testing.expectEqualDeep(expected, try simulationTestSnapshot(&sim));
    try std.testing.expectEqual(genotypes_before, genebank.genotypes.items.len);
    try std.testing.expectEqual(mother_record_before, genebank.genotypes.items[genebank.lookup_index(creature.birth_genotype).?]);
}

test "simulation: successful addressing dispatches exactly one hard instruction reward" {
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: TestSimulation = undefined;
    sim.init(&genebank);
    @memset(&sim.soup.memory, .inc_a);
    const id = try sim.inoculate(&.{ .adrf, .nop_0, .inc_a }, 0);
    _ = try sim.inoculate(&.{.nop_0}, 8);
    _ = try sim.inoculate(&.{.nop_0}, 10);
    sim.soup.memory[4] = .nop_1;
    sim.creatures[id].?.cpu.fl = 1;
    const memory = sim.soup.memory;
    try std.testing.expect(try sim.step());
    const creature = &sim.creatures[id].?;
    try std.testing.expectEqual(@as(u16, 5), creature.cpu.ax);
    try std.testing.expectEqual(@as(u16, 1), creature.cpu.cx);
    try std.testing.expectEqual(@as(u16, 2), creature.cpu.ip);
    try std.testing.expectEqual(@as(u8, 0), creature.cpu.fl);
    try std.testing.expectEqual(@as(u32, 0), creature.errors);
    try std.testing.expectEqual(@as(u64, 1), creature.instructions_executed);
    try std.testing.expectEqual(@as(u64, 1), sim.instructions_executed);
    try std.testing.expectEqualSlices(Instruction, &memory, &sim.soup.memory);
    try simulationTestOrder(&sim, "reaper_node", &.{ 1, 0, 2 });
    try simulationTestPopulation(&sim);
}

test "simulation: permitted copies count once and denied copies preserve code and registers" {
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: TestSimulation = undefined;
    sim.init(&genebank);
    const id = try sim.inoculate(&.{ .mov_iab, .mov_iab, .inc_a }, 0);
    _ = try sim.inoculate(&.{.zero}, 10);
    const creature = &sim.creatures[id].?;
    creature.cpu.ax = 2;
    creature.cpu.bx = 10;
    try std.testing.expect(try sim.step());
    try std.testing.expectEqual(Instruction.zero, sim.soup.memory[2]);
    try std.testing.expectEqual(@as(u64, 1), creature.instructions_copied);
    try std.testing.expectEqual(@as(u16, 2), creature.cpu.ax);
    try std.testing.expectEqual(@as(u16, 10), creature.cpu.bx);
    try std.testing.expectEqual(@as(u8, 0), creature.cpu.fl);
    creature.cpu.ax = 10;
    creature.cpu.bx = 0;
    const bytes = sim.soup.memory;
    try std.testing.expect(try sim.step());
    try std.testing.expectEqualSlices(Instruction, &bytes, &sim.soup.memory);
    try std.testing.expectEqual(@as(u64, 1), creature.instructions_copied);
    try std.testing.expectEqual(@as(u64, 2), creature.instructions_executed);
    try std.testing.expectEqual(@as(u64, 2), sim.instructions_executed);
    try std.testing.expectEqual(@as(u16, 10), creature.cpu.ax);
    try std.testing.expectEqual(@as(u16, 0), creature.cpu.bx);
    try std.testing.expectEqual(@as(u16, 2), creature.cpu.ip);
    try std.testing.expectEqual(@as(u8, 1), creature.cpu.fl);
    try std.testing.expectEqual(@as(u32, 1), creature.errors);
    try simulationTestPopulation(&sim);
}

test "simulation: a successful copy applies exactly the copy error its generator dictates" {
    // Rate 1 hits on every copy; fraction 1 makes every hit a single bit flip.
    const config = comptime blk: {
        var config = simulation_test_config;
        config.copy_error_rate = 1;
        config.mutation_bit_flip_fraction = 1;
        break :blk config;
    };
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: Simulation(config) = undefined;
    sim.init(&genebank);
    const id = try sim.inoculate(&.{ .mov_iab, .inc_a }, 0);
    _ = try sim.inoculate(&.{.zero}, 10);
    const creature = &sim.creatures[id].?;
    creature.cpu.ax = 1;
    creature.cpu.bx = 10;

    // Replay the step on copies: the plain copy, then the copy trial at the destination.
    var expected_rng = sim.rng;
    var expected_memory = sim.soup.memory;
    expected_memory[1] = .zero;
    try std.testing.expect(copy_error_mutation(expected_rng.random(), &expected_memory, 1, config.copy_error_rate, config.mutation_bit_flip_fraction));
    const owners_before = sim.soup.owner;

    try std.testing.expect(try sim.step());

    try std.testing.expectEqualSlices(Instruction, &expected_memory, &sim.soup.memory);
    try std.testing.expectEqual(expected_rng.s, sim.rng.s);
    // Only the destination differs from the source, and the source is untouched.
    try std.testing.expectEqual(Instruction.zero, sim.soup.memory[10]);
    try std.testing.expectEqual(@as(u8, 1), @popCount(@intFromEnum(Instruction.zero) ^ @intFromEnum(sim.soup.memory[1])));
    try std.testing.expectEqualSlices(?u16, &owners_before, &sim.soup.owner);
    try std.testing.expectEqual(@as(u64, 1), creature.instructions_copied);
    try std.testing.expectEqual(@as(u8, 0), creature.cpu.fl);
    try std.testing.expectEqual(@as(u32, 0), creature.errors);
    try std.testing.expectEqual(@as(u16, 1), creature.cpu.ax);
    try std.testing.expectEqual(@as(u16, 10), creature.cpu.bx);
    try simulationTestPopulation(&sim);
}

test "simulation: the copy trial draws before the same step's cosmic trial" {
    const config = comptime blk: {
        var config = simulation_test_config;
        config.copy_error_rate = 1;
        config.cosmic_rate = 1;
        config.mutation_bit_flip_fraction = 0.5;
        break :blk config;
    };
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: Simulation(config) = undefined;
    sim.init(&genebank);
    const id = try sim.inoculate(&.{ .mov_iab, .inc_a }, 0);
    _ = try sim.inoculate(&.{.zero}, 10);
    const creature = &sim.creatures[id].?;
    creature.cpu.ax = 1;
    creature.cpu.bx = 10;

    // Documented order: copy, copy trial, then cosmic trial, all from one generator.
    var expected_rng = sim.rng;
    var expected_memory = sim.soup.memory;
    expected_memory[1] = .zero;
    _ = copy_error_mutation(expected_rng.random(), &expected_memory, 1, config.copy_error_rate, config.mutation_bit_flip_fraction);
    _ = cosmic_ray_mutation(expected_rng.random(), &expected_memory, config.cosmic_rate, config.mutation_bit_flip_fraction);

    try std.testing.expect(try sim.step());

    try std.testing.expectEqualSlices(Instruction, &expected_memory, &sim.soup.memory);
    try std.testing.expectEqual(expected_rng.s, sim.rng.s);
    try simulationTestPopulation(&sim);
}

test "simulation: faulting copies and other instructions draw no copy trial" {
    // Cosmic rays are off, so any generator movement can only come from a copy trial.
    const config = comptime blk: {
        var config = simulation_test_config;
        config.copy_error_rate = 1;
        break :blk config;
    };
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: Simulation(config) = undefined;
    sim.init(&genebank);
    const id = try sim.inoculate(&.{ .mov_iab, .mov_iab, .inc_a }, 0);
    _ = try sim.inoculate(&.{.zero}, 10);
    const creature = &sim.creatures[id].?;
    const rng_before = sim.rng.s;

    // Self-copy: ax and bx normalize to the same owned cell.
    creature.cpu.ax = 2 + simulation_test_config.soup_size;
    creature.cpu.bx = 2;
    var memory = sim.soup.memory;
    try std.testing.expect(try sim.step());
    try std.testing.expectEqualSlices(Instruction, &memory, &sim.soup.memory);
    try std.testing.expectEqual(rng_before, sim.rng.s);
    try std.testing.expectEqual(@as(u8, 1), creature.cpu.fl);
    try std.testing.expectEqual(@as(u32, 1), creature.errors);
    try std.testing.expectEqual(@as(u64, 0), creature.instructions_copied);
    try std.testing.expectEqual(@as(u16, 1), creature.cpu.ip);

    // Denied write: the destination belongs to the other creature.
    creature.cpu.ax = 10;
    creature.cpu.bx = 0;
    memory = sim.soup.memory;
    try std.testing.expect(try sim.step());
    try std.testing.expectEqualSlices(Instruction, &memory, &sim.soup.memory);
    try std.testing.expectEqual(rng_before, sim.rng.s);
    try std.testing.expectEqual(@as(u32, 2), creature.errors);
    try std.testing.expectEqual(@as(u64, 0), creature.instructions_copied);

    // An instruction that is not a copy never triggers a copy trial.
    memory = sim.soup.memory;
    try std.testing.expect(try sim.step());
    try std.testing.expectEqualSlices(Instruction, &memory, &sim.soup.memory);
    try std.testing.expectEqual(rng_before, sim.rng.s);
    try std.testing.expectEqual(@as(u16, 11), creature.cpu.ax);
    try simulationTestPopulation(&sim);
}

test "simulation: split run budgets match one run with copy errors enabled" {
    const config = comptime blk: {
        var config = simulation_test_config;
        config.copy_error_rate = 2;
        config.cosmic_rate = 3;
        config.reaper_threshold = 0.5;
        break :blk config;
    };
    const total: u64 = 60;
    for ([_]u64{ 0, 1, 7, 30, 59, 60 }) |first| {
        var genebank_a: Genebank = undefined;
        genebank_a.init(std.testing.allocator);
        defer genebank_a.deinit();
        var genebank_b: Genebank = undefined;
        genebank_b.init(std.testing.allocator);
        defer genebank_b.deinit();
        var a: Simulation(config) = undefined;
        var b: Simulation(config) = undefined;
        a.init(&genebank_a);
        b.init(&genebank_b);
        for ([_]*Simulation(config){ &a, &b }) |sim| {
            // Both creatures start by repeatedly copying into a cell they own.
            const copier = try sim.inoculate(&.{ .mov_iab, .mov_iab, .mov_iab, .mov_iab }, 0);
            const other = try sim.inoculate(&.{ .mov_iab, .mov_iab }, 8);
            sim.creatures[copier].?.cpu.ax = 3;
            sim.creatures[copier].?.cpu.bx = 8;
            sim.creatures[other].?.cpu.ax = 9;
            sim.creatures[other].?.cpu.bx = 0;
        }

        const whole = try a.run(total);
        const head = try b.run(first);
        const tail = try b.run(total - first);

        try std.testing.expectEqual(whole, head + tail);
        try std.testing.expectEqualDeep(try simulationTestSnapshot(&a), try simulationTestSnapshot(&b));
        try std.testing.expectEqual(a.rng.s, b.rng.s);
        try simulationTestPopulation(&a);
        try simulationTestPopulation(&b);
        try simulationTestCensus(&a);
        try simulationTestEqualCensus(&genebank_a, &genebank_b);
    }
}

// Every instruction M5 subjects to flaws. From all-zero registers, an unflawed run
// leaves ax = 1, bx = 1, cx = 2.
const flaw_test_genome = [_]Instruction{ .inc_a, .inc_b, .inc_c, .dec_c, .sub_ab, .sub_ac, .or1, .shl };

test "simulation: flaws draw nothing when either copy_error_rate or flaw_rate is zero" {
    const configs = comptime .{
        blk: {
            var config = simulation_test_config;
            config.copy_error_rate = 0;
            config.flaw_rate = 1.5;
            break :blk withDerivedFlawInterval(config);
        },
        blk: {
            var config = simulation_test_config;
            config.copy_error_rate = 5;
            config.flaw_rate = 0;
            break :blk withDerivedFlawInterval(config);
        },
    };
    inline for (configs) |config| {
        var genebank: Genebank = undefined;
        genebank.init(std.testing.allocator);
        defer genebank.deinit();
        var sim: Simulation(config) = undefined;
        sim.init(&genebank);
        const id = try sim.inoculate(&flaw_test_genome, 0);
        const creature = &sim.creatures[id].?;
        const rng_before = sim.rng.s;

        for (flaw_test_genome) |_| try std.testing.expect(try sim.step());

        // Copy trials only follow mov_iab and cosmic rays are off, so the generator
        // can only have moved if a flaw trial ran.
        try std.testing.expectEqual(rng_before, sim.rng.s);
        try std.testing.expectEqual(@as(u16, 1), creature.cpu.ax);
        try std.testing.expectEqual(@as(u16, 1), creature.cpu.bx);
        try std.testing.expectEqual(@as(u16, 2), creature.cpu.cx);
        try simulationTestPopulation(&sim);
    }
}

test "simulation: an interval of 1 flaws a listed instruction with the generator's deviation" {
    // copy_error_rate * flaw_rate = 1, so the derived flaw interval is 1.
    const config = comptime blk: {
        var config = simulation_test_config;
        config.copy_error_rate = 1;
        config.flaw_rate = 1;
        break :blk withDerivedFlawInterval(config);
    };
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: Simulation(config) = undefined;
    sim.init(&genebank);
    const id = try sim.inoculate(&.{ .inc_a, .inc_a }, 0);
    const creature = &sim.creatures[id].?;

    // Replay the flaw request on a copy of the generator.
    var expected_rng = sim.rng;
    var expected_source = FlawSource{ .flaw_interval = 1, .random = expected_rng.random() };
    const dev = expected_source.deviation();
    try std.testing.expect(dev != 0);
    const expected_ax: u16 = if (dev < 0) 0 else 2;
    const memory_before = sim.soup.memory;

    try std.testing.expect(try sim.step());

    try std.testing.expectEqual(expected_ax, creature.cpu.ax);
    try std.testing.expectEqual(expected_rng.s, sim.rng.s);
    try std.testing.expectEqual(@as(u16, 1), creature.cpu.ip);
    try std.testing.expectEqual(@as(u8, 0), creature.cpu.fl);
    try std.testing.expectEqual(@as(u32, 0), creature.errors);
    try std.testing.expectEqualSlices(Instruction, &memory_before, &sim.soup.memory);
    try simulationTestPopulation(&sim);
}

test "simulation: the flaw draw happens before the same step's cosmic trial" {
    const config = comptime blk: {
        var config = simulation_test_config;
        config.copy_error_rate = 1;
        config.flaw_rate = 1;
        config.cosmic_rate = 1;
        config.mutation_bit_flip_fraction = 0.5;
        break :blk withDerivedFlawInterval(config);
    };
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: Simulation(config) = undefined;
    sim.init(&genebank);
    const id = try sim.inoculate(&.{ .inc_a, .inc_a }, 0);
    const creature = &sim.creatures[id].?;

    // Documented order: flaw during the CPU step, then the cosmic trial, from one generator.
    var expected_rng = sim.rng;
    var expected_memory = sim.soup.memory;
    var expected_source = FlawSource{ .flaw_interval = 1, .random = expected_rng.random() };
    const dev = expected_source.deviation();
    const expected_ax: u16 = if (dev < 0) 0 else if (dev > 0) 2 else 1;
    _ = cosmic_ray_mutation(expected_rng.random(), &expected_memory, config.cosmic_rate, config.mutation_bit_flip_fraction);

    try std.testing.expect(try sim.step());

    try std.testing.expectEqual(expected_ax, creature.cpu.ax);
    try std.testing.expectEqualSlices(Instruction, &expected_memory, &sim.soup.memory);
    try std.testing.expectEqual(expected_rng.s, sim.rng.s);
    try simulationTestPopulation(&sim);
}

test "simulation: split run budgets match one run with flaws enabled" {
    const config = comptime blk: {
        var config = simulation_test_config;
        config.copy_error_rate = 2;
        config.flaw_rate = 1.5;
        config.cosmic_rate = 3;
        config.reaper_threshold = 0.5;
        break :blk withDerivedFlawInterval(config);
    };
    const total: u64 = 60;
    for ([_]u64{ 0, 1, 7, 30, 59, 60 }) |first| {
        var genebank_a: Genebank = undefined;
        genebank_a.init(std.testing.allocator);
        defer genebank_a.deinit();
        var genebank_b: Genebank = undefined;
        genebank_b.init(std.testing.allocator);
        defer genebank_b.deinit();
        var a: Simulation(config) = undefined;
        var b: Simulation(config) = undefined;
        a.init(&genebank_a);
        b.init(&genebank_b);
        for ([_]*Simulation(config){ &a, &b }) |sim| {
            _ = try sim.inoculate(&flaw_test_genome, 0);
        }

        const whole = try a.run(total);
        const head = try b.run(first);
        const tail = try b.run(total - first);

        try std.testing.expectEqual(whole, head + tail);
        try std.testing.expectEqualDeep(try simulationTestSnapshot(&a), try simulationTestSnapshot(&b));
        try std.testing.expectEqual(a.rng.s, b.rng.s);
        try simulationTestPopulation(&a);
        try simulationTestPopulation(&b);
        try simulationTestCensus(&a);
        try simulationTestEqualCensus(&genebank_a, &genebank_b);
    }
}

test "simulation: slice budgets floor fractional powers and saturate huge powers" {
    const cases = .{
        .{ .len = 9, .power = 0.5, .budget = 3 },
        .{ .len = 2, .power = 0.5, .budget = 1 },
        .{ .len = 2, .power = 0.0, .budget = 1 },
        .{ .len = 2, .power = 64.0, .budget = std.math.maxInt(u64) },
        .{ .len = 2, .power = 1024.0, .budget = std.math.maxInt(u64) },
    };
    inline for (cases) |case| {
        const config = comptime blk: {
            var config = simulation_test_config;
            config.slicer_power = case.power;
            config.reaper_threshold = 0.9;
            break :blk config;
        };
        var genebank: Genebank = undefined;
        genebank.init(std.testing.allocator);
        defer genebank.deinit();
        var sim: Simulation(config) = undefined;
        sim.init(&genebank);
        _ = try sim.inoculate(&(@as([case.len]Instruction, @splat(.nop_0))), 0);
        try std.testing.expect(try sim.step());
        try std.testing.expectEqual(@as(u64, case.budget - 1), sim.slice_remaining);
        try std.testing.expectEqual(@as(u64, 1), sim.instructions_executed);
        try simulationTestPopulation(&sim);
    }
}

test "simulation: round robin executes full length based slices" {
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: TestSimulation = undefined;
    sim.init(&genebank);
    _ = try sim.inoculate(&.{ .nop_0, .nop_0 }, 0);
    _ = try sim.inoculate(&.{ .nop_0, .nop_0, .nop_0 }, 8);
    @memset(&sim.soup.memory, .nop_0);
    const order = [_]u16{ 0, 0, 1, 1, 1, 0, 0, 1, 1, 1 };
    for (order) |id| {
        try std.testing.expectEqual(id, sim.scheduler.current_creature().?.slot_id);
        try std.testing.expect(try sim.step());
    }
    try std.testing.expectEqual(@as(u64, 4), sim.creatures[0].?.instructions_executed);
    try std.testing.expectEqual(@as(u64, 6), sim.creatures[1].?.instructions_executed);
    try std.testing.expectEqual(@as(u64, 10), sim.instructions_executed);
    try std.testing.expectEqual(@as(u64, 0), sim.slice_remaining);
    try std.testing.expectEqual(@as(u16, 0), sim.scheduler.current_creature().?.slot_id);
    try simulationTestPopulation(&sim);
}

test "simulation: occupancy equal to threshold does not reap at a slice boundary" {
    const config = comptime blk: {
        var config = simulation_test_config;
        config.reaper_threshold = 0.5;
        break :blk config;
    };
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: Simulation(config) = undefined;
    sim.init(&genebank);
    _ = try sim.inoculate(&.{ .nop_0, .nop_0 }, 0);
    _ = try sim.inoculate(&(@as([6]Instruction, @splat(.nop_0))), 8);
    try std.testing.expectEqual(@as(u64, 2), try sim.run(2));
    try std.testing.expectEqual(@as(u16, 8), sim.occupied_cells);
    try std.testing.expectEqual(@as(usize, 14), sim.free_slots.items.len);
    try std.testing.expectEqual(@as(u16, 1), sim.scheduler.current_creature().?.slot_id);
    try simulationTestPopulation(&sim);
}

test "simulation: reaping waits for boundary removes multiple victims and repairs next cursor" {
    const config = comptime blk: {
        var config = simulation_test_config;
        config.reaper_threshold = 0.5;
        break :blk config;
    };
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: Simulation(config) = undefined;
    sim.init(&genebank);
    _ = try sim.inoculate(&.{.nop_0}, 0);
    _ = try sim.inoculate(&.{.nop_0}, 1);
    _ = try sim.inoculate(&.{ .nop_0, .nop_0 }, 2);
    _ = try sim.inoculate(&(@as([8]Instruction, @splat(.nop_0))), 4);
    for (0..3) |_| sim.scheduler.advance();
    sim.slice_remaining = 2;
    const memory = sim.soup.memory;
    try std.testing.expect(try sim.step());
    try std.testing.expectEqual(@as(u16, 12), sim.occupied_cells);
    try std.testing.expectEqual(@as(u64, 1), sim.slice_remaining);
    try simulationTestOrder(&sim, "reaper_node", &.{ 0, 1, 2, 3 });
    try std.testing.expect(try sim.step());
    try std.testing.expectEqual(@as(u16, 8), sim.occupied_cells);
    try std.testing.expectEqual(@as(u64, 0), sim.slice_remaining);
    try std.testing.expectEqual(@as(u16, 3), sim.scheduler.current_creature().?.slot_id);
    try std.testing.expectEqual(@as(u64, 2), sim.creatures[3].?.instructions_executed);
    try std.testing.expectEqualSlices(Instruction, &memory, &sim.soup.memory);
    try std.testing.expectEqualSlices(u16, &.{ 0, 1, 2 }, sim.free_slots.items[sim.free_slots.items.len - 3 ..]);
    try simulationTestOrder(&sim, "slicer_node", &.{3});
    try simulationTestOrder(&sim, "reaper_node", &.{3});
    try simulationTestPopulation(&sim);
    try simulationTestCensus(&sim);
}

test "simulation: singleton extinction empties queues and counts the final instruction" {
    const config = comptime blk: {
        var config = simulation_test_config;
        config.reaper_threshold = 0.5;
        config.slicer_power = 0;
        break :blk config;
    };
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: Simulation(config) = undefined;
    sim.init(&genebank);
    _ = try sim.inoculate(&(@as([9]Instruction, @splat(.nop_0))), 0);
    const memory = sim.soup.memory;
    try std.testing.expectEqual(@as(u64, 1), try sim.run(20));
    try std.testing.expectEqual(@as(u64, 1), sim.instructions_executed);
    try std.testing.expectEqual(@as(u16, 0), sim.occupied_cells);
    try std.testing.expectEqual(@as(u64, 0), sim.slice_remaining);
    try std.testing.expectEqualSlices(Instruction, &memory, &sim.soup.memory);
    try simulationTestPopulation(&sim);
    try simulationTestCensus(&sim);
    const extinct = try simulationTestSnapshot(&sim);
    try std.testing.expect(!try sim.step());
    try std.testing.expectEqual(@as(u64, 0), try sim.run(20));
    try std.testing.expectEqualDeep(extinct, try simulationTestSnapshot(&sim));
}

test "simulation: empty and zero budget runs do not change state" {
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: TestSimulation = undefined;
    sim.init(&genebank);
    const empty = try simulationTestSnapshot(&sim);
    try std.testing.expect(!try sim.step());
    try std.testing.expectEqual(@as(u64, 0), try sim.run(100));
    try std.testing.expectEqual(@as(u64, 0), try sim.run(0));
    try std.testing.expectEqualDeep(empty, try simulationTestSnapshot(&sim));
    _ = try sim.inoculate(&.{.inc_a}, 0);
    sim.slice_remaining = 5;
    const live = try simulationTestSnapshot(&sim);
    try std.testing.expectEqual(@as(u64, 0), try sim.run(0));
    try std.testing.expectEqualDeep(live, try simulationTestSnapshot(&sim));
}

test "simulation: global time exhaustion is atomic and bounded run propagates it" {
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: TestSimulation = undefined;
    sim.init(&genebank);
    _ = try sim.inoculate(&.{ .inc_a, .nop_0 }, 0);
    sim.instructions_executed = global_max_instructions - 1;
    try std.testing.expectError(error.InstructionLimitReached, sim.run(2));
    try std.testing.expectEqual(global_max_instructions, sim.instructions_executed);
    try std.testing.expectEqual(@as(u64, 1), sim.creatures[0].?.instructions_executed);
    try std.testing.expectEqual(@as(u16, 1), sim.creatures[0].?.cpu.ax);
    try std.testing.expectEqual(@as(u16, 1), sim.creatures[0].?.cpu.ip);
    const at_limit = try simulationTestSnapshot(&sim);
    try std.testing.expectError(error.InstructionLimitReached, sim.step());
    try std.testing.expectEqualDeep(at_limit, try simulationTestSnapshot(&sim));
    try std.testing.expectError(error.InstructionLimitReached, sim.run(1));
    try std.testing.expectEqualDeep(at_limit, try simulationTestSnapshot(&sim));
    try std.testing.expectEqual(@as(u64, 0), try sim.run(0));
    try std.testing.expectEqualDeep(at_limit, try simulationTestSnapshot(&sim));
}

test "simulation: split run budgets preserve partial slices births and reaping boundaries" {
    const Scenario = enum { partial_slice, birth, reap_boundary };
    inline for (std.meta.tags(Scenario)) |scenario| {
        const config = comptime blk: {
            var config = simulation_test_config;
            config.reaper_threshold = 0.5;
            break :blk config;
        };
        var genebank_a: Genebank = undefined;
        genebank_a.init(std.testing.allocator);
        defer genebank_a.deinit();
        var genebank_b: Genebank = undefined;
        genebank_b.init(std.testing.allocator);
        defer genebank_b.deinit();
        var a: Simulation(config) = undefined;
        var b: Simulation(config) = undefined;
        a.init(&genebank_a);
        b.init(&genebank_b);
        // These are independent objects initialized in their final locations.
        for ([_]*Simulation(config){ &a, &b }) |sim| {
            @memset(&sim.soup.memory, .nop_0);
            switch (scenario) {
                .partial_slice => {
                    _ = try sim.inoculate(&.{ .inc_a, .inc_b, .nop_0 }, 0);
                    _ = try sim.inoculate(&.{ .inc_a, .inc_b }, 8);
                },
                .birth => {
                    const id = try sim.inoculate(&.{ .divide, .inc_a, .inc_b, .nop_0 }, 0);
                    sim.mal_request(2, &sim.creatures[id].?);
                },
                .reap_boundary => {
                    _ = try sim.inoculate(&.{ .nop_0, .nop_0 }, 0);
                    _ = try sim.inoculate(&(@as([7]Instruction, @splat(.nop_0))), 8);
                },
            }
        }
        const first: u64 = 1;
        const second: u64 = switch (scenario) {
            .partial_slice => 6,
            .birth => 2,
            .reap_boundary => 1,
        };
        try std.testing.expectEqual(first + second, try a.run(first + second));
        try std.testing.expectEqual(first, try b.run(first));
        try std.testing.expectEqual(second, try b.run(second));
        try std.testing.expectEqualDeep(try simulationTestSnapshot(&a), try simulationTestSnapshot(&b));
        try simulationTestEqualCensus(&genebank_a, &genebank_b);
        // Continue both after the interrupted boundary as well.
        try std.testing.expectEqual(@as(u64, 3), try a.run(3));
        try std.testing.expectEqual(@as(u64, 3), try b.run(3));
        try std.testing.expectEqualDeep(try simulationTestSnapshot(&a), try simulationTestSnapshot(&b));
        try simulationTestPopulation(&a);
        try simulationTestPopulation(&b);
        try simulationTestCensus(&a);
        try simulationTestEqualCensus(&genebank_a, &genebank_b);
    }
}

test "simulation: ancestor self examination and two generations reproduce without mutations" {
    try simulationTestAncestorReplication(0, 0);
}

test "simulation: ancestor reproduces two generations under the production birth checks" {
    const production = @import("../config.zig");
    try simulationTestAncestorReplication(production.min_creature_size, production.min_copied_fraction);
}

fn simulationTestAncestorReplication(comptime min_creature_size: u16, comptime min_copied_fraction: f32) !void {
    const genome = @import("ancestor.zig").ancestor_genome;
    const config = .{
        .soup_size = @as(u16, 4096),
        .stack_depth = @as(u16, 10),
        .search_limit = @as(u16, 300),
        .rng_seed = @as(u64, 12345),
        .reaper_threshold = @as(f32, 0.9),
        .slicer_power = @as(f32, 1),
        .cosmic_rate = @as(u32, 0),
        .mutation_bit_flip_fraction = @as(f32, 0.2),
        .copy_error_rate = @as(u32, 0),
        .flaw_rate = @as(f32, 0),
        .display_enabled = false,
        .lineage_enabled = false,
        .snapshot_interval = @as(u64, 0),
        .flaw_interval = @as(u32, 0),
        .min_creature_size = min_creature_size,
        .min_copied_fraction = min_copied_fraction,
    };
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: Simulation(config) = undefined;
    sim.init(&genebank);
    @memset(&sim.soup.memory, .inc_a);
    const ancestor = try sim.inoculate(&genome, 0);
    const ancestor_genotype = creature_module.GenotypeId{ .size = 80, .code = "aaa".* };
    try std.testing.expectEqual(ancestor_genotype, sim.creatures[ancestor].?.birth_genotype);
    try std.testing.expectEqual(null, sim.creatures[ancestor].?.parent_genotype);
    var first_child: ?u16 = null;
    var saw_beginning = false;
    var saw_base = false;
    var saw_end = false;
    var saw_size = false;
    var saw_grandchild = false;
    while (sim.instructions_executed < 20_000) {
        const parent = sim.scheduler.current_creature() orelse return error.TestExpectedEqual;
        const parent_slot = parent.slot_id;
        const ip = parent.cpu.ip;
        const next_identity = sim.next_organism_id;
        const next_slot = sim.free_slots.getLast();
        const daughter_alloc = parent.daughter_alloc;
        const remaining = sim.slice_remaining;
        try std.testing.expect(try sim.step());
        if (parent_slot == ancestor) {
            switch (ip) {
                9 => {
                    try std.testing.expectEqual(@as(u16, 4), parent.cpu.ax);
                    saw_beginning = true;
                },
                14 => {
                    try std.testing.expectEqual(@as(u16, 0), parent.cpu.ax);
                    saw_base = true;
                },
                16 => {
                    try std.testing.expectEqual(@as(u16, 79), parent.cpu.ax);
                    saw_end = true;
                },
                22 => {
                    try std.testing.expectEqual(@as(u16, 80), parent.cpu.cx);
                    saw_size = true;
                },
                else => {},
            }
        }
        if (sim.next_organism_id != next_identity) {
            try std.testing.expectEqual(next_identity + 1, sim.next_organism_id);
            const allocation = daughter_alloc orelse return error.TestExpectedEqual;
            try simulationTestNewborn(&sim.creatures[next_slot].?, next_slot, next_identity, allocation, parent.birth_genotype, sim.instructions_executed);
            try std.testing.expectEqual(ancestor_genotype, sim.creatures[next_slot].?.birth_genotype);
            try std.testing.expectEqual(@as(?creature_module.GenotypeId, ancestor_genotype), sim.creatures[next_slot].?.parent_genotype);
            try std.testing.expectEqual(@as(u16, 80), allocation.len);
            try std.testing.expectEqualSlices(Instruction, &genome, sim.soup.memory[allocation.start .. @as(usize, allocation.start) + allocation.len]);
            try std.testing.expectEqual(null, parent.daughter_alloc);
            try std.testing.expectEqual(@as(u8, 0), parent.cpu.fl);
            try std.testing.expectEqual(@as(u32, 0), parent.errors);
            try std.testing.expectEqual(&parent.slicer_node, sim.creatures[next_slot].?.slicer_node.next);
            try std.testing.expectEqual(&sim.creatures[next_slot].?.reaper_node, sim.scheduler.reaper.last);
            if (remaining > 1) {
                try std.testing.expectEqual(remaining - 1, sim.slice_remaining);
                try std.testing.expectEqual(parent_slot, sim.scheduler.current_creature().?.slot_id);
            }
            try simulationTestPopulation(&sim);
            if (first_child == null) {
                try std.testing.expectEqual(ancestor, parent_slot);
                first_child = next_slot;
            } else if (parent_slot == first_child.?) {
                saw_grandchild = true;
                break;
            }
        }
    }
    if (!saw_grandchild) {
        std.debug.print("ancestor failed to produce a granddaughter within 20000 instructions (time={d}, first_child={any})\n", .{ sim.instructions_executed, first_child });
    }
    try std.testing.expect(saw_beginning and saw_base and saw_end and saw_size);
    try std.testing.expect(saw_grandchild);
    try std.testing.expectEqualSlices(Instruction, &genome, sim.soup.memory[0..80]);
    try std.testing.expectEqual(@as(usize, 1), genebank.genotypes.items.len);
    const ancestor_record = genebank.genotypes.items[genebank.lookup_index(ancestor_genotype).?];
    try std.testing.expectEqual(@as(u16, @intCast(sim.next_organism_id)), ancestor_record.live_count);
    try std.testing.expectEqual(@as(u16, @intCast(sim.next_organism_id)), ancestor_record.births);
    try std.testing.expect(ancestor_record.breeds_true);
    try std.testing.expect(ancestor_record.first_replication != null);
    try std.testing.expectEqual(@as(u16, 80), ancestor_record.first_replication.?.copies);
    try std.testing.expectEqual(@as(u32, 0), ancestor_record.first_replication.?.errors);
    try simulationTestCensus(&sim);
}

test "simulation: census matches living creatures after every step with births and reaping" {
    const ancestor = @import("ancestor.zig").ancestor_genome;
    const config = comptime blk: {
        var config = simulation_test_config;
        config.soup_size = 512;
        config.stack_depth = 10;
        config.search_limit = 300;
        config.reaper_threshold = 0.8;
        config.cosmic_rate = 2000;
        config.copy_error_rate = 200;
        config.flaw_rate = 3.0;
        config.min_creature_size = 12;
        config.min_copied_fraction = 0.5;
        break :blk withDerivedFlawInterval(config);
    };
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: Simulation(config) = undefined;
    sim.init(&genebank);

    try simulationTestCensus(&sim);
    _ = try sim.inoculate(&ancestor, 0);
    try simulationTestCensus(&sim);

    var births: usize = 0;
    var deaths: usize = 0;
    var prev_live: usize = 1;
    var prev_next_id = sim.next_organism_id;

    for (0..6_000) |_| {
        if (!try sim.step()) break;

        try simulationTestPopulation(&sim);
        try simulationTestCensus(&sim);

        const new_births = sim.next_organism_id - prev_next_id;
        births += @intCast(new_births);
        prev_next_id = sim.next_organism_id;

        const current_live = sim.creatures.len - sim.free_slots.items.len;
        const expected_without_deaths = prev_live + @as(usize, @intCast(new_births));
        if (current_live < expected_without_deaths) {
            deaths += expected_without_deaths - current_live;
        }
        prev_live = current_live;
    }

    // Confirm the run actually exercised births, reaping deaths, and multiple genotypes.
    try std.testing.expect(births >= 4);
    try std.testing.expect(deaths >= 2);
    try std.testing.expect(genebank.genotypes.items.len >= 2);
}

test "simulation: split and uninterrupted runs with births, mutations, and reaping produce the same census" {
    const ancestor = @import("ancestor.zig").ancestor_genome;
    const config = comptime blk: {
        var config = simulation_test_config;
        config.soup_size = 512;
        config.stack_depth = 10;
        config.search_limit = 300;
        config.reaper_threshold = 0.8;
        config.cosmic_rate = 2000;
        config.copy_error_rate = 200;
        config.flaw_rate = 3.0;
        config.min_creature_size = 12;
        config.min_copied_fraction = 0.5;
        break :blk withDerivedFlawInterval(config);
    };
    const total: u64 = 5_000;
    for ([_]u64{ 0, 1, 850, 2_500, 4_999, total }) |first| {
        var genebank_a: Genebank = undefined;
        genebank_a.init(std.testing.allocator);
        defer genebank_a.deinit();
        var genebank_b: Genebank = undefined;
        genebank_b.init(std.testing.allocator);
        defer genebank_b.deinit();
        var a: Simulation(config) = undefined;
        var b: Simulation(config) = undefined;
        a.init(&genebank_a);
        b.init(&genebank_b);
        _ = try a.inoculate(&ancestor, 0);
        _ = try b.inoculate(&ancestor, 0);

        const whole = try a.run(total);
        const head = try b.run(first);
        const tail = try b.run(total - first);

        try std.testing.expectEqual(whole, head + tail);
        try std.testing.expectEqualDeep(try simulationTestSnapshot(&a), try simulationTestSnapshot(&b));
        try std.testing.expectEqual(a.rng.s, b.rng.s);
        try simulationTestPopulation(&a);
        try simulationTestPopulation(&b);
        try simulationTestCensus(&a);
        try simulationTestEqualCensus(&genebank_a, &genebank_b);
        // Verify the run exercised multiple genotypes and reaping.
        try std.testing.expect(a.next_organism_id > 4);
        try std.testing.expect(genebank_a.genotypes.items.len >= 2);
        try std.testing.expect(a.creatures.len - a.free_slots.items.len < a.next_organism_id);
    }
}

test "simulation: genebank tracking and census do not alter soup memory or generator state" {
    const ancestor = @import("ancestor.zig").ancestor_genome;

    // Part 1: with mutations off, inoculate, divide, kill, and census never advance the RNG.
    {
        var genebank: Genebank = undefined;
        genebank.init(std.testing.allocator);
        defer genebank.deinit();
        var sim: TestSimulation = undefined;
        sim.init(&genebank);

        var expected_rng = std.Random.Xoshiro256.init(simulation_test_config.rng_seed);
        for (0..simulation_test_config.soup_size) |_| _ = expected_rng.next();
        try std.testing.expectEqual(expected_rng.s, sim.rng.s);

        const mother_slot = try sim.inoculate(&.{ .nop_0, .inc_a }, 0);
        try std.testing.expectEqual(expected_rng.s, sim.rng.s);

        const mother = &sim.creatures[mother_slot].?;
        sim.mal_request(2, mother);
        const memory_before_divide = sim.soup.memory;
        const child_slot = sim.free_slots.getLast();
        try sim.divide(mother);
        try std.testing.expectEqual(expected_rng.s, sim.rng.s);
        try std.testing.expectEqualSlices(Instruction, &memory_before_divide, &sim.soup.memory);

        var entries = try genebank.census(std.testing.allocator);
        defer entries.deinit(std.testing.allocator);
        try std.testing.expectEqual(expected_rng.s, sim.rng.s);
        try std.testing.expectEqualSlices(Instruction, &memory_before_divide, &sim.soup.memory);

        try sim.kill(&sim.creatures[child_slot].?);
        try std.testing.expectEqual(expected_rng.s, sim.rng.s);
        try std.testing.expectEqualSlices(Instruction, &memory_before_divide, &sim.soup.memory);
    }

    // Part 2: with mutations, births, and reaping active, different genebank state (pre-seeded
    // records and per-step census reads) produces the exact same soup, ownership, and RNG state.
    {
        const config = comptime blk: {
            var config = simulation_test_config;
            config.soup_size = 512;
            config.stack_depth = 10;
            config.search_limit = 300;
            config.reaper_threshold = 0.8;
            config.cosmic_rate = 2000;
            config.copy_error_rate = 200;
            config.flaw_rate = 3.0;
            config.min_creature_size = 12;
            config.min_copied_fraction = 0.5;
            break :blk withDerivedFlawInterval(config);
        };
        var genebank_a: Genebank = undefined;
        genebank_a.init(std.testing.allocator);
        defer genebank_a.deinit();
        var genebank_b: Genebank = undefined;
        genebank_b.init(std.testing.allocator);
        defer genebank_b.deinit();

        // Pre-seed genebank_b with unrelated genotypes and the ancestor so its hash tables
        // and code assignments differ from genebank_a throughout the run.
        const decoy = [_]Instruction{.nop_1} ** 80;
        _ = try genebank_b.record_birth(&decoy, null, 0);
        _ = try genebank_b.record_birth(&ancestor, null, 0);

        var a: Simulation(config) = undefined;
        var b: Simulation(config) = undefined;
        a.init(&genebank_a);
        b.init(&genebank_b);
        _ = try a.inoculate(&ancestor, 0);
        _ = try b.inoculate(&ancestor, 0);

        // Confirm their birth genotype labels actually differ (0080aaa vs 0080aab).
        try std.testing.expect(!std.meta.eql(a.creatures[0].?.birth_genotype, b.creatures[0].?.birth_genotype));

        for (0..4_000) |_| {
            const stepped_a = try a.step();
            const stepped_b = try b.step();
            try std.testing.expectEqual(stepped_a, stepped_b);
            var entries = try genebank_b.census(std.testing.allocator);
            entries.deinit(std.testing.allocator);
            if (!stepped_a) break;
        }

        try std.testing.expectEqualSlices(Instruction, &a.soup.memory, &b.soup.memory);
        try std.testing.expectEqualSlices(?u16, &a.soup.owner, &b.soup.owner);
        try std.testing.expectEqual(a.rng.s, b.rng.s);
        try std.testing.expectEqual(a.instructions_executed, b.instructions_executed);
        try std.testing.expectEqual(a.next_organism_id, b.next_organism_id);
        try std.testing.expectEqual(a.occupied_cells, b.occupied_cells);
        try std.testing.expectEqual(a.slice_remaining, b.slice_remaining);
        try std.testing.expect(a.next_organism_id > 4);
    }
}

// Both birth checks enabled, with room for a mother and a daughter without reaping.
const birth_check_test_config: SimulationTestConfig = blk: {
    var config = simulation_test_config;
    config.min_creature_size = 4;
    config.min_copied_fraction = 0.5;
    config.reaper_threshold = 0.9;
    break :blk config;
};

test "simulation: mal rejects one cell below the minimum size and accepts exactly the minimum" {
    const minimum = birth_check_test_config.min_creature_size;
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: Simulation(birth_check_test_config) = undefined;
    sim.init(&genebank);
    // Inoculation is exempt from the minimum: both of these are a single cell.
    const other = try sim.inoculate(&.{.nop_0}, 8);
    const id = try sim.inoculate(&.{.nop_0}, 0);
    const mother = &sim.creatures[id].?;
    mother.cpu.ax = 123;

    // Only the flag, the error count, and the reaper position may change.
    var expected = try simulationTestSnapshot(&sim);
    expected.creatures[id].?.fl = 1;
    expected.creatures[id].?.errors = 1;
    expected.reaper[0] = id;
    expected.reaper[1] = other;
    sim.mal_request(minimum - 1, mother);
    try std.testing.expectEqualDeep(expected, try simulationTestSnapshot(&sim));

    sim.mal_request(minimum, mother);
    try std.testing.expectEqualDeep(@as(?Allocation, .{ .start = 1, .len = minimum }), mother.daughter_alloc);
    try std.testing.expectEqual(@as(u32, 1), mother.errors);
    try simulationTestPopulation(&sim);
}

test "simulation: divide fails one copy short and succeeds after one more copy" {
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: Simulation(birth_check_test_config) = undefined;
    sim.init(&genebank);
    const id = try sim.inoculate(&.{ .mov_iab, .divide, .mov_iab, .divide, .nop_0 }, 0);
    const mother = &sim.creatures[id].?;
    // Five cells at a fraction of 0.5 require floor(2.5) = 2 copies.
    sim.mal_request(5, mother);
    const allocation = mother.daughter_alloc.?;
    mother.cpu.ax = allocation.start;
    mother.cpu.bx = 0;
    try std.testing.expect(try sim.step());
    try std.testing.expectEqual(@as(u16, 1), mother.daughter_copies);

    // The rejection keeps the daughter, her count, every free slot, and the next identity.
    var expected = try simulationTestSnapshot(&sim);
    expected.time += 1;
    expected.remaining -= 1;
    expected.creatures[id].?.ip = 2;
    expected.creatures[id].?.fl = 1;
    expected.creatures[id].?.errors = 1;
    expected.creatures[id].?.executed += 1;
    const genotypes_before = genebank.genotypes.items.len;
    const mother_record_before = genebank.genotypes.items[genebank.lookup_index(mother.birth_genotype).?];
    try std.testing.expect(try sim.step());
    try std.testing.expectEqualDeep(expected, try simulationTestSnapshot(&sim));
    try std.testing.expectEqual(genotypes_before, genebank.genotypes.items.len);
    try std.testing.expectEqual(mother_record_before, genebank.genotypes.items[genebank.lookup_index(mother.birth_genotype).?]);

    // ax has not moved: a second copy to the same cell counts again.
    try std.testing.expect(try sim.step());
    try std.testing.expectEqual(@as(u16, 2), mother.daughter_copies);

    const child_slot = sim.free_slots.getLast();
    const identity = sim.next_organism_id;
    try std.testing.expect(try sim.step());
    try simulationTestNewborn(&sim.creatures[child_slot].?, child_slot, identity, allocation, mother.birth_genotype, sim.instructions_executed);
    try std.testing.expectEqual(null, mother.daughter_alloc);
    try std.testing.expectEqual(@as(u16, 0), mother.daughter_copies);
    try std.testing.expectEqual(@as(u8, 0), mother.cpu.fl);
    try std.testing.expectEqual(@as(u32, 1), mother.errors);
    const mother_record = genebank.genotypes.items[genebank.lookup_index(mother.birth_genotype).?];
    try std.testing.expectEqual(@as(u16, 1), mother_record.replications);
    try std.testing.expectEqual(@as(u16, 2), mother_record.first_replication.?.copies);
    try simulationTestPopulation(&sim);
}

test "simulation: only successful copies into the daughter allocation are counted" {
    // First fit puts the daughter directly after a mother at 0 and directly before a
    // mother at 6, so both edges of the daughter border the mother's own memory.
    for ([_]u16{ 0, 6 }) |mother_start| {
        var genebank: Genebank = undefined;
        genebank.init(std.testing.allocator);
        defer genebank.deinit();
        var sim: Simulation(birth_check_test_config) = undefined;
        sim.init(&genebank);
        const id = try sim.inoculate(&([_]Instruction{.mov_iab} ** 6), mother_start);
        const mother = &sim.creatures[id].?;
        const bordering: u16 = if (mother_start == 0) 5 else 6;
        mother.cpu.bx = mother_start + 1;

        // No daughter yet.
        mother.cpu.ax = bordering;
        try std.testing.expect(try sim.step());
        try std.testing.expectEqual(@as(u16, 0), mother.daughter_copies);

        sim.mal_request(6, mother);
        const daughter = mother.daughter_alloc.?;
        try std.testing.expectEqual(@as(u16, if (mother_start == 0) 6 else 0), daughter.start);

        // The mother's own cell next to the daughter.
        mother.cpu.ax = bordering;
        try std.testing.expect(try sim.step());
        try std.testing.expectEqual(@as(u16, 0), mother.daughter_copies);
        try std.testing.expectEqual(@as(u64, 2), mother.instructions_copied);

        // The daughter's first cell, then her last through an address that wraps.
        mother.cpu.ax = daughter.start;
        try std.testing.expect(try sim.step());
        try std.testing.expectEqual(@as(u16, 1), mother.daughter_copies);
        mother.cpu.ax = daughter.start + daughter.len - 1 + sim.soup.len;
        try std.testing.expect(try sim.step());
        try std.testing.expectEqual(@as(u16, 2), mother.daughter_copies);

        // A denied write to an unowned cell, then a self-copy inside the daughter.
        mother.cpu.ax = 15;
        try std.testing.expect(try sim.step());
        mother.cpu.ax = daughter.start;
        mother.cpu.bx = daughter.start;
        try std.testing.expect(try sim.step());
        try std.testing.expectEqual(@as(u32, 2), mother.errors);
        try std.testing.expectEqual(@as(u16, 2), mother.daughter_copies);
        try std.testing.expectEqual(@as(u64, 4), mother.instructions_copied);
        try simulationTestPopulation(&sim);
    }
}

test "simulation: a successful mal resets the daughter copy count and a rejected one keeps it" {
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: Simulation(birth_check_test_config) = undefined;
    sim.init(&genebank);
    const id = try sim.inoculate(&.{.nop_0}, 0);
    const mother = &sim.creatures[id].?;

    // Below the minimum, then too large for the soup.
    mother.daughter_copies = 7;
    for ([_]u16{ 3, 17 }) |size| {
        sim.mal_request(size, mother);
        try std.testing.expectEqual(null, mother.daughter_alloc);
        try std.testing.expectEqual(@as(u16, 7), mother.daughter_copies);
    }

    sim.mal_request(4, mother);
    try std.testing.expect(mother.daughter_alloc != null);
    try std.testing.expectEqual(@as(u16, 0), mother.daughter_copies);

    // A second request while gestating must not discard progress.
    mother.daughter_copies = 3;
    sim.mal_request(4, mother);
    try std.testing.expectEqual(@as(u32, 3), mother.errors);
    try std.testing.expectEqual(@as(u16, 3), mother.daughter_copies);
}

test "simulation: required copies are the floor of daughter length times the fraction" {
    const cases = .{
        // The paper's Appendix E creature allocates 72 cells and copies 36.
        .{ .len = 72, .fraction = 0.5, .required = 36 },
        .{ .len = 73, .fraction = 0.5, .required = 36 },
        .{ .len = 72, .fraction = 1.0, .required = 72 },
        .{ .len = 72, .fraction = 0.0, .required = 0 },
    };
    inline for (cases) |case| {
        const config = comptime blk: {
            var config = birth_check_test_config;
            config.soup_size = 256;
            config.min_copied_fraction = case.fraction;
            break :blk config;
        };
        var genebank: Genebank = undefined;
        genebank.init(std.testing.allocator);
        defer genebank.deinit();
        var sim: Simulation(config) = undefined;
        sim.init(&genebank);
        const id = try sim.inoculate(&.{.nop_0}, 0);
        const mother = &sim.creatures[id].?;
        sim.mal_request(case.len, mother);

        if (case.required > 0) {
            const genotypes_before = genebank.genotypes.items.len;
            const mother_record_before = genebank.genotypes.items[genebank.lookup_index(mother.birth_genotype).?];
            mother.daughter_copies = case.required - 1;
            try sim.divide(mother);
            try std.testing.expectEqual(@as(u64, 1), sim.next_organism_id);
            try std.testing.expectEqual(@as(u32, 1), mother.errors);
            try std.testing.expectEqual(genotypes_before, genebank.genotypes.items.len);
            try std.testing.expectEqual(mother_record_before, genebank.genotypes.items[genebank.lookup_index(mother.birth_genotype).?]);
        }

        mother.daughter_copies = case.required;
        try sim.divide(mother);
        try std.testing.expectEqual(@as(u64, 2), sim.next_organism_id);
        try std.testing.expectEqual(null, mother.daughter_alloc);
        const mother_record = genebank.genotypes.items[genebank.lookup_index(mother.birth_genotype).?];
        try std.testing.expectEqual(@as(u16, 1), mother_record.replications);
        try std.testing.expectEqual(case.required, mother_record.first_replication.?.copies);
        try simulationTestPopulation(&sim);
    }
}

test "simulation: daughter copy count saturates" {
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: Simulation(birth_check_test_config) = undefined;
    sim.init(&genebank);
    const id = try sim.inoculate(&.{ .mov_iab, .nop_0 }, 0);
    const mother = &sim.creatures[id].?;
    sim.mal_request(4, mother);
    mother.cpu.ax = mother.daughter_alloc.?.start;
    mother.cpu.bx = 0;
    mother.daughter_copies = std.math.maxInt(u16);
    try std.testing.expect(try sim.step());
    try std.testing.expectEqual(@as(u16, std.math.maxInt(u16)), mother.daughter_copies);
    try std.testing.expectEqual(@as(u64, 1), mother.instructions_copied);
}

test "simulation: accumulated errors saturate while fault processing continues" {
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: TestSimulation = undefined;
    sim.init(&genebank);
    const id = try sim.inoculate(&.{ .pop_ax, .inc_a }, 0);
    const creature = &sim.creatures[id].?;
    creature.errors = std.math.maxInt(u32);
    try std.testing.expect(try sim.step());
    try std.testing.expectEqual(std.math.maxInt(u32), creature.errors);
    try std.testing.expectEqual(@as(u8, 1), creature.cpu.fl);
    try std.testing.expectEqual(@as(u16, 1), creature.cpu.ip);
    try std.testing.expectEqual(@as(u64, 1), sim.instructions_executed);
}

test "simulation: execution counter saturates while instruction and global time advance" {
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: TestSimulation = undefined;
    sim.init(&genebank);
    const id = try sim.inoculate(&.{ .inc_a, .nop_0 }, 0);
    const creature = &sim.creatures[id].?;
    creature.instructions_executed = std.math.maxInt(u64);
    try std.testing.expect(try sim.step());
    try std.testing.expectEqual(std.math.maxInt(u64), creature.instructions_executed);
    try std.testing.expectEqual(@as(u64, 1), sim.instructions_executed);
    try std.testing.expectEqual(@as(u16, 1), creature.cpu.ax);
    try std.testing.expectEqual(@as(u16, 1), creature.cpu.ip);
    try std.testing.expectEqual(@as(u8, 0), creature.cpu.fl);
}

test "simulation: copy counter saturates while permitted copying and global time advance" {
    var genebank: Genebank = undefined;
    genebank.init(std.testing.allocator);
    defer genebank.deinit();
    var sim: TestSimulation = undefined;
    sim.init(&genebank);
    const id = try sim.inoculate(&.{ .mov_iab, .inc_a }, 0);
    const creature = &sim.creatures[id].?;
    creature.cpu.ax = 1;
    creature.cpu.bx = 0;
    creature.instructions_copied = std.math.maxInt(u64);
    try std.testing.expect(try sim.step());
    try std.testing.expectEqual(std.math.maxInt(u64), creature.instructions_copied);
    try std.testing.expectEqual(Instruction.mov_iab, sim.soup.memory[1]);
    try std.testing.expectEqual(@as(u64, 1), sim.instructions_executed);
    try std.testing.expectEqual(@as(u64, 1), creature.instructions_executed);
    try std.testing.expectEqual(@as(u16, 1), creature.cpu.ip);
    try std.testing.expectEqual(@as(u16, 1), creature.cpu.ax);
    try std.testing.expectEqual(@as(u16, 0), creature.cpu.bx);
    try std.testing.expectEqual(@as(u8, 0), creature.cpu.fl);
}
