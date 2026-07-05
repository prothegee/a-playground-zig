# Debugging a zig program with gdb

A simple, step-by-step guide to build any zig program and walk through it in gdb.
Replace `myprog` with your own file name everywhere below.

## 1. Build the program

Compile the source into a runnable file. The `-femit-bin=NAME` part just picks
the output file name.

```bash
zig build-exe myprog.zig -femit-bin=myprog
```

Result: a file called `myprog` in the current folder.

Note: do not add `-O` or `--release`. The plain build keeps the debug info that
gdb needs to show your source lines and variables.

Quick check that it runs:

```bash
./myprog
```

## 2. Start gdb

```bash
gdb ./myprog
```

You now get a `(gdb)` prompt. You type commands there.

## 3. Set breakpoints (places to pause)

A breakpoint tells gdb: "stop here so I can look around". The easy way is by
line number:

```
break myprog.zig:20
```

You can set as many as you want. Other handy forms:

| form                         | stops at                                    |
| :- | :- |
| `break myprog.zig:20`          | line 20 of that file                        |
| `break 'myprog.myFunction'`    | the start of a function (full name, quoted) |

Note on names: zig puts every function under its file or struct, so the full
name looks like `myprog.myFunction` or `myprog.Worker.step`. A bare
`break myFunction` fails with "Function myFunction not defined". Wrap the full
name in single quotes, and find the exact name with `info functions myFunction`.

Important limit of the normal build: line breakpoints only work inside `main`.
A line inside any other function (a helper, a method) reports "No compiled code
for line N". To break by line anywhere, see section 8.

## 4. Run it

```
run
```

The program starts and stops at the first breakpoint it reaches.

## 5. Move around

Common commands once you are paused:

| command | short | what it does                                        |
| :- | :- | :- |
| `next`     | `n` | run the current line, stop on the next line          |
| `step`     | `s` | like next, but go inside a function call             |
| `continue` | `c` | keep running until the next breakpoint               |
| `finish`   |     | run until the current function returns               |
| `list`     | `l` | show the source lines around where you are           |
| `bt`       |     | show the call stack (who called who)                 |

Try it: after stopping, type `next` a few times to walk line by line.

Note: with the normal build, `step` does not actually go inside your own
functions (they have no line info, so it behaves like `next`). To step into a
function, build with the LLVM backend, see section 8.

## 6. Look at values (read)

`print` (short: `p`) shows a variable.

```
print count
print self.ticks
```

Tip: right when you stop at the very first line of a function, its inputs are
not ready yet, so a value can look like nonsense. Just do `next` once, then
`print` again and it will be correct.

Reading a file-level (global) variable uses its full name in single quotes:

```
print 'myprog.some_global'
```

Extra viewing help:

| command             | what it shows                                  |
| :- | :- |
| `print/x count`       | the value in hex (`/x`), or `/d` for decimal   |
| `display count`       | auto-print `count` every time you stop         |
| `info locals`         | all local variables at once                    |
| `info args`           | the current function inputs                     |
| `whatis count`        | the type of `count`                            |

## 7. Change a value (mutable) while paused

This is the part that is easy to miss. You can overwrite a variable live, then
keep running with the new value. Use `set var` (short for `set variable`):

```
set var count = 10
```

More examples:

```
set var self.ticks = 99
set var name[0] = 'X'
set var 'myprog.some_global' = 1
```

Notes:
- `set var` (not just `set`) avoids clashing with gdb's own settings. Always
  prefer `set var NAME = VALUE`.
- A shorter form is an assignment inside `print`, which also shows the result:
  ```
  print count = 10
  ```
- After changing, read it back to confirm:
  ```
  print count
  ```
- The change lives only in this run. It does not touch your source file, so the
  next `run` starts fresh.

Why this is useful: force an `if` down the other path, skip a slow loop by
setting its counter near the end, or fake an error value to test a handler,
all without editing and rebuilding.

## 8. Real projects: breaking by line in any function

In a normal `zig build` project the code sits in `src/` and is split across many
functions and files. You will quickly hit this: `break myprog.zig:20` works if
line 20 is inside `main`, but `break myprog.zig:40` inside a helper function
fails with "No compiled code for line 40".

The reason: the default zig backend (self-hosted) writes very little line
information. In practice only `main` gets usable line numbers. Your own helper
functions, methods, and files pulled in with `@import(...)` do not, so line
breakpoints and `step` into them do not work.

Two ways to deal with it:

1. Stop at a function by name (works with the normal build). Use the full name
   in quotes:
   ```
   break 'myprog.myFunction'
   ```
   Find the exact name with `info functions myFunction`. You stop at the first
   line of the function and can read its inputs with `info args`, but you cannot
   line-step the body.

2. Build with the LLVM backend to get full line numbers everywhere, then break
   by line just like C or C++. How you turn it on depends on how you build:

   With `zig build` (a project with a build.zig): edit build.zig and set the
   `use_llvm` field on the executable, then rebuild.
   ```
   const exe = b.addExecutable(.{
       .name = "myprog",
       .root_module = exe_mod,
       .use_llvm = true,
   });
   ```
   Warning: `zig build -Duse-llvm=true` is NOT a built-in flag. Passing it errors
   with `invalid option: -Duse-llvm` unless that build.zig itself declared the
   option with `b.option(...)`. Editing the `use_llvm` field is the reliable way.

   With a single-file build (`zig build-exe`): add `-fllvm` on the command line.
   ```
   zig build-exe src/main.zig -fllvm -femit-bin=myprog
   ```

   Either way, once built with LLVM every function behaves the same. Line
   breakpoints, `step` into calls, and `info locals` all work anywhere:
   ```
   break src/util.zig:6
   run
   step
   info locals
   ```
   Trade-off: the LLVM build is slower. Use it while stepping through code, the
   normal build otherwise.

Handy notes for many files and folders:
- gdb matches files by name, so `break util.zig:6` and `break src/util.zig:6`
  both work. The folder in front is optional.
- `info sources` lists every source file gdb knows about.
- `info functions NAME` finds the full quoted name of a function.
- `list src/util.zig:1` views a file even when you cannot break inside it.
- Run gdb from the folder where you built, so it finds the sources. If you moved
  the build, point gdb at them:
  ```
  directory src
  ```
  or remap the old build path to the new one:
  ```
  set substitute-path /old/build/path /new/path
  ```

## 9. If your program handles ctrl+c (signals)

Skip this if your program does not deal with `ctrl+c`.

By default gdb keeps `ctrl+c` for itself, so it will not reach your program.
Let it through once:

```
handle SIGINT nostop pass print
```

- pass: give the `ctrl+c` to the program (the important one)
- nostop: do not pause gdb when it happens
- print: still show a small note that it happened

You can also send the signal yourself from the prompt, no second window needed:

```
signal SIGINT
```

This acts the same as pressing `ctrl+c`.

## 10. Leave gdb

```
quit
```

## Full example session

```
break myprog.zig:20
run
info locals
print count
set var count = 10
print count
continue
quit
```

## Cheat sheet

| you want to           | type                       |
| :- | :- |
| stop at a line          | `break myprog.zig:20`      |
| start the program       | `run`                      |
| next line               | `next`                     |
| go into a call          | `step`                     |
| run to next stop        | `continue`                 |
| show a value            | `print count`              |
| change a value          | `set var count = 10`       |
| auto-show a value        | `display count`           |
| all locals              | `info locals`              |
| show nearby source      | `list`                     |
| call stack              | `bt`                       |
| stop at a function (not main) | `break 'myprog.func'`  |
| find a function name     | `info functions func`     |
| line-break/step any function | LLVM build: `.use_llvm = true` in build.zig, or `-fllvm` with build-exe |
| leave                   | `quit`                     |
```
