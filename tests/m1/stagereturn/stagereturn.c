// SPDX-License-Identifier: BSD-2-Clause
// A boot stage that gives up: the loader must take the other slot (M1 exit
// criteria).
#include <efi/efi.h>

efi_status efi_main(efi_handle image, struct efi_system_table *system);

efi_status efi_main(efi_handle image, struct efi_system_table *system)
{
    (void)image;
    (void)system;
    return EFI_LOAD_ERROR;
}
