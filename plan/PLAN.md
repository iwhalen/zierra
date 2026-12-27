# Zierra: High-Level Implementation Plan

This project teaches Zig 0.16.0 by building a Tierra simulation in small, testable steps.
The plan describes goals, contracts, and exercises; implementation remains the learner's work.
Work through one checkpoint at a time, predict its behavior, and write a small test before
connecting it to the next module.

## How to Use This Plan

- Checked items describe existing foundations, not a promise that an entire phase is finished.
  New acceptance criteria remain unchecked until implemented and verified. Phases 1–3 are
  complete. Phase 4 is in progress (M1–M5 done); Phases 5–7 and the feature flags are
  not yet wired into execution.
- Numbered steps give **Do** (what to build), **In/Out** (each new item's inputs,
  outputs, and state it reads or changes, as pseudo-signatures), **Test** (what to prove),
  and **Done when** (the observable result). Configuration fields are compile-time
  constants, not functions. Finish one step, with `zig build test` passing, before the next.
- Existing names below follow the code. Proposed modules describe intended boundaries;
  keep their behavior consistent with the contracts below as they are introduced.
- Establish mutation-free ancestor replication before adding evolution, persistence, or display.
- Prefer a small working program over infrastructure built in anticipation of later phases.
  Each phase ends with an observable result, which can initially be a test or textual trace.
- The local paper is the source for Tierra behavior. Where it does not specify an edge case,
  this plan labels the behavior as a Zierra convention instead of claiming historical fidelity.

### References and Version Checks

- [Tierra paper](../reference/tierra_paper.tex): operating-system sections for memory,
  scheduling, reaping, and mutation; Appendix B for opcodes; Appendix C for the ancestor.
- [Zig language reference](../reference/langref.html.in) and [standard library](../reference/std/):
  documentation only; never modify this directory.
- Confirm the compiler with `zig version`. If an API differs from the local reference,
  inspect the standard library installed with Zig 0.16.0, located through `zig env`.
- Ziglings exercises below are concept practice. This checkout includes examples written
  for older Zig versions; adapt API usage to 0.16.0.

### Current Implementation and Next Checkpoint

The deterministic core is implemented and tested:

- `src/config.zig` validates `src/config.zon` at compile time and exports typed constants.
- Soup stores `[size]Instruction`, where `Instruction` is an `enum(u8)` with 32 values.
  Ownership is separate, and CPU execution consumes instructions directly.
- CPU execution and template searches support the full instruction set. Creatures have
  optional daughter allocations, persistent organism identities, and saturating counters.
- Simulation initialization, inoculation, allocation/division/death, scheduling/reaping,
  and bounded execution are present. Tests include ancestor self-examination and two
  generations of identical replication, plus equivalent split and uninterrupted runs.
- `src/root.zig` exports `Simulation` and `ancestor_genome` and imports the simulation
  into the core test graph.
- `Soup.allocate`, `free`, and `inoculate` reject invalid ranges before touching any
  cell, with boundary tests for each.
- The executable checkpoint is implemented: `main` prints configuration, initializes
  static simulation storage, inoculates the ancestor at address zero, and calls `run`
  with a 20,000-instruction budget.

All three of the paper's mutation types are active (M1–M5): cosmic rays, copy errors,
and execution flaws. Flaws cover an initial set of instructions; M7 adds the rest.

Not started: genebank/statistics, persistence, and display. `GenotypeId` formatting and
the nullable `parent_genotype` field exist, but births set that field to null and no
genotype registration occurs. The production configuration enables lineage/display, but
those settings do nothing yet.

**Next steps, in order:**

1. Phase 4, step B1: minimum birth checks.
2. Phase 4: genebank and statistics.
3. Phase 4: lineage.
4. Phase 4, steps M6–M7: generation-relative rates, then the flaw audit.

---

## Architecture Overview

The simulation has these conceptual layers:

```text
main / future CLI
    Simulation: lifecycle, counters, scheduling
        Soup: instructions, ownership, allocation
        Creature: CPU state, allocations, identity, counters
        CPU: fetch, execute, report ExecResult
        Template search + instruction definitions
    Planned: mutation integration, genebank and statistics
    Planned persistence: lineage, summaries, checkpoints
    Planned optional display: notcurses
```

Keep the simulation single-threaded initially. The CPU does not import the scheduler,
genebank, display, or simulation. A returned execution outcome lets the simulation
complete lifecycle operations before another instruction executes.

### Compile-Time Shape and Runtime State

Use compile-time parameters for capacities, stack depth, instruction definitions,
ancestor instructions, and optional features. Keep mutable soup contents, ownership,
creatures, queues, RNG state, and statistics at runtime.

Production configuration comes from `src/config.zig`, which imports `src/config.zon`,
validates a typed configuration, and exports its fields as constants. `Simulation(config)`
accepts that imported module or a small test configuration. Changing production values
means rebuilding.

The existing factories are `Soup(size)`, `CPU(stack_depth, search_limit)`,
`Creature(CpuType)`, `Scheduler(CreatureType)`, and `Simulation(config)`.
Do not generalize every module before its needs are understood. A compile-time limit
bounds runtime work; it does not require unrolling loops or evaluating the simulation
at compile time.

Fixed arrays specify layout, not where an instance lives. A full simulation can be large;
choose its storage deliberately rather than assuming returning it by value or putting
multiple instances on the stack is free. Once queues or RNG interfaces hold internal
pointers, initialize the object in its final location and avoid moving it.
Use caller-provided storage and in-place initialization for Phase 3. Put the production
instance in static storage and small test instances in local storage. The simulation
and its creatures use no host allocator in this phase.

---

## Shared Behavioral Contracts

These rules describe the implemented core and requirements for its planned extensions.
The phase checklists identify unfinished work; future contracts are not completion claims.

### Memory, Addresses, and Arithmetic

- Soup stores one `Instruction` per cell. Its `enum(u8)` values are `0x00..0x1f`;
  CPU execution consumes the enum directly. Future mutation must preserve valid values,
  and persistence must validate external opcode values before creating instructions.
- Every soup cell has an instruction, including unowned cells. Simulation initialization
  fills the soup with seeded random instructions. Tiny tests may use a deterministic
  fill. Ownership determines whether memory is allocated.
- Freeing memory removes ownership and preserves its instructions, as described by the paper.
  Allocating reserves ownership without clearing old code.
- Read and execute privileges are unrestricted. A creature may write only cells owned
  by its current slot ID: its mother allocation and, before division, its daughter allocation.
  Cosmic rays are a separate privileged operation that can affect any soup cell.
- CPU instruction-pointer updates, template traversal, and register-derived memory
  accesses wrap modulo soup length. CPU fetch reads the current IP directly, so lifecycle
  initialization and IP updates must keep it valid. Low-level soup reads/writes require
  an already valid address; they do not implement wrapping.
- Allocations are linear contiguous ranges and never cross the end of the array.
  An allocation is valid when `len > 0`, `start < soup_size`, and
  `len <= soup_size - start`. Check this before indexing or changing state.
- Addresses and allocation lengths use `u16`. The current `Soup(size)` guard accepts
  capacities from 1 through 65534; it also rejects 65535, although that value fits the type.
  `CPU` applies the same restriction to stack depth. Use `usize` or a wider integer
  for intermediate range arithmetic when needed, and validate before narrowing.
- Registers are 16-bit bit patterns. Define addition/subtraction as wrapping modulo
  65536 and shifts as discarding bits beyond the register width. Normalize a register
  modulo soup length when using it as an address. These are different operations:
  register arithmetic must not accidentally wrap modulo soup length.
- Creature instruction/copy counters use saturating `u64` increments; errors use
  saturating `u32` increments. `origin_time` and global instruction time use `u64`.
  Global-time exhaustion returns `InstructionLimitReached` before executing another
  instruction. Organism identity exhaustion rejects a birth instead of wrapping.

Zierra's fixed-width registers and circular execution are explicit project conventions.
The paper's C `int` register fields do not by themselves establish 16-bit arithmetic.

### Ownership and Allocation Failure

`Soup.allocate(request_size, requester)` assigns ownership to a slot and returns an
`Allocation` or `SoupError`. Existing soup errors are `PermissionError`, `NoFreeSoup`,
and `InvalidAllocation`.

- Reject zero-size and oversized requests. Search all valid runs, including one ending
  at the final cell and one occupying the entire soup.
- Insufficient contiguous space is a normal virtual-machine failure, even when total
  free memory is sufficient. The initial allocator uses deterministic first-fit scans.
- Lifecycle methods validate ranges before inoculation, death, or division.
  Rejected lifecycle requests preserve allocations, slots, identities, and occupied
  memory; their VM error flag, error count, and possible reaper movement still apply.
- `Simulation.kill` validates the live creature pointer and expected owners before
  freeing; `divide` checks daughter ownership before transfer. `Soup.free` checks the
  range but has no expected-owner parameter, so it will free cells owned by anyone.
  Call it only through lifecycle methods that have already checked ownership.
- On division, ownership changes from the mother's slot to the daughter's slot.
  On death, release both the mother allocation and any gestating daughter allocation.

### Identity, Storage, and Queue Lifetimes

`slot_id: u16` is the reusable index used by soup ownership and in-memory lookup.
A separate monotonically increasing `organism_id: u64` identifies a birth for future
lineage and saved output. Slot reuse must never merge two organisms' histories.

The simulation embeds `[config.soup_size]?CreatureType`; null denotes a free slot.
`free_slots` is an `ArrayList(u16)` backed by `free_slots_buffer`, initialized with
`initBuffer` and operated without a host allocator. Every live creature owns at least
one soup cell, so soup capacity bounds the number of simultaneous creatures.
Fresh slots are acquired in ascending order; released slots are pushed for immediate
reuse. Preserve the exact free-slot order across save/load, and never read null payloads.

An `ArrayList(Creature)` that reallocates is incompatible with intrusive queue pointers.
Do not compact or swap-remove live creatures if their indices identify ownership.
Bound simultaneous slots by soup capacity and handle slot exhaustion as an explicit
resource failure.

Each live creature belongs to both queues exactly once, with separate link nodes.
Remove it from both before marking its slot free. Reinitialize both nodes before slot
reuse. The enclosing simulation must also stay in place while pointers refer into it.
A cached display selection must validate the organism identity when a slot is reused.

### CPU Outcomes, Flags, and Counters

`ExecResult` is the existing tagged union with one active variant:

| Outcome | Meaning |
| --- | --- |
| `none` | CPU-local work finished; no lifecycle request |
| `mal_request(size)` | Simulation must allocate a daughter block |
| `divide` | Payload-free request; simulation must validate and complete division for the executing creature |
| `error_condition` | Expected VM fault; record one error |
| `hard_instruction_success` | Apply the scheduler's hard-instruction reward |
| `copied(address)` | A successful `mov_iab` wrote the normalized destination `address`; simulation runs the copy-error trial |

`CPU.step` fetches an `Instruction`, dispatches through `execute`, and increments the
creature's executed counter once. Execution handlers own every instruction-pointer
update, including failures and requests. `step` must not increment IP again.

`Simulation.step` increments global instruction time once, dispatches `ExecResult`,
then consumes one unit of `slice_remaining`. At slice end it advances the slicer and
reaps while `occupied_cells > occupied_limit`. A failed allocation or division uses
the same error-accounting path as a CPU fault, exactly once.

Phase 4 adds copy errors inside outcome handling (the `copied` branch), then cosmic
mutation after outcome handling and before slice-end work. Within one step, random
draws happen in this order: flaw draws during the CPU step (M5), the copy trial, then
the cosmic trial;
observations in later phases see the completed instruction and any resulting reaping.
Births during execution use the updated instruction time. Inoculation uses the current
time, which is zero for the initial ancestor.

Clear `fl` at the beginning of each instruction; failures set it to 1. Successful
lifecycle completion leaves it at 0. Reading genebank/display state must not change it.
This makes `fl` describe the most recently completed instruction rather than a stale
earlier fault.

A successful `mov_iab` increments the copy counter once. Failed writes do not count
as copies. Template operand cells and skipped instructions do not count as executions.

Expected VM faults are outcomes; allocator/I/O failures in host infrastructure use
Zig error unions and cleanup paths. Do not turn an out-of-memory error from the host
allocator into an unnoticed Tierran mutation or instruction failure.

### Template Search

Template extraction and complementary search have separate limits and failure meanings.

- The operand begins at the cell after an addressing instruction. It is the consecutive
  run of `nop_0`/`nop_1` cells there.
- Extraction traverses at most one soup length. An all-NOP soup must terminate with an
  invalid-operand result. An invalid operand is distinct from an empty operand.
- Initially no extra configurable template-length cap is needed. If one is added later,
  exceeding it must not silently truncate the operand or turn it into an empty template.
  In particular, `search_limit / 2` is not a template-length definition.
- Complement swaps `nop_0` with `nop_1` at every position. Candidates are always
  read in forward order, even when candidate starts are searched backward.
- With operand start `s` and length `n`, the first forward candidate starts at
  `s + n`; the first backward candidate starts at `s - n - 1`, modulo soup size.
  Subsequent candidates move one cell in their respective direction.
- Exclude any candidate whose cells overlap the addressing instruction or its operand,
  including after wrapping around. A match elsewhere inside the same creature is legal.
- `search_limit` bounds candidate rounds per direction; zero means no search.
  Cap scanning at one soup traversal. Rejected candidates still consume a round.
- Bidirectional search compares both directions in each round and takes the first
  match; equal-round ties prefer forward. This is a Zierra convention for a detail
  the paper's prose leaves unspecified.
- A successful search returns the address immediately after the matched template.
  A failed instruction advances past its own full operand, sets `fl`, and reports
  one execution error.
- `pattern_length_at` returns zero for an empty operand, a positive length for a valid
  operand, and null for an invalid operand. Search helpers return null for no match;
  CPU handlers distinguish the empty case before treating a search as failed.

### Mutation Units and Reproducibility

The existing fields and derived-interval validation describe the initial Zierra
checkpoint, not the final Tierra-compatible rate model:

| Field | Meaning |
| --- | --- |
| `cosmic_rate` | Mean executed global instructions per cosmic event; 0 disables |
| `copy_error_rate` | Mean successful instruction copies per copy mutation; 0 disables |
| `flaw_rate` | Floating-point multiplier of the copy interval; 0 disables flaws |

For Zierra's initial model, each eligible opportunity is an independent trial:
probability `1 / cosmic_rate` after an executed instruction and
`1 / copy_error_rate` for a permitted copy. Flaws use probability `1 / interval`
per eligible arithmetic/bit execution, where
`interval = max(1, ceil(copy_error_rate * flaw_rate))`.
Disable flaws when either input is zero. An interval of 1 means every opportunity.
Thus `flaw_rate = 1.5` is a multiplier, not a 2/3 probability per instruction.

The final rate model (M6) sets each rate relative to how fast creatures replicate, so
a setting means "about one event per N generations" whatever size creatures evolve to.
The paper's Figure 4 runs use this kind of setting: for example, a copy error about once
every 4 generations, a flaw every 6, and a cosmic ray every 8.

It uses three statistics, measured over each interval of 1,000,000 executed instructions:

- `average_size`: the mean size (`mother_alloc.len`) of the living creatures.
- `average_population`: the time-weighted mean number of living creatures over the interval.
- `instructions_per_replication`: for the births in the interval, the mean number of
  instructions the mother executed since her previous birth (or since she was born).

Three settings, `generations_per_cosmic`, `generations_per_copy_error` and
`generations_per_flaw` (0 disables), give the rates:

```text
copy_rate   = 2 × generations_per_copy_error × average_size
flaw_rate   = 2 × generations_per_flaw × instructions_per_replication
generation_time = average_population × instructions_per_replication
cosmic_rate = 2 × generations_per_cosmic × generation_time × (average_size / soup_size)
```

The copy rate counts copies, so one generation is one genome's worth of copies. The flaw
rate counts flaw checks, so one generation is one replication's worth of instructions.
The cosmic rate counts executed instructions across the whole soup; the
`average_size / soup_size` factor is the chance that a random cell lands in a given
creature.

- **Startup.** Before the first interval ends there are no measurements, so compute the
  rates once after inoculation from estimates: `instructions_per_replication = 10 ×
  average_size` and `generation_time = instructions_per_replication × floor(soup_size /
  (4 × average_size))`.
- **Recalculation.** At the end of every interval, recompute all three rates from that
  interval's statistics, then reset the statistics. If an interval had no births, use
  100,000 for `instructions_per_replication`.
- **Countdowns.** Each rate drives a countdown instead of an independent trial:

  ```text
  counter starts at 0
  on each opportunity:
      counter += 1
      if rate > 0 and counter >= rate:
          hit
          counter = uniform draw in 0..rate-1
  ```

  After a hit, the next one comes between 1 and `rate` opportunities later, about
  `rate / 2` on average; that is why each formula has the factor 2. Recalculating a rate
  does not reset its counter; if the counter is already at or above the new rate, the
  next opportunity hits.

The simulation owns one generator, seeded with `rng_seed`. Initialization fills the
soup from it, and every later mutation draw continues the same sequence (Tierra's
implementation also uses a single generator). Filling the soup always takes exactly
`soup_size` draws, so runs stay reproducible; the mutation sequence does depend on soup
size. Record the seed and the draw order; rendering, logging, and reporting must not
consume this generator. Reproduce the event rules and distributions in this plan, not
the exact random sequence of any other implementation.

With one shared generator, any change to how often one mutation class draws shifts
every later draw for the others. For example, turning copy errors on moves every later
cosmic event. This is a Zierra simplification: tests compare runs with each other
(equal seeds, split versus uninterrupted budgets) and use forced decisions for
specific rules, rather than hard-coding the soup a seed produces.

Keep the generator at a stable address and retain its full state for save/load.
A seed alone cannot resume a run midway through its random sequence.

---

## Linear Implementation Plan

### Phase 1: Compile-Time Shape

Goal: establish configuration, instruction representation, soup storage, and CPU state.

#### Configuration (`src/config.zon`, `src/config.zig`)

- [x] A project-wide `src/config.zon` exists.
- [x] Add a typed config and compile-time validation.
- [x] Specialize factories from compile-time configuration, including small test configs.
- [x] Verify importing the config and rebuilding selects the intended concrete types.

Current production values, to keep distinct from experimental/test configurations:

| Field | Type | Value |
| --- | --- | --- |
| `soup_size` | `u16` | 60000 |
| `stack_depth` | `u16` | 10 |
| `search_limit` | `u16` | 300 |
| `lineage_enabled` | `bool` | true |
| `display_enabled` | `bool` | true |
| `reaper_threshold` | `f32` | 0.8 |
| `cosmic_rate` | `u32` | 10000 |
| `mutation_bit_flip_fraction` | `f32` | 0.2 (added in M2) |
| `copy_error_rate` | `u32` | 1000 |
| `flaw_rate` | `f32` | 1.5 |
| `slicer_power` | `f32` | 1.0 |
| `snapshot_interval` | `u64` | 100000 |
| `output_dir` | `[]const u8` | "output" |
| `rng_seed` | `u64` | 8675309 |

Validation requires positive soup size and stack depth, finite floats, a reaper threshold
strictly between 0 and 1, nonnegative flaw multiplier, and nonnegative slicer power.
It also checks that the derived flaw interval is finite and fits `u32`. M2 adds a check
that `mutation_bit_flip_fraction` is finite and in `[0, 1]`.
The soup/CPU factories impose the additional upper bounds documented above.
Search limit zero is valid and causes searches to fail. Phase 5 will interpret zero
snapshot interval as disabled; snapshot scheduling is not implemented yet.

These are Zierra defaults. Do not test that every field matches a universal “original
Tierra default”; several are project choices or values from one experiment.

#### Instruction Set (`src/core/instruction.zig`)

- [x] All 32 opcodes are represented by `Instruction`, an `enum(u8)`.
- [x] NOP recognition and complementary-NOP helpers exist.
- [x] Opcode ordering matches Appendix B; CPU tests cover the specified register effects.

#### Soup / Memory (`src/core/soup.zig`)

- [x] Compile-time `Soup(size)`, ownership, allocation, and inoculation foundations exist.
- [x] Store `[size]Instruction` memory plus `[size]?u16` ownership.
- [x] Enforce write ownership and find exact-fit first-fit allocations, including at the end.
- [x] Reject zero capacity; current accepted capacities are 1 through 65534.
- [x] Keep soup independent of CPU execution and queue management.
- [x] Complete low-level `allocate`/`free`/`inoculate` range validation and boundary tests.
  Each helper returns `InvalidAllocation` for empty or out-of-range input before touching
  any cell. Tests cover zero length, a start equal to the soup size, a range ending at
  the last cell (accepted), one cell past it, and `u16` overflow. Each rejection test
  checks that `memory` and `owner` are unchanged.

Each helper still does its own range check, separate from the simulation's
`valid_allocation`. Merging them is optional cleanup. Keep these helper tests even though
simulation tests also cover rejected lifecycle requests. Test wrapping in address
helpers, not in soup reads.

#### CPU State (`src/core/cpu.zig`)

- [x] Registers, a compile-time-sized stack, defaults, and push/pop foundations exist.
- [x] Stack overflow/underflow and a push/pop round trip have tests.
- [x] Confirm failed stack operations preserve stack contents and pointer position.
- [x] Keep stack capacity and stack-pointer types consistent.

A CPU contains `ax`, `bx`, `cx`, `dx`, `fl`, `sp`, the stack, and `ip`.
No full executor is needed to complete this checkpoint.

Learning checkpoint: explain why capacity is known at compile time while ownership
changes at runtime, and why a stack error need not crash the simulation.

Useful Ziglings:
[035_enums](../ziglings/exercises/035_enums.zig),
[037_structs](../ziglings/exercises/037_structs.zig),
[045_optionals](../ziglings/exercises/045_optionals.zig),
[021_errors](../ziglings/exercises/021_errors.zig),
[066_comptime](../ziglings/exercises/066_comptime.zig), and
[102_testing](../ziglings/exercises/102_testing.zig).

### Phase 2: Execution Engine

Goal: run one creature deterministically, without lifecycle creation or mutations.

#### Template Search (`src/core/template.zig`)

- [x] Forward, backward, bidirectional search, and address-wrap helpers exist.
- [x] Existing tests cover basic searches and boundary wrapping.
- [x] Separate extraction from searching and align with the shared template contract.
- [x] Test equal-distance matches, zero search limit, all-NOP soup, operand overlap after
  wrapping, and invalid versus empty operands.
- [x] Verify skipping a template uses its full length, independently of search distance.

#### CPU Execution (`src/core/cpu.zig`)

Arithmetic/register operations, stack operations, conditional skips, jumps/calls/returns,
addressing, copying, and lifecycle requests are implemented and tested. Phase 4 adds a
`copied` outcome (M4) and a flaw source parameter (M5); the CPU never holds the
simulation's generator.

```text
CPU.step:
    fetch an Instruction at the current valid instruction pointer
    execute it, clearing the prior flag and updating IP in its handler
    saturating-increment the creature's executed counter once
    return its outcome
```

Every cell contains an instruction, including unowned cells. There is no empty-cell
fetch branch. Simulation outcome handling and slice boundaries follow the shared contract.

| Instruction group | Established behavior |
| --- | --- |
| Plain arithmetic/register ops | Apply Appendix B's effect using defined 16-bit arithmetic; advance IP once |
| Stack ops | On failure, preserve the destination/stack state, advance IP, report an error |
| `if_cz` | If `cx == 0`, next step executes the next instruction; otherwise skip it, including its inline template if present |
| `jmp` / `jmpb` | Search bidirectionally/backward; land after the complementary template |
| `call` / `ret` | Push the address after the caller's operand only after a successful search; return to a popped, normalized address |
| `adr` / `adrb` / `adrf` | Search bidirectionally/backward/forward; store match-end address in `ax` and operand length in `cx`; advance past own operand |
| `mov_iab` | Copy one instruction from `[bx]` to `[ax]`, enforcing ownership; leave `ax` and `bx` unchanged |
| `mal` | Advance IP and request allocation of `cx` cells |
| `divide` | Advance IP and return a payload-free division request, or report an error when no daughter allocation exists |

Appendix C's copy loop executes `inc_a` and `inc_b` separately. Incrementing them
inside `mov_iab` would skip every other instruction and break the ancestor.
The ancestor also uses the template length in `cx` when calculating its own extent;
addressing must preserve that interface.

A skipped instruction has no effects on registers, flags, stack, counters, or ownership.
On failed search, leave address-result registers unchanged. On call stack overflow,
do not jump, and continue after the caller's operand.

For empty operands, retain these explicit Zierra conventions: `jmp`/`jmpb` jump
through normalized `bx`; `call` pushes the next address and continues there;
`adr*` advances once without changing registers. Check the empty case before a
no-match failure. These details are not established by the paper's abbreviated
executor; revisit together if a fuller historical specification is adopted.

Use successful `adr*` and completed `mal` as the initial “hard instruction” reward
policy. The paper describes two difficult instructions without naming them in its prose;
this opcode choice is a Zierra policy pending a fuller specification. A `mal_request`
needs no second simultaneous union variant: the simulation applies its reward after
allocation succeeds.

#### Creature (`src/core/creature.zig`)

- The specialized CPU is embedded directly alongside `slot_id`, `organism_id`,
  `mother_alloc`, optional `daughter_alloc`, `origin_time`, and the shared counters.
- `parent_genotype: ?GenotypeId` is present but not populated by lifecycle methods.
  Phase 4 adds the creature's own birth genotype separately.
- Generic execution parameters connect CPU and creature without duplicating CPU state
  or importing the simulation into the CPU.

Tests cover overflow/underflow in registers, IP movement for every instruction
group, successful/failing copy permissions, unchanged copy address registers, flags,
template skips, `adr*` updating `cx`, call failure atomicity, and single counting
on fault paths.

Learning checkpoint: trace a small copy loop by hand, including every IP change.
Explain which effects belong to CPU execution and which must await the simulation.

Useful Ziglings:
[030_switch](../ziglings/exercises/030_switch.zig),
[039_pointers](../ziglings/exercises/039_pointers.zig),
[033_iferror](../ziglings/exercises/033_iferror.zig),
[055_unions](../ziglings/exercises/055_unions.zig),
[059_integers](../ziglings/exercises/059_integers.zig),
[097_bit_manipulation](../ziglings/exercises/097_bit_manipulation.zig), and
[108_labeled_switch](../ziglings/exercises/108_labeled_switch.zig).

### Phase 3: Lifecycle Management

Goal: make the ancestor reproduce in a mutation-free, headless simulation.

#### Scheduler (`src/sim/scheduler.zig`)

Implemented with tests for round-robin traversal, birth order, cursor removal,
empty/singleton queues, local reaper movements, and membership in both queues.
The queues depend on the stable-storage contract above.

#### Ancestor (`src/sim/ancestor.zig`)

The 80-instruction `0080aaa` genome is transcribed as `[80]Instruction`.

- [x] The transcription matches Appendix C and fits the production soup.
- [x] `src/root.zig` exports `ancestor_genome` for use by the executable.
- [x] Tests trace its self-examination: at base 0, `adrb` finds match-end 4,
  `sub_ac` obtains base 0, `adrf` finds match-end 79, and `inc_a`/`sub_ab`
  calculate size 80, then allocation, copying, and division produce two generations.

#### Simulation (`src/sim/simulation.zig`)

The type factory, in-place initialization, inoculation, allocation/division/death,
instruction stepping, slice-boundary reaping, and bounded `run` entry point are
implemented. Creature identities and widened counters are present, and `src/root.zig`
imports the simulation into the test graph.

The fixed pool, inline free-slot buffer, and initialization RNG follow the shared
storage contract. Keep the simulation in its final storage while buffer and queue
pointers refer into it. Genebank, persistence, display, and mutation integration belong
to later phases.

Executable checkpoint:

- [x] In `main`, inoculate the ancestor at address zero after initialization and run
      a bounded mutation-free simulation using the existing `init`, `inoculate`, and
      `run` entry points.
      Static production storage is already present; full CLI parsing belongs to Phase 7.

Verified lifecycle behavior:

Tests instantiate small simulations and compare initialized fields and live creature
payloads, not raw struct bytes or unused stack entries. Slot/identity exhaustion tests
construct boundary states directly.

- [x] Empty initialization: valid instructions, no owners, all slots free, empty queues,
      zero counters, next organism ID zero, and the expected floored occupancy limit.
- [x] Equal configs/seeds produce identical initialized instructions.
- [x] Slot acquisition uses ascending fresh IDs; released slots are reused first;
      reused slots receive new organism IDs.
- [x] Inoculation initializes every live field and both queues. Empty, out-of-range,
      occupied, slot-exhausted, and identity-exhausted attempts leave the full state intact.
- [x] Successful allocation reserves cells and rewards once; duplicate, invalid, and
      fragmented requests preserve lifecycle state and record exactly one VM error.
- [x] Division transfers ownership, resets the child's CPU/counters at the updated time,
      preserves the mother's remaining budget, and does not change occupied cells.
      Missing, invalid, overlapping, or wrongly owned daughter handles leave lifecycle
      state intact.
- [x] Death releases mother and gestating daughter memory, preserves code, unlinks both
      queues, and permits slot reuse. Invalid ownership changes nothing.
- [x] Reaping uses a strict greater-than comparison, removes multiple victims when
      required, and handles singleton extinction and removal of the selected next creature.
- [x] CPU faults and failed lifecycle requests increment errors once; every executed
      instruction increments global time once. Global-time exhaustion changes nothing.
- [x] Creature execution/copy counters and accumulated errors saturate without stopping
      instruction execution or global time.
- [x] Slice budgets clamp to at least 1 and at most the maximum `u64`, including
      powers too large to represent as a finite `f64`.
- [x] Empty `step`/`run` execute nothing; zero-budget runs change nothing.
      `run(A + B)` matches `run(A)` followed by `run(B)`, including partial slices and a
      budget ending exactly at a reaping boundary.
- [x] With mutations absent, the ancestor produces an identical 80-instruction daughter, then
      that daughter reproduces. Tests compare ownership, CPU initialization, and queue
      membership as well as genome instructions.

Exit criterion met: core tests pass and `zig build run` completes bounded ancestor
execution. Preserve both when wiring in Phase 4 features.

Useful Ziglings:
[004_arrays](../ziglings/exercises/004_arrays.zig),
[043_pointers5](../ziglings/exercises/043_pointers5.zig),
[045_optionals](../ziglings/exercises/045_optionals.zig),
[047_methods](../ziglings/exercises/047_methods.zig),
[066_comptime](../ziglings/exercises/066_comptime.zig), and
[102_testing](../ziglings/exercises/102_testing.zig).

### Phase 4: Evolution and Lineage

Goal: extend the deterministic core with mutation, then genotype tracking/statistics,
then ordered organism events. Work in this order: Mutation 4A (M1–M5), Birth Checks
(B1), Genebank (G1–G4), Lineage, then Mutation Parity 4B (M6–M7), which needs genebank statistics.
Module paths other than `src/sim/mutation.zig` are proposed additions.

#### Mutation (`src/sim/mutation.zig`)

Zierra implements only the mutation types described in the paper: cosmic rays, copy
errors, and execution flaws. Later versions of Tierra also edit daughters at birth (point
mutation, crossover, insertion, and deletion); those operators are out of scope.
Genomes still change size and recombine, because mutated creatures mis-measure themselves
and parasites copy sloppily.

Add one class at a time and keep the mutation-free baseline: with every rate zero, all
existing tests pass unchanged and no mutation randomness is drawn. The endpoint is
behavioral coverage of the paper's three mutation types, not a port of Tierra's data
structures or unsafe edge cases. See
[Mutation Units and Reproducibility](#mutation-units-and-reproducibility) for the
initial checkpoint and the final rate model.

Every new configuration field goes in `src/config.zon`, `src/config.zig` (typed field,
validation, export), and both test configurations in `src/sim/simulation.zig` with a
disabled value. Keep `mutation.zig` free of simulation imports: it takes a soup or
instruction slice plus a `std.Random`, so its tests need no full simulation.

**Checkpoint 4A: the three mutation types.** Background and copy events
share one point-mutation rule: with probability `mutation_bit_flip_fraction`
flip one uniformly chosen opcode bit, otherwise draw a replacement uniformly from all
32 opcodes (it may equal the original).

- [x] **M1. Point-mutation primitive.** `PointMutation` and `point_mutation` exist,
  with tests for each bit, preserved bits, and replacement by the same opcode.
- [x] **M2. Simulation RNG and the point-mutation chooser.** Goal: the simulation owns
  one seeded generator that later mutation steps draw from, and a function turns its
  draws into a `PointMutation`. Nothing calls the chooser yet.

  Already done: `mutation_bit_flip_fraction` is in `config.zon`,
  the `Config` struct, its exports, and both test configurations; its range is
  validated. `choose_point_mutation` is implemented.

  Do:
  1. Config: also reject a non-finite `mutation_bit_flip_fraction`. NaN fails every
     comparison, so the current range check alone lets it through.
  2. Simulation: add an `rng: std.Random.Xoshiro256` field. In `init`, seed it with
     `config.rng_seed` and fill the soup from the field instead of a local variable.
     The soup fill draws the same values in the same order, so the initial soup does
     not change. Store the generator itself, not a `std.Random` value: a `std.Random`
     holds a pointer to its generator, so call `self.rng.random()` each time you draw.
  3. Chooser: `choose_point_mutation(random, bit_flip_fraction)` follows this rule.

     ```text
     u = one float draw in [0, 1)
     if u < bit_flip_fraction:
         return flip_bit(uniform bit index 0..4)
     else:
         return replace_opcode(uniform opcode 0..31)   # may equal the original
     ```

     With this rule, fraction 0 never flips (`u < 0` is never true) and fraction 1
     always flips (`u < 1` is always true).

  In/Out:

  | Item | Inputs | Output / effect |
  | --- | --- | --- |
  | `mutation_bit_flip_fraction` | none (config constant `f32`) | read by later callers of the chooser |
  | `Simulation.rng` | none (field, `std.Random.Xoshiro256`) | seeded in `init`; fills the soup, then supplies every mutation draw |
  | `choose_point_mutation` | `std.Random`, `bit_flip_fraction: f32` | `PointMutation`; advances only the generator behind the given `std.Random` |
  | `Simulation.init` | `*Self` | signature unchanged; seeds `rng` and fills the soup from it |

  Test (chooser tests in `mutation.zig` with a local generator; the rest in `simulation.zig`):
  - Fraction 0 always returns `replace_opcode`; fraction 1 always returns `flip_bit`.
  - Two generators with the same seed give the same sequence of chosen mutations.
  - Two simulations initialized from the same config have equal `rng` states, so their
    next draws match.
  - The existing equal-seed soup test in `simulation.zig` still passes unchanged.

  Done when: `zig build test` passes and simulation behavior is unchanged.

- [x] **M3. Background (cosmic) mutation.** Goal: after every executed instruction, a cosmic ray may rewrite one random soup cell.

  Do:
  1. Add a helper in `mutation.zig` that performs one cosmic trial on a soup memory
     slice. If `rate` is 0, it returns null without drawing. Otherwise:

     ```text
     if uniform draw in 0..rate-1 is not 0: return null      # miss
     address  = uniform draw in 0..len-1
     mutation = choose_point_mutation(random, bit_flip_fraction)
     memory[address] = point_mutation(mutation, memory[address])
     return address
     ```

     This writes memory directly. It is privileged: no owner check, and ownership is
     unchanged. Keep this draw order (trial, address, mutation).
  2. In `Simulation.step`, call the helper with `self.rng.random()` once per executed
     instruction. Place the call after the outcome `switch` and before
     `slice_remaining -= 1`, so faulting, allocating, and dividing steps get a trial too.

  In/Out:

  | Item | Inputs | Output / effect |
  | --- | --- | --- |
  | cosmic helper | `memory: []Instruction`, `std.Random`, `rate: u32`, `bit_flip_fraction: f32` | `?u16` hit address; changes at most one cell |
  | `Simulation.step` | `*Self` | signature and return value unchanged; one cosmic trial per instruction |

  Test:
  - Helper: rate 0 draws nothing and changes nothing; rate 1 hits on every call and
    changes at most the returned address.
  - Simulation with a test config where `cosmic_rate = 1`: each step changes at most one
    cell beyond what the instruction itself wrote, and never changes `owner`.
  - The same seed gives identical soups after the same number of steps.
  - `run(A + B)` equals `run(A)` then `run(B)` with mutation enabled.
  - With `cosmic_rate = 0`, the two-generation ancestor test is unchanged.

  Done when: `zig build run` completes with the production `cosmic_rate`.

- [x] **M4. Copy errors.** Goal: a successful `mov_iab` may mutate the instruction it
  just wrote.

  The CPU reports a successful copy and its destination through `ExecResult`, as it
  already does for `mal_request` and `divide`. The simulation decides whether to
  mutate. `CPU.step` and `execute` take no new arguments, and the CPU draws no
  randomness. Mutating the written cell when the simulation handles the outcome, rather
  than inside the instruction, gives the same result, because nothing reads the soup
  between the CPU returning and that handling.

  Do:
  1. **Self-copy fault (its own commit; no mutation involved).** In `mov_iab`, treat a
     self-copy (normalized `ax == bx`) as a fault, exactly like a denied write (checked
     against Tierra's implementation). The ancestor never copies onto its own source, so
     replication is unchanged.
  2. **`copied` outcome.** Add a `copied: u16` variant to `ExecResult`. Its payload is the
     normalized destination `d`. After a successful write, `mov_iab` returns `copied(d)`
     instead of `none`; failures still return `error_condition`. Update the existing
     `mov_iab` tests that expect `none`.
  3. **Copy-error helper** in `mutation.zig`, mirroring the cosmic helper. If `rate` is
     0, it returns false without drawing. Otherwise:

     ```text
     if uniform draw in 0..rate-1 is not 0: return false     # miss
     mutation = choose_point_mutation(random, bit_flip_fraction)
     memory[address] = point_mutation(mutation, memory[address])
     return true
     ```

     Keep this draw order (trial, then mutation).
  4. **Simulation.** In `Simulation.step`, handle `copied(d)` in the outcome `switch`
     by calling the helper with `self.rng.random()` and `config.copy_error_rate`. The
     copy trial therefore draws before the same step's cosmic trial.

  In/Out:

  | Item | Inputs | Output / effect |
  | --- | --- | --- |
  | `ExecResult.copied` | none (variant, payload `u16`) | normalized destination of a successful `mov_iab` |
  | `mov_iab` | existing args | `copied(d)` on success; `error_condition` on denied write or self-copy |
  | copy-error helper | `memory: []Instruction`, `address: u16`, `std.Random`, `rate: u32`, `bit_flip_fraction: f32` | `bool` hit; changes at most `memory[address]` |
  | `Simulation.step` | `*Self` | signature unchanged; one copy trial per successful copy |

  Test:
  - CPU: a successful copy returns `copied` with the normalized destination, including
    when `ax` is beyond the soup length.
  - CPU: denied copies and self-copies set `fl`, return `error_condition`, and do not
    increment the copy counter. `ax` and `bx` are unchanged in every case.
  - Helper: rate 0 draws nothing and changes nothing; rate 1 always hits and changes only
    the given address.
  - Simulation with `copy_error_rate = 1`: after a copy step, only the destination cell
    can differ from the source; the source cell is unchanged.
  - A faulting copy draws no copy trial (compare the generator with a copy of it that
    performed only the cosmic trial).
  - With `copy_error_rate = 0`, ancestor replication is unchanged.
  - Same seed gives the same soup, and `run(A + B)` equals `run(A)` then `run(B)`, with
    copy errors enabled.

  Done when: production runs produce copy mutations, and `cpu.zig` has no simulation
  import and draws no randomness.

- [x] **M5. Execution flaws (initial set).** Goal: some arithmetic and bit instructions
  occasionally produce a result that is off by one.

  A "deviation" is −1, 0, or +1. The flaw interval is
  `max(1, ceil(copy_error_rate * flaw_rate))`, or 0 (disabled) when either input is 0.
  Compute it once at compile time as a `u32`.

  Unlike copy errors, a flaw changes what an instruction computes, so it cannot be
  applied after the CPU returns. This is the one place the CPU receives an injected
  dependency: effects that happen after an instruction are reported out through
  `ExecResult` (M4), and effects that change its result are passed in. The CPU still
  never holds the generator; it only asks the flaw source for a deviation.

  Do:
  1. Add `flaw_source: anytype` to `CPU.step` and `CPU.execute`, like `soup` and
     `creature`. It provides one operation that returns a deviation.
  2. In the simulation, implement the flaw source with the simulation's `rng`. If the
     interval is 0, it returns 0 without drawing. Otherwise it runs one trial (hit when
     a uniform draw in `0..interval-1` is 0); on a hit, it returns −1 or +1 with equal
     probability, and on a miss it returns 0. These draws happen during the CPU step,
     before the same step's copy and cosmic trials.
  3. In CPU tests, add a flaw source that always returns 0 and use it in `run_opcode`
     and the other helpers. Add a test source that counts calls and returns a fixed
     deviation; handler tests use it to force −1, 0, or +1.
  4. In `execute`, pass `flaw_source` itself to the handlers of the instructions below;
     `execute` never asks for a deviation. Each handler asks the source once for each
     value it flaws, at the point where it computes that value. This keeps one pattern
     for M7, where one instruction can have several checks, and the handler decides how
     many draws it needs. Handlers stay deterministic under a fixed test source. Handlers
     not listed do not take a flaw source. These rules were checked against Tierra's
     implementation:

     | Instruction | Effect with deviation `dev` |
     | --- | --- |
     | `sub_ab`, `sub_ac`, `inc_a`, `inc_b`, `inc_c`, `dec_c` | normal result, then wrapping-add `dev` |
     | `or1` | `cx` XOR `(1 + dev)`: flips nothing, bit 0, or bit 1 |
     | `shl` | shift `cx` left by `1 + dev`: 0, 1, or 2 places |

     All other instructions get flaw checks later, in M7.

  In/Out:

  | Item | Inputs | Output / effect |
  | --- | --- | --- |
  | `CPU.step` / `execute` | existing args plus `flaw_source: anytype` | `ExecResult`, unchanged meaning |
  | flaw source | none (simulation version uses its `rng`) | deviation (−1, 0, or +1; for example an `i2`) |
  | flaw interval | `copy_error_rate`, `flaw_rate` (compile time) | `u32`; 0 means disabled |
  | listed handlers | existing args plus `flaw_source: anytype` | same `ExecResult` and IP movement as before; asks the source for a deviation once |

  Test:
  - Each listed instruction with a fixed-deviation source of −1, 0, and +1, including
    wrapping at 0 and 65535.
  - IP and `fl` behave exactly as for the unflawed instruction.
  - Each listed instruction asks the flaw source exactly once per execution (use a
    counting source).
  - Instructions not in the table never call the flaw source (use a counting source).
  - With an interval of 0, a full step draws nothing for flaws.

  Done when: checkpoint 4A runs headless with all three production rates active.

Learning checkpoint: explain why `mutation.zig` takes a `std.Random` rather than owning
the simulation, and why the simulation stores its generator and calls `.random()` at
each draw instead of storing a `std.Random` value. Explain why enabling copy errors
changes where later cosmic rays land, even with the same seed. Explain why copy errors
are reported out through `ExecResult` while flaws are passed into the CPU.

#### Birth Checks (`src/sim/simulation.zig`)

- [x] **B1. Minimum birth checks.** Goal: reject daughters that are too small or mostly uncopied. Without this, a creature can divide without copying anything, and the genebank would record each junk daughter as a new genotype.

  The paper does not describe these checks; they come from Tierra's implementation. They are not mutations and draw no randomness.

  | Setting | Type | Production value | Meaning |
  | --- | --- | --- | --- |
  | `min_creature_size` | `u16` | 12 | Smallest daughter `mal` may allocate; 0 disables |
  | `min_copied_fraction` | `f32` | 0.5 | Part of the daughter that must be copied before `divide`; 0 disables |

  Tierra uses 12 for the size, and between 0.3 and 0.7 for the fraction depending on the
  configuration. Use 0.5 because the paper's Appendix E creature allocates 72 cells and
  copies only 36, and a higher value would reject it.

  Do:
  1. Add both settings to the configuration. Reject a `min_copied_fraction` that is not
     finite or not in `[0, 1]`, and a `min_creature_size` larger than the soup. Both test
     configurations use 0, so existing tests with tiny daughters still pass.
  2. In `mal_request`, reject a size below `min_creature_size` the same way as a size of 0.
     Inoculation is not checked.
  3. Add `daughter_copies: u16 = 0` to `Creature`. In the `copied(d)` branch, add 1
     (saturating) when `d` is inside `daughter_alloc`. Copies into the mother's own memory
     do not count. Reset it to 0 after a successful allocation and a successful division.
  4. In `divide`, reject the division when too little was copied:

     ```text
     required = floor(daughter_alloc.len * min_copied_fraction)
     if daughter_copies < required: reject, like the other failed checks
     ```

     Do this after the allocation is validated and before a slot is popped from
     `free_slots`. Rejecting after the pop would lose the slot.

  A rejected division keeps the daughter and her count, so the mother can copy more and try again. She cannot request another daughter meanwhile. If she never copies enough, her errors move her up the reaper queue.

  Copying to the same cell twice counts twice, as in Tierra. Tierra also requires the
  distance between the first and last copied cells to be at least 12; Zierra leaves that out so it does not have to track the copied range.

  In/Out:

  | Item | Inputs | Output / effect |
  | --- | --- | --- |
  | `min_creature_size`, `min_copied_fraction` | none (config constants) | read by `mal_request` and `divide` |
  | `Creature.daughter_copies` | none (field, `u16`) | successful copies into the current daughter |
  | `copied(d)` branch in `Simulation.step` | destination address of a successful copy | may increment `daughter_copies`; the copy-error trial is unchanged |
  | `mal_request`, `divide` | existing args | signatures unchanged; more requests are rejected |

  Test (with a test configuration that enables both checks):
  - `mal` one cell below the minimum fails and changes only `fl`, errors, and reaper
    position; exactly the minimum succeeds.
  - `divide` with one copy too few fails the same way and loses no slot or identity. After
    one more copy into the daughter, it succeeds.
  - Copies into the mother's own memory and denied copies do not count.
  - The count is 0 after a successful allocation and a successful division, and a rejected
    `mal` or `divide` leaves it unchanged.
  - A 72-cell daughter with 36 copies is accepted at a fraction of 0.5.
  - With both settings at their production values, the two-generation ancestor test still
    passes. With both at 0, behavior is unchanged.

  Done when: `zig build test` passes and `zig build run` completes with the production
  values.

#### Genebank and Statistics (`src/sim/genebank.zig`)

The genebank is a catalogue of every distinct genome that has been born. At each birth it
answers "have I seen this exact instruction sequence before?" and returns a name such as
`0080aaa`. It also counts how many creatures of each genotype are alive.

Rules that apply to every step:

- **Genome.** A creature's genome is its whole mother allocation, as in the paper, where a
  creature's size is the size of its allocated block.
- **Birth genotype is historical identity.** Later cosmic changes to living code do not
  reclassify a creature. Its death is counted against the genotype it was born with.
- **Parents.** The same genotype can arise from different parents. The genebank records
  only the first one; actual organism parentage belongs in lineage events.
- **Naming.** Every birth genotype is named immediately. This is a Zierra simplification:
  the paper names a genotype only after it replicates twice, with at least one identical
  offspring.
- **Ownership.** Genomes outlive creatures and can accumulate beyond the fixed pool's
  capacity, so the genebank uses a host allocator and owns a copy of each genome. The
  caller owns the `Genebank` and lends a pointer (`*Genebank`) to `Simulation`, so
  `Simulation` itself manages no host allocations and needs no `deinit`.
- **Errors.** Running out of memory or labels is a host error that stops the run, not a
  VM fault. It never sets `fl` or increments a creature's errors.
- **Boundaries.** `genebank.zig` takes instruction slices and plain values. It does not
  import the simulation, so its tests need no soup. It draws no randomness.

Data structures:

| Type | Fields | Purpose |
| --- | --- | --- |
| `GenotypeId` (exists in `creature.zig`) | `size`, `code` | The name: `0080aaa` |
| `Genotype` | `id`, owned `genome`, `parent: ?GenotypeId`, `origin_time`, `live_count`, `births`, `replications`, `breeds_true`, `first_replication: ?ReplicationMetrics` | One permanent record per distinct genome |
| `ReplicationMetrics` | `instructions`, `errors`, `copies` | What the first replication cost (the paper's "metabolic" data) |
| `CensusEntry` | `id`, `live_count` | One row of a population report |
| `Genebank` | allocator, plus the three collections below | Owns all records |

`Genebank` needs to find a record in two ways, by content and by name:

```text
genotypes:                 growable list of Genotype, in order of first appearance
genome_to_genotype_idx:    map from genome content -> index into genotypes
size_to_genotype_idx_list: map from size -> list of indexes into genotypes, in label order
```

The position in a size class's list is the label number, so the list gives both the next
free label (its length) and lookup by name. Store indexes rather than pointers: growing
`genotypes` can move every record. `genome_to_genotype_idx` keys can borrow each record's
`genome` slice, because that is a separate allocation that does not move when `genotypes`
grows.

How the pieces connect:

```text
inoculate / divide --> record_birth(genome, parent, time) --> GenotypeId, stored in creature
divide             --> record_replication(mother, daughter, metrics)
kill               --> record_death(creature's birth genotype)
reports            --> census() / get(id)
```

- [x] **G1. Genotype labels.** Goal: convert between a label number and its three-letter
  code, and put names in order. These are pure functions with no allocation.

  Do:
  1. Treat the code as a three-digit base-26 number, where `a` is 0 and the last letter
     is the ones digit. There are `26^3 = 17,576` labels per size class.
  2. Order `GenotypeId`s by numeric size, then by code. Do not sort the formatted text:
     `{d:0>4}` pads to four digits, so sizes of 10,000 and up would sort incorrectly.

  In/Out:

  | Item | Inputs | Output / effect |
  | --- | --- | --- |
  | `code_from_number` | label number | three-letter code, or null past `zzz` |
  | `number_from_code` | three-letter code | label number |
  | `genotype_id_less_than` | two `GenotypeId`s | true if the first sorts before the second |

  Test:
  - 0, 1, 25, 26, and 17,575 give `aaa`, `aab`, `aaz`, `aba`, and `zzz`; 17,576 gives null.
  - Every valid number survives a round trip.
  - `0079zzz` sorts before `0080aaa`, and size 9,999 before size 10,000.

  Done when: the label tests pass. Import `genebank.zig` in the `src/root.zig` test block,
  or its tests will not run.

- [x] **G2. The genebank and births.** Goal: store genomes, deduplicate them by content,
  and name new ones. Nothing calls the genebank yet.

  Do:
  1. Add the types above. `deinit` frees every genome, every size class's list, and the
     collections themselves.
  2. Implement `record_birth`:

     ```text
     index = genome_to_genotype_idx lookup of genome
     if not found:
         label = length of this size's list, as a code    # error if past zzz
         reserve space for one more entry in all three collections
         copy the genome                                  # last step that can fail
         add the record and index it; live_count = births = 0
     record.live_count += 1
     record.births += 1
     return record.id
     ```

     Finish every step that can fail before changing anything visible. After a failure,
     the genebank must give the same answers as before the call, and leak nothing.

  For `genome_to_genotype_idx`, `Instruction` is an `enum(u8)`, so `std.mem.sliceAsBytes`
  can view a genome as bytes and a string-keyed map can hash it. That map compares content
  after a hash match, so two genomes with the same hash stay distinct. `AutoHashMap` rejects
  slice keys; read the error message in `reference/std/hash_map.zig` to see why.

  In/Out:

  | Item | Inputs | Output / effect |
  | --- | --- | --- |
  | `init` | host allocator | an empty `Genebank` |
  | `deinit` | the genebank | frees everything it owns |
  | `record_birth` | non-empty genome slice (borrowed for the call), `parent: ?GenotypeId`, birth time | `GenotypeId`, or `OutOfMemory` / `GenotypeLabelsExhausted`; adds a record if the genome is new and counts one birth |
  | `get` | `GenotypeId` | read-only `Genotype` pointer, or null if unknown; valid only until the next `record_birth` |

  Test (with `std.testing.allocator`, which reports leaks):
  - The same genome twice gives the same ID, one record, and a count of 2.
  - Different genomes of equal size get `aaa` then `aab`. A different size starts again
    at `aaa`.
  - Changing the caller's buffer after `record_birth` does not change the stored genome.
  - A second birth from a different parent keeps the first parent and origin time.
  - Earlier records are still found correctly after enough births to grow the collections.
  - After 17,576 genomes of one size, a new genome of that size fails and changes nothing.
    A known genome of that size, and a new genome of another size, still succeed.
  - `std.testing.checkAllAllocationFailures` passes for a short sequence of births.

  Done when: all of this passes without creating a `Simulation`.

- [x] **G3. Deaths, replications, and census.** Goal: complete the genebank's bookkeeping.

  Do:
  1. `record_death` saturating-decrements `live_count` (clamping at 0). The record stays
     after the count reaches 0, so a genotype that reappears keeps its name.
  2. `record_replication` increments the mother genotype's `replications`. If
     `first_replication` is null, store the metrics; otherwise leave it alone.
  3. Set `breeds_true` when an offspring's genome equals the mother's stored birth genome.
     Because births are deduplicated, comparing the two IDs is enough. Once true, it
     stays true.
  4. `census` lists genotypes with living creatures, sorted with `genotype_id_less_than`. Map
     iteration order is not a deterministic report order.

  An unknown ID is a bug in the caller. Assert it instead of returning an error, so
  `kill` and `divide` gain no new failure after they start changing state. A death when
  `live_count` is already 0 saturates at 0.

  In/Out:

  | Item | Inputs | Output / effect |
  | --- | --- | --- |
  | `record_death` | birth `GenotypeId` | none; `live_count` falls by 1, saturating at 0 |
  | `record_replication` | mother's `GenotypeId`, daughter's `GenotypeId`, `ReplicationMetrics` | none; updates the mother's record only |
  | `census` | an allocator | sorted list of `CensusEntry` that the caller frees, or `OutOfMemory` |

  Test:
  - Birth, death, then rebirth of one genome: same name, `live_count` 1, `births` 2.
  - The second replication does not replace the first one's metrics.
  - A mutated daughter does not set `breeds_true`; an identical one does, and a later
    mutated daughter does not clear it.
  - The census omits extinct genotypes and is sorted when births arrive out of order.

  Done when: a hand-written sequence of births, replications, and deaths gives the
  expected census.

- [ ] **G4. Connect it to the simulation.** Goal: every living creature has a birth
  genotype, and the census always matches the population.

  Do:
  1. Add a `genebank: *Genebank` field to `Simulation`, and have `init` accept an
     already-initialized `*Genebank` instead of a host allocator. The caller owns the
     genebank's lifetime (keeping it at a stable address and calling `genebank.deinit()`),
     so `Simulation` itself needs no `deinit`. Export `Genebank` from `src/root.zig`.
     In `main`, initialize a `Genebank` using `init.gpa` (with `defer genebank.deinit()`)
     and pass `&genebank` to `simulation.init`. Update the existing tests to initialize a
     `Genebank` with `std.testing.allocator`, defer its `deinit`, and pass `&genebank` to
     `init`.
  2. Add `birth_genotype: GenotypeId` to `Creature`. Keep it separate from
     `parent_genotype`, which is the mother's `birth_genotype`, or null when inoculated.
  3. Add the two genebank errors to `SimulationError`. `divide` now returns
     `SimulationError!void`, and `step` passes the error on with `try`. Rejected divisions
     are still VM faults and return normally.
  4. In `divide`, call the genebank between the last check and the first change:

     ```text
     run all existing checks, including "is a slot free?"    # without popping it
     metrics  = mother's instructions_executed, errors, daughter_copies
     genotype = try record_birth(daughter's cells, mother.birth_genotype, time)
     pop the slot, create the daughter, and transfer ownership, as now
     record_replication(mother.birth_genotype, genotype, metrics)
     ```

     Today the slot is popped as part of its check. Separate the two, or a genebank
     failure loses the slot. Read `daughter_copies` before `divide` resets it.
  5. In `inoculate`, check that the target cells are free before calling `record_birth`.
     Otherwise a failed inoculation uses up a label, or a genebank failure leaves code
     written in the soup.
  6. In `kill`, call `record_death` after all validation and before clearing the slot.
  7. At the end of `main`, print the census.

  The daughter's genome is contiguous because allocations never wrap, so a slice of
  `soup.memory` can be passed directly. Division runs before the same step's cosmic trial,
  so that cosmic ray cannot affect the recorded genome.

  If a host error stops a division, the mother keeps her daughter, and no slot, identity,
  or ownership changes. The `divide` instruction itself has already executed, so the state
  is safe to inspect (and the caller can still `deinit` the genebank cleanly), but
  continuing the run is not supported.

  In/Out:

  | Item | Inputs | Output / effect |
  | --- | --- | --- |
  | `Simulation.init` | simulation storage, initialized `*Genebank` | as now, plus stores the borrowed genebank pointer |
  | `inoculate` | unchanged | unchanged, plus the genebank errors; sets `birth_genotype` |
  | `divide` | unchanged | `SimulationError!void`; sets the daughter's `birth_genotype` and `parent_genotype` |
  | `kill` | unchanged | unchanged; also counts the death |

  Test:
  - After each step of a run with births and reaping, the census total equals the number
    of living creatures, and each entry equals the number of creatures holding that ID.
  - With mutations off, two ancestor generations are all `0080aaa`, it breeds true, and
    its first replication copied 80 cells. The inoculated creature has a null parent; its
    daughters have `0080aaa`.
  - Changing one daughter cell before `divide` gives `0080aab` with parent `0080aaa`.
  - Changing a living creature's code does not change its genotype, and its death is
    counted against its birth genotype.
  - A new creature in a reused slot has its own genotype.
  - Rejected divisions and inoculations leave the genebank unchanged.
  - An allocation failure during `divide` or `inoculate` returns `OutOfMemory`, records no
    VM error, and loses no slot or identity.
  - Split and uninterrupted runs produce the same census, and the genebank does not change
    the soup or generator compared with a run before this step.

  Done when: `zig build test` passes without leaks, and `zig build run` prints a sorted
  census.

Left for later steps: the per-interval averages used by the final rate model (M6),
per-birth history (Lineage), and size histograms and periodic reports (Phase 5). The paper
also measures each genotype's second replication and its environment at the time of origin.
Zierra records only the first replication; the environment is the fixed configuration,
which the run metadata stores.

Learning checkpoint: explain why `genome_to_genotype_idx` can borrow the genome slices but
must not hold pointers into `genotypes`, and why `record_birth` must be the last step of
`divide` that can fail.

Useful Ziglings:
[029_errdefer](../ziglings/exercises/029_errdefer.zig) (cleanup after a failure),
[045_optionals](../ziglings/exercises/045_optionals.zig) (no parent, no replication yet),
[052_slices](../ziglings/exercises/052_slices.zig) (borrowing a genome), and
[096_memory_allocation](../ziglings/exercises/096_memory_allocation.zig) (owning a copy).

#### Lineage (`src/persistence/lineage.zig`)

- [ ] Write synchronous buffered JSONL under the configured output directory and run ID.
  Record initial birth, later parent/child births, first successful replication, and
  reaper deaths. Use `organism_id` for organism identity, alongside genotype IDs,
  global instruction time, and an increasing event sequence.
- [ ] Capture event data while the relevant creature is live, before death releases
  its slot. Preserve lifecycle order for events sharing an instruction time.
  VM faults continue to affect the reaper; they do not introduce a new death policy.
- [ ] Write run metadata with the active configuration, RNG algorithm/seed derivation,
  Zig version, and output format version. Propagate write/flush errors and clean up
  resources on both normal shutdown and failure.
- [ ] Honor `lineage_enabled`: disabling tracing opens no lineage file and changes
  neither simulation randomness nor genebank/census behavior.

#### Mutation Parity (Checkpoint 4B)

Do this last in Phase 4: the rate model consumes genebank statistics, and lineage
output makes its effect observable.

- [ ] **M6. Generation-relative rates.** Replace 4A's independent trials with the
  countdowns and generation-relative rates described in
  [Mutation Units and Reproducibility](#mutation-units-and-reproducibility). Add the
  `generations_per_cosmic`, `generations_per_copy_error`, and `generations_per_flaw`
  settings (0 disables). Track the three statistics, compute the startup estimates once
  after inoculation, then recalculate at the end of every 1,000,000-instruction
  interval. Keep the 4A model selectable through configuration so existing forced tests
  remain valid.

- [ ] **M7. Flaw audit.** Add flaw checks to the remaining instructions. Pass
  `flaw_source` to each of these handlers, as in M5. Each check asks the source once and
  adds its deviation `dev` to one value. Wrap the result like other register
  arithmetic, and run every bounds, ownership, and privilege check on the flawed value.
  An instruction with several checks asks once per check, in the order listed.

  | Instruction | Checks, in order |
  | --- | --- |
  | `zero` | `cx = 0 + dev` |
  | `mov_cd`, `mov_ab` | Two: one when the source is read, one when the destination is written, so `dx = cx + dev1 + dev2` (likewise `bx` from `ax`) |
  | `push_ax` … `push_dx` | Two: one when the register is read, one when the value is pushed, so the stack gets `register + dev1 + dev2` |
  | `pop_ax` … `pop_dx` | The register gets `top + dev` |
  | `ret` | The IP gets `top + dev`, normalized to the soup |
  | `jmp`, `jmpb`, `adr`, `adrb`, `adrf` | One, only when the search finds a match: the match's start moves by `dev`, so the resulting address (the cell after the matched template) is off by one. A failed search asks nothing. `adr*` still stores the unflawed template length in `cx` |
  | `jmp`, `jmpb` with an empty operand | The target is `bx + dev` |
  | `call` | First the same match check as `jmp`, then one more when pushing: the return address pushed is `return_address + dev`. With an empty operand, only the push check |
  | `if_cz` | The test is whether `cx + dev == 0`; `cx` is unchanged |
  | `mov_iab` | Two, before normalization and the ownership and self-copy checks: the destination is `ax + dev1`, then the source is `bx + dev2`. `ax` and `bx` are unchanged |
  | `mal` | Validate the requested size `cx` as now, then request `cx + dev` cells. A flawed size of 0 fails like any invalid request |
  | `nop_0`, `nop_1`, `divide` | None |

  This list was checked against Tierra's implementation. That implementation also
  sometimes flaws which register an instruction reads or writes, so it can act on a
  neighboring register. The paper describes flaws only as results off by plus or minus
  one, so Zierra leaves register-selection flaws out.

Exit criterion: forced tests cover each mutation type in this plan and a repeatable
headless run reports consistent genotypes, census, and ordered lineage. Tests must
not require evolution to produce a particular population shape.

Learning checkpoint: distinguish slot identity, organism identity, and birth genotype;
explain why the genebank owns instructions instead of borrowing mutable soup memory.

Useful Ziglings:
[055_unions](../ziglings/exercises/055_unions.zig),
[096_memory_allocation](../ziglings/exercises/096_memory_allocation.zig),
[097_bit_manipulation](../ziglings/exercises/097_bit_manipulation.zig),
[099_formatting](../ziglings/exercises/099_formatting.zig), and
[106_files](../ziglings/exercises/106_files.zig).

### Phase 5: Summaries and Checkpoints

Goal: observe Phase 4 runs and resume them deterministically. Summary snapshots describe
a run; resumable checkpoints preserve its execution state. Both modules below are planned.

#### Periodic Summaries (`src/persistence/snapshot.zig`)

- [ ] Capture summaries every `config.snapshot_interval` global instructions, after
  outcome handling, cosmic mutation, and any slice-boundary reaping. Zero disables.
  Schedule from global time so splitting a run budget does not change capture boundaries.
- [ ] Report time, population, occupied/free memory, birth-genotype census, and size
  histogram in deterministic order. Refer to the run metadata introduced in Phase 4.
- [ ] Write synchronously with buffering. Keep observation read-only and independent
  of RNG; make any retained data's allocation and cleanup lifetime explicit.
  Surface output failures and flush on shutdown.

Verify exact boundaries, disabled summaries, census agreement, split-run equivalence,
and error cleanup before adding resumable state.

#### Save/Load (`src/persistence/state.zig`)

- [ ] Define a versioned data-only format with configuration compatibility information.
  Capture at completed instruction boundaries, including boundaries partway through
  a creature's slice.
- [ ] Preserve all soup instructions, including unowned code;
  ownership; live creature slots, CPU state, allocations, identities, counters
  (including `daughter_copies`), and birth metadata. Only initialized stack entries are
  data.
- [ ] Preserve slicer order/current position and `slice_remaining`, reaper order,
  exact `free_slots.items` order, next organism identity, the simulation RNG state and
  rate/countdown state, genebank/statistics, and event/observation sequencing state.
- [ ] Load into final storage and rebuild queue links, buffer references, genebank
  pointer, and lookup structures. Validate opcode values, ranges, owners, identities, queue membership,
  stack bounds, and configuration compatibility before exposing the instance.
  Release partially constructed state on failure.
- [ ] Write through a temporary file and replace the checkpoint after successful
  write/flush. Resume into a new output run whose metadata identifies the checkpoint.

Do not serialize raw struct memory, pointers, intrusive nodes, allocator internals,
or file handles. A seed alone cannot restore the generator's current state.

Exit criterion: run A+B uninterrupted and compare its logical state with run A,
save/load, then B, including a partial slice and enabled mutations. Compare soup,
ownership, creature/queue state, free-slot order, identities, genebank, counters, and
RNG state. Reject truncated files, invalid state, unsupported versions, and incompatible
configurations without exposing a partial load.

Learning checkpoint: explain why a population count or original seed cannot resume a run.

Useful Ziglings:
[029_errdefer](../ziglings/exercises/029_errdefer.zig),
[096_memory_allocation](../ziglings/exercises/096_memory_allocation.zig),
[106_files](../ziglings/exercises/106_files.zig), and
[107_files2](../ziglings/exercises/107_files2.zig).

### Phase 6: Visualization

Goal: display Phase 4 statistics and live soup state while preserving the headless run.
Display modules and notcurses integration are planned additions.

- [ ] Wire `display_enabled` into build/import decisions for display artifacts, using
  Zig 0.16.0's C interop and linking APIs. Headless builds and core tests must work
  without notcurses. Document its system dependency when adding it.
- [ ] Start with a soup map and basic statistics, then add creature inspection and a
  size histogram. Render read-only state at a throttled rate between completed
  instructions/batches on the simulation thread.
- [ ] Add quit, pause/resume, selection, and single-step input. Single-step completes
  one `Simulation.step`, including its lifecycle and reaping work. Pausing must not
  advance simulation counters or RNG.
- [ ] Handle resizing and extinction; validate selections against both `slot_id` and
  `organism_id` when slots are recycled. Clean up terminal resources on all exit paths.
- [ ] Add `zig build test-display` when display-specific checks exist. Keep view-mapping
  tests independent of terminal initialization; exercise terminal lifecycle in a
  suitable terminal or PTY.

Exit criterion: inspect and control a running simulation, then verify that display
enabled/disabled gives identical logical simulation state for a fixed instruction budget.

Learning checkpoint: explain why observing state must not change execution or randomness.

Useful Ziglings:
[093_hello_c](../ziglings/exercises/093_hello_c.zig),
[094_c_math](../ziglings/exercises/094_c_math.zig),
[045_optionals](../ziglings/exercises/045_optionals.zig), and
[027_defer](../ziglings/exercises/027_defer.zig).

### Phase 7: CLI and Performance

Goal: make the completed simulation convenient to run and optimize measured bottlenecks.

#### CLI (`src/main.zig`)

Extend existing configuration printing and the basic ancestor execution path from
Phase 3 with controls for the features introduced in Phases 4–6.

- [ ] Parse instruction budgets, output directory/run ID, checkpoint save/load, and
  headless execution where display support is compiled in. Reject invalid arguments
  and protect existing run output from accidental overwriting.
- [ ] Keep shape, mutation settings, seed, and compiled features in `src/config.zon`.
  Record effective runtime options alongside that configuration in run metadata.
- [ ] Report budget completion, extinction, global instruction-limit exhaustion,
  and persistence failures clearly. Preserve output flushing and terminal cleanup.

Exit criterion: start a bounded experiment and resume a checkpoint through the CLI,
with useful diagnostics for invalid arguments and output failures.

#### Performance

Profile instruction dispatch, allocation scans, queue operations, and rendering after
replication and checkpoint-replay tests pass. Benchmark headless runs with output
disabled to separate simulation cost from I/O. Optimize one measured bottleneck at
a time, preserving stable storage and deterministic behavior with fixed-seed comparisons.

---

## Planned File Layout

Core paths below exist. Entries marked planned are future additions.
Split display files only as their views are introduced.

```text
src/
    config.zon
    config.zig                # validated production configuration exports
    main.zig
    root.zig                  # public API and core test reachability
    core/
        instruction.zig
        soup.zig
        cpu.zig
        template.zig
        creature.zig
    sim/
        simulation.zig
        scheduler.zig
        ancestor.zig
        mutation.zig          # Phase 4: cosmic rays, copy errors, flaws (M1–M5)
        genebank.zig          # planned, Phase 4
    persistence/              # planned, Phases 4–5
        lineage.zig
        snapshot.zig
        state.zig
    display/                  # planned, Phase 6: notcurses integration and views
output/<run_id>/              # planned default run directory
    metadata.json
    lineage.jsonl
    snapshots/                # observational summaries
    checkpoints/
plan/PLAN.md
reference/                   # read-only documentation
ziglings/                    # concept exercises
```

When runtime output is introduced, add its default directory to `.gitignore`;
the current ignore file does not include it.

## Testing Strategy

Tests should demonstrate a rule or reveal a boundary failure. Start with small,
hand-checkable soups and deterministic CPU states; avoid tests that simply mirror
the implementation.

1. Keep the existing CPU/template, soup, scheduler, and lifecycle tests, including
   soup boundary checks, ancestor replication, counter saturation, and exact/split run
   budgets. Every Phase 4 step must leave them passing with mutation rates set to 0.
2. Add deterministic mutation, genebank, and ordered-lineage checks with Phase 4,
   then summary/checkpoint checks with Phase 5. Use `std.testing.allocator` for
   allocation-bearing tests and exercise host failure cleanup.
3. Add display compilation/linking and pure view-mapping checks in Phase 6, with
   terminal lifecycle tests in an appropriate terminal or PTY.

`zig build test` already includes core unit and lifecycle integration tests through
`src/root.zig`. `zig test src/root.zig` runs the library-root graph directly. Import
new modules into the appropriate test roots as they are introduced: Zig does not
discover every source file's tests automatically. Keep external display dependencies
out of the core test graph. `zig build test-display` is planned for Phase 6;
there is no current `test-integration` step.

Do not assert that evolution must produce a particular population shape or that every
daughter must differ. Mutations are stochastic, and a bit flip can later be reversed.
Use forced decisions for specific mutation rules, fixed seeds for repeatable integration
runs, and structural invariants for larger runs.

## Key Design Decisions

| Decision | Current implementation or planned direction | Why |
| --- | --- | --- |
| Instruction storage | `[size]Instruction`, with 32 `enum(u8)` values | Direct execution and valid opcodes without a decoding layer |
| Addressing | Circular CPU access, linear allocations, `u16` addresses | Explicit bounds without split allocation handles |
| Register arithmetic | Defined 16-bit wrapping, separate from address normalization | Mutated programs cannot rely on host overflow behavior |
| Config | `src/config.zig` validates ZON and exports typed constants | One production source of truth; factories also accept small test configs |
| Creature storage | Fixed optional pool and inline-buffer-backed free-slot list | Stable addresses and no per-birth host allocation |
| Simulation initialization | Initialize caller-provided final storage in place, then inoculate separately | Explicit storage ownership; internal pointers remain valid |
| Identity | Reusable `slot_id: u16` plus persistent `organism_id: u64` | Fast ownership checks and unambiguous lineage |
| Queues | Separate intrusive slicer/reaper nodes | Constant-time linking with explicit lifetime rules |
| RNG | One `Xoshiro256` field in `Simulation`, seeded with `rng_seed`; fills the soup, then supplies all mutation draws (M2) | Reproducible, with one state to save (Tierra's implementation also uses a single generator); classes share a sequence, so tests compare runs rather than fixed outputs |
| Genebank | Caller-owned, borrowed by `Simulation` via `*Genebank`; owns instruction sequences and birth-genotype identity | Stable history despite soup changes and slot reuse, while keeping `Simulation` free of host allocations |
| Persistence (planned) | Synchronous buffered output; data-only versioned checkpoints | Explicit ownership, error handling, and deterministic continuation |
| Display (planned) | Optional C integration, read-only views on the simulation thread | Headless core remains usable without notcurses |
| Mutation/CPU boundary (planned) | Copy errors via an `ExecResult.copied` outcome handled by the simulation; flaws via a `flaw_source` passed into the CPU | Keeps the CPU pure and all after-instruction randomness in `Simulation.step`; only flaws, which change a result mid-instruction, need injection |
| Error handling | `ExecResult` for VM outcomes; error unions for direct lifecycle calls and future host failures | Keep simulated faults distinct from infrastructure errors |
