# Zierra project

The goal of this project is to teach the user Zig through implementing the classic computer simulation Tierra.

The version of Zig being used is `0.16.0`.

IMPORTANT: Do not give a full implementation of anything unless explicitly asked. The goal of this project is _learning_ not implementing everything as fast as possible. When asked a specific question about how something should work, give pseudo code _not functioning Zig code_.

IMPORTANT: If editing, directly patch files and get user approval for edits.

When writing unit tests, write based on how the functionality _should_ work. Not how it is currently implemented. Leave failing unit tests to be updated by the user.

When possible, point to an exercise in ./ziglings that will help with implementing a particular step. 

## Reference material

For a paper in LaTex format outlining the full Tierra simulation, see ./reference/tierra_paper.tex

When the paper is truly ambiguous, refer to the implementation here: ./reference/Tierra/ 

IMPORTANT: this is not a 1-1 rewrite of the reference implementation. Best Zig practices should always be followed.

For the full Zig language reference, see ./reference/langref.html.in

For the full standard library of Zig, see the subdirectories of ./reference/std

Use this for documentation purposes and understanding tooling we can use to accomplish the implementation.

Be sure to reference the plan in plan/PLAN.md when appropriate.

IMPORTANT: Do not make any changes to the reference/ directory.
