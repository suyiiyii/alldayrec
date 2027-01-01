#ifndef LR_MCUBOOT_H
#define LR_MCUBOOT_H

/* r2c-mcuboot: updates over SMP (MCUmgr) into MCUboot's second slot, and the new image's self-check (lr_mcuboot.c) */

/* Before the first advertisement: SMP only on an encrypted link. Not possible: no SMP service at all. An error: it could
 * not be taken out either, and the board must not advertise. */
int lr_mcuboot_start(void);
/* The main loop, each time round: closes the recording and restarts when SMP asked for it; confirms an image on
 * trial once it has run well for CONFIG_LR_MCUBOOT_CONFIRM_MS. */
void lr_mcuboot_poll(void);

#endif
