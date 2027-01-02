# Windows hardened read-only candidate (not installed)
Candidate deliberately does not replace existing 0.2.0-win. The candidate exposes only MCP stdio health, list, read, literal search and empty task list. It accepts no write mode, has no task execution, no audit file, no listener, no startup registration, and does not create workspace directories. The operator must prepare a dedicated existing local fixed-drive workspace at LOCALAPPDATA/NimCommander/workspace and enforce private ACLs. All clients with the same LOCALAPPDATA and OS account still see that same workspace. Do not share confidential files or use this as a security boundary between processes running as the same user.

Reads: held Win32 handles from drive root through every ancestor, OPEN_REPARSE_POINT and share read only, check GetFileInformationByHandle and disk type, deny hardlinks, read using verified final handle. Maximum 256 KiB plus one sentinel byte; validate UTF-8; no hidden relative paths; extensions unchanged. Directory traversal: at most 200 visited entries, search at most 4 MiB reserved file budget; returns entries/visited/truncated. Concurrent writers may cause safe failure; no absolute protection against privileged adversaries, file system/filter drivers, or changes between requests. The stdio frame reader is memory-bounded but waiting for newline from an unresponsive caller is not wall-time bounded. No real client registration or connection was tested.

Future separate opt-in write mode: select a root per client using operator-controlled configuration, ACL-restrict to a dedicated service identity where practical (same OS user cannot be isolated by path alone), pin root identity; serialize cooperating mutations using an exclusive per-root lock, inspect destination with held parent handles, reject reparse/hardlinks, use unique same-volume staging with flush and no-overwrite atomic create. For replace, Windows rename is not compare-and-swap; expected-content comparison is only valid under exclusive writer ownership. Avoid claiming race-free atomic CAS under uncooperative writers. If external writers cannot be excluded, keep replacement disabled or explicitly offer non-atomic exclusive-handle mutation with journal and crash recovery. Do not silently change semantics. Test two clients, concurrent writer, hardlink/reparse swaps, failed publish, restart, ACL and lock contention.

Future exact tasks: explicit opt-in operator-owned config, fixed absolute executable path and argv; never discover in client PATH or accept user shell text, args, env or working directory. Pin executable identity/hash, check parents, use least privilege, minimal fixed environment, restricted work directory, no shell, bounded output and time; ensure children cannot escape timeout via Windows Job Object, start suspended then assign before resume and kill on close, close inheritable handles, cap retained output and drain pipe while process running. Job Object is not a filesystem sandbox; use OS-account isolation where task side effects need enforcement. Test mock tasks only (large output, delayed exit, descendants, rejected unknown ID and tampered binary). Neither write nor task mode is implemented or enabled here.

## Reproduce in a fresh disposable Windows directory

Build the separate read-only entry point and execute the three fixture scripts in order, only under the operator's existing script execution policy. Never replace a live write-capable client binary.

```powershell
$dir = Join-Path $env:TEMP ('nim-commander-ro-' + [guid]::NewGuid())
New-Item -ItemType Directory -Path $dir | Out-Null
nim c -d:release --nimcache:"$dir\nimcache" -o:"$dir\commander-ro.exe" src\nim_commander_win_ro.nim
Copy-Item tests\windows_ro\*.ps1 -Destination $dir
& "$dir\test-ro.ps1"
& "$dir\test-extra.ps1"
& "$dir\test-concurrency.ps1"
```

Each test creates only synthetic data. The native Windows Nim 2.4.2 release build passed 21/21 checks, including exact 256 KiB, oversized file, ancestor and child junctions, hardlink, concurrent exclusive writer, bounded listing/search, and refusal of writes/tasks. The exact binary was rerun with portable fixture paths in a second fresh isolated directory; 21/21 passed. No changes to existing client registrations or live workspace. Junction/hardlink support depends on the test filesystem. No remote connection or reboot tested.
