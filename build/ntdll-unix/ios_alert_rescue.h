/* ios_alert_rescue.h -- bounded INFINITE alert waits (lost-wake rescue).
 *
 * Ported from nwaf92641/Madeira (78ff1d67 + 778ebf51):
 * An INFINITE wait with a real address sleeps in slices (default 1000 ms,
 * madeira.cfg "alert-rescue-ms", 0 = off). At the end of each slice the word at
 * the wait address is compared with its entry snapshot:
 *   - Unchanged -> keep sleeping (zero false wakes for idle workers).
 *   - Changed   -> return STATUS_ALERTED so the caller re-tests the lock word.
 */
#ifndef MADEIRA_IOS_ALERT_RESCUE_H
#define MADEIRA_IOS_ALERT_RESCUE_H

#include <errno.h>
#include <stdint.h>
#include <sys/mman.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>

#define IOS_AR_DEFAULT_MS 1000
#define IOS_AR_MAX_MS     60000
#define IOS_AR_PAGE       0x4000ULL      /* iOS 16KB page; multiple of 4K hosts */

static inline int ios_ar_clamp_ms( long long v )
{
    if (v < 0) return IOS_AR_DEFAULT_MS;
    if (v > IOS_AR_MAX_MS) return IOS_AR_MAX_MS;
    return (int)v;
}

static inline int ios_ar_probe( const void *addr, unsigned long long *out )
{
    uintptr_t a = (uintptr_t)addr;
    if (a <= 0x10000 || a >= 0x8000000000ULL) return 0;
    /* Fault-safe copy: msync success does not prove the page is readable
     * (PROT_NONE / concurrent unmap would SIGSEGV on direct deref). */
    mach_vm_size_t size = !(a & 7) ? 8 : !(a & 3) ? 4 : !(a & 1) ? 2 : 1;
    mach_vm_size_t copied = 0;
    unsigned long long v = 0;
    if (mach_vm_read_overwrite( mach_task_self(), (mach_vm_address_t)a, size,
                                (mach_vm_address_t)&v, &copied ) != KERN_SUCCESS
        || copied != size)
        return 0;
    *out = v;
    return 1;
}

static inline int ios_ar_should_rescue( int have_snap, unsigned long long snap, const void *addr )
{
    unsigned long long now;
    if (!have_snap) return 0;
    if (!ios_ar_probe( addr, &now )) return 0;
    return now != snap;
}

#ifdef MADEIRA_CFG_H
static inline int ios_ar_cfg_ms( void )
{
    return ios_ar_clamp_ms( madeira_cfg_int("alert-rescue-ms", IOS_AR_DEFAULT_MS) );
}
#endif

#endif /* MADEIRA_IOS_ALERT_RESCUE_H */
