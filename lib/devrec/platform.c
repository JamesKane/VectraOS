// SPDX-License-Identifier: BSD-2-Clause
// What firmware gets wrong or does not say, by board and device, each with its
// source. A data file takes this table's place with a second board.
#include <devrec/devrec.h>
#include <rt/string.h>

static const struct ordered {
    const char *oem, *table;
    uint8_t class_code, subclass, progif;
} ordered[] = {
    // Orange Pi 6 Plus (CIX Sky1): NVMe behind the SMMU runs with relaxed
    // ordering off. The board record of the original
    // (docs/boards/orangepi-6-plus/README.md, "NVMe"), as FreeBSD sets it.
    {"CIXTEK", "SKY1EDK2", 0x01, 0x08, 0x02},
};

bool devrec_ordered(const char oem[6], const char table[8], const struct pci_function *f)
{
    for (size_t i = 0; i < sizeof ordered / sizeof *ordered; i++) {
        const struct ordered *e = &ordered[i];
        if (!memcmp(oem, e->oem, 6) && !memcmp(table, e->table, 8) &&
            f->class_code == e->class_code && f->subclass == e->subclass && f->progif == e->progif)
            return true;
    }
    return false;
}
