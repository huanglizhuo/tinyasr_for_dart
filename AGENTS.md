# Working on tinyasr_for_dart

Read `docs/plan.md` first. Your task names the files you own; edit nothing else.

- The signatures and doc comments in `lib/` are the contract. If one cannot work, stop and report; don't change it.
- Write the least code that meets the task: standard library first, no new dependencies unless the task names them, no abstractions with one user, no options nobody asked for. Mark a deliberate shortcut with a `ponytail:` comment naming its limit.
- Never cut: input validation, error handling, freeing native memory, a test for non-trivial logic.
- Comments and docs are in plain English and explain what the code cannot.
- Don't commit, push, tag, publish, or change git config. Don't delete anything outside `build/` and files you created. Install nothing on the machine.
- Don't weaken or skip a check to make it pass. If something is blocked after two honest attempts, stop and report what you saw.
- Before reporting: `dart format` on your files, `dart analyze` (or `flutter analyze` in `example/`) clean, your tests pass.
- Report briefly: what you built, the check commands with their results, anything untested, anything surprising.

Native libraries are already built in `build/out/<target>/`; uncompressed models for tests are in `.cache/models/` (`en-ru-uk.tzf`, `silero_vad.onnx`, `tinypar.tpar`, `tinylid.bin`). The C headers are in `build/upstream/include/`.
