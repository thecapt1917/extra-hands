# Development & Testing

## Requirements

- **Zig `0.17.1`**
- **Python `3.10+`** (only for running parity tests in `tests/parity/`)
- Single external Zig dependency: `muhammad-fiaz/regex.zig` (`0.0.2`)

## Build

```powershell
# Unit tests
zig build test

# Release binary (~1.72 MB on Windows x86_64)
zig build -Doptimize=ReleaseSmall
copy /Y zig-out\bin\extra-hands.exe bin\extra-hands.exe
```

## Parity Tests

```powershell
python tests\parity\test_worker_zig.py
python tests\parity\test_stdio_phase1.py
python tests\parity\test_stdio_phase2_3.py
python tests\parity\test_http_phase4.py
python tests\parity\test_pre_web.py
python tests\parity\test_web_fixes.py
python tests\parity\test_web_round2.py
python tests\parity\test_active_cancel.py
python tests\parity\test_edge_cases.py
python tests\parity\test_extreme_edge.py
python tests\parity\test_mcp_gateway.py
python tests\parity\test_mcp_transports.py
```

Note: `test_web_round2.py` sends a destructive `del` command to `serve` without pre-approving it in `/web/`, so it waits for the 45-second long-poll approval timeout.

## Roadmap

- Native macOS Seatbelt (`sandbox-exec`) and Linux `bubblewrap` (`bwrap`) sandboxing in `src/core/sandbox.zig`.
- Optional Win32 Job Object attachment (`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`) for orphaned grandchild cleanup.
- Manual file-claim release control in the local `/web/` dashboard.
