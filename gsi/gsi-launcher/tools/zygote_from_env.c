/*
 * Zygote launcher for a guest that already supplies its derived classpath.
 * Build: cc -std=c11 -O2 -Wall -Wextra -Werror -static -o zygote_exec zygote_from_env.c
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <linux/magic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/vfs.h>
#include <unistd.h>

static int has_classpaths(void) {
    const char *names[] = {"BOOTCLASSPATH", "DEX2OATBOOTCLASSPATH", "SYSTEMSERVERCLASSPATH"};
    for (size_t i = 0; i < sizeof(names) / sizeof(*names); i++) {
        const char *value = getenv(names[i]);
        if (value == NULL || *value == '\0') {
            fprintf(stderr, "Missing guest variable %s\n", names[i]);
            return 0;
        }
    }
    return 1;
}

/* Require a separate tmpfs mount of /dev/socket without propagation tags. */
static int private_socket_mount(void) {
    struct statfs fs;
    if (statfs("/dev/socket", &fs) < 0 || (unsigned long)fs.f_type != TMPFS_MAGIC) return 0;

    FILE *mountinfo = fopen("/proc/self/mountinfo", "r");
    if (mountinfo == NULL) return 0;

    char *line = NULL;
    size_t size = 0;
    int found = 0;
    while (getline(&line, &size, mountinfo) >= 0) {
        char *save;
        char *field = strtok_r(line, " ", &save);
        for (int i = 0; i < 4 && field != NULL; i++) field = strtok_r(NULL, " ", &save);
        if (field == NULL) continue;
        if (strcmp(field, "/postinstall") == 0 || strncmp(field, "/postinstall/", 13) == 0) {
            found = 0;
            break;
        }
        if (strcmp(field, "/dev/socket") != 0) continue;
        field = strtok_r(NULL, " ", &save); /* mount options */
        field = field != NULL ? strtok_r(NULL, " ", &save) : NULL;
        /* A private mount has no optional propagation fields. */
        const char *kind = field != NULL && strcmp(field, "-") == 0
            ? strtok_r(NULL, " ", &save) : NULL;
        found = kind != NULL && strcmp(kind, "tmpfs") == 0;
    }
    free(line);
    fclose(mountinfo);
    return found;
}

/* The launcher shell can leave extra descriptors for the takeover log open.
 * Zygote only accepts its own sockets and allowlisted descriptors on fork. */
static int close_inherited_descriptors(void) {
    DIR *fds = opendir("/proc/self/fd");
    if (fds == NULL) return -1;

    int directory_fd = dirfd(fds);
    for (;;) {
        errno = 0;
        const struct dirent *entry = readdir(fds);
        if (entry == NULL) {
            int failure = errno;
            int result = closedir(fds);
            if (failure == 0) return result;
            errno = failure;
            return -1;
        }
        char *end;
        long fd = strtol(entry->d_name, &end, 10);
        if (*end == '\0' && fd >= 3 && fd <= INT_MAX && fd != directory_fd) {
            close((int)fd);
        }
    }
}

static int redirect_standard_streams(void) {
    int null_fd = open("/dev/null", O_RDWR);
    if (null_fd < 0) return -1;

    for (int stream = STDIN_FILENO; stream <= STDERR_FILENO; stream++) {
        if (dup2(null_fd, stream) < 0) {
            int failure = errno;
            if (null_fd > STDERR_FILENO) close(null_fd);
            errno = failure;
            return -1;
        }
    }
    if (null_fd > STDERR_FILENO) close(null_fd);
    return 0;
}

static int create_socket(const char *path, const char *env_name, uid_t uid, gid_t gid) {
    struct sockaddr_un address = {.sun_family = AF_UNIX};
    int length = snprintf(address.sun_path, sizeof(address.sun_path), "%s", path);
    if (length < 0 || (size_t)length >= sizeof(address.sun_path)) {
        errno = ENAMETOOLONG;
        return -1;
    }

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    if (bind(fd, (struct sockaddr *)&address, sizeof(address)) < 0) {
        int failure = errno;
        close(fd);
        errno = failure;
        return -1;
    }

    char number[24];
    snprintf(number, sizeof(number), "%d", fd);
    struct stat result;
    if (chown(path, uid, gid) < 0 || chmod(path, 0660) < 0 || lstat(path, &result) < 0) {
        goto fail;
    }
    if (!S_ISSOCK(result.st_mode) || (result.st_mode & 0777) != 0660 ||
        result.st_uid != uid || result.st_gid != gid) {
        errno = EACCES;
        goto fail;
    }
    if (listen(fd, 16) < 0 || setenv(env_name, number, 1) < 0) goto fail;
    return fd;

fail: {
        int failure = errno;
        close(fd);
        unlink(path);
        errno = failure;
        return -1;
    }
}

int main(int argc, char **argv) {
    if (!has_classpaths()) return 1;
    if (argc == 2 && strcmp(argv[1], "--check-classpath") == 0) return 0;
    if (argc != 1) return 2;

    if (!private_socket_mount()) {
        fprintf(stderr, "A private guest tmpfs at /dev/socket and detached host root are required\n");
        return 1;
    }
    if (close_inherited_descriptors() < 0) {
        perror("close inherited Zygote descriptors");
        return 1;
    }
    const char *zygote = "/dev/socket/zygote";
    const char *usap = "/dev/socket/usap_pool_primary";
    mode_t previous_umask = umask(0077);
    int zfd = create_socket(zygote, "ANDROID_SOCKET_zygote", 0, 1000);
    if (zfd < 0) {
        perror(zygote);
        return 1;
    }
    int ufd = create_socket(usap, "ANDROID_SOCKET_usap_pool_primary", 0, 1000);
    if (ufd < 0) {
        perror(usap);
        close(zfd);
        unlink(zygote);
        return 1;
    }

    /* ART can duplicate stderr during startup. Give it /dev/null like init
     * does, and keep the takeover log only for reporting a failed exec. */
    int log_fd = fcntl(STDERR_FILENO, F_DUPFD_CLOEXEC, 3);
    if (redirect_standard_streams() < 0) {
        if (log_fd >= 0) dprintf(log_fd, "redirect Zygote streams: %s\n", strerror(errno));
    } else {
        umask(previous_umask);
        execl("/system/bin/app_process64", "/system/bin/app_process64", "-Xzygote",
              "/system/bin", "--zygote", "--start-system-server", "--socket-name=zygote",
              (char *)NULL);
        if (log_fd >= 0) dprintf(log_fd, "/system/bin/app_process64: %s\n", strerror(errno));
    }
    if (log_fd >= 0) close(log_fd);
    close(ufd);
    close(zfd);
    unlink(usap);
    unlink(zygote);
    return 1;
}
