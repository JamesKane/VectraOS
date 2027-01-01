// SPDX-License-Identifier: BSD-2-Clause
#include <dirent.h>
#include <errno.h>
#include <signal.h>
#include <spawn.h>
#include <stdarg.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>
#include "vx.h"

extern char **environ;

void die(const char *format, ...)
{
    va_list ap;
    va_start(ap, format);
    fputs("vx: ", stderr);
    vfprintf(stderr, format, ap);
    fputc('\n', stderr);
    va_end(ap);
    exit(1);
}

void *xalloc(size_t n)
{
    void *p = calloc(1, n ? n : 1);
    if (!p)
        die("out of memory");
    return p;
}

char *fmt(const char *format, ...)
{
    va_list ap;
    va_start(ap, format);
    int n = vsnprintf(nullptr, 0, format, ap);
    va_end(ap);
    char *s = xalloc((size_t)n + 1);
    va_start(ap, format);
    vsnprintf(s, (size_t)n + 1, format, ap);
    va_end(ap);
    if (n > 4096)
        die("string too long: %.100s...", s);
    return s;
}

void push(struct list *l, const char *s)
{
    if (l->n + 2 > l->cap) {
        l->cap = l->cap ? l->cap * 2 : 16;
        char **v = xalloc(l->cap * sizeof *v);
        if (l->n)
            memcpy(v, l->v, l->n * sizeof *v);
        free(l->v);
        l->v = v;
    }
    l->v[l->n++] = s ? fmt("%s", s) : nullptr;
    l->v[l->n] = nullptr; // so that v serves as an argv
}

void push_all(struct list *l, const struct list *from)
{
    for (size_t i = 0; i < from->n; i++)
        push(l, from->v[i]);
}

static int by_name(const void *a, const void *b)
{
    return strcmp(*(char *const *)a, *(char *const *)b);
}

void sort_list(struct list *l)
{
    if (l->n)
        qsort(l->v, l->n, sizeof *l->v, by_name);
}

char *read_file(const char *path, size_t *size)
{
    FILE *f = fopen(path, "rb");
    if (!f)
        return nullptr;
    size_t cap = 1 << 16, n = 0;
    char *data = xalloc(cap);
    for (;;) {
        n += fread(data + n, 1, cap - n - 1, f);
        if (n < cap - 1)
            break;
        data = realloc(data, cap *= 2);
        if (!data || cap > 1u << 28)
            die("%s: too large", path);
    }
    if (ferror(f))
        die("%s: read error", path);
    fclose(f);
    data[n] = '\0';
    if (size)
        *size = n;
    return data;
}

void make_dirs(const char *path)
{
    char *p = fmt("%s", path);
    for (char *s = p + 1; (s = strchr(s, '/')); s++) {
        *s = '\0';
        if (mkdir(p, 0777) && errno != EEXIST)
            die("%s: %s", p, strerror(errno));
        *s = '/';
    }
}

void write_file(const char *path, const void *data, size_t size)
{
    size_t old_size;
    char *old = read_file(path, &old_size);
    bool same = old && old_size == size && !memcmp(old, data, size);
    free(old);
    if (same)
        return;
    make_dirs(path);
    char *tmp = fmt("%s.tmp", path);
    FILE *f = fopen(tmp, "wb");
    if (!f || fwrite(data, 1, size, f) != size || fclose(f) || rename(tmp, path))
        die("cannot write %s", path);
}

bool exists(const char *path)
{
    struct stat s;
    return !stat(path, &s);
}

static void walk(struct list *out, const char *dir, const char *below, const char *suffix)
{
    char *path = *below ? fmt("%s/%s", dir, below) : fmt("%s", dir);
    DIR *d = opendir(path);
    if (!d)
        return;
    for (struct dirent *e; (e = readdir(d));) {
        if (e->d_name[0] == '.')
            continue;
        char *rel = *below ? fmt("%s/%s", below, e->d_name) : fmt("%s", e->d_name);
        struct stat s;
        if (stat(fmt("%s/%s", dir, rel), &s))
            continue;
        size_t n = strlen(rel), k = strlen(suffix);
        if (S_ISDIR(s.st_mode))
            walk(out, dir, rel, suffix);
        else if (n >= k && !strcmp(rel + n - k, suffix))
            push(out, rel);
    }
    closedir(d);
}

void find_files(struct list *out, const char *dir, const char *suffix)
{
    walk(out, dir, "", suffix);
    sort_list(out);
}

static volatile sig_atomic_t children[256];
static volatile sig_atomic_t workers[256]; // forks of vx: asked, not killed

static void interrupted(int sig)
{
    for (int i = 0; i < 256; i++) {
        if (children[i])
            kill(children[i], SIGKILL);
        if (workers[i])
            kill(workers[i], SIGTERM);
    }
    _exit(128 + sig);
}

static void forget(int pid)
{
    for (int i = 0; i < 256; i++) {
        if (children[i] == pid)
            children[i] = 0;
        if (workers[i] == pid)
            workers[i] = 0;
    }
}

static void handle_interrupts(void)
{
    signal(SIGINT, interrupted);
    signal(SIGTERM, interrupted);
}

int fork_worker(void)
{
    handle_interrupts();
    fflush(stdout);
    fflush(stderr);
    int pid = fork();
    if (pid < 0)
        die("cannot fork");
    if (!pid) {
        // The parent's children are not this one's to end.
        for (int i = 0; i < 256; i++)
            children[i] = workers[i] = 0;
        return 0;
    }
    for (int i = 0; i < 256; i++) {
        if (!workers[i]) {
            workers[i] = pid;
            break;
        }
    }
    return pid;
}

int spawn(char *const argv[], int out_fd, int err_fd)
{
    handle_interrupts();
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    if (out_fd >= 0)
        posix_spawn_file_actions_adddup2(&actions, out_fd, 1);
    if (err_fd >= 0)
        posix_spawn_file_actions_adddup2(&actions, err_fd, 2);
    pid_t pid;
    int error = posix_spawn(&pid, argv[0], &actions, nullptr, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    if (error)
        die("%s: %s", argv[0], strerror(error));
    for (int i = 0; i < 256; i++) {
        if (!children[i]) {
            children[i] = pid;
            break;
        }
    }
    return pid;
}

int wait_any(int *status)
{
    pid_t pid = waitpid(-1, status, 0);
    if (pid > 0)
        forget(pid);
    return pid;
}

int wait_child(int pid)
{
    int status = 0;
    if (waitpid(pid, &status, 0) != pid)
        return -1;
    forget(pid);
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

void kill_child(int pid)
{
    kill(pid, SIGKILL);
    waitpid(pid, nullptr, 0);
    forget(pid);
}

static void wait_for(int pid, const char *what)
{
    int status;
    if (waitpid(pid, &status, 0) != pid || !WIFEXITED(status) || WEXITSTATUS(status))
        die("%s failed", what);
    forget(pid);
}

void run_checked(const struct list *argv)
{
    wait_for(spawn(argv->v, -1, -1), argv->v[0]);
}

char *capture(const struct list *argv)
{
    int fd[2];
    if (pipe(fd))
        die("pipe: %s", strerror(errno));
    int pid = spawn(argv->v, fd[1], -1);
    close(fd[1]);
    size_t cap = 1 << 16, n = 0;
    char *out = xalloc(cap);
    for (ssize_t got; (got = read(fd[0], out + n, cap - n - 1)) > 0;) {
        n += (size_t)got;
        if (n == cap - 1 && !(out = realloc(out, cap *= 2)))
            die("out of memory");
    }
    out[n] = '\0';
    close(fd[0]);
    wait_for(pid, argv->v[0]);
    return out;
}
