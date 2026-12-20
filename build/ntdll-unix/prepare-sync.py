import pathlib
import sys

source_root = pathlib.Path(sys.argv[1])
output = pathlib.Path(sys.argv[2])
relative = 'dlls/ntdll/unix/sync.c'

# iOS 15 (Madeira port): wine's futex_wait/futex_wake_one gate the os_sync_*
# calls behind `__builtin_available( macOS 14.4, * )`.  That check is always
# true on iOS, so on 15.6 (os_sync needs 17.4) the weak-imported symbol is NULL
# and the call jumps to address 0; name iOS so the __ulock_* path is taken.
text = (source_root / relative).read_text(encoding='utf-8')
original = 'if (__builtin_available( macOS 14.4, * ))'
replacement = 'if (__builtin_available( macOS 14.4, iOS 17.4, * ))'
count = text.count(original)
if count != 2:
    raise SystemExit(
        f'wine sync.c availability pattern changed: expected 2 occurrences of '
        f'{original!r}, found {count}')
text = text.replace(original, replacement)

# Guard TID alert block bounds (off-by-one <= / > allowed block_idx == ARRAY_SIZE).
tid_valid_old = '    handle_to_index( tid, &block_idx );\n    return block_idx <= ARRAY_SIZE(tid_alert_blocks);'
tid_valid_new = '    if (!tid) return FALSE;\n    handle_to_index( tid, &block_idx );\n    return block_idx < ARRAY_SIZE(tid_alert_blocks);'
if text.count(tid_valid_old) != 1:
    raise SystemExit('wine sync.c is_alert_tid_valid pattern changed')
text = text.replace(tid_valid_old, tid_valid_new, 1)

tid_entry_old = '    if (block_idx > ARRAY_SIZE(tid_alert_blocks))'
tid_entry_new = '    if (!tid || block_idx >= ARRAY_SIZE(tid_alert_blocks))'
if text.count(tid_entry_old) != 1:
    raise SystemExit('wine sync.c get_tid_alert_entry pattern changed')
text = text.replace(tid_entry_old, tid_entry_new, 1)

# Ported from nwaf92641/Madeira (78ff1d67 + 778ebf51): bounded INFINITE alert
# waits (lost-wake rescue). Sleep in 1000 ms slices and return STATUS_ALERTED
# only when the wait word actually moved since the thread parked.
def replace_once(src, old, new, label):
    n = src.count(old)
    if n != 1:
        raise SystemExit(f'wine sync.c {label} pattern matched {n} times')
    return src.replace(old, new, 1)

text = replace_once(
    text,
    '#include "../../../../build/madeira_cfg.h"',
    '#include "../../../../build/madeira_cfg.h"\n'
    '#include "ios_alert_rescue.h"\n'
    'static volatile long long ios_alert_rescues;\n'
    'static inline int ios_alert_rescue_ms( void )\n'
    '{\n'
    '    static int cached = -1;\n'
    '    if (cached < 0) cached = ios_ar_cfg_ms();\n'
    '    return cached;\n'
    '}',
    'ios_alert_rescue include',
)

text = replace_once(
    text,
    '        while (!InterlockedExchange( futex, 0 ))\n'
    '        {\n'
    '            unsigned long long ios_woke;\n'
    '            if (timeout)\n'
    '            {\n'
    '                LONGLONG timeleft = update_timeout( end );\n'
    '                struct timespec timespec;\n'
    '\n'
    '                timespec.tv_sec = timeleft / (ULONGLONG)TICKSPERSEC;\n'
    '                timespec.tv_nsec = (timeleft % TICKSPERSEC) * 100;\n'
    '                ret = futex_wait( futex, 0, &timespec );\n'
    '            }\n'
    '            else\n'
    '                ret = futex_wait( futex, 0, NULL );\n'
    '            ios_woke = mach_absolute_time();   /* ml1122 */\n',
    '        unsigned long long ios_ar_snap = 0;\n'
    '        int ios_ar_have = (!timeout && address && ios_alert_rescue_ms() > 0)\n'
    '                          ? ios_ar_probe( address, &ios_ar_snap ) : 0;\n'
    '        while (!InterlockedExchange( futex, 0 ))\n'
    '        {\n'
    '            unsigned long long ios_woke;\n'
    '            if (timeout)\n'
    '            {\n'
    '                LONGLONG timeleft = update_timeout( end );\n'
    '                struct timespec timespec;\n'
    '\n'
    '                timespec.tv_sec = timeleft / (ULONGLONG)TICKSPERSEC;\n'
    '                timespec.tv_nsec = (timeleft % TICKSPERSEC) * 100;\n'
    '                ret = futex_wait( futex, 0, &timespec );\n'
    '            }\n'
    '            else if (ios_ar_have)\n'
    '            {\n'
    '                int ms = ios_alert_rescue_ms();\n'
    '                struct timespec slice;\n'
    '                slice.tv_sec = ms / 1000;\n'
    '                slice.tv_nsec = (long)(ms % 1000) * 1000000;\n'
    '                ret = futex_wait( futex, 0, &slice );\n'
    '                if (ret == -1 && errno == ETIMEDOUT)\n'
    '                {\n'
    '                    if (*(volatile LONG *)futex) continue;\n'
    '                    if (!ios_ar_should_rescue( ios_ar_have, ios_ar_snap, address )) continue;\n'
    '                    {\n'
    '                        long long n = __sync_add_and_fetch( &ios_alert_rescues, 1 );\n'
    '                        if (n <= 16 || !(n % 1024))\n'
    '                            dprintf( 2, "[alert-rescue] #%lld tid=%04x addr=%p: wait word moved without alert -> STATUS_ALERTED\\n",\n'
    '                                     n, (int)(ULONG_PTR)NtCurrentTeb()->ClientId.UniqueThread, address );\n'
    '                    }\n'
    '                    if (ios_wslot >= 0) ios_alert_waiters[ios_wslot].addr = NULL;\n'
    '                    return STATUS_ALERTED;\n'
    '                }\n'
    '            }\n'
    '            else\n'
    '                ret = futex_wait( futex, 0, NULL );\n'
    '            ios_woke = mach_absolute_time();   /* ml1122 */\n',
    'futex_wait slice rescue',
)

text = replace_once(
    text,
    '    dprintf( 2, "[waiters] parked=%d over60s=%d rev=ml444\\n", parked, over );',
    '    dprintf( 2, "[waiters] parked=%d over60s=%d rescued=%lld rev=ml444+rescue\\n", parked, over, (long long)ios_alert_rescues );',
    'waiters rescued counter',
)

output.parent.mkdir(parents=True, exist_ok=True)
output.write_text(text, encoding='utf-8')
print(f'iOS os_sync, TID bounds & alert-rescue applied in {relative} ({count} sites)')
