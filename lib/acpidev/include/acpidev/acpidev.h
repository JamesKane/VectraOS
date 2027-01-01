// SPDX-License-Identifier: BSD-2-Clause
// Device records from the ACPI namespace (M06-1 §3.3). The `acpi` program
// writes them; devmgr reads them, and believes nothing it has not checked.
#pragma once
#include <stddef.h>
#include <stdint.h>

#define ACPIDEV_MAGIC 0x56444341u // "ACDV"
#define ACPIDEV_BYTES (256u << 10)
#define ACPIDEV_RECORDS 512
#define ACPIDEV_RESOURCES 32
#define ACPIDEV_PROPERTIES 32
#define ACPIDEV_PROPERTY_BYTES 2048 // of one record's text
#define ACPIDEV_PATH 64
#define ACPIDEV_ID 16
#define ACPIDEV_CIDS 4

enum : uint32_t { // of the answer
    ACPIDEV_COMPLETE = 1,
    ACPIDEV_TRUNCATED = 2,
    ACPIDEV_HOST_LOST = 4, // what was dropped or cut was a host bridge's
};

enum : uint32_t {     // of a record
    ACPIDEV_HOST = 1, // PNP0A08
    ACPIDEV_STATUS_UNKNOWN = 2,
    ACPIDEV_CRS_FAILED = 4, // there is a _CRS and it was not read whole
    ACPIDEV_COHERENT_KNOWN = 8,
    ACPIDEV_COHERENT = 16,
    ACPIDEV_HAS_ADR = 32,
    ACPIDEV_BUS_UNKNOWN = 64, // there is a _SEG or _BBN and it was not read
};

enum acpidev_kind : uint8_t {
    ACPIDEV_MEMORY,
    ACPIDEV_IO,
    ACPIDEV_BUS,
    ACPIDEV_IRQ, // base is its number
};

enum : uint8_t {          // of a resource
    ACPIDEV_PRODUCED = 1, // forwarded to what is below, not used by the device
    ACPIDEV_LEVEL = 2,
    ACPIDEV_LOW = 4,
    ACPIDEV_SHARED = 8,
};

struct acpidev_header {
    uint32_t magic, count, flags, bytes; // bytes: of the whole answer
};

struct acpidev_resource {
    enum acpidev_kind kind;
    uint8_t flags;
    uint16_t unused0;
    uint32_t unused1;
    uint64_t base, length, translation;
};

// Followed by resources of them, then properties as text, then zeros to a
// multiple of 8. length covers all of it.
struct acpidev_record {
    uint32_t length, flags;
    char path[ACPIDEV_PATH];
    char hid[ACPIDEV_ID], uid[ACPIDEV_ID], cid[ACPIDEV_CIDS][ACPIDEV_ID];
    uint64_t adr;
    uint32_t seg, bbn, status;
    uint16_t resources, skipped; // descriptors kept, and of kinds not kept
    uint32_t property_bytes, unused;
};

struct aml;

// The records of every device under \_SB, into out. loaded: every table was
// loaded to its end. The bytes written, at least a header; 0 if size is less.
size_t acpidev_gather(struct aml *a, bool loaded, void *out, size_t size);

// Whether the size bytes at answer are a well-formed answer. Nothing else here
// may be asked of one that is not.
bool acpidev_check(const void *answer, size_t size);
const struct acpidev_record *acpidev_next(const void *answer, const struct acpidev_record *after);

static inline const struct acpidev_resource *acpidev_resources(const struct acpidev_record *r)
{
    return (const struct acpidev_resource *)(const void *)(r + 1);
}

// property_bytes of "name value" lines, not terminated.
static inline const char *acpidev_properties(const struct acpidev_record *r)
{
    return (const char *)(acpidev_resources(r) + r->resources);
}
