// SPDX-License-Identifier: BSD-2-Clause
#include <pushcheck/pushcheck.h>
#include <rt/string.h>

#define GATE_PORT 17019u // gate's: a pushed program may not take its place

// "dial [pattern]" and "listen N": N a port, not gate's and not a pattern, so
// that it cannot stand in for a service of the remote set. No "inspect": the
// word after dial is its pattern, proto!host!port, and nothing else.
static const char *net_words(const char *const *word, unsigned count)
{
    for (unsigned i = 0; i < count; i++) {
        if (!strcmp(word[i], "dial")) {
            if (i + 1 < count && strcmp(word[i + 1], "dial") && strcmp(word[i + 1], "listen")) {
                unsigned parts = 1;
                for (const char *p = word[++i]; *p; p++)
                    parts += *p == '!';
                if (parts != 3)
                    return "a dial pattern that is not proto!host!port";
            }
            continue;
        }
        if (strcmp(word[i], "listen"))
            return "a grant of net other than dial and listen";
        unsigned port = 0;
        const char *p = i + 1 < count ? word[++i] : "";
        while (*p >= '0' && *p <= '9' && port <= 65535)
            port = port * 10 + (unsigned)(*p++ - '0');
        if (*p || !port || port > 65535 || port == GATE_PORT)
            return "a listen that is not for one port, or is gate's";
    }
    return nullptr;
}

const char *push_manifest_refused(const struct manifest *m, const char *program)
{
    if (strcmp(m->service, program) || !m->program || strcmp(m->program, program))
        return "its service and program are not its name";
    if (m->resources)
        return "a resource";
    if (m->exports || m->per_client || m->srv || m->loads || m->push || m->early || m->until ||
        m->preferences || m->test || m->restart != MANIFEST_RESTART_NEVER || m->app ||
        m->shutdown_file || m->priority >= 0 || m->env_count)
        return "a directive a pushed program may not use";
    for (unsigned i = 0; i < m->wire_count; i++) {
        const struct manifest_wire *w = &m->wires[i];
        if (!w->name || (strcmp(w->service, "log") && strcmp(w->service, "net")))
            return "a service other than log and net";
        // Each wire is a grant of its own, and net bounds conversations by grant.
        for (unsigned j = 0; j < i; j++) {
            if (!strcmp(m->wires[j].service, w->service))
                return "two wires to one service";
        }
    }
    for (unsigned i = 0; i < m->grant_count; i++) {
        const struct manifest_grant *g = &m->grants[i];
        if (strcmp(g->service, "net"))
            return "a grant of a service other than net";
        const char *why = net_words(&m->words[g->first], g->count);
        if (why)
            return why;
    }
    return nullptr;
}
