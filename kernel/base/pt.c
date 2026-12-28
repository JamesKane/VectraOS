// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/frame.h>
#include <kbase/pt.h>

#define ENTRIES 512

static uint32_t table_new(struct account *payer, uint64_t *out)
{
    uint32_t status = account_charge(payer, PAGE_SIZE);
    if (status != VX_OK)
        return status;
    *out = frame_alloc(0);
    if (!*out) {
        account_uncharge(payer, PAGE_SIZE);
        return VX_NO_MEMORY;
    }
    return VX_OK;
}

static unsigned index_at(uint64_t va, unsigned level)
{
    return va >> (12 + 9 * (machine_pt_levels() - 1 - level)) & (ENTRIES - 1);
}

uint32_t pt_init(struct pt *pt, struct account *payer)
{
    pt->payer = payer;
    uint32_t status = table_new(payer, &pt->root);
    if (status == VX_OK)
        machine_pt_root_init(pt->root);
    return status;
}

// The leaf slot for va, or null where a table is missing.
static uint64_t *leaf(const struct pt *pt, uint64_t va)
{
    uint64_t *table = machine_phys(pt->root);
    for (unsigned level = 0; level + 1 < machine_pt_levels(); level++) {
        uint64_t e = table[index_at(va, level)];
        if (!machine_pte_present(e))
            return nullptr;
        table = machine_phys(machine_pte_address(e));
    }
    return &table[index_at(va, machine_pt_levels() - 1)];
}

uint32_t pt_map(struct pt *pt, uint64_t va, uint64_t pa, unsigned access, enum pt_type type)
{
    uint64_t *table = machine_phys(pt->root);
    for (unsigned level = 0; level + 1 < machine_pt_levels(); level++) {
        uint64_t *slot = &table[index_at(va, level)];
        if (!machine_pte_present(*slot)) {
            uint64_t below;
            uint32_t status = table_new(pt->payer, &below);
            if (status != VX_OK)
                return status;
            machine_pt_commit(); // the zeroes before the link
            *slot = machine_pte_table(below);
        }
        table = machine_phys(machine_pte_address(*slot));
    }
    table[index_at(va, machine_pt_levels() - 1)] = machine_pte_leaf(pa, access, type, true);
    machine_pt_commit();
    return VX_OK;
}

void pt_unmap(struct pt *pt, uint64_t va)
{
    uint64_t *slot = leaf(pt, va);
    if (slot)
        *slot = 0;
}

void pt_protect(struct pt *pt, uint64_t va, unsigned access)
{
    uint64_t *slot = leaf(pt, va);
    if (!slot || !machine_pte_present(*slot))
        return;
    uint64_t pa = machine_pte_address(*slot);
    enum pt_type type = machine_pte_type(*slot);
    *slot = machine_pte_leaf(pa, access, type, true);
    machine_pt_commit();
}

bool pt_walk(const struct pt *pt, uint64_t va, uint64_t *pa, unsigned *access)
{
    uint64_t *slot = leaf(pt, va);
    if (!slot || !machine_pte_present(*slot))
        return false;
    *pa = machine_pte_address(*slot);
    *access = machine_pte_access(*slot);
    return true;
}

// Frees the tables under `table` and then it, while *step lasts. An entry is
// emptied as its table goes, so the next call passes it. True if `table` went.
static bool destroy(struct pt *pt, uint64_t table, unsigned level, unsigned *step)
{
    if (level + 1 < machine_pt_levels()) {
        uint64_t *e = machine_phys(table);
        unsigned n = level ? ENTRIES : machine_pt_user_entries();
        for (unsigned i = 0; i < n; i++) {
            if (!machine_pte_present(e[i]))
                continue;
            if (!destroy(pt, machine_pte_address(e[i]), level + 1, step))
                return false;
            e[i] = 0;
        }
    }
    if (!*step)
        return false;
    (*step)--;
    frame_free(table, 0);
    account_uncharge(pt->payer, PAGE_SIZE);
    return true;
}

bool pt_destroy(struct pt *pt, unsigned step)
{
    if (pt->root && !destroy(pt, pt->root, 0, &step))
        return false;
    pt->root = 0;
    return true;
}
