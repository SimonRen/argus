# The per-tool exclusive section also holds a lock file, so argus-cli and the app never interleave

`Vault.exclusive(tool)` (ADR-0003) now also holds an exclusive `flock` on `vault/<tool>.lock` around its body. It takes the lock after the tool's earlier bodies in this process have finished and keeps it until the body ends, through every await. A second process running the same code, `argus-cli` beside the menubar app, waits there too. The lock is polled every 50 ms with `LOCK_NB`, and after 30 s the section throws a `VaultError` ("<Tool> is busy in another Argus process…") without running the body. Vault launch housekeeping (promoting staged files, re-keying agy entries) runs for a tool only when its lock can be taken at once, and skips that tool otherwise. (tech-design F-10)

## Why

argus-cli saves and switches logins with the same `Vault`, `Switcher` and tool adapters as the app, and it runs whether the app is open or not. The in-process task chain of ADR-0003 cannot see another process. Without the lock, a switch from a shell could read a saved account's refresh token while the app is renewing it, and single-use refresh tokens make that unrecoverable. Every body already re-reads what it decides on inside the section (ADR-0003), so widening the section across processes is all the two need. Claude sync-back's baseline check then rejects the first read after a CLI switch, as it does after an in-app one.

A launching process could also promote another's staged file while that write is still under way. The try-lock in housekeeping prevents that.

## Considered alternatives

- **argus-cli as a client of the running app** (a socket or XPC). Rejected by the owner: the CLI must work with the app closed and over SSH.
- **A blocking `flock` on a thread.** Rejected: no clean timeout without leaving a thread blocked, and Swift's cooperative pool must not block.
- **One lock for the whole vault.** Rejected for the same reason ADR-0003 chose per tool: a Codex switch would wait behind a Claude renewal.

## Consequences

- The lock files are `vault/claude.lock`, `vault/codex.lock` and `vault/agy.lock`, mode 0600, and are never removed. They sit beside the app's single-instance `vault/.lock`, which argus-cli never takes.
- `flock` belongs to the open file, so two `Vault` instances on one folder exclude each other in one process. The tests use that to stand for two processes.
- A lock held by a crashed process is released by the kernel.
- Once the lock is held, the tool's staged files are settled before the body runs. No write is under way then, so a leftover is a write the other process staged and never committed, such as a renewal's rotated token when the app died mid-commit. It must win over the committed copy before a switch reads it.
- A busy switch is refused ("Nothing was written"), and a busy Save is refused with the same text. A busy renewal or sync-back is skipped and retried at the next batch. A busy Remove says so, and a busy Undo keeps the removed bytes and its banner for another try.
- Adding or removing a context (the app's or argus-cli's) re-reads the stored `contexts.<tool>` list and writes it inside the same section, so neither process writes its in-memory list over the other's edit.
- Risk: polling is unfair, so a section that waits behind a long run of the other process's sections can time out. It is rare at one owner's pace, and the operation retries.
- Builds of Argus before this lock ignore it. argus-cli ships inside the app bundle, so the two are always the same version.
