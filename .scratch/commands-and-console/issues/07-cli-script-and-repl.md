# 07: CLI --script and --repl over stdin/stdout

**What to build:** CLI flags `--python PATH`, `--script FILE`, and `--repl` driving the shared Python worker thread and namespace. `--script FILE` executes a script once the startup file opens and exits non-zero on uncaught exceptions. `--repl` reads Python statements (including multi-line blocks via `codeop`) from `stdin`, mirrors commands/output/errors to `stdout`/`stderr` with immediate flushing for interactive terminal and piped agent automation, and handles broken pipes cleanly on desktop launches.

**Blocked by:** 04: Editing and file commands (with async settling), 05: Display, diff, and data commands, 06: Read-only queries and fast frame reads

**Status:** resolved

- [x] `--python PATH` selects the Python interpreter for the session; `--script FILE` executes a script after startup file open and exits non-zero on uncaught Python exceptions
- [x] `--repl` reads single-line and multi-line Python from `stdin` on a reader thread feeding the shared script worker thread, flushing `stdout`/`stderr` after every statement and exiting cleanly on EOF
- [x] Desktop launches without an attached terminal handle closed/broken `stdout`/`stderr` silently without hanging or panicking
- [x] Offscreen binary tests (`SDL_VIDEO_DRIVER=offscreen`) verify `--script` (success, saved output, non-zero exit on error) and piped `--repl` sessions end-to-end
- [x] `README.md`, `docs/PLAN.md`, and help text (`F1`) document the Console, `--python`, `--script`, and `--repl`

## Answer

Implemented CLI `--python PATH`, `--script FILE`, and `--repl` in `src/main.zig` and `src/python/runtime.zig`, with `SIGPIPE` ignored on POSIX and cancellable `ReplReader` shutdown on all platforms. Added automated offscreen CLI integration tests (`src/tools/test_cli.zig`, run via `zig build test-cli`), documented in `README.md`, `docs/PLAN.md`, and the `F1` help window, and addressed all Standards + Spec code review findings across D36.
