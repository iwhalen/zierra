const std = @import("std");
const zierra = @import("zierra");

var simulation: zierra.Simulation(zierra.config) = undefined;
var genebank: zierra.Genebank = undefined;

pub fn main(init: std.process.Init) !void {
    std.debug.print("Printing config...\n", .{});

    zierra.print_config();

    std.debug.print("Starting simulation...", .{});

    genebank.init(init.gpa);
    defer genebank.deinit();

    simulation.init(&genebank);
    _ = try simulation.inoculate(&zierra.ancestor_genome, 0);
    _ = try simulation.run(20_000); // TEMP: Temporary max instructions in simulation run.

    std.debug.print("\nDone! Printing census...\n", .{});

    var census = try genebank.census(init.gpa);
    defer census.deinit(init.gpa);

    std.debug.print("\n{s:<10} {s:>6}\n", .{ "Genotype", "Live" });
    std.debug.print("{s:-<10} {s:->6}\n", .{ "", "" });

    var total_live: usize = 0;
    var id_buf: [8]u8 = undefined;
    for (census.items) |entry| {
        const id_str = std.fmt.bufPrint(&id_buf, "{f}", .{entry.id}) catch unreachable;
        std.debug.print("{s:<10} {d:>6}\n", .{ id_str, entry.live_count });
        total_live += entry.live_count;
    }

    std.debug.print("{s:-<10} {s:->6}\n", .{ "", "" });
    std.debug.print("{s:<10} {d:>6} ({d} genotypes)\n", .{ "Total", total_live, census.items.len });
}
