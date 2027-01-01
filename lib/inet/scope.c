// SPDX-License-Identifier: BSD-2-Clause
#include <inet/scope.h>
#include <rt/format.h>
#include <rt/string.h>

// '*' alone, or at the end of a part, stands for the rest of that part.
static bool matches(const char *pattern, const char *end, const char *s)
{
    while (pattern < end && *pattern != '*' && *pattern == *s)
        pattern++, s++;
    return pattern < end && *pattern == '*' ? pattern + 1 == end : pattern == end && !*s;
}

// proto!host!port, each part by itself.
static bool dial_matches(const char *pattern, uint32_t address, uint16_t port)
{
    char host[16], number[8];
    size_t h = vx_snprintf(host, sizeof host, "%u.%u.%u.%u", address >> 24, address >> 16 & 255,
                           address >> 8 & 255, address & 255);
    size_t n = vx_snprintf(number, sizeof number, "%u", port);
    host[h] = number[n] = '\0';
    const char *part[3] = {"tcp", host, number};
    for (unsigned i = 0; i < 3; i++) {
        const char *end = pattern;
        while (*end && *end != '!')
            end++;
        if (!matches(pattern, end, part[i]) || (i < 2 ? !*end : *end))
            return false;
        pattern = end + 1;
    }
    return true;
}

bool inet_scope_permits(inet_scope_word *next, const void *ctx, enum inet_scope what,
                        uint32_t address, uint16_t port)
{
    static const char *const names[] = {"dial", "listen", "inspect"};
    size_t at = 0;
    const char *word = next(ctx, &at);
    while (word) {
        bool ours = !strcmp(word, names[what]);
        bool narrows = !strcmp(word, "dial") || !strcmp(word, "listen");
        const char *pattern = nullptr;
        word = next(ctx, &at);
        if (narrows && word && strcmp(word, "dial") && strcmp(word, "listen")) {
            pattern = word;
            word = next(ctx, &at);
        }
        if (!ours)
            continue;
        if (!pattern)
            return true;
        if (what == INET_SCOPE_DIAL && dial_matches(pattern, address, port))
            return true;
        if (what == INET_SCOPE_LISTEN) {
            char number[8];
            size_t n = vx_snprintf(number, sizeof number, "%u", port);
            number[n] = '\0';
            if (matches(pattern, pattern + strlen(pattern), number))
                return true;
        }
    }
    return false;
}
