const std = @import("std");
const testing = std.testing;
const creature_module = @import("creature.zig");
const Creature = creature_module.Creature;
const instruction_module = @import("instruction.zig");
const Instruction = instruction_module.Instruction;
const soup_module = @import("soup.zig");
const Soup = soup_module.Soup;
const Allocation = soup_module.Allocation;
const template_module = @import("template.zig");
const count_nops_at = template_module.count_nops_at;
const wrap_increment = template_module.wrap_increment;
const wrap_decrement = template_module.wrap_decrement;
const search_bidirectional = template_module.search_bidirectional;
const search_backward = template_module.search_backward;
const search_forward = template_module.search_forward;
const pattern_length_at = template_module.pattern_length_at;

pub const StackError = error{ StackOverflow, StackUnderflow };

// Tracks if the execution result requires any extra work to be done
// by the simulation.
pub const ExecResult = union(enum) {
    // No extra work is needed from the simulation.
    none,
    // Creature request for reproduction.
    divide,
    // Creature request for memory.
    mal_request: u16,
    // Instruction generated an error flag.
    error_condition,
    // Creature successfully executed a hard instruction (adr/mal).
    hard_instruction_success,
    // The address that an instruction was copied in mov_iab.
    copied: u16,
};

pub fn CPU(comptime stack_depth: u16, comptime search_limit: u16) type {
    if (comptime stack_depth <= 0) {
        @compileError("Stack depth must be positive.");
    }

    if (comptime stack_depth >= std.math.maxInt(u16)) {
        @compileError("Stack depth must fit in u16.");
    }

    return struct {
        const Self = @This();

        // Address registers.
        ax: u16 = 0x000,
        bx: u16 = 0x000,

        // Numerical registers.
        cx: u16 = 0x000,
        dx: u16 = 0x000,

        // Flags
        fl: u8 = 0x00,

        // Stack pointer
        sp: u16 = 0x00,

        stack: [stack_depth]u16 = undefined,

        // Instruction pointer
        ip: u16 = 0x000,

        pub fn push(self: *Self, value: u16) StackError!void {
            if (self.sp == self.stack.len) {
                self.fl = 1;
                return StackError.StackOverflow;
            }

            self.stack[self.sp] = value;
            self.sp += 1;
        }

        pub fn pop(self: *Self) StackError!u16 {
            if (self.sp == 0) {
                self.fl = 1;
                return StackError.StackUnderflow;
            }

            self.sp -= 1;
            return self.stack[self.sp];
        }

        pub fn step(self: *Self, soup: anytype, creature: anytype, flaw_source: anytype) ExecResult {
            const result = self.execute(soup.read(self.ip), soup, creature, flaw_source);

            creature.instructions_executed +|= 1;

            return result;
        }

        pub fn execute(self: *Self, instruction: Instruction, soup: anytype, creature: anytype, flaw_source: anytype) ExecResult {
            self.fl = 0;

            switch (instruction) {
                // Plain register operations and no ops
                Instruction.nop_0, Instruction.nop_1 => return self.nop(soup.len),
                Instruction.or1 => return self.or1(soup.len, flaw_source),
                Instruction.shl => return self.shl(soup.len, flaw_source),
                Instruction.zero => return self.zero(soup.len, flaw_source),
                Instruction.sub_ab => return self.sub_ab(soup.len, flaw_source),
                Instruction.sub_ac => return self.sub_ac(soup.len, flaw_source),
                Instruction.inc_a => return self.inc_a(soup.len, flaw_source),
                Instruction.inc_b => return self.inc_b(soup.len, flaw_source),
                Instruction.dec_c => return self.dec_c(soup.len, flaw_source),
                Instruction.inc_c => return self.inc_c(soup.len, flaw_source),
                Instruction.mov_cd => return self.mov_cd(soup.len, flaw_source),
                Instruction.mov_ab => return self.mov_ab(soup.len, flaw_source),
                // Stack operations
                Instruction.push_ax => return self.execute_push(soup.len, self.ax, flaw_source),
                Instruction.push_bx => return self.execute_push(soup.len, self.bx, flaw_source),
                Instruction.push_cx => return self.execute_push(soup.len, self.cx, flaw_source),
                Instruction.push_dx => return self.execute_push(soup.len, self.dx, flaw_source),
                Instruction.pop_ax => return self.execute_pop(soup.len, &self.ax, flaw_source),
                Instruction.pop_bx => return self.execute_pop(soup.len, &self.bx, flaw_source),
                Instruction.pop_cx => return self.execute_pop(soup.len, &self.cx, flaw_source),
                Instruction.pop_dx => return self.execute_pop(soup.len, &self.dx, flaw_source),
                // Conditional skip
                Instruction.if_cz => return self.if_cz(soup, flaw_source),
                // Jumps
                Instruction.jmp => return self.jmp(soup, flaw_source),
                Instruction.jmpb => return self.jmpb(soup, flaw_source),
                Instruction.call => return self.call(soup, flaw_source),
                Instruction.ret => return self.ret(soup.len, flaw_source),
                // Address to register
                Instruction.adr => return self.adr(soup, flaw_source),
                Instruction.adrb => return self.adrb(soup, flaw_source),
                Instruction.adrf => return self.adrf(soup, flaw_source),
                // Copy
                Instruction.mov_iab => return self.mov_iab(soup, creature, flaw_source),
                // Allocation
                Instruction.mal => return self.mal(soup, flaw_source),
                // Divide
                Instruction.divide => return self.divide(soup, creature),
            }
        }

        pub fn advance_ip(self: *Self, increment: u16, soup_len: u16) void {
            self.ip = wrap_increment(self.ip, increment, soup_len);
        }

        pub fn nop(self: *Self, soup_len: u16) ExecResult {
            self.advance_ip(1, soup_len);
            return .{ .none = {} };
        }

        pub fn or1(self: *Self, soup_len: u16, flaw_source: anytype) ExecResult {
            self.cx ^= 1 +% cast_deviation(flaw_source.deviation());
            self.advance_ip(1, soup_len);
            return .{ .none = {} };
        }

        pub fn shl(self: *Self, soup_len: u16, flaw_source: anytype) ExecResult {
            self.cx <<= @intCast(1 +% cast_deviation(flaw_source.deviation()));
            self.advance_ip(1, soup_len);
            return .{ .none = {} };
        }

        pub fn zero(self: *Self, soup_len: u16, flaw_source: anytype) ExecResult {
            _ = flaw_source;
            self.cx = 0;
            self.advance_ip(1, soup_len);
            return .{ .none = {} };
        }

        pub fn sub_ab(self: *Self, soup_len: u16, flaw_source: anytype) ExecResult {
            self.cx = self.ax -% self.bx +% cast_deviation(flaw_source.deviation());
            self.advance_ip(1, soup_len);
            return .{ .none = {} };
        }

        pub fn sub_ac(self: *Self, soup_len: u16, flaw_source: anytype) ExecResult {
            self.ax = self.ax -% self.cx +% cast_deviation(flaw_source.deviation());
            self.advance_ip(1, soup_len);
            return .{ .none = {} };
        }

        pub fn inc_a(self: *Self, soup_len: u16, flaw_source: anytype) ExecResult {
            self.ax +%= 1 +% cast_deviation(flaw_source.deviation());
            self.advance_ip(1, soup_len);
            return .{ .none = {} };
        }

        pub fn inc_b(self: *Self, soup_len: u16, flaw_source: anytype) ExecResult {
            self.bx +%= 1 +% cast_deviation(flaw_source.deviation());
            self.advance_ip(1, soup_len);
            return .{ .none = {} };
        }

        pub fn dec_c(self: *Self, soup_len: u16, flaw_source: anytype) ExecResult {
            self.cx -%= 1;
            self.cx +%= cast_deviation(flaw_source.deviation());
            self.advance_ip(1, soup_len);
            return .{ .none = {} };
        }

        pub fn inc_c(self: *Self, soup_len: u16, flaw_source: anytype) ExecResult {
            self.cx +%= 1 +% cast_deviation(flaw_source.deviation());
            self.advance_ip(1, soup_len);
            return .{ .none = {} };
        }

        pub fn mov_cd(self: *Self, soup_len: u16, flaw_source: anytype) ExecResult {
            _ = flaw_source;
            self.dx = self.cx;
            self.advance_ip(1, soup_len);
            return .{ .none = {} };
        }

        pub fn mov_ab(self: *Self, soup_len: u16, flaw_source: anytype) ExecResult {
            _ = flaw_source;
            self.bx = self.ax;
            self.advance_ip(1, soup_len);
            return .{ .none = {} };
        }

        pub fn execute_push(self: *Self, soup_len: u16, value: u16, flaw_source: anytype) ExecResult {
            _ = flaw_source;
            self.advance_ip(1, soup_len);

            self.push(value) catch {
                return .{ .error_condition = {} };
            };

            return .{ .none = {} };
        }

        pub fn execute_pop(self: *Self, soup_len: u16, destination: *u16, flaw_source: anytype) ExecResult {
            _ = flaw_source;
            self.advance_ip(1, soup_len);

            const result = self.pop() catch {
                return .{ .error_condition = {} };
            };

            destination.* = result;
            return .{ .none = {} };
        }

        pub fn if_cz(self: *Self, soup: anytype, flaw_source: anytype) ExecResult {
            _ = flaw_source;
            if (self.cx == 0) {
                self.advance_ip(1, soup.len);
                return .{ .none = {} };
            }

            const skip_address = wrap_increment(self.ip, 1, soup.len);
            const skip_instruction = soup.read(skip_address);

            switch (skip_instruction) {
                Instruction.jmp, Instruction.jmpb, Instruction.call, Instruction.adr, Instruction.adrb, Instruction.adrf => {
                    const template_start = wrap_increment(skip_address, 1, soup.len);
                    const template_length = count_nops_at(soup, template_start, soup.len);
                    self.ip = wrap_increment(template_start, template_length, soup.len);
                },
                else => {
                    self.ip = wrap_increment(skip_address, 1, soup.len);
                },
            }

            return .{ .none = {} };
        }

        pub fn execute_jump(self: *Self, soup: anytype, comptime search_fn: anytype) ExecResult {
            const search_start = wrap_increment(self.ip, 1, soup.len);
            const pattern_length = pattern_length_at(soup, search_start);

            // No NOPs were found, so we jump to the address in bx.
            if (pattern_length == 0) {
                self.ip = wrap_increment(self.bx, 0, soup.len);
                return .{ .none = {} };
            }

            // Invalid pattern found, skip the operand.
            if (pattern_length == null) {
                const operand_length = count_nops_at(soup, search_start, soup.len);
                self.ip = wrap_increment(search_start, operand_length, soup.len);
                self.fl = 1;
                return .{ .error_condition = {} };
            }

            const search_result = search_fn(soup, search_start, search_limit);

            // No matching template found, skip the operand.
            if (search_result == null) {
                self.ip = wrap_increment(search_start, pattern_length.?, soup.len);
                self.fl = 1;
                return .{ .error_condition = {} };
            }

            self.ip = search_result.?;
            return .{ .none = {} };
        }

        pub fn jmp(self: *Self, soup: anytype, flaw_source: anytype) ExecResult {
            _ = flaw_source;
            return execute_jump(self, soup, search_bidirectional);
        }

        pub fn jmpb(self: *Self, soup: anytype, flaw_source: anytype) ExecResult {
            _ = flaw_source;
            return execute_jump(self, soup, search_backward);
        }

        pub fn call(self: *Self, soup: anytype, flaw_source: anytype) ExecResult {
            _ = flaw_source;
            const search_start = wrap_increment(self.ip, 1, soup.len);
            const pattern_length = pattern_length_at(soup, search_start);

            // Operand is invalid, continue on and set error condition.
            if (pattern_length == null) {
                self.advance_ip(1, soup.len);
                self.fl = 1;
                return .{ .error_condition = {} };
            }

            const return_address = wrap_increment(search_start, pattern_length.?, soup.len);

            // Operand is empty...
            if (pattern_length == 0) {

                // ... attempt to push return address.
                self.push(return_address) catch {
                    // Stack was too full to push return address.
                    self.ip = return_address;
                    self.fl = 1;
                    return .{ .error_condition = {} };
                };

                self.ip = return_address;
                return .{ .none = {} };
            }

            const search_result = search_bidirectional(soup, search_start, search_limit);

            // Search found nothing, continue and set error condition.
            if (search_result == null) {
                self.ip = return_address;
                self.fl = 1;
                return .{ .error_condition = {} };
            }

            self.push(return_address) catch {
                // Stack was too full to push return address.
                self.ip = return_address;
                self.fl = 1;
                return .{ .error_condition = {} };
            };

            self.ip = search_result.?;
            return .{ .none = {} };
        }

        pub fn ret(self: *Self, soup_len: u16, flaw_source: anytype) ExecResult {
            _ = flaw_source;
            const address = self.pop() catch {
                self.advance_ip(1, soup_len);
                return .{ .error_condition = {} };
            };

            self.ip = wrap_increment(address, 0, soup_len);
            return .{ .none = {} };
        }

        pub fn store_address(self: *Self, soup: anytype, comptime search_fn: anytype) ExecResult {
            const search_start = wrap_increment(self.ip, 1, soup.len);
            const pattern_length = pattern_length_at(soup, search_start);

            // Operand is empty, continue on without setting error condition.
            if (pattern_length == 0) {
                self.advance_ip(1, soup.len);
                return .{ .none = {} };
            }

            // Operand is invalid, continue after template and set error.
            if (pattern_length == null) {
                const operand_length = count_nops_at(soup, search_start, soup.len);
                self.ip = wrap_increment(search_start, operand_length, soup.len);
                self.fl = 1;
                return .{ .error_condition = {} };
            }

            const search_result = search_fn(soup, search_start, search_limit);

            // No matching template found, skip the operand.
            if (search_result == null) {
                self.ip = wrap_increment(search_start, pattern_length.?, soup.len);
                self.fl = 1;
                return .{ .error_condition = {} };
            }

            self.ax = search_result.?;
            self.cx = pattern_length.?;

            self.ip = wrap_increment(search_start, pattern_length.?, soup.len);

            return .{ .hard_instruction_success = {} };
        }

        pub fn adr(self: *Self, soup: anytype, flaw_source: anytype) ExecResult {
            _ = flaw_source;
            return self.store_address(soup, search_bidirectional);
        }

        pub fn adrb(self: *Self, soup: anytype, flaw_source: anytype) ExecResult {
            _ = flaw_source;
            return self.store_address(soup, search_backward);
        }

        pub fn adrf(self: *Self, soup: anytype, flaw_source: anytype) ExecResult {
            _ = flaw_source;
            return self.store_address(soup, search_forward);
        }

        pub fn mov_iab(self: *Self, soup: anytype, creature: anytype, flaw_source: anytype) ExecResult {
            _ = flaw_source;
            const address_ax = wrap_increment(self.ax, 0, soup.len);
            const address_bx = wrap_increment(self.bx, 0, soup.len);

            if (address_ax == address_bx) {
                self.fl = 1;
                self.advance_ip(1, soup.len);
                return ExecResult{ .error_condition = {} };
            }

            const instruction = soup.read(address_bx);

            var copy_increment: u16 = 1;
            var return_value = ExecResult{ .copied = address_ax };

            soup.write(address_ax, instruction, creature.slot_id) catch {
                return_value = ExecResult{ .error_condition = {} };
                self.fl = 1;
                copy_increment = 0;
            };

            creature.instructions_copied +|= copy_increment;
            self.advance_ip(1, soup.len);

            return return_value;
        }

        pub fn mal(self: *Self, soup: anytype, flaw_source: anytype) ExecResult {
            _ = flaw_source;
            self.advance_ip(1, soup.len);
            return .{ .mal_request = self.cx };
        }

        pub fn divide(self: *Self, soup: anytype, creature: anytype) ExecResult {
            self.advance_ip(1, soup.len);

            if (creature.daughter_alloc == null) {
                self.fl = 1;
                return .{ .error_condition = {} };
            }

            return .{ .divide = {} };
        }
    };
}

pub fn cast_deviation(deviation: i2) u16 {
    return @bitCast(@as(i16, deviation));
}

test "stack overflow" {
    var cpu = CPU(5, 500){};

    for (0..5) |i| {
        try cpu.push(@intCast(i));
    }

    try testing.expectError(StackError.StackOverflow, cpu.push(0x000));
    try testing.expectEqual(1, cpu.fl);
}

test "stack underflow" {
    var cpu = CPU(5, 500){};

    try cpu.push(1);
    _ = try cpu.pop();

    try testing.expectError(StackError.StackUnderflow, cpu.pop());
    try testing.expectEqual(1, cpu.fl);
}

test "push pop roundtrip" {
    var cpu = CPU(5, 500){};

    try cpu.push(1);
    try cpu.push(2);

    try testing.expectEqual(2, cpu.pop());
    try testing.expectEqual(1, cpu.pop());
    try testing.expectEqual(0, cpu.fl);
}

test "advance ip uses wrapped address" {
    var cpu = CPU(5, 500){ .ip = 99 };

    cpu.advance_ip(2, 100);

    try testing.expectEqual(1, cpu.ip);
}

//
// AI generated unit tests.
//

fn test_creature(comptime stack_depth: u16, comptime search_limit: u16) Creature(CPU(stack_depth, search_limit)) {
    return .{
        .slot_id = 1,
        .organism_id = 0,
        .cpu = CPU(stack_depth, search_limit){},
        .mother_alloc = .{ .start = 0, .len = 1 },
        .daughter_alloc = null,
        .birth_genotype = .{ .size = 1, .code = "aaa".* },
        .parent_genotype = null,
        .origin_time = 0,
    };
}

// Flaw source that never flaws: every instruction computes its normal result.
const ZeroFlawSource = struct {
    pub fn deviation(_: *ZeroFlawSource) i2 {
        return 0;
    }
};

fn run_opcode(creature: anytype, soup: anytype, opcode: Instruction) ExecResult {
    soup.memory[creature.cpu.ip] = opcode;
    var flaw_source = ZeroFlawSource{};
    return creature.cpu.step(soup, creature, &flaw_source);
}

test "both NOP opcodes advance once and clear the previous flag" {
    var soup = Soup(3){};
    var creature = test_creature(5, 3);
    creature.cpu = .{ .ip = 2, .fl = 1 };

    try testing.expect(run_opcode(&creature, &soup, .nop_0) == .none);
    try testing.expectEqual(@as(u16, 0), creature.cpu.ip);
    try testing.expectEqual(@as(u8, 0), creature.cpu.fl);
    try testing.expect(run_opcode(&creature, &soup, .nop_1) == .none);
    try testing.expectEqual(@as(u16, 1), creature.cpu.ip);
    try testing.expectEqual(@as(u16, 2), creature.instructions_executed);
}

test "bit operations change only cx and discard shifted high bits" {
    var soup = Soup(5){};
    var creature = test_creature(5, 5);
    creature.cpu = .{ .ax = 7, .bx = 8, .cx = 0x8001, .dx = 9 };

    try testing.expect(run_opcode(&creature, &soup, .or1) == .none);
    try testing.expectEqual(@as(u16, 0x8000), creature.cpu.cx);
    try testing.expect(run_opcode(&creature, &soup, .or1) == .none);
    try testing.expectEqual(@as(u16, 0x8001), creature.cpu.cx);
    try testing.expect(run_opcode(&creature, &soup, .shl) == .none);
    try testing.expectEqual(@as(u16, 2), creature.cpu.cx);
    try testing.expect(run_opcode(&creature, &soup, .zero) == .none);
    try testing.expectEqual(@as(u16, 0), creature.cpu.cx);
    try testing.expectEqual(@as(u16, 7), creature.cpu.ax);
    try testing.expectEqual(@as(u16, 8), creature.cpu.bx);
    try testing.expectEqual(@as(u16, 9), creature.cpu.dx);
    try testing.expectEqual(@as(u16, 4), creature.cpu.ip);
    try testing.expectEqual(@as(u16, 4), creature.instructions_executed);
}

test "subtractions place the result in the specified register" {
    var soup = Soup(4){};
    var creature = test_creature(5, 4);
    creature.cpu = .{ .ax = 9, .bx = 4, .cx = 99 };

    try testing.expect(run_opcode(&creature, &soup, .sub_ab) == .none);
    try testing.expectEqual(@as(u16, 5), creature.cpu.cx);
    try testing.expectEqual(@as(u16, 9), creature.cpu.ax);
    try testing.expect(run_opcode(&creature, &soup, .sub_ac) == .none);
    try testing.expectEqual(@as(u16, 4), creature.cpu.ax);
    try testing.expectEqual(@as(u16, 5), creature.cpu.cx);
    try testing.expectEqual(@as(u16, 4), creature.cpu.bx);
    try testing.expectEqual(@as(u16, 2), creature.cpu.ip);
    try testing.expectEqual(@as(u16, 2), creature.instructions_executed);
}

test "sub_ab wraps at 16 bits" {
    var soup = Soup(3){};
    var creature = test_creature(5, 3);
    creature.cpu = .{ .ax = 2, .bx = 5 };

    try testing.expect(run_opcode(&creature, &soup, .sub_ab) == .none);
    try testing.expectEqual(@as(u16, 0xfffd), creature.cpu.cx);
    try testing.expectEqual(@as(u16, 1), creature.cpu.ip);
}

test "sub_ac wraps at 16 bits" {
    var soup = Soup(3){};
    var creature = test_creature(5, 3);
    creature.cpu = .{ .ax = 0, .cx = 1 };

    try testing.expect(run_opcode(&creature, &soup, .sub_ac) == .none);
    try testing.expectEqual(@as(u16, 0xffff), creature.cpu.ax);
    try testing.expectEqual(@as(u16, 1), creature.cpu.cx);
    try testing.expectEqual(@as(u16, 1), creature.cpu.ip);
}

test "increments and decrement affect only their target registers" {
    var soup = Soup(5){};
    var creature = test_creature(5, 5);
    creature.cpu = .{ .ax = 2, .bx = 3, .cx = 1 };

    try testing.expect(run_opcode(&creature, &soup, .inc_a) == .none);
    try testing.expectEqual(@as(u16, 3), creature.cpu.ax);
    try testing.expect(run_opcode(&creature, &soup, .inc_b) == .none);
    try testing.expectEqual(@as(u16, 4), creature.cpu.bx);
    try testing.expect(run_opcode(&creature, &soup, .inc_c) == .none);
    try testing.expectEqual(@as(u16, 2), creature.cpu.cx);
    try testing.expect(run_opcode(&creature, &soup, .dec_c) == .none);
    try testing.expectEqual(@as(u16, 1), creature.cpu.cx);
    try testing.expectEqual(@as(u16, 3), creature.cpu.ax);
    try testing.expectEqual(@as(u16, 4), creature.cpu.bx);
    try testing.expectEqual(@as(u16, 4), creature.cpu.ip);
    try testing.expectEqual(@as(u16, 4), creature.instructions_executed);
}

test "inc_a wraps at 16 bits" {
    var soup = Soup(3){};
    var creature = test_creature(5, 3);
    creature.cpu.ax = 0xffff;
    try testing.expect(run_opcode(&creature, &soup, .inc_a) == .none);
    try testing.expectEqual(@as(u16, 0), creature.cpu.ax);
}

test "inc_b wraps at 16 bits" {
    var soup = Soup(3){};
    var creature = test_creature(5, 3);
    creature.cpu.bx = 0xffff;
    try testing.expect(run_opcode(&creature, &soup, .inc_b) == .none);
    try testing.expectEqual(@as(u16, 0), creature.cpu.bx);
}

test "inc_c wraps at 16 bits" {
    var soup = Soup(3){};
    var creature = test_creature(5, 3);
    creature.cpu.cx = 0xffff;
    try testing.expect(run_opcode(&creature, &soup, .inc_c) == .none);
    try testing.expectEqual(@as(u16, 0), creature.cpu.cx);
}

test "dec_c wraps at 16 bits" {
    var soup = Soup(3){};
    var creature = test_creature(5, 3);
    try testing.expect(run_opcode(&creature, &soup, .dec_c) == .none);
    try testing.expectEqual(@as(u16, 0xffff), creature.cpu.cx);
}

test "register moves copy values without changing their sources" {
    var soup = Soup(3){};
    var creature = test_creature(5, 3);
    creature.cpu = .{ .ax = 7, .bx = 22, .cx = 13, .dx = 44 };

    try testing.expect(run_opcode(&creature, &soup, .mov_cd) == .none);
    try testing.expect(run_opcode(&creature, &soup, .mov_ab) == .none);
    try testing.expectEqual(@as(u16, 7), creature.cpu.ax);
    try testing.expectEqual(@as(u16, 7), creature.cpu.bx);
    try testing.expectEqual(@as(u16, 13), creature.cpu.cx);
    try testing.expectEqual(@as(u16, 13), creature.cpu.dx);
    try testing.expectEqual(@as(u16, 2), creature.cpu.ip);
}

test "all push and pop opcodes preserve stack order" {
    var soup = Soup(9){};
    var creature = test_creature(4, 9);
    creature.cpu = .{ .ax = 11, .bx = 22, .cx = 33, .dx = 44 };

    inline for (.{ Instruction.push_ax, Instruction.push_bx, Instruction.push_cx, Instruction.push_dx }) |opcode| {
        try testing.expect(run_opcode(&creature, &soup, opcode) == .none);
    }
    try testing.expectEqual(@as(u16, 4), creature.cpu.sp);
    creature.cpu.ax = 0;
    creature.cpu.bx = 0;
    creature.cpu.cx = 0;
    creature.cpu.dx = 0;
    inline for (.{ Instruction.pop_dx, Instruction.pop_cx, Instruction.pop_bx, Instruction.pop_ax }) |opcode| {
        try testing.expect(run_opcode(&creature, &soup, opcode) == .none);
    }
    try testing.expectEqual(@as(u16, 11), creature.cpu.ax);
    try testing.expectEqual(@as(u16, 22), creature.cpu.bx);
    try testing.expectEqual(@as(u16, 33), creature.cpu.cx);
    try testing.expectEqual(@as(u16, 44), creature.cpu.dx);
    try testing.expectEqual(@as(u16, 0), creature.cpu.sp);
    try testing.expectEqual(@as(u16, 8), creature.cpu.ip);
    try testing.expectEqual(@as(u16, 8), creature.instructions_executed);
}

test "failed stack instructions advance and preserve stack and destination" {
    var soup = Soup(4){};
    var creature = test_creature(2, 4);
    creature.cpu = .{ .ax = 42, .sp = 2 };
    creature.cpu.stack[0] = 11;
    creature.cpu.stack[1] = 22;

    try testing.expect(run_opcode(&creature, &soup, .push_ax) == .error_condition);
    try testing.expectEqual(@as(u16, 1), creature.cpu.ip);
    try testing.expectEqual(@as(u16, 2), creature.cpu.sp);
    try testing.expectEqual(@as(u16, 11), creature.cpu.stack[0]);
    try testing.expectEqual(@as(u16, 22), creature.cpu.stack[1]);
    try testing.expectEqual(@as(u8, 1), creature.cpu.fl);

    creature.cpu.sp = 0;
    try testing.expect(run_opcode(&creature, &soup, .pop_ax) == .error_condition);
    try testing.expectEqual(@as(u16, 2), creature.cpu.ip);
    try testing.expectEqual(@as(u16, 0), creature.cpu.sp);
    try testing.expectEqual(@as(u16, 42), creature.cpu.ax);
    try testing.expectEqual(@as(u16, 11), creature.cpu.stack[0]);
    try testing.expectEqual(@as(u16, 22), creature.cpu.stack[1]);
    try testing.expectEqual(@as(u8, 1), creature.cpu.fl);
    try testing.expectEqual(@as(u16, 2), creature.instructions_executed);
}

test "if_cz executes the next opcode only when cx is zero" {
    var soup = Soup(5){};
    soup.memory[1] = .inc_a;
    var creature = test_creature(5, 5);

    try testing.expect(run_opcode(&creature, &soup, .if_cz) == .none);
    try testing.expectEqual(@as(u16, 1), creature.cpu.ip);
    var flaw_source = ZeroFlawSource{};
    try testing.expect(creature.cpu.step(&soup, &creature, &flaw_source) == .none);
    try testing.expectEqual(@as(u16, 1), creature.cpu.ax);
    try testing.expectEqual(@as(u16, 2), creature.instructions_executed);

    creature.cpu = .{ .cx = 1 };
    creature.instructions_executed = 0;
    try testing.expect(run_opcode(&creature, &soup, .if_cz) == .none);
    try testing.expectEqual(@as(u16, 2), creature.cpu.ip);
    try testing.expectEqual(@as(u16, 0), creature.cpu.ax);
    try testing.expectEqual(@as(u16, 1), creature.instructions_executed);
}

test "if_cz skips a complete template without executing any skipped cell" {
    inline for (.{ Instruction.jmp, Instruction.jmpb, Instruction.call, Instruction.adr, Instruction.adrb, Instruction.adrf }) |skipped_opcode| {
        var soup = Soup(7){};
        soup.memory = .{ .inc_a, skipped_opcode, .nop_0, .nop_1, .inc_a, .inc_a, .inc_a };
        var creature = test_creature(5, 7);
        creature.cpu = .{ .ax = 23, .cx = 1, .fl = 1 };

        try testing.expect(run_opcode(&creature, &soup, .if_cz) == .none);
        try testing.expectEqual(@as(u16, 4), creature.cpu.ip);
        try testing.expectEqual(@as(u16, 23), creature.cpu.ax);
        try testing.expectEqual(@as(u16, 1), creature.cpu.cx);
        try testing.expectEqual(@as(u8, 0), creature.cpu.fl);
        try testing.expectEqual(@as(u16, 0), creature.cpu.sp);
        try testing.expectEqual(@as(u16, 1), creature.instructions_executed);
    }

    var soup = Soup(7){};
    soup.memory = .{ .nop_0, .nop_1, .inc_a, .inc_a, .inc_a, .inc_a, .jmp };
    var creature = test_creature(5, 7);
    creature.cpu = .{ .ip = 5, .cx = 1 };
    try testing.expect(run_opcode(&creature, &soup, .if_cz) == .none);
    try testing.expectEqual(@as(u16, 2), creature.cpu.ip);
    try testing.expectEqual(@as(u16, 1), creature.instructions_executed);
}

test "empty jumps use normalized bx and clear the error flag" {
    var soup = Soup(7){};
    soup.memory[0] = Instruction.inc_a;

    inline for (.{ 0, 1, 100 }) |budget| {
        inline for (.{ false, true }) |backward| {
            var creature = test_creature(5, budget);
            creature.cpu = .{ .ip = 6, .bx = 17, .fl = 1 };
            const result = run_opcode(&creature, &soup, if (backward) .jmpb else .jmp);

            try testing.expect(result == .none);
            try testing.expectEqual(@as(u16, 3), creature.cpu.ip);
            try testing.expectEqual(@as(u8, 0), creature.cpu.fl);
            try testing.expectEqual(@as(u16, 17), creature.cpu.bx);
            try testing.expectEqual(@as(u16, 1), creature.instructions_executed);
        }
    }
}

test "failed jumps skip a nonempty operand and set the error flag" {
    var soup = Soup(7){};
    soup.memory = .{ Instruction.jmp, Instruction.nop_0, Instruction.nop_0, Instruction.inc_a, Instruction.inc_b, Instruction.zero, Instruction.ret };

    inline for (.{ false, true }) |backward| {
        var creature = test_creature(5, 100);
        creature.cpu.bx = 5;
        const result = run_opcode(&creature, &soup, if (backward) .jmpb else .jmp);

        try testing.expect(result == .error_condition);
        try testing.expectEqual(@as(u16, 3), creature.cpu.ip);
        try testing.expectEqual(@as(u8, 1), creature.cpu.fl);
        try testing.expectEqual(@as(u16, 5), creature.cpu.bx);
        try testing.expectEqual(@as(u16, 1), creature.instructions_executed);
    }
}

test "jump direction chooses the appropriate successful match" {
    var soup = Soup(9){};
    soup.memory = .{Instruction.inc_a} ** 9;
    soup.memory[4] = Instruction.jmp;
    soup.memory[5] = Instruction.nop_0;
    soup.memory[7] = Instruction.nop_1;
    soup.memory[1] = Instruction.nop_1;

    inline for (.{ false, true }) |backward| {
        var creature = test_creature(5, 3);
        creature.cpu = .{ .ip = 4, .bx = 42, .fl = 1 };
        const result = run_opcode(&creature, &soup, if (backward) .jmpb else .jmp);

        try testing.expect(result == .none);
        try testing.expectEqual(@as(u16, if (backward) 2 else 8), creature.cpu.ip);
        try testing.expectEqual(@as(u8, 0), creature.cpu.fl);
        try testing.expectEqual(@as(u16, 42), creature.cpu.bx);
    }
}

test "successful jumps handle a wrapped forward target and equal round matches" {
    var soup = Soup(9){};
    soup.memory = .{Instruction.inc_a} ** 9;
    soup.memory[7] = Instruction.jmp;
    soup.memory[8] = Instruction.nop_0;
    soup.memory[1] = Instruction.nop_1;
    soup.memory[5] = Instruction.nop_1;

    inline for (.{ false, true }) |backward| {
        var creature = test_creature(5, 2);
        creature.cpu = .{ .ip = 7, .bx = 42, .fl = 1 };
        const result = run_opcode(&creature, &soup, if (backward) .jmpb else .jmp);

        try testing.expect(result == .none);
        try testing.expectEqual(@as(u16, if (backward) 6 else 2), creature.cpu.ip);
        try testing.expectEqual(@as(u8, 0), creature.cpu.fl);
        try testing.expectEqual(@as(u16, 42), creature.cpu.bx);
    }
}

test "template search respects the candidate round limit" {
    var soup = Soup(9){};
    soup.memory = .{Instruction.inc_a} ** 9;
    soup.memory[5] = .nop_0;
    soup.memory[7] = .nop_1;

    inline for (.{ Instruction.jmp, Instruction.adrf }) |opcode| {
        var too_short = test_creature(5, 1);
        too_short.cpu = .{ .ip = 4, .ax = 55, .cx = 99 };
        try testing.expect(run_opcode(&too_short, &soup, opcode) == .error_condition);
        try testing.expectEqual(@as(u16, 6), too_short.cpu.ip);
        try testing.expectEqual(@as(u16, 55), too_short.cpu.ax);
        try testing.expectEqual(@as(u16, 99), too_short.cpu.cx);
        try testing.expectEqual(@as(u8, 1), too_short.cpu.fl);

        var enough = test_creature(5, 2);
        enough.cpu.ip = 4;
        const result = run_opcode(&enough, &soup, opcode);
        try testing.expect(result == if (opcode == .jmp) ExecResult.none else ExecResult.hard_instruction_success);
        try testing.expectEqual(@as(u16, if (opcode == .jmp) 8 else 6), enough.cpu.ip);
        if (opcode == .adrf) {
            try testing.expectEqual(@as(u16, 8), enough.cpu.ax);
            try testing.expectEqual(@as(u16, 1), enough.cpu.cx);
        }
    }
}

test "failed jumps skip the full wrapped operand even with short budgets" {
    var soup = Soup(7){};
    soup.memory = .{ Instruction.nop_0, Instruction.inc_a, Instruction.inc_a, Instruction.inc_a, Instruction.inc_a, Instruction.jmp, Instruction.nop_0 };

    inline for (.{ 0, 1, 100 }) |budget| {
        inline for (.{ false, true }) |backward| {
            var creature = test_creature(5, budget);
            creature.cpu = .{ .ip = 5, .bx = 3 };
            const result = run_opcode(&creature, &soup, if (backward) .jmpb else .jmp);

            try testing.expect(result == .error_condition);
            try testing.expectEqual(@as(u16, 1), creature.cpu.ip);
            try testing.expectEqual(@as(u8, 1), creature.cpu.fl);
            try testing.expectEqual(@as(u16, 3), creature.cpu.bx);
        }
    }
}

test "invalid all NOP jump input reports an error after a bounded traversal" {
    // Synthetic helper input: an actual jump opcode would terminate the NOP run.
    var soup = Soup(7){};
    soup.memory = .{Instruction.nop_0} ** 7;

    inline for (.{ 0, 100 }) |budget| {
        inline for (.{ false, true }) |backward| {
            var creature = test_creature(5, budget);
            creature.cpu = .{ .ip = 5, .bx = 3 };
            var flaw_source = ZeroFlawSource{};
            const result = if (backward) creature.cpu.jmpb(&soup, &flaw_source) else creature.cpu.jmp(&soup, &flaw_source);

            try testing.expect(result == .error_condition);
            try testing.expectEqual(@as(u16, 6), creature.cpu.ip);
            try testing.expectEqual(@as(u8, 1), creature.cpu.fl);
            try testing.expectEqual(@as(u16, 3), creature.cpu.bx);
        }
    }
}

test "call finds a complementary template and ret uses its return address" {
    var soup = Soup(10){};
    soup.memory = .{Instruction.inc_a} ** 10;
    soup.memory[4] = .nop_0;
    soup.memory[7] = .nop_1;
    var creature = test_creature(5, 3);
    creature.cpu.ip = 3;

    try testing.expect(run_opcode(&creature, &soup, .call) == .none);
    try testing.expectEqual(@as(u16, 8), creature.cpu.ip);
    try testing.expectEqual(@as(u16, 1), creature.cpu.sp);
    try testing.expectEqual(@as(u16, 5), creature.cpu.stack[0]);
    try testing.expectEqual(@as(u16, 1), creature.instructions_executed);

    try testing.expect(run_opcode(&creature, &soup, .ret) == .none);
    try testing.expectEqual(@as(u16, 5), creature.cpu.ip);
    try testing.expectEqual(@as(u16, 0), creature.cpu.sp);
    try testing.expectEqual(@as(u16, 2), creature.instructions_executed);
}

test "empty call pushes the next address and ret normalizes a popped address" {
    var soup = Soup(10){};
    soup.memory = .{Instruction.inc_a} ** 10;
    var creature = test_creature(5, 0);
    creature.cpu.ip = 3;

    try testing.expect(run_opcode(&creature, &soup, .call) == .none);
    try testing.expectEqual(@as(u16, 4), creature.cpu.ip);
    try testing.expectEqual(@as(u16, 1), creature.cpu.sp);
    try testing.expectEqual(@as(u16, 4), creature.cpu.stack[0]);
    try testing.expectEqual(@as(u8, 0), creature.cpu.fl);

    creature.cpu.sp = 0;
    creature.cpu.ip = 1;
    try creature.cpu.push(27);
    try testing.expect(run_opcode(&creature, &soup, .ret) == .none);
    try testing.expectEqual(@as(u16, 7), creature.cpu.ip);
    try testing.expectEqual(@as(u16, 0), creature.cpu.sp);
}

test "failed call leaves the stack intact and continues after its operand" {
    var soup = Soup(7){};
    soup.memory = .{Instruction.inc_a} ** 7;
    soup.memory[1] = .nop_0;
    var creature = test_creature(5, 7);
    try creature.cpu.push(77);

    try testing.expect(run_opcode(&creature, &soup, .call) == .error_condition);
    try testing.expectEqual(@as(u16, 2), creature.cpu.ip);
    try testing.expectEqual(@as(u16, 1), creature.cpu.sp);
    try testing.expectEqual(@as(u16, 77), creature.cpu.stack[0]);
    try testing.expectEqual(@as(u8, 1), creature.cpu.fl);
    try testing.expectEqual(@as(u16, 1), creature.instructions_executed);
}

test "full stack prevents call from jumping even when a template matches" {
    var soup = Soup(10){};
    soup.memory = .{Instruction.inc_a} ** 10;
    soup.memory[4] = .nop_0;
    soup.memory[7] = .nop_1;
    var creature = test_creature(1, 3);
    creature.cpu.ip = 3;
    try creature.cpu.push(77);

    try testing.expect(run_opcode(&creature, &soup, .call) == .error_condition);
    try testing.expectEqual(@as(u16, 5), creature.cpu.ip);
    try testing.expectEqual(@as(u16, 1), creature.cpu.sp);
    try testing.expectEqual(@as(u16, 77), creature.cpu.stack[0]);
    try testing.expectEqual(@as(u8, 1), creature.cpu.fl);
}

test "ret on an empty stack reports an error and advances once" {
    var soup = Soup(3){};
    var creature = test_creature(5, 3);
    creature.cpu.ip = 2;

    try testing.expect(run_opcode(&creature, &soup, .ret) == .error_condition);
    try testing.expectEqual(@as(u16, 0), creature.cpu.ip);
    try testing.expectEqual(@as(u16, 0), creature.cpu.sp);
    try testing.expectEqual(@as(u8, 1), creature.cpu.fl);
    try testing.expectEqual(@as(u16, 1), creature.instructions_executed);
}

test "adr variants select their direction and store match end and operand length" {
    var soup = Soup(9){};
    soup.memory = .{Instruction.inc_a} ** 9;
    soup.memory[5] = .nop_0;
    soup.memory[7] = .nop_1;
    soup.memory[1] = .nop_1;

    inline for (.{ Instruction.adr, Instruction.adrb, Instruction.adrf }) |opcode| {
        var creature = test_creature(5, 3);
        creature.cpu = .{ .ip = 4, .ax = 55, .bx = 12, .cx = 99, .fl = 1 };
        const result = run_opcode(&creature, &soup, opcode);

        try testing.expect(result == .hard_instruction_success);
        try testing.expectEqual(@as(u16, if (opcode == .adrb) 2 else 8), creature.cpu.ax);
        try testing.expectEqual(@as(u16, 1), creature.cpu.cx);
        try testing.expectEqual(@as(u16, 6), creature.cpu.ip);
        try testing.expectEqual(@as(u16, 12), creature.cpu.bx);
        try testing.expectEqual(@as(u8, 0), creature.cpu.fl);
        try testing.expectEqual(@as(u16, 1), creature.instructions_executed);
    }
}

test "adr variants with no operand leave result registers unchanged" {
    var soup = Soup(7){};
    soup.memory = .{Instruction.inc_a} ** 7;

    inline for (.{ Instruction.adr, Instruction.adrb, Instruction.adrf }) |opcode| {
        var creature = test_creature(5, 0);
        creature.cpu = .{ .ip = 3, .ax = 55, .cx = 99, .fl = 1 };
        try testing.expect(run_opcode(&creature, &soup, opcode) == .none);
        try testing.expectEqual(@as(u16, 4), creature.cpu.ip);
        try testing.expectEqual(@as(u16, 55), creature.cpu.ax);
        try testing.expectEqual(@as(u16, 99), creature.cpu.cx);
        try testing.expectEqual(@as(u8, 0), creature.cpu.fl);
    }
}

test "failed adr search skips the operand without changing result registers" {
    var soup = Soup(7){};
    soup.memory = .{Instruction.inc_a} ** 7;
    soup.memory[1] = .nop_0;
    soup.memory[2] = .nop_0;

    inline for (.{ 0, 7 }) |budget| {
        inline for (.{ Instruction.adr, Instruction.adrb, Instruction.adrf }) |opcode| {
            var creature = test_creature(5, budget);
            creature.cpu = .{ .ax = 55, .cx = 99 };
            try testing.expect(run_opcode(&creature, &soup, opcode) == .error_condition);
            try testing.expectEqual(@as(u16, 3), creature.cpu.ip);
            try testing.expectEqual(@as(u16, 55), creature.cpu.ax);
            try testing.expectEqual(@as(u16, 99), creature.cpu.cx);
            try testing.expectEqual(@as(u8, 1), creature.cpu.fl);
            try testing.expectEqual(@as(u16, 1), creature.instructions_executed);
        }
    }
}

test "adrb recognizes a wrapped operand and stores the address after its match" {
    var soup = Soup(7){};
    soup.memory = .{Instruction.inc_a} ** 7;
    soup.memory[6] = .nop_0;
    soup.memory[0] = .nop_1;
    soup.memory[3] = .nop_1;
    soup.memory[4] = .nop_0;
    var creature = test_creature(5, 1);
    creature.cpu.ip = 5;

    try testing.expect(run_opcode(&creature, &soup, .adrb) == .hard_instruction_success);
    try testing.expectEqual(@as(u16, 1), creature.cpu.ip);
    try testing.expectEqual(@as(u16, 5), creature.cpu.ax);
    try testing.expectEqual(@as(u16, 2), creature.cpu.cx);
    try testing.expectEqual(@as(u16, 1), creature.instructions_executed);
}

test "mov_iab copies a normalized source into owned memory exactly once" {
    var soup = Soup(7){};
    soup.memory[2] = .inc_c;
    soup.memory[5] = .zero;
    soup.owner[0] = 1;
    soup.owner[5] = 1;
    var creature = test_creature(5, 7);
    creature.daughter_alloc = .{ .start = 5, .len = 1 };
    creature.cpu = .{ .ax = 12, .bx = 9, .fl = 1 };

    const result = run_opcode(&creature, &soup, .mov_iab);
    try testing.expect(result == .copied);
    // Payload is the normalized destination: 12 % 7 == 5.
    try testing.expectEqual(@as(u16, 5), result.copied);
    try testing.expectEqual(Instruction.inc_c, soup.memory[5]);
    try testing.expectEqual(@as(u16, 12), creature.cpu.ax);
    try testing.expectEqual(@as(u16, 9), creature.cpu.bx);
    try testing.expectEqual(@as(u16, 1), creature.cpu.ip);
    try testing.expectEqual(@as(u16, 1), creature.instructions_copied);
    try testing.expectEqual(@as(u16, 1), creature.instructions_executed);
    try testing.expectEqual(@as(u8, 0), creature.cpu.fl);
}

test "mov_iab rejects an unowned destination without counting a copy" {
    var soup = Soup(7){};
    soup.memory[2] = .inc_c;
    soup.memory[5] = .zero;
    soup.owner[0] = 1;
    soup.owner[5] = 2;
    var creature = test_creature(5, 7);
    creature.cpu = .{ .ax = 12, .bx = 9 };

    try testing.expect(run_opcode(&creature, &soup, .mov_iab) == .error_condition);
    try testing.expectEqual(Instruction.zero, soup.memory[5]);
    try testing.expectEqual(@as(u16, 12), creature.cpu.ax);
    try testing.expectEqual(@as(u16, 9), creature.cpu.bx);
    try testing.expectEqual(@as(u16, 1), creature.cpu.ip);
    try testing.expectEqual(@as(u16, 0), creature.instructions_copied);
    try testing.expectEqual(@as(u16, 1), creature.instructions_executed);
    try testing.expectEqual(@as(u8, 1), creature.cpu.fl);
}

test "mov_iab treats a normalized self-copy as a fault and still advances" {
    var soup = Soup(7){};
    soup.memory[5] = .zero;
    soup.owner[0] = 1;
    soup.owner[5] = 1;
    var creature = test_creature(5, 7);
    creature.daughter_alloc = .{ .start = 5, .len = 1 };
    // ax and bx differ as raw values but both normalize to address 5.
    creature.cpu = .{ .ax = 12, .bx = 5 };

    try testing.expect(run_opcode(&creature, &soup, .mov_iab) == .error_condition);
    try testing.expectEqual(Instruction.zero, soup.memory[5]);
    try testing.expectEqual(@as(?u16, 1), soup.owner[5]);
    try testing.expectEqual(@as(u16, 12), creature.cpu.ax);
    try testing.expectEqual(@as(u16, 5), creature.cpu.bx);
    try testing.expectEqual(@as(u16, 1), creature.cpu.ip);
    try testing.expectEqual(@as(u64, 0), creature.instructions_copied);
    try testing.expectEqual(@as(u64, 1), creature.instructions_executed);
    try testing.expectEqual(@as(u8, 1), creature.cpu.fl);

    // Identical raw registers are a self-copy too.
    creature.cpu = .{ .ip = 1, .ax = 3, .bx = 3 };
    try testing.expect(run_opcode(&creature, &soup, .mov_iab) == .error_condition);
    try testing.expectEqual(@as(u16, 2), creature.cpu.ip);
    try testing.expectEqual(@as(u64, 0), creature.instructions_copied);
    try testing.expectEqual(@as(u8, 1), creature.cpu.fl);
}

test "mal requests the exact cx size and advances without allocating" {
    var soup = Soup(3){};
    var creature = test_creature(5, 3);
    creature.cpu = .{ .cx = 7, .fl = 1 };

    const first = run_opcode(&creature, &soup, .mal);
    try testing.expect(first == .mal_request);
    try testing.expectEqual(@as(u16, 7), first.mal_request);
    try testing.expectEqual(@as(u16, 1), creature.cpu.ip);
    try testing.expectEqual(@as(u8, 0), creature.cpu.fl);

    creature.cpu.cx = 0;
    const second = run_opcode(&creature, &soup, .mal);
    try testing.expect(second == .mal_request);
    try testing.expectEqual(@as(u16, 0), second.mal_request);
    try testing.expectEqual(@as(u16, 2), creature.cpu.ip);
    try testing.expectEqual(@as(u16, 2), creature.instructions_executed);
}

test "divide requests reproduction or reports an error when daughter allocation is absent" {
    var soup = Soup(4){};
    soup.owner[0] = 1;
    soup.owner[2] = 1;
    soup.owner[3] = 1;
    var creature = test_creature(5, 4);
    creature.daughter_alloc = .{ .start = 2, .len = 2 };
    creature.cpu.fl = 1;

    const success = run_opcode(&creature, &soup, .divide);
    try testing.expect(success == .divide);
    try testing.expectEqual(@as(u16, 1), creature.cpu.ip);
    try testing.expectEqual(@as(u8, 0), creature.cpu.fl);
    try testing.expect(creature.daughter_alloc != null);
    try testing.expectEqual(@as(u16, 2), creature.daughter_alloc.?.start);
    try testing.expectEqual(@as(u16, 2), creature.daughter_alloc.?.len);
    try testing.expectEqual(@as(?u16, 1), soup.owner[2]);
    try testing.expectEqual(@as(?u16, 1), soup.owner[3]);

    creature.daughter_alloc = null;
    try testing.expect(run_opcode(&creature, &soup, .divide) == .error_condition);
    try testing.expectEqual(@as(u16, 2), creature.cpu.ip);
    try testing.expectEqual(@as(u8, 1), creature.cpu.fl);
    try testing.expectEqual(@as(u16, 2), creature.instructions_executed);
}

//
// M5 execution flaw tests.
//

// Flaw source that returns one fixed deviation and counts how often it is asked.
const FixedFlawSource = struct {
    dev: i2,
    calls: usize = 0,

    pub fn deviation(self: *FixedFlawSource) i2 {
        self.calls += 1;
        return self.dev;
    }
};

fn run_opcode_flawed(creature: anytype, soup: anytype, opcode: Instruction, flaw_source: anytype) ExecResult {
    soup.memory[creature.cpu.ip] = opcode;
    return creature.cpu.step(soup, creature, flaw_source);
}

// The instructions that M5 subjects to execution flaws.
fn flawed_in_m5(opcode: Instruction) bool {
    return switch (opcode) {
        .sub_ab, .sub_ac, .inc_a, .inc_b, .inc_c, .dec_c, .or1, .shl => true,
        else => false,
    };
}

const FlawRegisters = struct { ax: u16 = 0, bx: u16 = 0, cx: u16 = 0, dx: u16 = 0x5a5a };

const FlawCase = struct {
    opcode: Instruction,
    dev: i2,
    before: FlawRegisters,
    after: FlawRegisters,
};

// Expected values follow "normal result, then wrapping-add dev" for arithmetic,
// "cx XOR (1 + dev)" for or1, and "cx << (1 + dev)" for shl.
const flaw_cases = [_]FlawCase{
    // sub_ab: cx = ax - bx + dev
    .{ .opcode = .sub_ab, .dev = -1, .before = .{ .ax = 9, .bx = 4 }, .after = .{ .ax = 9, .bx = 4, .cx = 4 } },
    .{ .opcode = .sub_ab, .dev = 0, .before = .{ .ax = 9, .bx = 4 }, .after = .{ .ax = 9, .bx = 4, .cx = 5 } },
    .{ .opcode = .sub_ab, .dev = 1, .before = .{ .ax = 9, .bx = 4 }, .after = .{ .ax = 9, .bx = 4, .cx = 6 } },
    .{ .opcode = .sub_ab, .dev = -1, .before = .{ .ax = 4, .bx = 4, .cx = 7 }, .after = .{ .ax = 4, .bx = 4, .cx = 0xffff } },
    .{ .opcode = .sub_ab, .dev = 1, .before = .{ .ax = 3, .bx = 4, .cx = 7 }, .after = .{ .ax = 3, .bx = 4, .cx = 0 } },
    // sub_ac: ax = ax - cx + dev
    .{ .opcode = .sub_ac, .dev = -1, .before = .{ .ax = 9, .cx = 4 }, .after = .{ .ax = 4, .cx = 4 } },
    .{ .opcode = .sub_ac, .dev = 0, .before = .{ .ax = 9, .cx = 4 }, .after = .{ .ax = 5, .cx = 4 } },
    .{ .opcode = .sub_ac, .dev = 1, .before = .{ .ax = 9, .cx = 4 }, .after = .{ .ax = 6, .cx = 4 } },
    .{ .opcode = .sub_ac, .dev = -1, .before = .{ .ax = 4, .cx = 4 }, .after = .{ .ax = 0xffff, .cx = 4 } },
    .{ .opcode = .sub_ac, .dev = 1, .before = .{ .ax = 3, .cx = 4 }, .after = .{ .ax = 0, .cx = 4 } },
    // inc_a: ax = ax + 1 + dev
    .{ .opcode = .inc_a, .dev = -1, .before = .{ .ax = 5 }, .after = .{ .ax = 5 } },
    .{ .opcode = .inc_a, .dev = 0, .before = .{ .ax = 5 }, .after = .{ .ax = 6 } },
    .{ .opcode = .inc_a, .dev = 1, .before = .{ .ax = 5 }, .after = .{ .ax = 7 } },
    .{ .opcode = .inc_a, .dev = -1, .before = .{ .ax = 0xffff }, .after = .{ .ax = 0xffff } },
    .{ .opcode = .inc_a, .dev = 0, .before = .{ .ax = 0xffff }, .after = .{ .ax = 0 } },
    .{ .opcode = .inc_a, .dev = 1, .before = .{ .ax = 0xffff }, .after = .{ .ax = 1 } },
    .{ .opcode = .inc_a, .dev = 1, .before = .{ .ax = 0xfffe }, .after = .{ .ax = 0 } },
    // inc_b: bx = bx + 1 + dev
    .{ .opcode = .inc_b, .dev = -1, .before = .{ .bx = 5 }, .after = .{ .bx = 5 } },
    .{ .opcode = .inc_b, .dev = 0, .before = .{ .bx = 5 }, .after = .{ .bx = 6 } },
    .{ .opcode = .inc_b, .dev = 1, .before = .{ .bx = 5 }, .after = .{ .bx = 7 } },
    .{ .opcode = .inc_b, .dev = 0, .before = .{ .bx = 0xffff }, .after = .{ .bx = 0 } },
    .{ .opcode = .inc_b, .dev = 1, .before = .{ .bx = 0xffff }, .after = .{ .bx = 1 } },
    // inc_c: cx = cx + 1 + dev
    .{ .opcode = .inc_c, .dev = -1, .before = .{ .cx = 5 }, .after = .{ .cx = 5 } },
    .{ .opcode = .inc_c, .dev = 0, .before = .{ .cx = 5 }, .after = .{ .cx = 6 } },
    .{ .opcode = .inc_c, .dev = 1, .before = .{ .cx = 5 }, .after = .{ .cx = 7 } },
    .{ .opcode = .inc_c, .dev = 0, .before = .{ .cx = 0xffff }, .after = .{ .cx = 0 } },
    .{ .opcode = .inc_c, .dev = 1, .before = .{ .cx = 0xffff }, .after = .{ .cx = 1 } },
    // dec_c: cx = cx - 1 + dev
    .{ .opcode = .dec_c, .dev = -1, .before = .{ .cx = 5 }, .after = .{ .cx = 3 } },
    .{ .opcode = .dec_c, .dev = 0, .before = .{ .cx = 5 }, .after = .{ .cx = 4 } },
    .{ .opcode = .dec_c, .dev = 1, .before = .{ .cx = 5 }, .after = .{ .cx = 5 } },
    .{ .opcode = .dec_c, .dev = -1, .before = .{ .cx = 0 }, .after = .{ .cx = 0xfffe } },
    .{ .opcode = .dec_c, .dev = 0, .before = .{ .cx = 0 }, .after = .{ .cx = 0xffff } },
    .{ .opcode = .dec_c, .dev = 1, .before = .{ .cx = 0 }, .after = .{ .cx = 0 } },
    .{ .opcode = .dec_c, .dev = -1, .before = .{ .cx = 1 }, .after = .{ .cx = 0xffff } },
    // or1: cx ^= 1 + dev (flip nothing, bit 0, or bit 1)
    .{ .opcode = .or1, .dev = -1, .before = .{ .cx = 0b100 }, .after = .{ .cx = 0b100 } },
    .{ .opcode = .or1, .dev = 0, .before = .{ .cx = 0b100 }, .after = .{ .cx = 0b101 } },
    .{ .opcode = .or1, .dev = 1, .before = .{ .cx = 0b100 }, .after = .{ .cx = 0b110 } },
    .{ .opcode = .or1, .dev = -1, .before = .{ .cx = 0xffff }, .after = .{ .cx = 0xffff } },
    .{ .opcode = .or1, .dev = 0, .before = .{ .cx = 0xffff }, .after = .{ .cx = 0xfffe } },
    .{ .opcode = .or1, .dev = 1, .before = .{ .cx = 0xffff }, .after = .{ .cx = 0xfffd } },
    // shl: cx <<= 1 + dev (shift by 0, 1, or 2 places; high bits are discarded)
    .{ .opcode = .shl, .dev = -1, .before = .{ .cx = 3 }, .after = .{ .cx = 3 } },
    .{ .opcode = .shl, .dev = 0, .before = .{ .cx = 3 }, .after = .{ .cx = 6 } },
    .{ .opcode = .shl, .dev = 1, .before = .{ .cx = 3 }, .after = .{ .cx = 12 } },
    .{ .opcode = .shl, .dev = -1, .before = .{ .cx = 0x8001 }, .after = .{ .cx = 0x8001 } },
    .{ .opcode = .shl, .dev = 0, .before = .{ .cx = 0x8001 }, .after = .{ .cx = 0x0002 } },
    .{ .opcode = .shl, .dev = 1, .before = .{ .cx = 0xc001 }, .after = .{ .cx = 0x0004 } },
    .{ .opcode = .shl, .dev = 1, .before = .{ .cx = 0x4000 }, .after = .{ .cx = 0 } },
};

test "flawed instructions apply a fixed deviation to their normal result" {
    for (flaw_cases) |case| {
        var soup = Soup(3){};
        var creature = test_creature(5, 3);
        creature.cpu = .{
            .ip = 2,
            .fl = 1,
            .ax = case.before.ax,
            .bx = case.before.bx,
            .cx = case.before.cx,
            .dx = case.before.dx,
        };
        var flaw_source = FixedFlawSource{ .dev = case.dev };

        const result = run_opcode_flawed(&creature, &soup, case.opcode, &flaw_source);

        errdefer std.debug.print("failed case: {s} dev={d} before={any}\n", .{ @tagName(case.opcode), case.dev, case.before });
        try testing.expect(result == .none);
        try testing.expectEqual(case.after.ax, creature.cpu.ax);
        try testing.expectEqual(case.after.bx, creature.cpu.bx);
        try testing.expectEqual(case.after.cx, creature.cpu.cx);
        try testing.expectEqual(case.after.dx, creature.cpu.dx);
        // IP and fl behave exactly as for the unflawed instruction: advance by one
        // (wrapping 2 -> 0 in a three-cell soup) and clear the previous fault.
        try testing.expectEqual(@as(u16, 0), creature.cpu.ip);
        try testing.expectEqual(@as(u8, 0), creature.cpu.fl);
        try testing.expectEqual(@as(u64, 1), creature.instructions_executed);
        // Exactly one deviation is requested per flawed execution.
        try testing.expectEqual(@as(usize, 1), flaw_source.calls);
    }
}

test "every flawed instruction asks for one deviation per execution" {
    for (std.meta.tags(Instruction)) |opcode| {
        if (!flawed_in_m5(opcode)) continue;
        var soup = Soup(4){};
        var creature = test_creature(5, 4);
        var flaw_source = FixedFlawSource{ .dev = 0 };

        _ = run_opcode_flawed(&creature, &soup, opcode, &flaw_source);
        _ = run_opcode_flawed(&creature, &soup, opcode, &flaw_source);

        errdefer std.debug.print("failed opcode: {s}\n", .{@tagName(opcode)});
        try testing.expectEqual(@as(usize, 2), flaw_source.calls);
    }
}

test "instructions outside the M5 flaw set never ask for a deviation and ignore it" {
    for (std.meta.tags(Instruction)) |opcode| {
        if (flawed_in_m5(opcode)) continue;

        // Two identical worlds: one with a source that would always flaw, one that never does.
        var soup_flawed = Soup(8){};
        var soup_plain = Soup(8){};
        for (0..8) |i| {
            soup_flawed.owner[i] = 1;
            soup_plain.owner[i] = 1;
        }
        var creature_flawed = test_creature(5, 8);
        creature_flawed.mother_alloc = .{ .start = 0, .len = 8 };
        creature_flawed.cpu = .{ .ax = 3, .bx = 5, .cx = 2, .dx = 1 };
        var creature_plain = creature_flawed;

        var flaw_source = FixedFlawSource{ .dev = 1 };
        var zero_source = ZeroFlawSource{};
        const result_flawed = run_opcode_flawed(&creature_flawed, &soup_flawed, opcode, &flaw_source);
        const result_plain = run_opcode_flawed(&creature_plain, &soup_plain, opcode, &zero_source);

        errdefer std.debug.print("failed opcode: {s}\n", .{@tagName(opcode)});
        try testing.expectEqual(@as(usize, 0), flaw_source.calls);
        try testing.expectEqual(result_plain, result_flawed);
        try testing.expectEqual(creature_plain.cpu.ax, creature_flawed.cpu.ax);
        try testing.expectEqual(creature_plain.cpu.bx, creature_flawed.cpu.bx);
        try testing.expectEqual(creature_plain.cpu.cx, creature_flawed.cpu.cx);
        try testing.expectEqual(creature_plain.cpu.dx, creature_flawed.cpu.dx);
        try testing.expectEqual(creature_plain.cpu.ip, creature_flawed.cpu.ip);
        try testing.expectEqual(creature_plain.cpu.fl, creature_flawed.cpu.fl);
        try testing.expectEqualSlices(Instruction, &soup_plain.memory, &soup_flawed.memory);
    }
}
