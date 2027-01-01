// SPDX-License-Identifier: BSD-2-Clause
// The trust list: its text and its two changes (M05-1 §3.2, §3.4). Public keys
// only, so nothing here is secret.
#include <gatewire/gatewire.h>
#include <rt/string.h>

static int nibble(char c)
{
    if (c >= '0' && c <= '9')
        return c - '0';
    if (c >= 'a' && c <= 'f')
        return c - 'a' + 10;
    if (c >= 'A' && c <= 'F')
        return c - 'A' + 10;
    return -1;
}

bool gw_key_parse(const char *s, size_t n, uint8_t key[NOISE_KEY])
{
    if (n != 2 * NOISE_KEY)
        return false;
    for (size_t i = 0; i < NOISE_KEY; i++) {
        int high = nibble(s[2 * i]), low = nibble(s[2 * i + 1]);
        if (high < 0 || low < 0)
            return false;
        key[i] = (uint8_t)(high << 4 | low);
    }
    return true;
}

void gw_key_format(const uint8_t key[NOISE_KEY], char out[2 * NOISE_KEY])
{
    static const char digits[] = "0123456789abcdef";
    for (size_t i = 0; i < NOISE_KEY; i++) {
        out[2 * i] = digits[key[i] >> 4];
        out[2 * i + 1] = digits[key[i] & 15];
    }
}

// Whether the n bytes at s are the word.
static bool is(const char *s, size_t n, const char *word)
{
    return n == strlen(word) && !memcmp(s, word, n);
}

unsigned gw_roles_parse(const char *s, size_t n)
{
    unsigned roles = 0;
    for (size_t start = 0, at = 0; at <= n; at++) {
        if (at < n && s[at] != ',')
            continue;
        unsigned role = is(s + start, at - start, "terminal") ? GW_ROLE_TERMINAL
                        : is(s + start, at - start, "admin")  ? GW_ROLE_ADMIN
                        : is(s + start, at - start, "server") ? GW_ROLE_SERVER
                                                              : 0;
        if (!role || (roles & role))
            return 0;
        roles |= role;
        start = at + 1;
    }
    return roles;
}

bool gw_name_valid(const char *s, size_t n)
{
    if (!n || n > GW_NAME_MAX)
        return false;
    for (size_t i = 0; i < n; i++) {
        bool ok = (s[i] >= 'a' && s[i] <= 'z') || (s[i] >= '0' && s[i] <= '9') || s[i] == '-' ||
                  s[i] == '.';
        if (!ok)
            return false;
    }
    return true;
}

bool gw_role_allows(unsigned roles, unsigned role)
{
    if (roles & GW_ROLE_ADMIN)
        return role == GW_ROLE_ADMIN || role == GW_ROLE_TERMINAL;
    return (roles & GW_ROLE_TERMINAL) && role == GW_ROLE_TERMINAL;
}

// Takes `label` off the front of the line, then the word up to a space or, for
// the last one, the end.
static bool field(const char **at, const char *end, const char *label, bool last, const char **word,
                  size_t *n)
{
    size_t l = strlen(label);
    if ((size_t)(end - *at) < l || memcmp(*at, label, l))
        return false;
    const char *p = *at + l;
    *word = p;
    while (p < end && *p != ' ')
        p++;
    *n = (size_t)(p - *word);
    if (last)
        return p == end;
    if (p == end)
        return false;
    *at = p + 1;
    return true;
}

static bool parse_line(const char *line, size_t length, struct gw_trust_entry *e)
{
    const char *at = line, *end = line + length, *word;
    size_t n;
    if (!field(&at, end, "key=", false, &word, &n) || !gw_key_parse(word, n, e->key))
        return false;
    if (!field(&at, end, "role=", false, &word, &n) || !(e->roles = gw_roles_parse(word, n)))
        return false;
    if (!field(&at, end, "name=", true, &word, &n) || !gw_name_valid(word, n))
        return false;
    memset(e->name, 0, sizeof e->name);
    memcpy(e->name, word, n);
    return true;
}

// The next line of text from *at, without its newline.
static bool next_line(const char *text, size_t n, size_t *at, const char **line, size_t *length)
{
    if (*at >= n)
        return false;
    size_t end = *at;
    while (end < n && text[end] != '\n')
        end++;
    *line = text + *at;
    *length = end - *at;
    *at = end + 1;
    return true;
}

// How many lines that parse have this key.
static unsigned lines_with(const char *text, size_t n, const uint8_t key[NOISE_KEY])
{
    unsigned found = 0;
    const char *line;
    size_t length, at = 0;
    struct gw_trust_entry e;
    while (next_line(text, n, &at, &line, &length)) {
        if (parse_line(line, length, &e) && !memcmp(e.key, key, NOISE_KEY))
            found++;
    }
    return found;
}

void gw_trust_parse(struct gw_trust *t, const char *text, size_t n)
{
    *t = (struct gw_trust){};
    if (n > GW_TRUST_TEXT_MAX) {
        t->skipped = t->first_skipped = 1;
        return;
    }
    const char *line;
    size_t length, at = 0;
    for (unsigned number = 1; next_line(text, n, &at, &line, &length); number++) {
        if (!length)
            continue;
        struct gw_trust_entry e;
        if (parse_line(line, length, &e) && t->count < GW_TRUST_MAX &&
            lines_with(text, n, e.key) == 1) {
            t->entry[t->count++] = e;
            continue;
        }
        if (!t->skipped++)
            t->first_skipped = number;
    }
}

// Appends to out, which has room up to capacity.
static bool put(char *out, size_t capacity, size_t *at, const char *s, size_t n)
{
    if (n > capacity - *at)
        return false;
    memcpy(out + *at, s, n);
    *at += n;
    return true;
}

static bool put_string(char *out, size_t capacity, size_t *at, const char *s)
{
    return put(out, capacity, at, s, strlen(s));
}

bool gw_trust_format(const struct gw_trust *t, char *out, size_t capacity, size_t *length)
{
    size_t at = 0;
    for (unsigned i = 0; i < t->count; i++) {
        const struct gw_trust_entry *e = &t->entry[i];
        char hex[2 * NOISE_KEY];
        gw_key_format(e->key, hex);
        static const char *const words[8] = {
            "",       "terminal",        "admin",        "terminal,admin",
            "server", "terminal,server", "admin,server", "terminal,admin,server"};
        const char *roles = words[e->roles & 7];
        if (!put_string(out, capacity, &at, "key=") || !put(out, capacity, &at, hex, sizeof hex) ||
            !put_string(out, capacity, &at, " role=") || !put_string(out, capacity, &at, roles) ||
            !put_string(out, capacity, &at, " name=") || !put_string(out, capacity, &at, e->name) ||
            !put_string(out, capacity, &at, "\n"))
            return false;
    }
    *length = at;
    return true;
}

const struct gw_trust_entry *gw_trust_find(const struct gw_trust *t, const uint8_t key[NOISE_KEY])
{
    for (unsigned i = 0; i < t->count; i++) {
        if (!memcmp(t->entry[i].key, key, NOISE_KEY))
            return &t->entry[i];
    }
    return nullptr;
}

// Whether any entry but `but` is an admin.
static bool another_admin(const struct gw_trust *t, const struct gw_trust_entry *but)
{
    for (unsigned i = 0; i < t->count; i++) {
        if (&t->entry[i] != but && (t->entry[i].roles & GW_ROLE_ADMIN))
            return true;
    }
    return false;
}

enum gw_trust_result gw_trust_set(struct gw_trust *t, const uint8_t key[NOISE_KEY], unsigned roles,
                                  const char *name, unsigned *lost)
{
    if (lost)
        *lost = 0;
    size_t n = strnlen(name, GW_NAME_MAX + 1);
    if (!roles || (roles & ~(GW_ROLE_TERMINAL | GW_ROLE_ADMIN | GW_ROLE_SERVER)) ||
        !gw_name_valid(name, n))
        return GW_TRUST_BAD;
    const struct gw_trust_entry *found = gw_trust_find(t, key);
    struct gw_trust_entry *e;
    if (found) {
        e = &t->entry[found - t->entry];
        if ((e->roles & GW_ROLE_ADMIN) && !(roles & GW_ROLE_ADMIN) && !another_admin(t, e))
            return GW_TRUST_LAST_ADMIN;
        // What it could do and now cannot: "admin" for "terminal,admin" takes
        // nothing away.
        for (unsigned role = GW_ROLE_TERMINAL; role <= GW_ROLE_ADMIN; role <<= 1) {
            if (lost && gw_role_allows(e->roles, role) && !gw_role_allows(roles, role))
                *lost |= role;
        }
    } else {
        if (t->count == GW_TRUST_MAX)
            return GW_TRUST_FULL;
        e = &t->entry[t->count++];
        memcpy(e->key, key, NOISE_KEY);
    }
    // `name` may be the entry's own.
    char kept[GW_NAME_MAX + 1] = {0};
    memcpy(kept, name, n);
    e->roles = (uint8_t)roles;
    memset(e->name, 0, sizeof e->name);
    memcpy(e->name, kept, n);
    return GW_TRUST_OK;
}

enum gw_trust_result gw_trust_remove(struct gw_trust *t, const uint8_t key[NOISE_KEY])
{
    const struct gw_trust_entry *found = gw_trust_find(t, key);
    if (!found)
        return GW_TRUST_UNKNOWN;
    if ((found->roles & GW_ROLE_ADMIN) && !another_admin(t, found))
        return GW_TRUST_LAST_ADMIN;
    for (size_t i = (size_t)(found - t->entry); i + 1 < t->count; i++)
        t->entry[i] = t->entry[i + 1];
    t->count--;
    return GW_TRUST_OK;
}
