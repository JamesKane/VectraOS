// SPDX-License-Identifier: BSD-2-Clause
#include <fcntl.h>
#include <sys/file.h>
#include <unistd.h>
#include "ops.h"
#include "push.h"
#include "remote.h"
#include "vx.h"

static const char usage[] =
    "usage: vx build|test|boot|check|repro [--arch arm64|amd64]"
    " [--release] [--control] [--slots] [--exit]"
    " | telemetry [--site [PATH]]\n"
    "       vx key | status|log|... NODE\n"
    "       vx push|run|warmboot NODE ... [--no-faults]\n"
    "       vx update NODE [--stage] [--no-faults] [tries=N] [mode=M]\n"
    "       vx batch NODE FILE | host-boot NODE REASON | record\n"
    "       vx disk NAME OUT [--esp DIR] [--net FILE] [--dry] [--installed] | node NAME ADDRESS\n"
    "       vx board test NODE FILE serial=DEVICE";

// The first line of a tool's --version.
static const char *version(const char *path)
{
    struct list a = {};
    push(&a, path);
    push(&a, "--version");
    char *out = capture(&a);
    out[strcspn(out, "\n")] = '\0';
    return out;
}

static void find_tools(struct tools *t)
{
    const char *llvm = getenv("VX_LLVM_BIN"), *lld = getenv("VX_LLD_BIN");
    if (!llvm || !lld)
        die("run vx through ./vx");
    t->clang = fmt("%s/clang", llvm);
    t->ar = fmt("%s/llvm-ar", llvm);
    t->format = fmt("%s/clang-format", llvm);
    t->ld = fmt("%s/ld.lld", lld);
    t->lld_link = fmt("%s/lld-link", lld);
    t->clang_version = version(t->clang);
    t->lld_version = version(t->ld);
    char root[1024];
    if (!getcwd(root, sizeof root))
        die("no working directory");
    t->root = fmt("%s", root);
}

static void lock(const char *build_dir)
{
    const char *path = fmt("%s/lock", build_dir);
    make_dirs(path);
    int fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0666);
    if (fd < 0 || flock(fd, LOCK_EX | LOCK_NB))
        die("another vx is running in this tree");
}

static int run_tests(struct config *c)
{
    struct list exes = {};
    build_tests(c, &exes);
    // At once, one per processor; each one's output is kept and printed in order.
    long cores = sysconf(_SC_NPROCESSORS_ONLN);
    size_t jobs = cores < 1 ? 1 : cores > 64 ? 64 : (size_t)cores;
    struct {
        int pid, status;
    } *run = calloc(exes.n ? exes.n : 1, sizeof *run);
    if (!run)
        die("out of memory");
    int failed = 0;
    size_t next = 0, running = 0, printed = 0;
    while (printed < exes.n) {
        while (running < jobs && next < exes.n) {
            struct list a = {};
            push(&a, exes.v[next]);
            int fd =
                open(fmt("%s.log", exes.v[next]), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0666);
            if (fd < 0)
                die("%s.log: not written", exes.v[next]);
            run[next++].pid = spawn(a.v, fd, fd);
            close(fd);
            running++;
        }
        int status = 0, pid = wait_any(&status);
        for (size_t i = 0; i < next; i++) {
            if (run[i].pid != pid)
                continue;
            run[i] = (typeof(*run)){-1, status};
            running--;
        }
        for (; printed < next && run[printed].pid < 0; printed++) {
            size_t size;
            char *log = read_file(fmt("%s.log", exes.v[printed]), &size);
            fwrite(log, 1, size, stdout);
            if (run[printed].status) {
                fflush(stdout);
                fprintf(stderr, "vx: FAILED %s\n", exes.v[printed]);
                failed++;
            }
        }
    }
    free(run);
    test_probes(c);
    printf("vx: %zu test programs, %d failed; stack probes present\n", exes.n, failed);
    return failed ? 1 : 0;
}

// Builds twice into two places and lists what differs.
static int repro(struct config *c)
{
    struct list first = {}, second = {};
    const char *base = c->build_dir;
    const char *a = fmt("%s/repro/a", base), *b = fmt("%s/repro/b", base);
    struct list rm = {};
    push(&rm, "/bin/rm");
    push(&rm, "-rf");
    push(&rm, fmt("%s/repro", base));
    run_checked(&rm);
    c->build_dir = a;
    build_all(c);
    c->build_dir = b;
    build_all(c);
    find_files(&first, a, "");
    find_files(&second, b, "");
    int differ = 0, compared = 0;
    for (size_t i = 0; i < first.n; i++) {
        const char *name = first.v[i];
        const char *dot = strrchr(name, '.');
        if (dot && (!strcmp(dot, ".cmd") || !strcmp(dot, ".d")))
            continue;
        size_t x, y;
        char *p = read_file(fmt("%s/%s", a, name), &x);
        char *q = read_file(fmt("%s/%s", b, name), &y);
        compared++;
        if (!q || x != y || memcmp(p, q, x)) {
            printf("differs: %s\n", name);
            differ++;
        }
        free(p);
        free(q);
    }
    printf("vx: %d outputs compared, %d differ\n", compared, differ);
    return differ || first.n != second.n;
}

static struct config config = {.variant = "debug", .arches = ARCH_ARM64 | ARCH_AMD64};

const char *tree_root(void)
{
    static char root[1024];
    if (!*root && !getcwd(root, sizeof root))
        die("no working directory");
    return root;
}

struct config *tree_config(void)
{
    static bool ready;
    if (!ready) {
        find_tools(&config.tools);
        config.build_dir = fmt("%s/build", config.tools.root);
        lock(config.build_dir);
        load_graph(&config.graph);
        ready = true;
    }
    return &config;
}

// `update NODE [--stage] [tries=N] [mode=M]` and `update-loader NODE`: this tree
// built for the node, then pushed (remote.c takes what is built already, with
// from=).
static int update(int argc, char **argv)
{
    bool loader = !strcmp(argv[0], "update-loader"), stage = false;
    const char *node = nullptr, *arch = nullptr, *settings[4];
    unsigned count = 0;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--release"))
            config.variant = "release";
        else if (!loader && !strcmp(argv[i], "--stage"))
            stage = true;
        else if (!strcmp(argv[i], "--arch") && i + 1 < argc &&
                 (!strcmp(argv[i + 1], "arm64") || !strcmp(argv[i + 1], "amd64")))
            arch = argv[++i];
        else if (!node)
            node = argv[i];
        else if (!loader && count < 4)
            settings[count++] = argv[i];
        else
            die("%s", usage);
    }
    if (!node)
        die("%s", usage);
    if (!arch) {
        static char text[16384];
        const char *client = base_client(node);
        enum node_answer answer = push_status(node, text, sizeof text, 0);
        if (answer != NODE_OK_ANSWER &&
            (!client ||
             base_run(client, (const char *const[]){"status", node, nullptr}, text, sizeof text)))
            die("the node did not say its architecture; give --arch");
        arch = strstr(text, "arch=amd64") ? "amd64" : "arm64";
    }
    struct config *c = tree_config();
    c->arches = !strcmp(arch, "arm64") ? ARCH_ARM64 : ARCH_AMD64;
    build_all(c);
    struct remote_file file[REMOTE_SLOT_FILES];
    if (loader) {
        update_loader_file(c, arch, &file[0]);
        return remote_update_loader(node, &file[0]);
    }
    char *stamp = update_files(c, arch, nullptr, file);
    printf("build %s\n", stamp);
    fflush(stdout);
    return flow_update(node, settings, count, file, REMOTE_SLOT_FILES, stage);
}

// `node NAME ADDRESS`: where the node `disk` made answers, for status, log,
// warmboot and the rest.
static int node(int argc, char **argv)
{
    if (argc != 3)
        die("usage: vx node NAME ADDRESS");
    uint8_t private[32], public[32];
    remote_node_key(argv[1], private, public);
    remote_node_set(argv[1], argv[2], public);
    return 0;
}

#define DISK_USAGE                                                                                 \
    "usage: vx disk NAME OUT [--esp DIR] [--net FILE] [--arch A] [--release] [--stray | --dry | "  \
    "--cuts]"                                                                                      \
    " [--installed, with --esp: OUT is then the record partition]"

// `disk NAME OUT`: this tree as the disk of the node NAME, trusting this host.
static int disk(int argc, char **argv)
{
    const char *name = nullptr, *out = nullptr, *esp = nullptr, *net = nullptr, *arch = "arm64";
    bool stray = false, dry = false, cuts = false, installed = false;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--release"))
            config.variant = "release";
        else if (!strcmp(argv[i], "--arch") && i + 1 < argc &&
                 (!strcmp(argv[i + 1], "arm64") || !strcmp(argv[i + 1], "amd64")))
            arch = argv[++i];
        else if (!strcmp(argv[i], "--esp") && i + 1 < argc)
            esp = argv[++i];
        else if (!strcmp(argv[i], "--net") && i + 1 < argc)
            net = argv[++i];
        else if (!strcmp(argv[i], "--stray"))
            stray = true;
        else if (!strcmp(argv[i], "--dry"))
            dry = true;
        else if (!strcmp(argv[i], "--cuts"))
            cuts = true;
        else if (!strcmp(argv[i], "--installed"))
            installed = true;
        else if (!name)
            name = argv[i];
        else if (!out)
            out = argv[i];
        else
            die(DISK_USAGE);
    }
    if (!out || stray + dry + cuts > 1 || (installed && !esp))
        die(DISK_USAGE);
    struct node_contents contents = {
        .stray = stray, .dry = dry, .cuts = cuts, .installed = installed};
    uint8_t public[32], host[32];
    remote_node_key(name, contents.key, public);
    remote_host_public(host);
    char hex[65] = {};
    for (unsigned i = 0; i < 32; i++)
        snprintf(hex + 2 * i, 3, "%02x", host[i]);
    contents.trust = fmt("key=%s role=admin name=host\n", hex);
    if (net && !(contents.net = read_file(net, nullptr)))
        die("cannot read %s", net);
    struct config *c = tree_config();
    c->arches = !strcmp(arch, "arm64") ? ARCH_ARM64 : ARCH_AMD64;
    build_all(c);
    node_disk(c, arch, &contents, out, esp);
    if (installed) {
        printf("vx: %s holds %s's ESP files; write %s to its 1 MiB record partition\n", esp, name,
               out);
        return 0;
    }
    printf("vx: %s is %s's disk: write it to a whole stick (dd), and once the node has an\n"
           "vx: address, `vx node %s ADDRESS`\n",
           out, name, name);
    return 0;
}

int main(int argc, char **argv)
{
    if (argc < 2)
        die("%s", usage);
    const char *command = argv[1];
    char self[4096];
    vx_self_path = realpath(argv[0], self) ? fmt("%s", self) : argv[0];
    // Taken out here, for the commands that push what may be the remote set.
    if (!strcmp(command, "push") || !strcmp(command, "warmboot") || !strcmp(command, "update")) {
        int kept = 2;
        for (int i = 2; i < argc; i++) {
            if (!strcmp(argv[i], "--no-faults"))
                no_faults = true;
            else
                argv[kept++] = argv[i];
        }
        argc = kept;
        argv[argc] = nullptr;
    }
    if (!strcmp(command, "telemetry"))
        return telemetry(argc - 2, argv + 2);        // builds nothing, so takes no lock
    int remote = record_command(argc - 1, argv + 1); // nor does recording
    if (remote < 0)
        remote = push_command(argc - 1, argv + 1); // nor does talking to a node
    if (remote < 0)
        remote = remote_command(argc - 1, argv + 1);
    if (remote >= 0)
        return remote;
    if (!strcmp(command, "update") || !strcmp(command, "update-loader"))
        return update(argc - 1, argv + 1);
    if (!strcmp(command, "disk"))
        return disk(argc - 1, argv + 1);
    if (!strcmp(command, "node"))
        return node(argc - 1, argv + 1);
    for (int i = 2; i < argc; i++) {
        if (!strcmp(argv[i], "--release"))
            config.variant = "release";
        else if (!strcmp(argv[i], "--control"))
            config.control = true;
        else if (!strcmp(argv[i], "--slots"))
            config.slots = true;
        else if (!strcmp(argv[i], "--exit"))
            config.exit = true;
        else if (!strcmp(argv[i], "--arch") && i + 1 < argc && !strcmp(argv[i + 1], "arm64"))
            config.arches = ARCH_ARM64, i++;
        else if (!strcmp(argv[i], "--arch") && i + 1 < argc && !strcmp(argv[i + 1], "amd64"))
            config.arches = ARCH_AMD64, i++;
        else
            die("%s", usage);
    }
    struct config *c = tree_config();

    if (!strcmp(command, "build")) {
        build_all(c);
        return 0;
    }
    if (!strcmp(command, "test"))
        return run_tests(c);
    if (!strcmp(command, "check"))
        return check(c);
    if (!strcmp(command, "repro"))
        return repro(c);
    if (!strcmp(command, "boot")) {
        build_all(c);
        return boot(c);
    }
    die("%s", usage);
}
