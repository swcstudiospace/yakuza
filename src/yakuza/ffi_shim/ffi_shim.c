// SPDX-License-Identifier: Apache-2.0
//
// FFI-SHIM: the foreign side of the Phase 16 foreign-function layer
// (.planning/phase-16-plan.md §1.3). This is the smallest C that can
// perform the listed operations in FFI-LIST.txt. It makes no decisions,
// no retries and no policy: every argument is used exactly as the
// contract in src/lib.rt states, every failure is the raw errno value
// returned as a uint32_t (never a trap, a panic or an unwind across the
// boundary, §2.1/§2.2), and output parameters are written only on
// success. It keeps no state between calls: handles and buffers are
// caller-owned (§2.3), and the one mapping KVM_RUN needs is made and
// unmade inside that single call.

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <linux/kvm.h>
#include <sched.h>
#include <signal.h>
#include <spawn.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

// The layer's version. Its contract (`result == 1`) is the one clause
// the proved side checks the shim against directly.
uint32_t yakuza_ffi_version(void) { return 1; }

// Every operation returns the raw errno value, which is a small
// positive number on Linux; the contracts bound it by 4096.
static uint32_t as_errno(int value) {
  if (value <= 0) {
    return 0;
  }
  return value < 4096 ? (uint32_t)value : (uint32_t)ENOSYS;
}

static uint32_t current_errno(void) { return as_errno(errno); }

// Builds an argv from the layer's wire form: the path is the bytes up
// to the first NUL (the proved side checks it ends in one), and the
// arguments are NUL-terminated strings laid end to end, ended by an
// empty string or by the end of the buffer. Returns NULL on ENOMEM.
static char **build_argv(const uint8_t *path, size_t path_len,
                         const uint8_t *args, size_t args_len,
                         char **path_out) {
  size_t plen = 0;
  while (plen < path_len && path[plen] != '\0') {
    plen++;
  }
  char *path_copy = malloc(plen + 1);
  if (path_copy == NULL) {
    return NULL;
  }
  memcpy(path_copy, path, plen);
  path_copy[plen] = '\0';

  size_t count = 1; // argv[0] is the path.
  for (size_t at = 0; at < args_len && args[at] != '\0';) {
    count++;
    while (at < args_len && args[at] != '\0') {
      at++;
    }
    at++; // The string's NUL, or one past the end.
  }
  char **argv = calloc(count + 1, sizeof(char *));
  if (argv == NULL) {
    free(path_copy);
    return NULL;
  }
  argv[0] = path_copy;
  size_t slot = 1;
  for (size_t at = 0; at < args_len && args[at] != '\0'; slot++) {
    size_t len = 0;
    while (at + len < args_len && args[at + len] != '\0') {
      len++;
    }
    argv[slot] = malloc(len + 1);
    if (argv[slot] == NULL) {
      for (size_t i = 0; i < slot; i++) {
        free(argv[i]);
      }
      free(argv);
      return NULL;
    }
    memcpy(argv[slot], args + at, len);
    argv[slot][len] = '\0';
    at += len + 1;
  }
  *path_out = path_copy;
  return argv;
}

static void free_argv(char **argv) {
  if (argv == NULL) {
    return;
  }
  for (size_t i = 0; argv[i] != NULL; i++) {
    free(argv[i]);
  }
  free(argv);
}

// The three standard streams of a spawned process: /dev/null. A process
// started here outlives the call, so it must never hold its parent's
// pipes: containerd reads a shim's Start output until every holder of
// the pipe has gone.
static int null_streams(posix_spawn_file_actions_t *actions) {
  int rc = posix_spawn_file_actions_addopen(actions, STDIN_FILENO, "/dev/null",
                                            O_RDONLY, 0);
  if (rc != 0) {
    return rc;
  }
  rc = posix_spawn_file_actions_addopen(actions, STDOUT_FILENO, "/dev/null",
                                        O_WRONLY, 0);
  if (rc != 0) {
    return rc;
  }
  return posix_spawn_file_actions_addopen(actions, STDERR_FILENO, "/dev/null",
                                          O_WRONLY, 0);
}

// spawn: one process, no confinement, started by posix_spawn (never by
// a fork that returns into Rattle code, gap G6), with null standard
// streams. The handle returned is a pidfd, never a bare pid.
uint32_t yakuza_ffi_spawn(const uint8_t *path, size_t path_len,
                          const uint8_t *args, size_t args_len,
                          int32_t *out_pidfd) {
  // NULL with len > 0 (reachable only through the C ABI) is EINVAL,
  // as in wire_dup, rather than a dereference in build_argv.
  if ((path_len > 0 && path == NULL) || (args_len > 0 && args == NULL)) {
    return as_errno(EINVAL);
  }
  char *path_copy = NULL;
  char **argv = build_argv(path, path_len, args, args_len, &path_copy);
  if (argv == NULL) {
    return as_errno(ENOMEM);
  }
  pid_t pid = 0;
  posix_spawn_file_actions_t actions;
  int rc = posix_spawn_file_actions_init(&actions);
  if (rc == 0) {
    rc = null_streams(&actions);
    if (rc == 0) {
      rc = posix_spawn(&pid, path_copy, &actions, NULL, argv, environ);
    }
    posix_spawn_file_actions_destroy(&actions);
  }
  free_argv(argv);
  if (rc != 0) {
    return as_errno(rc);
  }
  long fd = syscall(SYS_pidfd_open, pid, 0);
  if (fd < 0) {
    uint32_t err = current_errno();
    kill(pid, SIGKILL);
    int status = 0;
    waitpid(pid, &status, 0);
    return err;
  }
  *out_pidfd = (int32_t)fd;
  return 0;
}

// The confinement bits, in the order the child applies them. The
// proved side has already refused any other bits.
#define CONFINE_NEWNS 1u
#define CONFINE_NEWNET 2u
#define CONFINE_NEWPID 4u
#define CONFINE_NEWUSER 8u
#define CONFINE_NO_NEW_PRIVS 16u
#define CONFINE_DROP_PRIVS 32u

// The kernel's PR_SCHED_CORE scope words are PIDTYPE_PID (0),
// PIDTYPE_TGID (1) and PIDTYPE_PGID (2) — the PR_SCHED_CORE_SCOPE_*
// set. PIDTYPE_SID (3) is not a scope the prctl serves: the kernel
// answers EINVAL to any type word above PIDTYPE_PGID, for every
// command, so the layer does not admit it either; a scope word at
// or above the limit is EINVAL from the shim before any syscall.
#define SCHED_CORE_SCOPE_LIMIT 3u

// What the confinement child does before it execs, in the one audited
// order: no-new-privs, user namespace and its maps, the other
// namespaces, mounts made private, privileges dropped. On failure it
// writes the errno value to the error pipe and exits; it never returns.
// With CONFINE_NEWPID the child forks once more, because a process
// that unshares a PID namespace is not itself in it: the grandchild is
// the namespace's first process and the program, and the child waits
// and forwards its exit status (kind, code or signal, core bit) — the
// one place a status is relayed rather than observed directly, and
// the reason wait on such a handle reports the intermediate's wait.
static void confine_child(int error_pipe, uint32_t flags, char *path_copy,
                          char **argv) {
  int err = 0;
  if (flags & CONFINE_NO_NEW_PRIVS) {
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) {
      err = errno;
      goto fail;
    }
  }
  if (flags & CONFINE_NEWUSER) {
    uid_t uid = getuid();
    gid_t gid = getgid();
    if (unshare(CLONE_NEWUSER) != 0) {
      err = errno;
      goto fail;
    }
    char buf[64];
    int fd = open("/proc/self/setgroups", O_WRONLY);
    if (fd >= 0) {
      ssize_t ignored = write(fd, "deny", 4);
      (void)ignored;
      close(fd);
    }
    int n = snprintf(buf, sizeof(buf), "0 %d 1", (int)uid);
    fd = open("/proc/self/uid_map", O_WRONLY);
    if (fd < 0) {
      err = errno;
      goto fail;
    }
    // The map writes report the kernel's own errno when the write is
    // refused (a short count keeps EIO): the layer's errors are lossless.
    if (write(fd, buf, (size_t)n) != n) {
      err = errno != 0 ? errno : EIO;
      close(fd);
      goto fail;
    }
    close(fd);
    n = snprintf(buf, sizeof(buf), "0 %d 1", (int)gid);
    fd = open("/proc/self/gid_map", O_WRONLY);
    if (fd < 0) {
      err = errno;
      goto fail;
    }
    if (write(fd, buf, (size_t)n) != n) {
      err = errno != 0 ? errno : EIO;
      close(fd);
      goto fail;
    }
    close(fd);
  }
  {
    int ns_flags = 0;
    if (flags & CONFINE_NEWNS) {
      ns_flags |= CLONE_NEWNS;
    }
    if (flags & CONFINE_NEWNET) {
      ns_flags |= CLONE_NEWNET;
    }
    if (flags & CONFINE_NEWPID) {
      ns_flags |= CLONE_NEWPID;
    }
    if (ns_flags != 0 && unshare(ns_flags) != 0) {
      err = errno;
      goto fail;
    }
  }
  if (flags & CONFINE_NEWNS) {
    if (mount(NULL, "/", NULL, MS_REC | MS_PRIVATE, NULL) != 0) {
      err = errno;
      goto fail;
    }
  }
  if (flags & CONFINE_DROP_PRIVS) {
    for (unsigned long cap = 0; cap < 64; cap++) {
      prctl(PR_CAPBSET_DROP, cap, 0, 0, 0); // Absent capabilities refuse; that is fine.
    }
    if (getuid() == 0) {
      if (setgid(65534) != 0 || setuid(65534) != 0) {
        err = errno;
        goto fail;
      }
    }
  }
  if (flags & CONFINE_NEWPID) {
    pid_t grandchild = fork();
    if (grandchild < 0) {
      err = errno;
      goto fail;
    }
    if (grandchild > 0) {
      int status = 0;
      while (waitpid(grandchild, &status, 0) < 0) {
        if (errno != EINTR) {
          _exit(127);
        }
      }
      if (WIFEXITED(status)) {
        _exit(WEXITSTATUS(status));
      }
      if (WIFSIGNALED(status)) {
        signal(WTERMSIG(status), SIG_DFL);
        raise(WTERMSIG(status));
        _exit(127);
      }
      _exit(127);
    }
  }
  close(error_pipe);
  execve(path_copy, argv, environ);
  err = errno;
fail: {
  ssize_t ignored = write(error_pipe, &err, sizeof(err));
  (void)ignored;
  _exit(127);
}
}

// confine-and-exec: one container start as one operation, so the
// ordering above cannot be reassembled wrongly by a caller (§1.2(a)).
uint32_t yakuza_ffi_confine_and_exec(const uint8_t *path, size_t path_len,
                                     const uint8_t *args, size_t args_len,
                                     uint32_t flags, int32_t *out_pidfd) {
  if ((path_len > 0 && path == NULL) || (args_len > 0 && args == NULL)) {
    return as_errno(EINVAL);
  }
  char *path_copy = NULL;
  char **argv = build_argv(path, path_len, args, args_len, &path_copy);
  if (argv == NULL) {
    return as_errno(ENOMEM);
  }
  int pipe_fds[2];
  if (pipe2(pipe_fds, O_CLOEXEC) != 0) {
    uint32_t err = current_errno();
    free_argv(argv);
    return err;
  }
  pid_t pid = fork();
  if (pid < 0) {
    uint32_t err = current_errno();
    close(pipe_fds[0]);
    close(pipe_fds[1]);
    free_argv(argv);
    return err;
  }
  if (pid == 0) {
    close(pipe_fds[0]);
    confine_child(pipe_fds[1], flags, path_copy, argv);
    _exit(127); // confine_child never returns.
  }
  close(pipe_fds[1]);
  int child_err = 0;
  size_t got = 0;
  while (got < sizeof(child_err)) {
    ssize_t n = read(pipe_fds[0], (char *)&child_err + got, sizeof(child_err) - got);
    if (n == 0) {
      break;
    }
    if (n < 0) {
      if (errno == EINTR) {
        continue;
      }
      break;
    }
    got += (size_t)n;
  }
  close(pipe_fds[0]);
  free_argv(argv);
  if (got == sizeof(child_err) && child_err != 0) {
    int status = 0;
    waitpid(pid, &status, 0);
    return as_errno(child_err);
  }
  long fd = syscall(SYS_pidfd_open, pid, 0);
  if (fd < 0) {
    uint32_t err = current_errno();
    kill(pid, SIGKILL);
    int status = 0;
    waitpid(pid, &status, 0);
    return err;
  }
  *out_pidfd = (int32_t)fd;
  return 0;
}

// wait: reaps the process a pidfd names and fills the 8-byte exit
// structure ffi's parse_exit decodes (kind, core bit, code or signal).
uint32_t yakuza_ffi_wait(int32_t pidfd, uint8_t *out_status, size_t out_len) {
  if (out_len != 8) {
    return as_errno(EINVAL);
  }
  siginfo_t info;
  memset(&info, 0, sizeof(info));
  if (waitid(P_PIDFD, (id_t)pidfd, &info, WEXITED) != 0) {
    return current_errno();
  }
  memset(out_status, 0, 8);
  if (info.si_code == CLD_EXITED) {
    out_status[0] = 1;
  } else if (info.si_code == CLD_KILLED || info.si_code == CLD_DUMPED) {
    out_status[0] = 2;
    out_status[1] = info.si_code == CLD_DUMPED ? 1 : 0;
  } else {
    return as_errno(EINVAL);
  }
  int code = info.si_status;
  out_status[2] = (uint8_t)((code >> 8) & 0xff);
  out_status[3] = (uint8_t)(code & 0xff);
  return 0;
}

// close: the one listed close for every handle the layer hands out.
// The foreign side closes only descriptors it was told to close; a
// lent descriptor is never closed here (§2.3).
// signal by handle: pidfd_send_signal, never kill(2) on a number.
uint32_t yakuza_ffi_pidfd_signal(int32_t pidfd, uint32_t signal) {
  if (syscall(SYS_pidfd_send_signal, pidfd, (int)signal, NULL, 0) != 0) {
    return current_errno();
  }
  return 0;
}

// Mount and namespace operations (16-07, filed by 17-01 as delta
// D1): the runtime's own resource acts — rootfs assembly, share-fs and
// volume mounts, hugepages, sandbox bind mounts — and the netns
// lifecycle (create/persist/enter) that netns-rs performs for the
// manager. These are not the confinement set of a container start
// (that is confine_and_exec); they are named operations of their own,
// under the same rules: strings cross in the layer's wire form (a
// NUL-terminated byte string; for mount data the ONLY empty form is
// the empty buffer, which crosses as NULL, and a lone NUL is EINVAL
// — see wire_dup), every failure is the raw errno, and nothing is
// retried.
//
// Reads the wire length of one string argument: the index of its NUL,
// or -1 when the buffer holds no NUL or holds bytes after that NUL
// (the proved side checks the form before the call; the shim refuses
// a malformed buffer rather than reading past it or silently
// truncating trailing bytes).
static int wire_len(const uint8_t *bytes, size_t len, size_t *out) {
  for (size_t i = 0; i < len; i++) {
    if (bytes[i] == '\0') {
      if (i + 1 != len) {
        return -1;
      }
      *out = i;
      return 0;
    }
  }
  return -1;
}

// Heap-copies one wire-form string into a NUL-terminated buffer sized
// exactly to it; the caller owns and frees it (free(NULL) is a no-op).
// No stack buffer, and a finite cap far above PATH_MAX (1 MiB of
// wire bytes): within it an overlong string reaches the kernel,
// which reports its own errno (e.g. ENAMETOOLONG for a path past
// PATH_MAX) instead of a shim-invented EINVAL, so no
// truncation-class failure is masked as a malformed-buffer error.
// Past the cap the answer is ENAMETOOLONG without scanning or
// copying the caller's claimed length, so a huge buffer cannot
// force a huge allocation the kernel would have rejected cheaply.
// EINVAL is reserved for the malformed wire form (no NUL, bytes after
// the NUL, or a lone NUL where a string is required); allocation
// failure is ENOMEM. `empty_mode` says what an empty buffer means:
// 0 is EINVAL (a string is required), 1 yields NULL (the C call's "no
// string" case, e.g. mount data), and 2 yields an allocated empty
// string. Mode 2 is for mount source/fstype: the kernel's
// copy_mount_string rejects NULL for a fresh mount, while "" is the
// dummy source it accepts, so an empty buffer there must cross as ""
// and never as NULL. Contract for empty mount data (mode 1): the
// empty buffer is the ONLY empty wire form and crosses as NULL; a
// lone NUL is EINVAL, so no "" data form is reachable and the two
// spellings of "empty" cannot silently mean different things. (In
// mode 2 both spellings give "" unconditionally, so they agree.)
// A lone NUL is therefore EINVAL in modes 0 and 1, "" only in 2.
static uint32_t wire_dup(const uint8_t *bytes, size_t len, int empty_mode,
                         char **out) {
  *out = NULL;
  // The C ABI can carry NULL with len > 0 (the Rust safe wrappers'
  // &[u8] cannot): refuse it as EINVAL rather than dereferencing it
  // in wire_len. NULL with len == 0 is the empty form and stays valid.
  if (bytes == NULL && len > 0) {
    return as_errno(EINVAL);
  }
  if (len == 0) {
    if (empty_mode == 1) {
      return 0;
    }
    if (empty_mode == 0) {
      return as_errno(EINVAL);
    }
    char *empty = malloc(1);
    if (empty == NULL) {
      return as_errno(ENOMEM);
    }
    empty[0] = '\0';
    *out = empty;
    return 0;
  }
  // Refuse past 1 MiB before scanning or copying: len <= cap keeps
  // n + 1 overflow-free, and the cap sits far above PATH_MAX so no
  // path the kernel could accept is refused here.
  if (len > 1024u * 1024u) {
    return as_errno(ENAMETOOLONG);
  }
  size_t n = 0;
  if (wire_len(bytes, len, &n) != 0 || (n == 0 && empty_mode != 2)) {
    return as_errno(EINVAL);
  }
  char *copy = malloc(n + 1);
  if (copy == NULL) {
    return as_errno(ENOMEM);
  }
  memcpy(copy, bytes, n);
  copy[n] = '\0';
  *out = copy;
  return 0;
}

// mount(2): attaches the filesystem `source` names (or, with an empty
// source, the filesystem type alone) at `target`, with the caller's
// MS_* flag word and the filesystem's own data bytes (the empty data
// buffer is the only empty form and is NULL; a lone NUL is EINVAL;
// otherwise the data is the NUL-terminated string the filesystem
// expects, terminator included). An empty source or
// fstype crosses as "" —
// never NULL, which the kernel rejects for a fresh mount. Empty
// source/fstype are forwarded as "" unconditionally: the kernel's
// do_mount precedence (MS_REMOUNT, then MS_BIND, then MS_MOVE, else
// a fresh mount) decides whether either is parsed, so a shim-side
// flag-word guard would diverge on combined flags (e.g.
// MS_REMOUNT|MS_BIND takes the remount path and ignores source).
uint32_t yakuza_ffi_mount(const uint8_t *source, size_t source_len,
                          const uint8_t *target, size_t target_len,
                          const uint8_t *fstype, size_t fstype_len,
                          uint32_t flags, const uint8_t *data,
                          size_t data_len) {
  // MS_* flags are an int in the kernel syscall: a word above
  // INT_MAX would truncate to a negative int in mount(2) rather
  // than fail, so refuse it here as the sibling umount/setns do.
  if (flags > (uint32_t)INT_MAX) {
    return as_errno(EINVAL);
  }
  char *source_buf = NULL;
  char *target_buf = NULL;
  char *fstype_buf = NULL;
  char *data_buf = NULL;
  uint32_t err = wire_dup(source, source_len, 2, &source_buf);
  if (err != 0) {
    return err;
  }
  err = wire_dup(target, target_len, 0, &target_buf);
  if (err != 0) {
    free(source_buf);
    return err;
  }
  err = wire_dup(fstype, fstype_len, 2, &fstype_buf);
  if (err != 0) {
    free(source_buf);
    free(target_buf);
    return err;
  }
  err = wire_dup(data, data_len, 1, &data_buf);
  if (err != 0) {
    free(source_buf);
    free(target_buf);
    free(fstype_buf);
    return err;
  }
  uint32_t result = 0;
  if (mount(source_buf, target_buf, fstype_buf, (unsigned long)flags,
            data_buf) != 0) {
    result = current_errno();
  }
  free(source_buf);
  free(target_buf);
  free(fstype_buf);
  free(data_buf);
  return result;
}

// umount2(2): detaches the mount at `target` with the caller's flag
// word (0, or MNT_DETACH / MNT_EXPIRE / UMOUNT_NOFOLLOW as the caller
// states them).
uint32_t yakuza_ffi_umount(const uint8_t *target, size_t target_len,
                           uint32_t flags) {
  if (flags > (uint32_t)INT_MAX) {
    return as_errno(EINVAL);
  }
  char *target_buf = NULL;
  uint32_t err = wire_dup(target, target_len, 0, &target_buf);
  if (err != 0) {
    return err;
  }
  uint32_t result = 0;
  if (umount2(target_buf, (int)flags) != 0) {
    result = current_errno();
  }
  free(target_buf);
  return result;
}

// setns(2): the calling process enters the namespace the descriptor
// names (nstype 0 lets the descriptor's own type decide, as the C
// call allows). This is the enter half of the netns lifecycle;
// entering is a one-way act on the caller's own process, which is
// why it is a named operation and never folded into a spawn.
// The descriptor is duplicated first (F_DUPFD_CLOEXEC): the
// duplicate pins the same open file description, so a concurrent
// close/reuse of the caller's number after the duplicate cannot
// redirect setns to an unintended namespace (closing the check-
// then-syscall TOCTOU a bare fcntl(F_GETFD) pre-check leaves). The
// duplicate also preserves EBADF-before-EINVAL ordering for an
// out-of-range nstype. Callers must still not close/reuse `fd`
// concurrently with this call absent exclusive ownership up to the
// duplicate. setns itself needs no new descriptor, so when the
// duplicate fails only because the process is at its descriptor
// limit (EMFILE/ENFILE) or out of memory (ENOMEM) the call falls
// back to a direct syscall on `fd` rather than failing a valid
// namespace entry the kernel could have performed; the failed
// duplicate already proved `fd` open, so the nstype guard still
// fires after that EBADF proof.
uint32_t yakuza_ffi_setns(int32_t fd, uint32_t nstype) {
  int dup_fd = fcntl(fd, F_DUPFD_CLOEXEC, 0);
  if (dup_fd < 0) {
    int dup_err = errno;
    if (dup_err == EMFILE || dup_err == ENFILE || dup_err == ENOMEM) {
      if (nstype > (uint32_t)INT_MAX) {
        return as_errno(EINVAL);
      }
      if (syscall(SYS_setns, fd, (int)nstype) != 0) {
        return current_errno();
      }
      return 0;
    }
    return as_errno(dup_err);
  }
  if (nstype > (uint32_t)INT_MAX) {
    close(dup_fd);
    return as_errno(EINVAL);
  }
  uint32_t result = 0;
  if (syscall(SYS_setns, dup_fd, (int)nstype) != 0) {
    result = current_errno();
  }
  close(dup_fd);
  return result;
}

// setsid(2): the calling process becomes leader of a new session
// (and process group) containing no other process. A one-way act on
// the caller's own process, like setns above.
uint32_t yakuza_ffi_setsid(void) {
  if (setsid() == (pid_t)-1) {
    return current_errno();
  }
  return 0;
}

// The persist half of the netns lifecycle: bind-mounts the namespace
// file `source` (a /proc/<pid>/ns/net path, or a persisted path) onto
// the existing file `target`, so the namespace outlives its process
// and can be re-entered by name — the act netns-rs performs for the
// manager's sandbox netns creation.
uint32_t yakuza_ffi_netns_persist(const uint8_t *source, size_t source_len,
                                  const uint8_t *target, size_t target_len) {
  char *source_buf = NULL;
  char *target_buf = NULL;
  uint32_t err = wire_dup(source, source_len, 0, &source_buf);
  if (err != 0) {
    return err;
  }
  err = wire_dup(target, target_len, 0, &target_buf);
  if (err != 0) {
    free(source_buf);
    return err;
  }
  uint32_t result = 0;
  if (mount(source_buf, target_buf, NULL, MS_BIND, NULL) != 0) {
    result = current_errno();
  }
  free(source_buf);
  free(target_buf);
  return result;
}

// Creates a core-scheduling cookie at `scope` for the calling
// process: CREATE takes the scope as its type word, with pid 0
// naming the caller. The kernel installs the one new cookie on
// every task in the scope (the caller's thread, thread group or
// process group), replacing any cookie those tasks held.
uint32_t yakuza_ffi_sched_core_create(uint32_t scope) {
  if (scope >= SCHED_CORE_SCOPE_LIMIT) {
    return as_errno(EINVAL);
  }
  if (prctl(PR_SCHED_CORE, PR_SCHED_CORE_CREATE, 0,
            (unsigned long)scope, 0) != 0) {
    return current_errno();
  }
  return 0;
}

// Shares the caller's cookie FROM the process `pid` (the C call's
// PR_SCHED_CORE_SHARE_FROM): the daemon adopts the cookie of the
// process that created it. `pid` 0 denotes the calling process
// itself and is passed to the kernel as a literal 0, which
// find_task_by_pid_type() resolves to current at every scope (see
// CREATE above). `pid` values above INT32_MAX (2147483647) are
// EINVAL from the shim before any syscall: the kernel's pid is a
// signed pid_t, so a u32 >= 2^31 would wrap to a negative pid_t
// (4294967295 -> -1), which find_task_by_pid_type may treat as
// current rather than ESRCH — never a source process to share
// from. Any other `pid` is passed through as given. A pid naming
// no process (ESRCH) or one the caller may not share from (EPERM)
// is returned as that raw errno, like every other failure here.
// The kernel defines SHARE_FROM only at PIDTYPE_PID: any other
// type word is EINVAL, and the adoption lands on the calling task
// alone — a group-wide adoption is each task's own share_from.
// The shim therefore always passes PIDTYPE_PID; `scope` is
// admission-checked like the other operations and names the
// caller's scope context, never the kernel's type word. No EBUSY
// exists in this interface (the documented error set is EINVAL,
// ENOMEM, ESRCH, EPERM, EACCES, ENODEV): sharing from a process
// whose cookie the caller already holds succeeds and changes
// nothing.
uint32_t yakuza_ffi_sched_core_share_from(uint32_t pid, uint32_t scope) {
  if (scope >= SCHED_CORE_SCOPE_LIMIT || pid > 2147483647u) {
    return as_errno(EINVAL);
  }
  if (prctl(PR_SCHED_CORE, PR_SCHED_CORE_SHARE_FROM, (unsigned long)pid,
            0 /* PIDTYPE_PID */, 0) != 0) {
    return current_errno();
  }
  return 0;
}

// Reads the caller's cookie for `scope` into the first 16 bytes of
// `out_cookie` (a buffer holding more than 16 bytes is accepted and
// its bytes past 16 are left untouched; fewer than 16 is EINVAL).
// The kernel writes a single u64 cookie to the address buffer, so
// the first 8 bytes are that cookie and the following 8 bytes are
// zero padding today (unused; retained for the 16-byte wire layout;
// callers must not rely on their contents).
// A zero cookie means no cookie exists for that scope.
// The kernel defines GET only at PIDTYPE_PID — any other type
// word is EINVAL — and returns the named task's own cookie. That
// is the caller's cookie for every admitted scope, because CREATE
// installs a group scope's cookie on each task in the group; the
// shim reads it with pid 0 and PIDTYPE_PID always, exactly as the
// consumer's own core_sched code reads it. `scope` is
// admission-checked and names the caller's scope context.
uint32_t yakuza_ffi_sched_core_get(uint32_t scope, uint8_t *out_cookie,
                                   size_t out_len) {
  if (scope >= SCHED_CORE_SCOPE_LIMIT) {
    return as_errno(EINVAL);
  }
  if (out_len < 16 || out_cookie == NULL) {
    return as_errno(EINVAL);
  }
  uint64_t cookie = 0;
  if (prctl(PR_SCHED_CORE, PR_SCHED_CORE_GET, 0,
            0 /* PIDTYPE_PID */, (unsigned long)&cookie) != 0) {
    return current_errno();
  }
  uint64_t cookie64[2] = {cookie, 0};
  memcpy(out_cookie, cookie64, sizeof(cookie64));
  return 0;
}

uint32_t yakuza_ffi_close(int32_t fd) {
  if (close(fd) != 0) {
    return current_errno();
  }
  return 0;
}

uint32_t yakuza_ffi_mmap_anon(size_t len, uint32_t prot, uintptr_t *out_addr) {
  void *at = mmap(NULL, len, (int)prot, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  if (at == MAP_FAILED) {
    return current_errno();
  }
  *out_addr = (uintptr_t)at;
  return 0;
}

// A file mapping is shared, as the tree's shared filesystems and guest
// memory files use it; the mapping is owned by this side until the
// listed munmap (§2.3).
uint32_t yakuza_ffi_mmap_file(int32_t fd, uint64_t offset, size_t len,
                              uint32_t prot, uintptr_t *out_addr) {
  void *at = mmap(NULL, len, (int)prot, MAP_SHARED, fd, (off_t)offset);
  if (at == MAP_FAILED) {
    return current_errno();
  }
  *out_addr = (uintptr_t)at;
  return 0;
}

uint32_t yakuza_ffi_munmap(uintptr_t addr, size_t len) {
  if (munmap((void *)addr, len) != 0) {
    return current_errno();
  }
  return 0;
}

uint32_t yakuza_ffi_mprotect(uintptr_t addr, size_t len, uint32_t prot) {
  if (mprotect((void *)addr, len, (int)prot) != 0) {
    return current_errno();
  }
  return 0;
}

uint32_t yakuza_ffi_kvm_open(int32_t *out_fd) {
  int fd = open("/dev/kvm", O_RDWR | O_CLOEXEC);
  if (fd < 0) {
    return current_errno();
  }
  *out_fd = fd;
  return 0;
}

uint32_t yakuza_ffi_kvm_api_version(int32_t fd, uint32_t *out_version) {
  int version = ioctl(fd, KVM_GET_API_VERSION, 0);
  if (version < 0) {
    return current_errno();
  }
  *out_version = (uint32_t)version;
  return 0;
}

uint32_t yakuza_ffi_kvm_create_vm(int32_t fd, int32_t *out_vmfd) {
  int vmfd = ioctl(fd, KVM_CREATE_VM, (unsigned long)0);
  if (vmfd < 0) {
    return current_errno();
  }
  *out_vmfd = vmfd;
  return 0;
}

uint32_t yakuza_ffi_kvm_create_vcpu(int32_t vmfd, uint32_t vcpu_id,
                                    int32_t *out_cpufd) {
  int cpufd = ioctl(vmfd, KVM_CREATE_VCPU, (unsigned long)vcpu_id);
  if (cpufd < 0) {
    return current_errno();
  }
  *out_cpufd = cpufd;
  return 0;
}

// The region crosses as the 32 fixed bytes ffi documents: slot (u32),
// flags (u32), guest_phys_addr (u64), memory_size (u64),
// userspace_addr (u64), each little-endian as the host reads them.
uint32_t yakuza_ffi_kvm_set_memory_region(int32_t vmfd, const uint8_t *region,
                                          size_t region_len) {
  if (region_len != 32) {
    return as_errno(EINVAL);
  }
  struct kvm_userspace_memory_region parsed;
  memset(&parsed, 0, sizeof(parsed));
  memcpy(&parsed.slot, region, 4);
  memcpy(&parsed.flags, region + 4, 4);
  memcpy(&parsed.guest_phys_addr, region + 8, 8);
  memcpy(&parsed.memory_size, region + 16, 8);
  memcpy(&parsed.userspace_addr, region + 24, 8);
  if (ioctl(vmfd, KVM_SET_USER_MEMORY_REGION, &parsed) != 0) {
    return current_errno();
  }
  return 0;
}

// KVM_RUN as its own operation (§1.2(c)): it does not return like a
// normal call, so its exits are data. The run structure is mapped and
// unmapped inside this call — the shim keeps no state — the ioctl
// runs, and the exit reason crosses as the 4-byte structure ffi's
// parse_kvm_exit decodes. An ioctl failure (for example EINTR when a
// signal arrives) is the returned errno, not an exit.
uint32_t yakuza_ffi_kvm_run(int32_t cpufd, uint8_t *out_exit, size_t out_len) {
  if (out_len != 4) {
    return as_errno(EINVAL);
  }
  int size = ioctl(cpufd, KVM_GET_VCPU_MMAP_SIZE, 0);
  if (size < 0) {
    return current_errno();
  }
  void *run = mmap(NULL, (size_t)size, PROT_READ | PROT_WRITE, MAP_SHARED,
                   cpufd, 0);
  if (run == MAP_FAILED) {
    return current_errno();
  }
  int rc = ioctl(cpufd, KVM_RUN, 0);
  if (rc != 0) {
    uint32_t err = current_errno();
    munmap(run, (size_t)size);
    return err;
  }
  struct kvm_run *kvm_state = (struct kvm_run *)run;
  memset(out_exit, 0, 4);
  out_exit[0] = (uint8_t)kvm_state->exit_reason;
  munmap(run, (size_t)size);
  return 0;
}

uint32_t yakuza_ffi_kvm_irq_line(int32_t vmfd, uint32_t irq, uint32_t level) {
  struct kvm_irq_level parsed;
  memset(&parsed, 0, sizeof(parsed));
  parsed.irq = irq;
  parsed.level = level;
  if (ioctl(vmfd, KVM_IRQ_LINE, &parsed) != 0) {
    return current_errno();
  }
  return 0;
}

// The ioeventfd crosses as 24 fixed bytes: addr (u64), len (u32),
// flags (u32), datamatch (u64), little-endian. The fd itself is the
// eventfd the caller passes separately, never one the shim invents.
uint32_t yakuza_ffi_kvm_ioeventfd(int32_t vmfd, int32_t fd,
                                  const uint8_t *spec, size_t spec_len) {
  if (spec_len != 24) {
    return as_errno(EINVAL);
  }
  struct kvm_ioeventfd parsed;
  memset(&parsed, 0, sizeof(parsed));
  memcpy(&parsed.addr, spec, 8);
  memcpy(&parsed.len, spec + 8, 4);
  memcpy(&parsed.flags, spec + 12, 4);
  memcpy(&parsed.datamatch, spec + 16, 8);
  parsed.fd = fd;
  if (ioctl(vmfd, KVM_IOEVENTFD, &parsed) != 0) {
    return current_errno();
  }
  return 0;
}

uint32_t yakuza_ffi_kvm_irqfd(int32_t vmfd, int32_t fd, uint32_t gsi) {
  struct kvm_irqfd parsed;
  memset(&parsed, 0, sizeof(parsed));
  parsed.fd = fd;
  parsed.gsi = gsi;
  if (ioctl(vmfd, KVM_IRQFD, &parsed) != 0) {
    return current_errno();
  }
  return 0;
}

// SCM_RIGHTS fd passing (§1.2(d), gap G4): the descriptors named in
// fds cross to whoever receives on the socket, as new descriptors
// owned by the receiver. One dummy byte carries the message, as the
// protocol requires a byte beside the ancillary data.
uint32_t yakuza_ffi_send_fds(int32_t sock, const int32_t *fds, size_t fds_len,
                             uint32_t *out_count) {
  if (fds_len == 0 || fds_len > 253) {
    return as_errno(EINVAL);
  }
  char byte = 0;
  struct iovec iov = {.iov_base = &byte, .iov_len = 1};
  size_t control_len = CMSG_SPACE(sizeof(int32_t) * fds_len);
  char *control = malloc(control_len);
  if (control == NULL) {
    return as_errno(ENOMEM);
  }
  struct msghdr msg;
  memset(&msg, 0, sizeof(msg));
  msg.msg_iov = &iov;
  msg.msg_iovlen = 1;
  msg.msg_control = control;
  msg.msg_controllen = control_len;
  struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg);
  cmsg->cmsg_level = SOL_SOCKET;
  cmsg->cmsg_type = SCM_RIGHTS;
  cmsg->cmsg_len = CMSG_LEN(sizeof(int32_t) * fds_len);
  memcpy(CMSG_DATA(cmsg), fds, sizeof(int32_t) * fds_len);
  ssize_t sent = sendmsg(sock, &msg, 0);
  free(control);
  if (sent < 0) {
    return current_errno();
  }
  *out_count = (uint32_t)fds_len;
  return 0;
}

uint32_t yakuza_ffi_recv_fds(int32_t sock, int32_t *out_fds, size_t out_len,
                             uint32_t *out_count) {
  if (out_len == 0 || out_len > 253) {
    return as_errno(EINVAL);
  }
  char byte = 0;
  struct iovec iov = {.iov_base = &byte, .iov_len = 1};
  size_t control_len = CMSG_SPACE(sizeof(int32_t) * out_len);
  char *control = malloc(control_len);
  if (control == NULL) {
    return as_errno(ENOMEM);
  }
  struct msghdr msg;
  memset(&msg, 0, sizeof(msg));
  msg.msg_iov = &iov;
  msg.msg_iovlen = 1;
  msg.msg_control = control;
  msg.msg_controllen = control_len;
  ssize_t received = recvmsg(sock, &msg, 0);
  if (received < 0) {
    uint32_t err = current_errno();
    free(control);
    return err;
  }
  uint32_t count = 0;
  for (struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg); cmsg != NULL;
       cmsg = CMSG_NXTHDR(&msg, cmsg)) {
    if (cmsg->cmsg_level == SOL_SOCKET && cmsg->cmsg_type == SCM_RIGHTS) {
      size_t n = (cmsg->cmsg_len - CMSG_LEN(0)) / sizeof(int32_t);
      for (size_t i = 0; i < n && count < out_len; i++) {
        int32_t fd = 0;
        memcpy(&fd, (const char *)CMSG_DATA(cmsg) + i * sizeof(int32_t), sizeof(fd));
        out_fds[count++] = fd;
      }
    }
  }
  free(control);
  *out_count = count;
  return 0;
}
