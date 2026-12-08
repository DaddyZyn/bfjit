# bfjit

A Brainfuck JIT written in x86-64 NASM. No libc, no CRT. The Windows build is a 6 KB exe that only imports kernel32; the Linux build talks to the kernel with raw syscalls.

![mandelbrot](assets/mandelbrot.png)

## speed

`mandelbrot.bf`, best of 5 on Windows 11. The baseline is a plain switch-loop interpreter compiled with `cl /O2`, so it's a sanity check rather than a fight against other JITs.

![bench](assets/bench.png)

About 25x. Most of that comes from folding pointer moves into addressing, collapsing multiply loops, and scanning for zero cells 16 bytes at a time.
## build

Linux (`nasm` + `ld`):
```sh
make
./build/bfjit examples/mandelbrot.bf
```

Windows (`nasm` + MSVC build tools):
```bat
build.bat
build\bfjit.exe examples\mandelbrot.bf
```

Dump raw emitted x86-64 machine code with `-d`:
```sh
./build/bfjit -d prog.bf | ndisasm -b 64 -
```

## codegen

Compiles in a single pass into an anonymous RW buffer and flips it to RX (`mprotect` / `VirtualProtect`, W^X) before entry.

JIT register layout:
- `rbx`: tape pointer (64 KB zeroed tape with 4 KB guard padding on both ends)
- `r12`: `io_putc` (4 KB buffered stdout, flushes on `\n` or full buffer)
- `r13`: `io_getc` (flushes stdout before reading, returns 0 on EOF)

Optimizations:
- Deferred pointer offsets: tracks `>`/`<` at compile time and folds displacements into `[rbx + disp]` across `+`/`-`/`.`/`,`/clear/linear loops without mutating `rbx`
- Run-length folding for `+`/`-` (`inc`/`dec`/`add byte [rbx + disp], imm8`)
- Clear and clear-then-add folding (`[-]+++++`, `[+]` -> single `mov byte [rbx + disp], imm8`)
- SSE2 16-byte vector scan loops for `[>]` and `[<]` (`pcmpeqb` + `pmovmskb` + `bsf`/`bsr`) and compact `rel8` loops for strided scans (`[>>]`, `[<<]`)
- Linear transfer / multiply-add loop fusion for `-1` and `+1` counters (`[->+++>+<<]`, `[+>-<]`) with zero-skip guard
- Dead-loop elimination for leading `[comment]` blocks and unreachable `][` loops
- Bottom-tested general loops with `rel8` back-edges when the body fits within 128 bytes

What `[dead]>+++++[->+++>+<<]>[>]` compiles to (`bfjit -d`):

<img src="assets/disasm.png" width="420">

The SSE2 scan emitter in `src/jit.asm` writes those bytes directly:

<img src="assets/code.png" width="640">

## layout

- `src/main.asm` - entry driver, `-d` dump mode, W^X buffer lifecycle
- `src/jit.asm` - x86-64 emitter and single-pass optimizer
- `src/io.asm` - buffered stdio helpers called from JITted code
- `src/os_linux.asm` - Linux x86-64 syscall backend (partial-write / `EINTR` safe)
- `src/os_win64.asm` - Win64 kernel32 backend
- `examples/` - `sierpinski.bf`, `mandelbrot.bf`

