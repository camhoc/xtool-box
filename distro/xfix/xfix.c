// SPDX-License-Identifier: GPL-3.0-only
// libxfix.so, loaded into every Linux program through /etc/ld.so.preload.
//
// On iOS the engine passes access(path, X_OK) to the host, and the iOS sandbox answers "no" for
// every regular file, although running the file works. Programs that ask before they run a tool
// (swift-driver, SwiftPM, clang, gcc, bash's "test -x") then report the tool as missing.
// This answers X_OK for regular files from the file's mode bits instead.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

static int real_access(int dirfd, const char *path, int mode, int flags) {
    long r = syscall(SYS_faccessat2, dirfd, path, mode, flags);
    if (r < 0 && (errno == ENOSYS || errno == EINVAL || errno == EOPNOTSUPP))
        r = syscall(SYS_faccessat, dirfd, path, mode);
    return (int)r;
}

static int fixed_access(int dirfd, const char *path, int mode, int flags) {
    int r = real_access(dirfd, path, mode, flags);
    if (r == 0 || mode == F_OK || !(mode & X_OK)) return r;
    int saved = errno;
    struct stat st;
    if (syscall(SYS_newfstatat, dirfd, path, &st, flags & AT_SYMLINK_NOFOLLOW) != 0 ||
        !S_ISREG(st.st_mode) || !(st.st_mode & 0111)) {
        errno = saved;
        return -1;
    }
    int rest = mode & ~X_OK;
    if (rest == 0) { errno = saved; return 0; }
    return real_access(dirfd, path, rest, flags);
}

int access(const char *path, int mode) { return fixed_access(AT_FDCWD, path, mode, 0); }
int faccessat(int dirfd, const char *path, int mode, int flags) { return fixed_access(dirfd, path, mode, flags); }
int euidaccess(const char *path, int mode) { return fixed_access(AT_FDCWD, path, mode, AT_EACCESS); }
int eaccess(const char *path, int mode) { return fixed_access(AT_FDCWD, path, mode, AT_EACCESS); }
