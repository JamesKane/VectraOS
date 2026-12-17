// The AES accelerator's entry points (crypto/accel/include/td_aes.h) for Athanor's user programs: the CPU's AES instructions are not used here
// (TDCrypto's constant-time software runs), so the hardware test says no and the XTS functions are never called. C because the header is C.
#include "td_aes.h"
int td_aes_hardware(void) { return 0; }
void td_aes_xts_encrypt(const uint8_t *data_keys, const uint8_t *tweak_keys, uint64_t unit, uint8_t *data, size_t blocks) {
    (void)data_keys; (void)tweak_keys; (void)unit; (void)data; (void)blocks;
}
void td_aes_xts_decrypt(const uint8_t *data_keys, const uint8_t *tweak_keys, uint64_t unit, uint8_t *data, size_t blocks) {
    (void)data_keys; (void)tweak_keys; (void)unit; (void)data; (void)blocks;
}
