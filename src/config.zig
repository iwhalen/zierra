const std = @import("std");

const config_raw = @import("config.zon");

const Config = struct {
    comptime soup_size: u16 = config_raw.soup_size,
    comptime stack_depth: u16 = config_raw.stack_depth,
    comptime search_limit: u16 = config_raw.search_limit,
    comptime lineage_enabled: bool = config_raw.lineage_enabled,
    comptime display_enabled: bool = config_raw.display_enabled,
    comptime reaper_threshold: f32 = config_raw.reaper_threshold,
    comptime cosmic_rate: u32 = config_raw.cosmic_rate,
    comptime mutation_bit_flip_fraction: f32 = config_raw.mutation_bit_flip_fraction,
    comptime copy_error_rate: u32 = config_raw.copy_error_rate,
    comptime flaw_rate: f32 = config_raw.flaw_rate,
    comptime slicer_power: f32 = config_raw.slicer_power,
    comptime snapshot_interval: u64 = config_raw.snapshot_interval,
    comptime output_dir: []const u8 = config_raw.output_dir,
    comptime rng_seed: u64 = config_raw.rng_seed,
    comptime min_creature_size: u16 = config_raw.min_creature_size,
    comptime min_copied_fraction: f32 = config_raw.min_copied_fraction,
};

fn validate() Config {
    const config = Config{};

    if (config.soup_size == 0) {
        @compileError("Soup size cannot be 0.");
    }

    if (config.stack_depth == 0) {
        @compileError("Stack depth cannot be 0.");
    }

    if (!std.math.isFinite(config.reaper_threshold) or config.reaper_threshold <= 0 or config.reaper_threshold >= 1) {
        @compileError("Reaper threshold must be finite and in the open interval (0, 1).");
    }

    if (!std.math.isFinite(config.flaw_rate) or config.flaw_rate < 0) {
        @compileError("Flaw rate must be finite and non-negative.");
    }

    if (!std.math.isFinite(config.slicer_power) or config.slicer_power < 0) {
        @compileError("Slicer power must be finite and non-negative.");
    }

    if (!std.math.isFinite(config.mutation_bit_flip_fraction) or config.mutation_bit_flip_fraction > 1 or config.mutation_bit_flip_fraction < 0) {
        @compileError("Mutation bit flip fraction must be [0, 1].");
    }

    if (!std.math.isFinite(config.min_copied_fraction) or config.min_copied_fraction < 0 or config.min_copied_fraction > 1) {
        @compileError("Minimum copied fraction must be finite and in [0, 1]");
    }

    if (config.min_creature_size > config.soup_size) {
        @compileError("Minimum creature size cannot be larger than the soup size.");
    }

    return config;
}

pub fn compute_flaw_interval(comptime copy_rate: u32, comptime multiplier: f32) u32 {
    if (comptime !std.math.isFinite(multiplier) or multiplier < 0) {
        @compileError("Flaw rate must be finite and non-negative.");
    }

    if (copy_rate == 0 or multiplier == 0) {
        return 0;
    }

    const copy_interval: f64 = @floatFromInt(copy_rate);
    const flaw_multiplier: f64 = multiplier;
    const interval = @max(1, @ceil(copy_interval * flaw_multiplier));

    if (comptime interval > std.math.maxInt(u32)) {
        @compileError("copy_error_rate * flaw_rate must fit in u32.");
    }

    return @intFromFloat(interval);
}

const validated = validate();

pub const soup_size: u16 = validated.soup_size;
pub const stack_depth: u16 = validated.stack_depth;
pub const search_limit: u16 = validated.search_limit;
pub const lineage_enabled: bool = validated.lineage_enabled;
pub const display_enabled: bool = validated.display_enabled;
pub const reaper_threshold: f32 = validated.reaper_threshold;
pub const cosmic_rate: u32 = validated.cosmic_rate;
pub const mutation_bit_flip_fraction: f32 = validated.mutation_bit_flip_fraction;
pub const copy_error_rate: u32 = validated.copy_error_rate;
pub const flaw_rate: f32 = validated.flaw_rate;
pub const slicer_power: f32 = validated.slicer_power;
pub const snapshot_interval: u64 = validated.snapshot_interval;
pub const output_dir: []const u8 = validated.output_dir;
pub const rng_seed: u64 = validated.rng_seed;
pub const flaw_interval: u32 = compute_flaw_interval(validated.copy_error_rate, validated.flaw_rate);
pub const min_creature_size: u16 = validated.min_creature_size;
pub const min_copied_fraction: f32 = validated.min_copied_fraction;

//
// AI generated unit tests.
//

test "flaw interval is disabled when either input is zero" {
    try std.testing.expectEqual(@as(u32, 0), compute_flaw_interval(0, 1.5));
    try std.testing.expectEqual(@as(u32, 0), compute_flaw_interval(100, 0));
    try std.testing.expectEqual(@as(u32, 0), compute_flaw_interval(0, 0));
}

test "flaw interval multiplies the copy interval and rounds up" {
    try std.testing.expectEqual(@as(u32, 150), compute_flaw_interval(100, 1.5));
    try std.testing.expectEqual(@as(u32, 7), compute_flaw_interval(7, 1));
    try std.testing.expectEqual(@as(u32, 2), compute_flaw_interval(3, 0.5));
    try std.testing.expectEqual(@as(u32, 250), compute_flaw_interval(1000, 0.25));
}

test "flaw interval is at least 1 when enabled" {
    try std.testing.expectEqual(@as(u32, 1), compute_flaw_interval(3, 0.1));
    try std.testing.expectEqual(@as(u32, 1), compute_flaw_interval(1, 0.5));
    try std.testing.expectEqual(@as(u32, 1), compute_flaw_interval(1, 1));
}

test "flaw interval handles the largest copy rate" {
    const max = std.math.maxInt(u32);
    try std.testing.expectEqual(@as(u32, max), compute_flaw_interval(max, 1));
}
