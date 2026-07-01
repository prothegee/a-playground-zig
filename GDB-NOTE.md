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
| `break myFunction`             | the start of a function (plain name)        |
| `break 'myprog.myFunction'`    | a function named inside a struct or file    |

Note on names: zig puts functions under their file or struct, so the full name
looks like `myprog.Worker.step`. When a plain name is not found, wrap the full
name in single quotes. Using line numbers avoids this completely.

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

## 8. Real projects: src/, libraries, and other folders

In a normal `zig build` project the code sits in `src/` and often uses libraries
from other folders or packages. Can you do `break file.zig:123` like in C or C++?
Yes, but it depends on one thing: is that file a module root or a secondary file.

- Module root file: the one file each module points at. Your `src/main.zig`, and
  each library's main file (for example `lib/greet/greet.zig`). These always
  carry line numbers, in any folder. `break main.zig:9` and `break greet.zig:5`
  work out of the box, exactly the C or C++ habit.
- Secondary file: a file pulled into a module with `@import("util.zig")`, so
  `src/util.zig` is part of the exe module, not its own module. With the normal
  build these carry no line numbers, so `break src/util.zig:6` fails with
  "No compiled code for line 6".

So a separate library gets full line breaks even in a normal build. Only the
extra files imported inside a module lose their line numbers.

Two ways to break inside a secondary file:

1. Stop at a function by name (works with the normal build). The name is the file
   plus the function:
   ```
   break 'util.sumTo'
   ```
   Find the exact name with `info functions sumTo`. You can read inputs there,
   but cannot line-step the body.

2. Turn on the LLVM backend to get line numbers for every file, then break by
   line just like C or C++. With `zig build`, set it on the executable in
   build.zig:
   ```
   exe.use_llvm = true;
   ```
   (some projects expose this as an option, for example `zig build -Duse-llvm=true`).
   With a single-file build instead, add `-fllvm`:
   ```
   zig build-exe myprog.zig -fllvm -femit-bin=myprog
   ```
   Now every file behaves the same:
   ```
   break src/util.zig:6
   run
   info locals
   ```
   Trade-off: the LLVM build is slower. Use it while stepping through secondary
   files, the normal build otherwise.

Handy notes:
- gdb matches files by name, so `break util.zig:6` and `break src/util.zig:6`
  both work. The folder in front is optional.
- `info sources` lists every source file gdb knows about.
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
| stop in a module/library file | `break greet.zig:5`   |
| stop in a secondary file  | `break 'util.func'`       |
| find a function name     | `info functions func`     |
| line-step secondary files | build with `-fllvm`      |
| leave                   | `quit`                     |
```
