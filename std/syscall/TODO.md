# Syscall library roadmap

Inventory of the syscall-backed functions glibc exposes, grouped by area, with
the planned location in the library and current status. The list was derived
from the glibc headers on the supported Linux x86-64 target (`unistd.h`,
`fcntl.h`, `sys/stat.h`, `sys/mman.h`, `sys/wait.h`, `signal.h`, `time.h`,
`sys/socket.h`, `sys/uio.h`, `dirent.h`, `termios.h`, `pwd.h`, `grp.h`,
`sched.h`, `sys/epoll.h`, `sys/inotify.h`, `sys/timerfd.h`, `sys/xattr.h`, and
related headers under `/usr/include`).

Legend:

- `[x]` implemented and covered by a native test.
- `[ ]` implementable with the current language and runtime.
- `[!]` blocked by a compiler or language gap; see [Blockers](#blockers).

The `*64`, `*_time64`, and `__*` alias symbols are not listed separately; they
are ABI aliases of the canonical entry on LP64, not additional APIs.

## Current state

The public facade lives in `std/syscall.lls`; area modules live under
`std/syscall/`, and raw externs live in `std/syscall/c.lls`.

- `[x]` `Fd` and `Pid` nominal types.
- `[x]` enums: `Stdio`, `Access`, `OpenFlag`, `Permission`, `SeekWhence`, `ExitCode`.
- `[x]` closed `SyscallError` set and `errno` mapping.
- `[x]` `STDIN`, `STDOUT`, `STDERR` constants.
- `[x]` `exit`, `abort` (`never`), `process_id`.
- `[x]` `read`, `write`, `write_all`, `is_terminal`, `seek`, `truncate_file`.
- `[x]` `open_read`, `open_write`, `open_append`, `create` (plus private
  `open_with`), `close`, `unlink`.

## Module layout

Keep related calls together; one module per area rather than one file per call.
`std/syscall.lls` remains the facade, and existing modules are re-exported by
it. A few rows below are still planned and do not have a file yet.

| File | Contents |
|---|---|
| `std/syscall.lls` | Public facade, shared types, enums, errors, stdio constants |
| `std/syscall/c.lls` | Raw externs and C ABI helpers (internal) |
| `std/syscall/io.lls` | Descriptors, open flags, read/write/seek, dup, sync, truncate, pipe |
| `std/syscall/stat.lls` | `stat` family, permissions, ownership, timestamps |
| `std/syscall/dir.lls` | `mkdir`, directory iteration, cwd |
| `std/syscall/process.lls` | Identity, fork/exec/wait, sessions, priority |
| `std/syscall/signal.lls` | Signal sets, masking, sending, handlers |
| `std/syscall/time.lls` | Clocks, sleeps, interval timers |
| `std/syscall/memory.lls` | `mmap` family, locking, page queries |
| `std/syscall/socket.lls` | Sockets, addresses, send/recv, options |
| `std/syscall/poll.lls` | `select`, `poll`, `epoll` readiness |
| `std/syscall/event.lls` | `eventfd`, `timerfd`, `inotify`, `fanotify`, `signalfd` |
| `std/syscall/user.lls` | passwd and group database calls |
| `std/syscall/term.lls` | Terminal attributes and control |
| `std/syscall/system.lls` | `uname`, `sysconf`, rlimits, scheduling, mounts |
| `std/syscall/ipc.lls` | System V shared memory, semaphores, message queues |
| `std/syscall/xattr.lls` | Extended attributes |

Module re-export works today: the facade binds area modules with
`pub @const $io = @import("std/syscall/io")` (and likewise for the other
areas), so importers can write `sys.io.open_read(...)`. Area modules remain
importable directly by path.

## Blockers

These are compiler/language issues, not library design choices. They decide
which entries below are marked `[!]`.

1. **[RESOLVED] C struct layout.** Added `@extern "c" @struct` support.
   Native emitter renders as Zig `extern struct` preserving declaration order and C ABI layout.
2. **[RESOLVED] `@sizeOf` disagrees with the backend.** Compiler layout calculates exact C ABI
   size and alignment, and `@sizeOf` / `@alignOf` match native Zig `extern struct` sizes.
3. **[RESOLVED] Function pointers in extern signatures.** Added `@func(...)` and
   `?@func(...)` support in extern signatures and extern structs. Native emitter
   generates C ABI thunks (`callconv(.c)`) with active runtime context routing.
4. **[RESOLVED] `**T` out-pointers.** `&place` reaches pointer slots: `&p`
   where `p: *T` is `**T`, `p: ?*T` is `*?*T`, and `&argv[i]` on a `?c_str`
   element is `*?*c_str`. Addressed locals are emitted writable, so a callee
   storing through the pointer is observed by the binding, and extern
   signatures accept `*T`, `?*T`, `**T`, and `*?*T` parameters and returns.
   `*` and `**` dereference expressions exist for reading values back. The
   bytecode backend is no longer maintained, so this work targets the native
   backend only. Shipped wrappers: `exec*`, `posix_spawn*`,
   `posix_memalign` (`aligned_alloc`), `getpwnam_r`/`getpwuid_r`,
   `getgrnam_r`/`getgrgid_r`, and the `timer_*` family. `getaddrinfo` walks its
   result list through `ai_next` (no pointer arithmetic).
5. **[RESOLVED] Scalar pointers (`*i32`).** Scalar pointers work in extern
   signatures and expressions; the `IntCell`/`IdCell` wrapper structs remain as
   harmless ABI helpers.
6. **[RESOLVED] No pointer arithmetic — replaced by a slice bridge.**
   `@sliceOf(ptr, count)` borrows C memory as a slice, `@bytesOf(slice) -> []u8`
   and `@fromBytes(T, bytes) -> []T` cross back, and `&slice[i]` gives `*T`
   again. This unblocked C-pointer arrays (`scandir`), variable-length records
   (`inotify`, `fanotify`), and borrowed libc static strings (`getlogin`,
   `ttyname`, `ctermid`). No pointer arithmetic was added.
7. **[RESOLVED] LLTS functions as C callbacks.** An LLTS function or `@func`
   value can be passed where C expects a function pointer. A top-level function
   becomes a static C thunk; any other function value travels through a global
   slot plus a per-signature C trampoline that is filled for the duration of
   the call, so closures (capturing or not) work for synchronous callbacks
   (`scandir` filters and comparators, `qsort`, `atexit`-style hooks called
   during the call). A closure that captures a frame is dropped when the call
   returns; one that captures nothing stays valid, which is what asynchronous
   handlers need — so a signal handler may be a top-level function or a
   non-capturing `@func`, never a capturing closure.
8. **[RESOLVED] C-to-LLTS string conversion and vice versa.** `@as(string, c_str)`
   / `from_c_str` and `@as(c_str, str)` / `to_c_str` support bidirectional
   conversions between `string` and `c_str` (including `?string` and `?c_str`),
   with zero-copy slice construction from `c_str` and frame-allocated
   NUL-termination for runtime strings.
9. **[RESOLVED] Struct arrays in literals.** Inline `[N]T{...}` literals are
   accepted in field position, call arguments, and array elements. The literal
   carries its declared type, so the elements narrow to the element width and
   the length is checked against the type.
10. **[RESOLVED] Variadic externs.** True varargs are supported and used by
    `ioctl` and `syscall`; fixed-arity entry points (`open`, `fcntl`, `prctl`)
    are still declared with their concrete trailing parameters.
11. **Resolved enum members and imported extern types** were fixed on this
    branch and are prerequisites for the modules above.

## Descriptors and basic I/O (`io.lls`)

- `[x]` `read`
- `[x]` `write`
- `[x]` `write_all` (library helper)
- `[x]` `close`
- `[x]` `seek` (`lseek`)
- `[x]` `ftruncate` as `truncate_file`
- `[x]` `pread`, `pwrite`
- `[x]` `readv`, `writev`, `preadv`, `pwritev`, `preadv2`, `pwritev2`
- `[x]` `truncate`
- `[x]` `fsync`, `fdatasync`, `sync`, `syncfs`
- `[x]` `dup`, `dup2`, `dup3`
- `[x]` `pipe`, `pipe2`
- `[x]` `sendfile`, `copy_file_range`
- `[x]` `fallocate`, `posix_fallocate`, `posix_fadvise`
- `[x]` `close_range`, `closefrom`
- `[x]` `fcntl` (`F_GETFD`, `F_SETFD`, `F_GETFL`, `F_SETFL`, `F_DUPFD`,
  `F_DUPFD_CLOEXEC`, `F_GETPIPE_SZ`, `F_SETPIPE_SZ`; record locks are under
  locking)
- `[x]` `ioctl` (variadic extern; typed wrappers for `TIOCGWINSZ`,
  `TIOCSWINSZ`, `FIONREAD`)
- `[x]` `getdtablesize` (as `descriptor_table_size`)
- `[x]` `vhangup`, `revoke`, `profil`

## Opening and creation (`io.lls`)

- `[x]` `open_read`, `open_write`, `open_append`, `create`
- `[x]` general `open(path, flags, mode)`
- `[x]` `openat` (with `AT_FDCWD`)
- `[x]` `creat`
- `[x]` `open64`, `openat64` (alias; no separate wrapper)
- `[x]` `mkstemp` (as `TempFile`), `mkdtemp`
- `[x]` `mkostemp` (same template rewrite, with extra `open` flags)
- `[x]` `shm_open`, `shm_unlink`

## File metadata (`stat.lls`)

- `[x]` `stat`, `fstat`, `lstat`, `fstatat`
- `[x]` `statfs`, `fstatfs`, `statvfs`, `fstatvfs`
- `[x]` `chmod`, `fchmod`, `fchmodat`
- `[x]` `umask`, `getumask`
- `[x]` `chown`, `fchown`, `lchown`, `fchownat`
- `[x]` `utimensat`, `futimens`
- `[x]` `mknod`, `mknodat`, `mkfifo`, `mkfifoat`
- `[x]` `readlink`, `readlinkat`

## Paths, links and permissions (`dir.lls`)

- `[x]` `unlink`
- `[x]` `unlinkat`, `rmdir`
- `[x]` `link`, `linkat`, `symlink`, `symlinkat`
- `[x]` `rename`, `renameat` (`renameat2` is raw-only)
- `[x]` `mkdir`, `mkdirat`
- `[x]` `chdir`, `fchdir`
- `[x]` `getcwd`, `get_current_dir_name`
- `[ ]` `getwd` (deprecated; caller-supplied fixed buffer)
- `[x]` `chroot`
- `[x]` `access`, `faccessat`, `eaccess`, `euidaccess`
- `[x]` `realpath`

## Directories (`dir.lls`)

- `[x]` `opendir`, `fdopendir`, `closedir`, `readdir` (`readdir_r` omitted:
  deprecated by glibc)
- `[x]` `rewinddir`, `seekdir`, `telldir`, `dirfd`
- `[x]` `scandir`, `scandirat` (returning a `Listing` of `?*Dirent`),
  `scandir_filtered` (LLTS filter and comparator, see blocker 7)
- `[x]` `alphasort`, `versionsort` (`alphabetical`, `version_order`)
- `[x]` `getdirentries` (glibc wrapper; raw `getdents64` also available via
  the syscall escape hatch)

## Process identity and control (`process.lls`)

- `[x]` `getpid` as `process_id`
- `[x]` `exit`, `abort`
- `[x]` `getppid`
- `[x]` `getuid`, `geteuid`, `getgid`, `getegid`
- `[x]` `setuid`, `seteuid`, `setgid`, `setegid`
- `[x]` `setreuid`, `setregid`, `setresuid`, `setresgid`
- `[x]` `getresuid`, `getresgid`
- `[x]` `getgroups`, `setgroups`, `initgroups`, `getgrouplist`
- `[x]` `getsid`, `setsid`, `getpgid`, `setpgid`, `getpgrp`, `setpgrp`
- `[x]` `getlogin_r` as `login_name_r` (caller-supplied buffer)
- `[x]` `getlogin` as `login_name` (borrowed static buffer; `?c_str` view)
- `[x]` `daemon`
- `[ ]` `_exit` is not planned; `exit` is the public path

## Process creation and exec (`process.lls`)

- `[x]` `fork` (`vfork` omitted: unsafe with runtime allocator/stdio)
- `[x]` `execv`, `execvp`, `execvpe`, `execve`, `execveat`, `fexecve`
  (`argv`/`envp` are caller `[N]?c_str` vectors, passed as `&args[0]`)
- `[ ]` `execl`, `execle`, `execlp` (NULL-sentinel call sites; use `execv`
  with a `[N]?c_str` vector instead — the sentinel form has no safe wrapper)
- `[x]` `posix_spawn`, `posix_spawnp`
- `[x]` `posix_spawn_file_actions_*` and `posix_spawnattr_*`, exposed through
  `spawn_file_actions_*`, `spawn_attr_*`, and `posix_spawn_with` /
  `posix_spawnp_with` (opaque `SpawnFileActions`/`SpawnAttr` storage)
- `[x]` `wait`, `waitpid` (status inspectable via `wait_status`, `wifexited`, `wexitstatus`, etc.)
- `[x]` `pause`
- `[x]` `sleep`, `usleep`, `alarm`
- `[x]` `sched_yield`

## Signals (`signal.lls`)

- `[x]` `signal` (`SignalHandler` = `@func(i32): void`; reports whether a
  handler was installed, and `null` restores the default action)
- `[!]` `sigaction`, `bsd_signal`, `sysv_signal`, `ssignal`, `gsignal`,
  `siginterrupt`, `sigset`, `sighold`, `sigrelse`, `sigignore`, `sigpause`,
  `sigstack` (`sigaction` stores its handler in a union, which the language
  has no type for; the rest are legacy C-only interfaces)
- `[x]` `kill`, `killpg`, `raise`
- `[x]` `sigqueue` (`union sigval` passed as its pointer-sized `i64` payload)
- `[x]` `sigemptyset`, `sigfillset`, `sigaddset`, `sigdelset`,
  `sigismember`, `sigandset`, `sigorset`, `sigisemptyset` (explicit `SigSet`
  bitset type with `sigset_*` helpers)
- `[x]` `sigprocmask`, `sigpending`, `sigsuspend`, `sigwait`, `sigwaitinfo`,
  `sigtimedwait`
- `[x]` `sigaltstack`
- `[x]` `psignal`, `psiginfo`
- `[ ]` `sigreturn` (raw only; not useful from a libc wrapper)
- `[x]` `signalfd` (creates or updates a descriptor from a `SigSet`)

## Time and timers (`time.lls`)

- `[x]` `time`
- `[x]` `clock_gettime`, `clock_settime`, `clock_getres`, `clock_nanosleep`, `nanosleep`
- `[x]` `clock_getcpuclockid`
- `[x]` `getitimer`, `setitimer`
- `[x]` `timer_create`, `timer_delete`, `timer_settime`, `timer_gettime`,
  `timer_getoverrun` (`SigEvent` keeps the union tail as raw 48-byte storage;
  wrappers only touch `value`, `signo`, and `notify`)
- `[x]` `adjtime`
- `[x]` `mktime`, `timegm`, `timelocal`, `difftime`, `tzset` (libc date math)
- `[!]` `strftime`, `strptime`, `localtime`, `gmtime`, `ctime`, `asctime`
  (formatting/locale, out of scope for the syscall layer)

## Memory (`memory.lls`)

- `[x]` `mmap`, `munmap`, `mprotect`, `mremap`, `msync`
- `[x]` `madvise`, `posix_madvise`
- `[x]` `mlock`, `munlock`, `mlockall`, `munlockall`
- `[x]` `brk`, `sbrk` (legacy, exported for completeness)
- `[x]` `getpagesize`, `sysconf(_SC_PAGESIZE)`
- `[x]` `posix_memalign` as `aligned_alloc(alignment, size)`
- `[x]` `memfd_create`
- `[x]` `shm_open`, `shm_unlink` (also listed under opening)

## Pipes and vector I/O (`io.lls`)

- `[x]` `pipe`, `pipe2` (pass a pointer to a struct / PipeFds)
- `[x]` `dup`, `dup2`, `dup3`

## Sockets (`socket.lls`)

- `[x]` `socket`
- `[x]` `socketpair`
- `[x]` `bind`, `connect`, `listen`, `accept`, `shutdown`
- `[x]` `accept4`, `sendto`, `recvfrom`
- `[x]` `send`, `recv`
- `[x]` `sendmsg`, `recvmsg`, `sendmmsg`, `recvmmsg` (`msghdr` layout)
- `[x]` `getsockname`, `getpeername`
- `[x]` `getsockopt`, `setsockopt`
- `[x]` `sockatmark`, `isfdtype`
- `[x]` `getaddrinfo`, `freeaddrinfo`, `getnameinfo`, `gai_strerror`
  (`resolve`, `free_addresses`, `next_address`, `address_bytes`,
  `address_hints`, `name_info`, `resolve_message`)

Planned typed surface: `RequestedAddressFamily` (`Inet`, `Inet6`, `Unix`),
`SocketKind` (`Stream`, `Datagram`, `SequentialPacket`), `Address` as a
nominal struct with constructors rather than a raw `sockaddr`, and
`set_option`/`get_option` enums for common `SOL_SOCKET`/`IPPROTO_TCP` options.

## Readiness and polling (`poll.lls`)

- `[x]` `select`, `pselect` (`FdSet` with `fd_set_empty`/`fd_set_add`/`fd_set_has`)
- `[x]` `poll` (with `poll_one` and slice `poll`; `pollfd` layout)
- `[x]` `ppoll`
- `[x]` `epoll_create1`, `epoll_ctl`, `epoll_wait` (with `EpollEvent`)
- `[x]` `epoll_create`, `epoll_pwait`, `epoll_pwait2`

## Event, timer and notification descriptors (`event.lls`)

- `[x]` `eventfd`, `eventfd_read`, `eventfd_write`
- `[x]` `timerfd_create`, `timerfd_gettime`, `timerfd_settime`
- `[x]` `inotify_init`, `inotify_init1`, `inotify_add_watch`,
  `inotify_rm_watch` (`EventBuffer`, `inotify_record`, `record_size`)
- `[x]` `fanotify_init`, `fanotify_mark` (`FanotifyEventMetadata`)


## Users and groups (`user.lls`)

The `_r` variants are in `std/syscall/user.lls`: they fill caller-supplied
`Passwd`/`Group` records and a 4096-byte `Storage` buffer, then report found
versus absent as a boolean. The plain variants return libc-owned static
structs; the pointer indirection they need now exists, they are simply not
written yet.

- `[ ]` `getpwnam`, `getpwuid`, `getpwent`, `fgetpwent` (`?*CPasswd` return;
  unblocked, unwritten)
- `[x]` `getpwnam_r`, `getpwuid_r`
- `[x]` `getpwent_r` (fills caller record and `Storage`)
- `[x]` `setpwent`, `endpwent`
- `[ ]` `fgetpwent_r` (per-`FILE` enumeration state)
- `[ ]` `putpwent` (writes to a C `FILE`)
- `[!]` `getgrnam`, `getgrgid`, `getgrent`, `fgetgrent` (borrowed static
  structs)
- `[x]` `getgrnam_r`, `getgrgid_r`
- `[x]` `getgrent_r` (fills caller record and `Storage`)
- `[x]` `setgrent`, `endgrent`
- `[ ]` `fgetgrent_r` (per-`FILE` enumeration state)
- `[ ]` `putgrent` (writes to a C `FILE`)

## Terminals (`term.lls`)

- `[x]` `isatty` as `is_terminal`
- `[x]` `tcgetattr`, `tcsetattr` (`termios` layout)
- `[x]` `cfmakeraw` as `make_raw`, speed get/set as `input_speed`, `output_speed`, `set_input_speed`, `set_output_speed`, `set_speed`
- `[x]` `tcgetpgrp`, `tcsetpgrp`, `tcgetsid`, `tcdrain`, `tcflow`, `tcflush`,
  `tcsendbreak`
- `[x]` `ttyname_r` as `terminal_name_r`
- `[ ]` `ttyslot` (utmp access)
- `[x]` `ttyname`, `ctermid` (`terminal_name`, `controlling_terminal`)

## System information (`system.lls`)

- `[x]` `uname` (as `UtsInfo`; `utsname` layout)
- `[x]` `gethostname`, `sethostname`, `getdomainname`, `setdomainname`
  (fixed char arrays plus string conversion)
- `[x]` `sysconf`, `pathconf`, `fpathconf`
- `[x]` `getauxval`
- `[x]` `sysinfo` (struct layout)
- `[x]` `get_nprocs`, `get_nprocs_conf`, `get_phys_pages`, `get_avphys_pages`
- `[x]` `gethostid`
- `[x]` `personality`
- `[x]` `prctl`
- `[x]` `getrandom`
- `[x]` `memfd_create`

## Resources, scheduling and priority (`system.lls`)

- `[x]` `getrlimit`, `setrlimit`, `prlimit` (`rlimit` layout)
- `[x]` `getrusage` (struct layout)
- `[x]` `getpriority`, `setpriority`, `nice`
- `[x]` `sched_get_priority_max`, `sched_get_priority_min`, `sched_yield`
- `[x]` `sched_getparam`, `sched_setparam`, `sched_getscheduler`,
  `sched_setscheduler`, `sched_rr_get_interval` (as `scheduler_param`,
  `set_scheduler_param`, `scheduler`, `set_scheduler`, `rr_interval`)
- `[x]` `sched_getaffinity`, `sched_setaffinity` (as `cpu_affinity` and
  `set_cpu_affinity` over a `[N]u64` mask; `cpu_affinity` returns the set-bit
  count)

## Advisory locking (`io.lls`)

- `[x]` `flock`
- `[ ]` `fcntl` record locks (`F_GETLK`, `F_SETLK`, `F_SETLKW`; the `struct
  flock` layout is expressible, but the generic `fcntl` wrapper passes `i64`,
  so these need a typed entry point)
- `[ ]` `lockf` (`fd`/`cmd`/`len` only; no struct)

## System V IPC (`ipc.lls`)

- `[!]` `shmget`, `shmat`, `shmdt`, `shmctl` (`shmat` returns an address that
  needs casting; blocker 6)
- `[!]` `semget`, `semop`, `semtimedop`, `semctl` (`union semun` needs
  explicit per-command wrappers)
- `[!]` `msgget`, `msgsnd`, `msgrcv`, `msgctl` (variable-length message
  payloads need pointer casts; blocker 6)
- `[x]` `ftok`

Prefer `shm_open`/`mmap` for new code; System V IPC is completeness only.

## Extended attributes (`xattr.lls`)

All `[!]` until pointer casts and nullable buffer probes are settled; string
conversion is done, and the value buffers themselves can be slices, but
`listxattr` returns NUL-separated name lists (blocker 6).

- `[!]` `getxattr`, `lgetxattr`, `fgetxattr`
- `[!]` `setxattr`, `lsetxattr`, `fsetxattr`
- `[!]` `listxattr`, `llistxattr`, `flistxattr`
- `[!]` `removexattr`, `lremovexattr`, `fremovexattr`

## Mounts, swap and kernel control (`system.lls`)

Privileged operations; keep them in one submodule with explicit
`CapabilityRequired` documentation.

- `[!]` `mount`, `umount`, `umount2`, `mount_setattr`
- `[!]` `open_tree`, `move_mount`, `fsopen`, `fsconfig`, `fsmount`, `fspick`
- `[x]` `swapon`, `swapoff`
- `[x]` `reboot`
- `[x]` `klogctl`
- `[x]` `acct`

## Raw escape hatch (`std/syscall.lls`)

- `[x]` `syscall(number, ...)` behind a nominal `SyscallNumber` struct, with
  `syscall0`…`syscall5` arity helpers and `SYS_*` constants, so unwrapped
  Linux entry points are still reachable without importing libc.
- Not every one of the 384 entries in `asm/unistd_64.h` has a glibc wrapper;
  `syscall` is the only way to reach the rest from this library.

## Out of scope

These are libc services rather than syscall wrappers; they belong in other
stdlib modules:

- stdio (`printf`, `fopen`, `fread`, `FILE*`), already served by `rt.print`
- allocator (`malloc`, `free`, `calloc`, `realloc`, `aligned_alloc`)
- string/memory routines (`memcpy`, `strlen`, `strcmp`, `strdup`, ...)
- formatting, locale, iconv, regex
- dynamic loading (`dlopen`, `dlsym`, `dlclose`)
- DNS/service lookup beyond the socket layer (`getaddrinfo` is listed above
  because networking needs it)
- math, random, hashing

## Suggested order

Layout, `@sizeOf`, scalar pointers, function pointers, string conversion, and
varargs are done, and the descriptor, stat, path, socket, poll, and system
layers exist. What remains, in dependency order:

1. `**T` out-pointers are landed (blocker 4): `exec*`, `posix_spawn*`,
   `aligned_alloc`, the `_r` passwd/group lookups, and `timer_*` are in the
   library. `getaddrinfo` still needs blocker 6 to walk its result list.
2. Close the cheap gaps: `select`/`pselect`, `ppoll`, `epoll_pwait*`,
   `timerfd_*`, `signalfd`, `cfmakeraw` and the baud helpers, `sched_*`,
   `sched_{get,set}affinity`, `mkostemp`, `getlogin_r`, `ttyname_r`.
3. `sigaction` and `siginterrupt` — `signal` itself is done (blocker 7 solved
   callbacks); the rest wait on a union-typed handler field.
4. ~~Pointer arithmetic (blocker 6)~~ Done via the slice bridge: `inotify`,
   `fanotify`, borrowed lookup results (`ttyname`, `ctermid`, `getlogin`), and
   `scandir` are in the library.
5. Completeness passes: `user.lls`, `ipc.lls` (SysV shm/sem/msg), `xattr.lls`,
   privileged mounts.
