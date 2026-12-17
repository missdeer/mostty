# Mostty

Mostty is a Zig terminal emulator built on `libghostty-vt` (imported as `vt`).
Windows starts in `src/mosttywindows.zig` and macOS in `src/mosttymacos.zig`.
Read [ARCHITECTURE.md](ARCHITECTURE.md) before changes that span modules or rely on an invariant. Keep architecture details there.

## Working agreement

- Identify the requested outcome and how to check it. Ask only when unresolved ambiguity would materially change scope or behavior. Otherwise state any relevant assumption and proceed.
- Check callers and existing implementations. Make the smallest complete change, including affected callers and tests. Leave unrelated code alone.
- When challenged, check the evidence. Explain what supports the decision or correct the specific mistake.
- If an approach fails, try another within scope and finish independent work. On long tasks, give brief updates at natural breaks, roughly once a minute.

## Repository constraints

- Use Swift and AppKit exclusively for macOS UI and lifecycle. Never import, link or use SwiftUI, including in tests.
- Platform test scripts, helpers and embedded code must use PowerShell on Windows and shell, Swift or AppleScript on macOS. When migrating tests, preserve coverage, update callers and remove replaced files.
- Keep temporary files in `${project_root_dir}/tmp`. Never use `/tmp`.
- Prefer built-in file tools. Use built-in editing tools for **all** edits, including bulk changes.
- Follow the [Bash hook](.claude/hooks/legacy-cli-pretool.sh) mappings (`find` → `fd`, `grep` → `rg`, `cat` → `bat`, `ls` → `eza`, `diff` → `delta`, JSON → `jq`). `git grep` and `git diff` are allowed. On Windows, give `fd` a drive root for drive-wide searches.

## Build

Use Zig `0.17.1` from the repository root with `./.zig-cache`. Run non-build commands directly.

### Windows

Use the MSVC ABI. Build `zig-out/bin/Mostty.exe` with this command. For other `zig build` commands below, insert the step and flags after `build` inside the quotes.

```cmd
cmd.exe /c "set ZIG_GLOBAL_CACHE_DIR=.\.zig-cache&& D:\zig-x86_64-windows-0.17.1\zig.exe build"
```

Use `run -- [args]` to launch or `-Doptimize=ReleaseSmall` for a size-optimized build.

The two shader compilers named `dxc.exe` serve different targets. See [build.zig](build.zig) for tool path overrides.

- Windows SDK (`WindowsSdkVerBinPath`) supplies `fxc.exe` and `dxc.exe` with adjacent `dxil.dll`. D3D12 requires signed DXIL.
- LunarG Vulkan SDK (`VULKAN_SDK`) supplies the SPIR-V `dxc.exe`, `spirv-cross.exe`, `glslangValidator.exe` and `spirv-val.exe`.

### macOS

With `swiftc` and the Apple SDK, `zig build` assembles `zig-out/Mostty.app`. Use `zig build macos-app` for just the bundle.

## Verification

Choose the smallest check that exercises the requested behavior. Add a regression test only when existing coverage misses the rule. For documentation, check the diff and verify referenced paths and commands.

| Scope | Check |
| --- | --- |
| Shared terminal session | `zig build test-core -Dcore-only` |
| Pane layout | `zig build test-layout -Dcore-only` |
| Platform-neutral grid | `zig build test-macos-grid -Dcore-only` |
| Host unit suites | `zig build test --summary all` |
| macOS PTY and renderer compilation | `zig build check-macos-session` |
| Native UI, renderer or PTY behavior | Run the relevant scenario in [tests/README.md](tests/README.md) on the target platform. |

Review the result against the original goal. Report what ran and what it showed. Distinguish compile-only, skipped, failed and blocked checks from passes. If anything remains unverified, name the gap and why.
