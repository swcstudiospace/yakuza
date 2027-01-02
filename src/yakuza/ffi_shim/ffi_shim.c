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
#include <linux/capability.h>
#include <linux/filter.h>
#include <linux/kvm.h>
#include <linux/seccomp.h>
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
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <unistd.h>

#ifndef SYS_close_range
#define SYS_close_range 436
#endif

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

// ---------------------------------------------------------------------
// Unit 16-10 (Phase 18 unit 18-02 filing): F1 start, F2 reap any,
// F4 subreaper and the C5 delta block_sigchld. Same rules as every
// listed call: raw errno, output slots untouched unless the call
// succeeds, no decisions, no retries, no callbacks into Rattle.

// start flags: the known bits are the low four.
#define START_NEW_SESSION 1u
#define START_NEW_PID_NS 2u
#define START_NEW_MOUNT_NS 4u
#define START_DEFAULT_SIGNALS 8u
#define START_KNOWN_LIMIT 16u
#define START_MAX_DESCRIPTORS 1024u

struct start_pair {
  int src;
  int dst;
};

struct start_plan {
  char *path;
  char **argv;
  char **envp;
  char *cwd;
  struct start_pair *pairs;
  size_t pair_count;
  int *temps;
  int *keep;
  uint32_t flags;
  int32_t pidns_fd;
};

struct start_ns_msg {
  uint32_t pid;
  uint32_t err;
};

// Parses the layer's wire form of an environment: NUL-terminated
// strings laid end to end, ended by an empty string or the end of the
// buffer. An empty buffer is the empty environment (never inherited).
// Returns NULL on ENOMEM (errno is set to ENOMEM) or EINVAL for NULL
// with length.
static char **build_env(const uint8_t *env, size_t env_len, uint32_t *err) {
  *err = 0;
  if (env == NULL && env_len > 0) {
    *err = as_errno(EINVAL);
    return NULL;
  }
  size_t count = 0;
  for (size_t at = 0; at < env_len && env[at] != '\0';) {
    count++;
    while (at < env_len && env[at] != '\0') {
      at++;
    }
    at++;
  }
  char **envp = calloc(count + 1, sizeof(char *));
  if (envp == NULL) {
    *err = as_errno(ENOMEM);
    return NULL;
  }
  size_t slot = 0;
  for (size_t at = 0; at < env_len && env[at] != '\0'; slot++) {
    size_t len = 0;
    while (at + len < env_len && env[at + len] != '\0') {
      len++;
    }
    envp[slot] = malloc(len + 1);
    if (envp[slot] == NULL) {
      for (size_t i = 0; i < slot; i++) {
        free(envp[i]);
      }
      free(envp);
      *err = as_errno(ENOMEM);
      return NULL;
    }
    memcpy(envp[slot], env + at, len);
    envp[slot][len] = '\0';
    at += len + 1;
  }
  return envp;
}

// Parses the descriptor table: little-endian pairs (source fd, target
// fd). Length must be a multiple of 8, each value an int32 bound, no
// duplicate target (which would leave the last one silently winning),
// and at most 1024 pairs.
static uint32_t parse_pairs(const uint8_t *desc, size_t desc_len,
                            struct start_pair **out, size_t *out_count) {
  *out = NULL;
  *out_count = 0;
  if (desc == NULL && desc_len > 0) {
    return as_errno(EINVAL);
  }
  if (desc_len % 8 != 0) {
    return as_errno(EINVAL);
  }
  size_t count = desc_len / 8;
  if (count > START_MAX_DESCRIPTORS) {
    return as_errno(EINVAL);
  }
  if (count == 0) {
    return 0;
  }
  struct start_pair *pairs = calloc(count, sizeof(*pairs));
  if (pairs == NULL) {
    return as_errno(ENOMEM);
  }
  for (size_t i = 0; i < count; i++) {
    const uint8_t *p = desc + i * 8;
    uint32_t src = (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
                   ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
    uint32_t dst = (uint32_t)p[4] | ((uint32_t)p[5] << 8) |
                   ((uint32_t)p[6] << 16) | ((uint32_t)p[7] << 24);
    if (src > (uint32_t)INT_MAX || dst > (uint32_t)INT_MAX) {
      free(pairs);
      return as_errno(EINVAL);
    }
    for (size_t j = 0; j < i; j++) {
      if (pairs[j].dst == (int)dst) {
        free(pairs);
        return as_errno(EINVAL);
      }
    }
    pairs[i].src = (int)src;
    pairs[i].dst = (int)dst;
  }
  *out = pairs;
  *out_count = count;
  return 0;
}

static void sort_ints(int *values, size_t count) {
  for (size_t i = 1; i < count; i++) {
    int value = values[i];
    size_t j = i;
    while (j > 0 && values[j - 1] > value) {
      values[j] = values[j - 1];
      j--;
    }
    values[j] = value;
  }
}

// Closes every descriptor not in `keep` by closing the gaps around the
// sorted keep list with close_range(2). A kernel that lacks
// close_range (ENOSYS) returns its errno: the child must never exec
// with an unlisted descriptor still open.
static int close_unlisted(int *keep, size_t count) {
  sort_ints(keep, count);
  uint32_t next = 0;
  for (size_t i = 0; i < count; i++) {
    if (keep[i] < 0) {
      continue;
    }
    uint32_t fd = (uint32_t)keep[i];
    if (fd < next) {
      continue;
    }
    if (fd > next) {
      if (syscall(SYS_close_range, next, fd - 1, 0) != 0) {
        return errno;
      }
    }
    if (fd == UINT32_MAX) {
      return 0;
    }
    next = fd + 1;
  }
  if (next != 0 && syscall(SYS_close_range, next, UINT32_MAX, 0) != 0) {
    return errno;
  }
  return 0;
}

// Restores default signal handling in the child: empty signal mask and
// every catchable signal set to SIG_DFL, through raw syscalls (the
// child after clone must not rely on libc state copied from a possibly
// multithreaded parent).
static int reset_signals(void) {
  unsigned long empty[1] = {0};
  if (syscall(SYS_rt_sigprocmask, 2 /* SIG_SETMASK */, empty, NULL, 8) != 0) {
    return errno;
  }
  for (int sig = 1; sig <= 64; sig++) {
    if (sig == SIGKILL || sig == SIGSTOP) {
      continue;
    }
    unsigned long action[4] = {0, 0, 0, 0};
    if (syscall(SYS_rt_sigaction, sig, action, NULL, 8) != 0 && errno != EINVAL) {
      return errno;
    }
  }
  return 0;
}

// The child half of start: signal reset, session, descriptor table,
// directory, then exec. Uses only preallocated memory and syscalls and
// never returns (execve success replaces the process; every failure
// writes its errno to the CLOEXEC error pipe and exits 127).
static void start_child(const struct start_plan *plan, int error_fd) {
  int err = 0;
  if (plan->flags & START_DEFAULT_SIGNALS) {
    err = reset_signals();
    if (err != 0) {
      goto fail;
    }
  }
  if (plan->flags & START_NEW_SESSION) {
    if (setsid() == (pid_t)-1) {
      err = errno;
      goto fail;
    }
  }
  {
    int max_target = -1;
    for (size_t i = 0; i < plan->pair_count; i++) {
      if (plan->pairs[i].dst > max_target) {
        max_target = plan->pairs[i].dst;
      }
    }
    // Compute in long: max_target may be INT_MAX, where +1 overflows int.
    long min_long = (long)max_target + 1;
    if (min_long < 1024) {
      min_long = 1024;
    }
    if ((long)error_fd >= min_long) {
      min_long = (long)error_fd + 1;
    }
    if (min_long > INT_MAX) {
      err = EINVAL;
      goto fail;
    }
    int min_fd = (int)min_long;
    for (size_t i = 0; i < plan->pair_count; i++) {
      int temp = fcntl(plan->pairs[i].src, F_DUPFD_CLOEXEC, min_fd);
      if (temp < 0) {
        err = errno;
        goto fail;
      }
      plan->temps[i] = temp;
      min_fd = temp + 1;
    }
    for (size_t i = 0; i < plan->pair_count; i++) {
      if (dup2(plan->temps[i], plan->pairs[i].dst) < 0) {
        err = errno;
        goto fail;
      }
    }
    for (size_t i = 0; i < plan->pair_count; i++) {
      close(plan->temps[i]);
      plan->keep[i] = plan->pairs[i].dst;
    }
    plan->keep[plan->pair_count] = error_fd;
    err = close_unlisted(plan->keep, plan->pair_count + 1);
    if (err != 0) {
      goto fail;
    }
  }
  if (plan->cwd != NULL && chdir(plan->cwd) != 0) {
    err = errno;
    goto fail;
  }
  execve(plan->path, plan->argv, plan->envp);
  err = errno;
fail: {
  ssize_t ignored = write(error_fd, &err, sizeof(err));
  (void)ignored;
}
  _exit(127);
}

// Reads the exec error pipe: true when the child wrote an errno,
// false when every write end closed (exec succeeded).
static int read_exec_error(int fd, int *out_err) {
  size_t got = 0;
  char *into = (char *)out_err;
  while (got < sizeof(int)) {
    ssize_t n = read(fd, into + got, sizeof(int) - got);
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
  return got == sizeof(int);
}

static void wait_for_pid(pid_t pid) {
  int status = 0;
  while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {
  }
}

static void free_start_plan(struct start_plan *plan) {
  if (plan->argv != NULL) {
    // argv[0] is plan->path: freed by free_argv.
    free_argv(plan->argv);
    plan->path = NULL;
  }
  if (plan->path != NULL) {
    free(plan->path);
  }
  if (plan->envp != NULL) {
    free_argv(plan->envp);
  }
  if (plan->cwd != NULL) {
    free(plan->cwd);
  }
  free(plan->pairs);
  free(plan->temps);
  free(plan->keep);
}

// F1 start: one program with stated argv, exact environment, directory,
// descriptor table, optional new session, new PID namespace or join of
// a given PID namespace, and optional new mount namespace and default
// signal handling. Returns a pidfd in out_pidfd and the child's pid in
// out_pid; on failure no child is left running and both slots are
// untouched. The clone happens in the shim (never a fork returning into
// Rattle code), and the child only runs C setup before execve.
uint32_t yakuza_ffi_start(const uint8_t *path, size_t path_len,
                          const uint8_t *argv_bytes, size_t argv_len,
                          const uint8_t *env_bytes, size_t env_len,
                          const uint8_t *cwd, size_t cwd_len,
                          const uint8_t *desc, size_t desc_len,
                          uint32_t flags, int32_t pidns_fd,
                          int32_t *out_pidfd, uint32_t *out_pid) {
  if (flags >= START_KNOWN_LIMIT || pidns_fd < -1) {
    return as_errno(EINVAL);
  }
  if ((flags & START_NEW_PID_NS) && pidns_fd >= 0) {
    return as_errno(EINVAL);
  }
  if ((path == NULL && path_len > 0) || (argv_bytes == NULL && argv_len > 0) ||
      (env_bytes == NULL && env_len > 0) || (cwd == NULL && cwd_len > 0) ||
      (desc == NULL && desc_len > 0)) {
    return as_errno(EINVAL);
  }
  struct start_plan plan;
  memset(&plan, 0, sizeof(plan));
  plan.flags = flags;
  plan.pidns_fd = pidns_fd;
  uint32_t err = 0;

  // Validate the path wire form and the 4096-byte bound the proved
  // side's spawn_path_valid states.
  if (path_len == 0 || path_len > 4096 || path[path_len - 1] != '\0') {
    return as_errno(EINVAL);
  }
  {
    char *checked = NULL;
    err = wire_dup(path, path_len, 0, &checked);
    if (err != 0) {
      return err;
    }
    free(checked);
  }
  char *path_copy = NULL;
  plan.argv = build_argv(path, path_len, argv_bytes, argv_len, &path_copy);
  if (plan.argv == NULL) {
    return as_errno(ENOMEM);
  }
  plan.path = path_copy;
  plan.envp = build_env(env_bytes, env_len, &err);
  if (plan.envp == NULL) {
    free_start_plan(&plan);
    return err != 0 ? err : as_errno(ENOMEM);
  }
  err = wire_dup(cwd, cwd_len, 1, &plan.cwd);
  if (err != 0) {
    free_start_plan(&plan);
    return err;
  }
  err = parse_pairs(desc, desc_len, &plan.pairs, &plan.pair_count);
  if (err != 0) {
    free_start_plan(&plan);
    return err;
  }
  plan.keep = calloc(plan.pair_count + 1, sizeof(int));
  if (plan.pair_count > 0) {
    plan.temps = calloc(plan.pair_count, sizeof(int));
  }
  if (plan.keep == NULL || (plan.pair_count > 0 && plan.temps == NULL)) {
    free_start_plan(&plan);
    return as_errno(ENOMEM);
  }
  int max_target = -1;
  for (size_t i = 0; i < plan.pair_count; i++) {
    if (plan.pairs[i].dst > max_target) {
      max_target = plan.pairs[i].dst;
    }
  }
  long move_long = (long)max_target + 1;
  if (move_long < 1024) {
    move_long = 1024;
  }
  if (move_long > INT_MAX) {
    free_start_plan(&plan);
    return as_errno(EINVAL);
  }
  int pipe_fds[2];
  if (pipe2(pipe_fds, O_CLOEXEC) != 0) {
    err = current_errno();
    free_start_plan(&plan);
    return err;
  }
  // Move the error pipe's write end above every target fd so a caller
  // target number can never collide with the shim's private pipe.
  int move_from = (int)move_long;
  int error_w = fcntl(pipe_fds[1], F_DUPFD_CLOEXEC, move_from);
  if (error_w < 0) {
    err = current_errno();
    close(pipe_fds[0]);
    close(pipe_fds[1]);
    free_start_plan(&plan);
    return err;
  }
  close(pipe_fds[1]);
  int error_r = pipe_fds[0];

  if (pidns_fd < 0) {
    int pidfd = -1;
    unsigned long clone_flags = SIGCHLD | CLONE_PIDFD;
    if (flags & START_NEW_PID_NS) {
      clone_flags |= CLONE_NEWPID;
    }
    if (flags & START_NEW_MOUNT_NS) {
      clone_flags |= CLONE_NEWNS;
    }
    long pid = syscall(SYS_clone, clone_flags, 0, &pidfd, 0, 0);
    if (pid < 0) {
      err = current_errno();
      close(error_r);
      close(error_w);
      free_start_plan(&plan);
      return err;
    }
    if (pid == 0) {
      start_child(&plan, error_w);
    }
    close(error_w);
    int child_err = 0;
    int failed = read_exec_error(error_r, &child_err);
    close(error_r);
    if (failed) {
      if (pidfd >= 0) {
        close(pidfd);
      }
      wait_for_pid((pid_t)pid);
      free_start_plan(&plan);
      return as_errno(child_err);
    }
    *out_pidfd = pidfd;
    *out_pid = (uint32_t)pid;
    free_start_plan(&plan);
    return 0;
  }

  // Given PID namespace: a short-lived intermediate enters it with
  // setns(CLONE_NEWPID) and clones the real child with CLONE_PARENT,
  // so the child is in the target namespace and remains this process's
  // own child. The intermediate passes the child's pidfd back over a
  // private SCM_RIGHTS socketpair and exits.
  int sock[2];
  if (socketpair(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0, sock) != 0) {
    err = current_errno();
    close(error_r);
    close(error_w);
    free_start_plan(&plan);
    return err;
  }
  long mid = syscall(SYS_clone, SIGCHLD, 0, NULL, 0, 0);
  if (mid < 0) {
    err = current_errno();
    close(sock[0]);
    close(sock[1]);
    close(error_r);
    close(error_w);
    free_start_plan(&plan);
    return err;
  }
  if (mid == 0) {
    close(sock[0]);
    close(error_r);
    uint32_t child_err = 0;
    int child_pidfd = -1;
    uint32_t child_pid = 0;
    int ns_fd = fcntl(plan.pidns_fd, F_DUPFD_CLOEXEC, 0);
    if (ns_fd < 0) {
      child_err = current_errno();
    } else {
      if (syscall(SYS_setns, ns_fd, CLONE_NEWPID) != 0) {
        child_err = current_errno();
      }
      close(ns_fd);
    }
    if (child_err == 0) {
      unsigned long child_flags = SIGCHLD | CLONE_PIDFD | CLONE_PARENT;
      if (plan.flags & START_NEW_MOUNT_NS) {
        child_flags |= CLONE_NEWNS;
      }
      long pid = syscall(SYS_clone, child_flags, 0, &child_pidfd, 0, 0);
      if (pid < 0) {
        child_err = current_errno();
      } else if (pid == 0) {
        start_child(&plan, error_w);
      } else {
        child_pid = (uint32_t)pid;
      }
    }
    struct start_ns_msg message;
    message.pid = child_pid;
    message.err = child_err;
    struct iovec iov;
    iov.iov_base = &message;
    iov.iov_len = sizeof(message);
    char control[CMSG_SPACE(sizeof(int))];
    struct msghdr msg;
    memset(&msg, 0, sizeof(msg));
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    if (child_err == 0 && child_pidfd >= 0) {
      memset(control, 0, sizeof(control));
      msg.msg_control = control;
      msg.msg_controllen = sizeof(control);
      struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg);
      cmsg->cmsg_level = SOL_SOCKET;
      cmsg->cmsg_type = SCM_RIGHTS;
      cmsg->cmsg_len = CMSG_LEN(sizeof(int));
      memcpy(CMSG_DATA(cmsg), &child_pidfd, sizeof(int));
    }
    if (sendmsg(sock[1], &msg, 0) < 0 && child_pid != 0) {
      // The parent will never learn this child's pid; do not leave it
      // running unattached when the descriptor hand-off failed.
      kill((pid_t)child_pid, SIGKILL);
    }
    if (child_pidfd >= 0) {
      close(child_pidfd);
    }
    close(error_w);
    close(sock[1]);
    _exit(0);
  }
  close(sock[1]);
  struct start_ns_msg message;
  memset(&message, 0, sizeof(message));
  struct iovec iov;
  iov.iov_base = &message;
  iov.iov_len = sizeof(message);
  char control[CMSG_SPACE(sizeof(int))];
  memset(control, 0, sizeof(control));
  struct msghdr msg;
  memset(&msg, 0, sizeof(msg));
  msg.msg_iov = &iov;
  msg.msg_iovlen = 1;
  msg.msg_control = control;
  msg.msg_controllen = sizeof(control);
  ssize_t received;
  do {
    received = recvmsg(sock[0], &msg, MSG_CMSG_CLOEXEC);
  } while (received < 0 && errno == EINTR);
  uint32_t recv_err = received < 0 ? current_errno() : 0;
  int received_fd = -1;
  size_t received_fds = 0;
  if (received > 0) {
    for (struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg); cmsg != NULL;
         cmsg = CMSG_NXTHDR(&msg, cmsg)) {
      if (cmsg->cmsg_level == SOL_SOCKET && cmsg->cmsg_type == SCM_RIGHTS) {
        size_t n = (cmsg->cmsg_len - CMSG_LEN(0)) / sizeof(int);
        for (size_t i = 0; i < n; i++) {
          int fd = -1;
          memcpy(&fd, (const char *)CMSG_DATA(cmsg) + i * sizeof(int), sizeof(fd));
          if (received_fd < 0) {
            received_fd = fd;
          } else {
            close(fd);
          }
          received_fds++;
        }
      }
    }
  }
  close(sock[0]);
  close(error_w);
  wait_for_pid((pid_t)mid);
  if (received < 0 || recv_err != 0) {
    if (received_fd >= 0) {
      close(received_fd);
    }
    close(error_r);
    free_start_plan(&plan);
    return recv_err != 0 ? recv_err : as_errno(EIO);
  }
  if (received != (ssize_t)sizeof(message)) {
    if (received_fd >= 0) {
      close(received_fd);
    }
    close(error_r);
    free_start_plan(&plan);
    return as_errno(EIO);
  }
  if (message.err != 0) {
    if (received_fd >= 0) {
      close(received_fd);
    }
    close(error_r);
    free_start_plan(&plan);
    return message.err;
  }
  if (received_fd < 0 || received_fds != 1 || message.pid == 0) {
    if (received_fd >= 0) {
      close(received_fd);
    }
    close(error_r);
    free_start_plan(&plan);
    return as_errno(EIO);
  }
  int child_err = 0;
  int failed = read_exec_error(error_r, &child_err);
  close(error_r);
  if (failed) {
    close(received_fd);
    kill((pid_t)message.pid, SIGKILL);
    wait_for_pid((pid_t)message.pid);
    free_start_plan(&plan);
    return as_errno(child_err);
  }
  *out_pidfd = received_fd;
  *out_pid = message.pid;
  free_start_plan(&plan);
  return 0;
}

// F2 reap any: non-blocking reap of any finished child (including
// reparented orphans when the caller is a subreaper). On success
// (result 0) writes out_reaped (1 when a child was reaped, 0 when
// nothing was ready or there are no children), and, when 1, out_pid
// and the 8-byte exit structure ffi::parse_exit decodes. out_status
// must have room for exactly 8 bytes (EINVAL otherwise). On an errno
// no slot is written.
uint32_t yakuza_ffi_reap_any(uint32_t *out_reaped, uint32_t *out_pid,
                             uint8_t *out_status, size_t out_status_len) {
  if (out_status_len != 8) {
    return as_errno(EINVAL);
  }
  int status = 0;
  pid_t pid;
  do {
    pid = waitpid(-1, &status, WNOHANG | __WALL);
  } while (pid < 0 && errno == EINTR);
  if (pid < 0) {
    if (errno == ECHILD) {
      *out_reaped = 0;
      return 0;
    }
    return current_errno();
  }
  if (pid == 0) {
    *out_reaped = 0;
    return 0;
  }
  uint8_t exit[8] = {0, 0, 0, 0, 0, 0, 0, 0};
  if (WIFEXITED(status)) {
    int code = WEXITSTATUS(status);
    exit[0] = 1;
    exit[2] = (uint8_t)((code >> 8) & 0xff);
    exit[3] = (uint8_t)(code & 0xff);
  } else if (WIFSIGNALED(status)) {
    int signal_number = WTERMSIG(status);
    exit[0] = 2;
    exit[1] = WCOREDUMP(status) ? 1 : 0;
    exit[2] = (uint8_t)((signal_number >> 8) & 0xff);
    exit[3] = (uint8_t)(signal_number & 0xff);
  } else {
    // Stopped/continued children are not requested (no WUNTRACED /
    // WCONTINUED): return EINVAL rather than claiming a bogus exit.
    return as_errno(EINVAL);
  }
  memcpy(out_status, exit, 8);
  *out_pid = (uint32_t)pid;
  *out_reaped = 1;
  return 0;
}

// F4 subreaper: become a child subreaper in the calling process.
uint32_t yakuza_ffi_set_subreaper(void) {
  if (prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0) != 0) {
    return current_errno();
  }
  return 0;
}

// C5 delta: block SIGCHLD in the calling thread. Threads started
// afterwards inherit the mask; call it once before any thread starts
// when the caller's signalfd is to receive child exits. The public
// signalfd4 (Rattle std) then delivers them.
uint32_t yakuza_ffi_block_sigchld(void) {
  sigset_t set;
  sigemptyset(&set);
  sigaddset(&set, SIGCHLD);
  // rt_sigprocmask on the calling thread (SIG_BLOCK = 0, sigset size 8):
  // the kernel mask is per thread, so this affects only the caller and
  // the threads it starts afterwards (their inherited mask).
  if (syscall(SYS_rt_sigprocmask, 0, &set, NULL, 8) != 0) {
    return current_errno();
  }
  return 0;
}

// ---------------------------------------------------------------------
// Unit 16-11 (Phase 18 unit 18-02 filing): F3 unshare, F5 identity,
// F6 seccomp load, F7 exec and F16 resource limits. Same rules as every
// listed call: raw errno, no decisions, no retries, no callbacks into
// Rattle, output slots untouched unless the call succeeds (none of
// these has an output slot; exec replaces the process or returns an
// errno).

static uint32_t read_le32(const uint8_t *bytes) {
  return (uint32_t)bytes[0] | ((uint32_t)bytes[1] << 8) |
         ((uint32_t)bytes[2] << 16) | ((uint32_t)bytes[3] << 24);
}

static uint64_t read_le64(const uint8_t *bytes) {
  return (uint64_t)read_le32(bytes) |
         ((uint64_t)read_le32(bytes + 4) << 32);
}

// F3 unshare: create the named namespaces in the calling process. The
// admitted bits are exactly the kernel's namespace clone bits; any
// other bit is EINVAL before any syscall. Zero reaches the kernel as
// unshare(0) (a successful no-op, as the raw syscall defines it).
#define UNSHARE_KNOWN_NAMESPACES                                        \
  ((uint32_t)(CLONE_NEWUSER | CLONE_NEWNS | CLONE_NEWUTS | CLONE_NEWIPC | \
              CLONE_NEWNET | CLONE_NEWCGROUP | CLONE_NEWPID))
uint32_t yakuza_ffi_unshare(uint32_t namespaces) {
  if ((namespaces & ~UNSHARE_KNOWN_NAMESPACES) != 0) {
    return as_errno(EINVAL);
  }
  if (unshare((int)namespaces) != 0) {
    return current_errno();
  }
  return 0;
}

// F5 identity and capability sets. One fixed little-endian span:
//   u32 gid, u32 group_count, group_count * u32 supplementary groups,
//   u32 uid, then five u64 masks in order: bounding, effective,
//   permitted, inheritable, ambient.
// The exact length is 52 + 4 * group_count; anything else is EINVAL
// before scanning the fields or calling a syscall. uid and gid are
// the real, effective and saved ids together; 0xffffffff is refused
// because that is the kernel's "leave unchanged" sentinel in
// setresuid/setresgid, not an identity to apply.
// The order is the kernel's required one:
//   1. setgroups: it needs CAP_SETGID, which a later uid drop clears;
//   2. setresgid: changing gid while the gid change still has its
//      privilege, before the uid change can clear capabilities;
//   3. setresuid: changes the identity; a 0 -> nonzero transition
//      clears permitted/effective/ambient unless PR_SET_KEEPCAPS was
//      set natively by the caller;
//   4. capset (version 3, struct __user_cap_data_struct[2]) installs
//      the final effective/permitted/inheritable masks; capabilities
//      must be installed after the uid change because that change
//      clears them;
//   5. the bounding mask is applied by dropping every capability the
//      mask omits that the kernel still has in the bounding set (the
//      kernel has no operation to add to the bounding set, so a bit
//      already absent stays absent: the result is the subset the
//      kernel allows). This runs after capset so a requested
//      CAP_SETPCAP can be restored first; the kernel returns EPERM if
//      the current effective set lacks it;
//   6. the ambient set is cleared and the requested ambient bits
//      raised; ambient raise requires the capability in both the
//      final permitted and inheritable sets, so it follows capset.
// Every syscall's raw errno is returned immediately (the first
// failure wins); nothing is retried or suppressed, and no trap is
// possible.
uint32_t yakuza_ffi_set_identity(const uint8_t *identity,
                                 size_t identity_len) {
  if (identity == NULL) {
    return as_errno(EINVAL);
  }
  if (identity_len < 52) {
    return as_errno(EINVAL);
  }
  uint32_t gid = read_le32(identity);
  uint32_t group_count = read_le32(identity + 4);
  if (group_count > (uint32_t)INT_MAX) {
    return as_errno(EINVAL);
  }
  uint64_t expected = 52ull + 4ull * (uint64_t)group_count;
  if (expected != (uint64_t)identity_len) {
    return as_errno(EINVAL);
  }
  size_t tail = 8 + (size_t)group_count * 4;
  uint32_t uid = read_le32(identity + tail);
  if (gid == UINT32_MAX || uid == UINT32_MAX) {
    return as_errno(EINVAL);
  }
  uint64_t bounding = read_le64(identity + tail + 4);
  uint64_t effective = read_le64(identity + tail + 12);
  uint64_t permitted = read_le64(identity + tail + 20);
  uint64_t inheritable = read_le64(identity + tail + 28);
  uint64_t ambient = read_le64(identity + tail + 36);

  gid_t *groups = NULL;
  if (group_count > 0) {
    groups = malloc((size_t)group_count * sizeof(gid_t));
    if (groups == NULL) {
      return as_errno(ENOMEM);
    }
    for (uint32_t i = 0; i < group_count; i++) {
      groups[i] = (gid_t)read_le32(identity + 8 + (size_t)i * 4);
    }
  }
  if (syscall(SYS_setgroups, (int)group_count, groups) != 0) {
    uint32_t err = current_errno();
    free(groups);
    return err;
  }
  free(groups);
  gid_t target_gid = (gid_t)gid;
  uid_t target_uid = (uid_t)uid;
  if (syscall(SYS_setresgid, target_gid, target_gid, target_gid) != 0) {
    return current_errno();
  }
  if (syscall(SYS_setresuid, target_uid, target_uid, target_uid) != 0) {
    return current_errno();
  }

  struct __user_cap_header_struct header;
  memset(&header, 0, sizeof(header));
  header.version = _LINUX_CAPABILITY_VERSION_3;
  header.pid = 0;
  struct __user_cap_data_struct data[2];
  memset(data, 0, sizeof(data));
  data[0].effective = (uint32_t)effective;
  data[1].effective = (uint32_t)(effective >> 32);
  data[0].permitted = (uint32_t)permitted;
  data[1].permitted = (uint32_t)(permitted >> 32);
  data[0].inheritable = (uint32_t)inheritable;
  data[1].inheritable = (uint32_t)(inheritable >> 32);
  if (syscall(SYS_capset, &header, data) != 0) {
    return current_errno();
  }

  for (unsigned long cap = 0; cap < 64; cap++) {
    if (((bounding >> cap) & 1ull) != 0) {
      continue;
    }
    int present = prctl(PR_CAPBSET_READ, cap, 0, 0, 0);
    if (present < 0) {
      // EINVAL from PR_CAPBSET_READ means cap is past the kernel's
      // last supported capability; capability numbers are contiguous,
      // so there is nothing further to drop.
      if (errno == EINVAL) {
        break;
      }
      return current_errno();
    }
    if (present == 1 && prctl(PR_CAPBSET_DROP, cap, 0, 0, 0) != 0) {
      return current_errno();
    }
  }

  if (prctl(PR_CAP_AMBIENT, PR_CAP_AMBIENT_CLEAR_ALL, 0, 0, 0) != 0) {
    return current_errno();
  }
  for (unsigned long cap = 0; cap < 64; cap++) {
    if (((ambient >> cap) & 1ull) == 0) {
      continue;
    }
    if (prctl(PR_CAP_AMBIENT, PR_CAP_AMBIENT_RAISE, cap, 0, 0) != 0) {
      return current_errno();
    }
  }
  return 0;
}

// F6 seccomp filter load. `filter` is struct sock_filter bytes (8
// bytes per instruction: u16 code, u8 jt, u8 jf, u32 k, little-endian
// as the x86-64 ABI lays them out). Empty, a length not a multiple of
// 8, or more than BPF_MAXINSNS (4096) instructions is EINVAL before
// any syscall. The shim only fills struct sock_fprog and calls
// seccomp(SECCOMP_SET_MODE_FILTER, 0, &prog): whether the caller may
// install (CAP_SYS_ADMIN in its user namespace or native
// no_new_privs) and whether the program is a valid filter are the
// kernel's answers, returned as its raw errno (EACCES, EINVAL, ...).
uint32_t yakuza_ffi_seccomp_load(const uint8_t *filter, size_t filter_len) {
  if (filter == NULL && filter_len > 0) {
    return as_errno(EINVAL);
  }
  if (filter_len == 0 || filter_len % 8 != 0) {
    return as_errno(EINVAL);
  }
  size_t count = filter_len / 8;
  if (count > (size_t)BPF_MAXINSNS) {
    return as_errno(EINVAL);
  }
  struct sock_filter *insns = malloc(count * sizeof(struct sock_filter));
  if (insns == NULL) {
    return as_errno(ENOMEM);
  }
  memcpy(insns, filter, filter_len);
  struct sock_fprog prog;
  prog.len = (unsigned short)count;
  prog.filter = insns;
  long rc = syscall(SYS_seccomp, SECCOMP_SET_MODE_FILTER, 0, &prog);
  uint32_t err = rc == 0 ? 0 : current_errno();
  free(insns);
  return err;
}

// F7 exec: replace the caller, by path (execve) or by descriptor
// (execveat(dirfd, "", argv, envp, AT_EMPTY_PATH) when flags bit 0 is
// set). Any other flag bit is EINVAL. `path` is the same non-empty
// NUL-terminated wire form of at most 4096 bytes yakuza_ffi_start
// validates; `argv` is the same wire form (argv[0] is the path, then
// NUL-terminated arguments, ended by an empty string or the buffer's
// end); `env` is the list form (the empty buffer is the empty
// environment). This returns only on failure, with the raw errno
// (ENOENT for a missing program, EBADF for a bad dirfd in
// by-descriptor mode, and so on). On success the process image is
// replaced and it never returns.
uint32_t yakuza_ffi_exec(const uint8_t *path, size_t path_len,
                         const uint8_t *argv_bytes, size_t argv_len,
                         const uint8_t *env_bytes, size_t env_len,
                         int32_t dirfd, uint32_t flags) {
  if (flags > 1u) {
    return as_errno(EINVAL);
  }
  if ((path == NULL && path_len > 0) ||
      (argv_bytes == NULL && argv_len > 0) ||
      (env_bytes == NULL && env_len > 0)) {
    return as_errno(EINVAL);
  }
  if (path_len == 0 || path_len > 4096 || path[path_len - 1] != '\0') {
    return as_errno(EINVAL);
  }
  {
    // Same wire validation as start: a lone NUL is rejected, and no
    // embedded NUL may hide trailing bytes after the terminator.
    char *checked = NULL;
    uint32_t err = wire_dup(path, path_len, 0, &checked);
    if (err != 0) {
      return err;
    }
    free(checked);
  }
  char *path_copy = NULL;
  char **argv = build_argv(path, path_len, argv_bytes, argv_len, &path_copy);
  if (argv == NULL) {
    return as_errno(ENOMEM);
  }
  uint32_t err = 0;
  char **envp = build_env(env_bytes, env_len, &err);
  if (envp == NULL) {
    free_argv(argv);
    return err != 0 ? err : as_errno(ENOMEM);
  }
  if (flags & 1u) {
    if (syscall(SYS_execveat, (int)dirfd, "", argv, envp, AT_EMPTY_PATH) !=
        0) {
      err = current_errno();
    }
  } else {
    if (execve(path_copy, argv, envp) != 0) {
      err = current_errno();
    }
  }
  free_argv(argv);
  free_argv(envp);
  return err;
}

// F16 resource limit on the calling process: prlimit64(0, resource,
// &{soft, hard}, NULL). The resource number is passed through (the
// kernel validates it: unknown resource EINVAL, soft > hard EINVAL);
// the shim makes no decisions and the kernel returns its raw errno.
struct yakuza_rlimit64 {
  uint64_t soft;
  uint64_t hard;
};

uint32_t yakuza_ffi_setrlimit(uint32_t resource, uint64_t soft,
                              uint64_t hard) {
  struct yakuza_rlimit64 limit;
  limit.soft = soft;
  limit.hard = hard;
  if (syscall(SYS_prlimit64, 0, (unsigned int)resource, &limit, NULL) != 0) {
    return current_errno();
  }
  return 0;
}
