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
}
