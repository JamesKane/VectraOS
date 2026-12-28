// SPDX-License-Identifier: BSD-2-Clause
// A boot stage that hangs: the firmware's watchdog, set by the loader, resets
// the machine, and the try is already counted (M1 exit criteria).
#include <efi/efi.h>

efi_status efi_main(efi_handle image, struct efi_system_table *system);

efi_status efi_main(efi_handle image, struct efi_system_table *system)
{
    (void)image;
    (void)system;
    for (;;) {
    }
}
