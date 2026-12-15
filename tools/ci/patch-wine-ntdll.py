#!/usr/bin/env python3
# Apply the Madeira wine ntdll patches (signal_arm64ec.c iOS floor guard +
# sync.c futex-ios retry) to the wine submodule checkout.
#
# Why a standalone script: these patches used to live only inside
# tools/ci/build-all.sh's stage_native heredoc, but the wine CI job runs on a
# different runner and skips stage_wine entirely on a wine cache hit, so the
# patches never reached the checkout that build/wine-pe/build-ntdll.sh builds
# from -- its guard check then failed deterministically (run 49344376091).
# build-ntdll.sh now runs this script itself before the guard check;
# build-all.sh also calls it (with --allow-missing, for app-only runs where
# wine is not checked out). Idempotent; a pattern mismatch is a hard error.
import io
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
os.chdir(ROOT)

allow_missing = '--allow-missing' in sys.argv[1:]
for _p in ('wine/dlls/ntdll/signal_arm64ec.c', 'wine/dlls/ntdll/sync.c'):
    if not os.path.exists(_p):
        if allow_missing:
            print('[patch] skipped: wine ntdll patches (%s not checked out)' % _p)
            sys.exit(0)
        raise SystemExit('[patch] %s not found -- wine submodule not checked out?' % _p)

# MADEIRA: arm64x_check_call (__os_arm64x_check_icall) bounds-checks the target
# ABOVE the EcCodeBitMap's coverage (ml975: >= 2^39 -> .Lexit) but not BELOW the
# iOS user-space floor, and ml975's own comment records that gap:
#   "a NULL or small-but-invalid target still reaches `ldr x16,[x11]` below and
#    faults there, which is what Windows would also do."
#
# iOS 15.6 makes that gap fatal.  The observed target is exactly 0x100000000 --
# the iOS user-space floor, which this port already uses as "below this nothing
# is mapped" in build/ntdll-unix/signal_arm64_ios.c (bus_pc_ok, ml982).  It is
# far below the 2^39 ceiling, so the ml975 guard passes it, the bitmap reads
# "not EC code", and the FFS sniff dereferences it inside ntdll:
#   [first-fault] pc=<ntdll pool>+0x5623c addr=0x100000000 x11=0x100000000
#   lr PE: libarm64ecfex.dll+0x1412c
# -> guest c0000005, and the process dies with an exception the guest cannot
# handle, because it is raised from inside ntdll's classifier.
#
# Reject at or below the floor and take .Lexit, the "not EC code, use the x64
# exit thunk" answer -- the same reasoning and the same exit as ml975, and the
# only exit that does not dereference x11.  A target that is genuinely mapped
# code at or below the floor has never existed on iOS (the app's own region
# starts at [device] address-map=0x10216c000 and above), so this cannot reject
# real code; if it ever did, .Lexit still runs it correctly through the thunk.
#
# The count and the last target/caller are kept in a small array so the next
# report can say whether this fires once or in a loop, and who supplied it.
p = 'wine/dlls/ntdll/signal_arm64ec.c'
try:
    s = io.open(p, encoding='utf-8').read()
except FileNotFoundError:
    # app-only（PR 预检）只克隆 FEX，wine 不在；完整流水线里它已在，照常打补丁。
    s = None
    print('[patch] skipped: arm64x_check_call iOS floor guard (wine not checked out)')
if s is None:
    pass
elif 'madeira_ec_floor_log' in s:
    print('[patch] already applied: arm64x_check_call iOS floor guard')
else:
    # 1) the storage
    anchor = ("static void __attribute__((naked)) arm64x_check_call(void)\n{\n")
    if anchor not in s:
        raise SystemExit('[patch] arm64x_check_call definition not found')
    s = s.replace(
        anchor,
        "/* MADEIRA: [0]=times the iOS-floor guard rejected a target,\n"
        " * [1]=the last rejected target, [2]=the caller that supplied it. */\n"
        "UINT64 madeira_ec_floor_log[3] __attribute__((used));\n"
        "\n"
        + anchor, 1)

    # 2) the guard itself
    old = ('         "lsr x16, x11, #39\\n\\t"            /* ml975: beyond 39-bit VA / map coverage? */\n'
           '         "cbnz x16, .Lexit\\n\\t"             /*        -> not EC code, exit thunk */\n'
           '         "ldr x16, [x18, #0x60]\\n\\t"        /* peb -- see above, intentionally x18 */\n')
    if old not in s:
        raise SystemExit('[patch] ml975 guard text not found -- wine signal_arm64ec.c changed?')
    new = ('         "lsr x16, x11, #39\\n\\t"            /* ml975: beyond 39-bit VA / map coverage? */\n'
           '         "cbnz x16, .Lexit\\n\\t"             /*        -> not EC code, exit thunk */\n'
           '         /* MADEIRA: also reject at or below the iOS user-space floor. */\n'
           '         "movz x16, #0x1, lsl #32\\n\\t"       /* x16 = 0x100000000 */\n'
           '         "cmp x11, x16\\n\\t"\n'
           '         "b.hi .Labove_floor\\n\\t"\n'
           '         "adrp x16, madeira_ec_floor_log\\n\\t"\n'
           '         "add x16, x16, #:lo12:madeira_ec_floor_log\\n\\t"\n'
           '         "ldr x17, [x16]\\n\\t"\n'
           '         "add x17, x17, #1\\n\\t"\n'
           '         "str x17, [x16]\\n\\t"\n'
           '         "str x11, [x16, #8]\\n\\t"\n'
           '         "str x30, [x16, #16]\\n\\t"\n'
           '         "b .Lexit\\n\\t"\n'
           '         ".Labove_floor:\\n\\t"\n'
           '         "ldr x16, [x18, #0x60]\\n\\t"        /* peb -- see above, intentionally x18 */\n')
    s = s.replace(old, new, 1)
    io.open(p, 'w', encoding='utf-8').write(s)
    print('[patch] applied: arm64x_check_call iOS floor guard')

# MADEIRA: do not permanently cache the private futex_queues fallback when
# 0xf00d fails during early init; retry on later calls and publish atomically.
p = 'wine/dlls/ntdll/sync.c'
s = io.open(p, encoding='utf-8').read()
if 'MADEIRA: retry 0xf00d' in s:
    print('[patch] already applied: ios_get_futex_table retry')
else:
    old = (
        'static struct futex_queue *ios_shared_queues;\n'
        'static const char ios_futex_shared_pe_marker[] __attribute__((used)) = "ios-futex-shared-pe rev=ml441";\n'
        '\n'
        'static struct futex_queue *ios_get_futex_table(void)\n'
        '{\n'
        '    void *ptr = NULL;\n'
        '    ULONG len;\n'
        '\n'
        '    if (ios_shared_queues) return ios_shared_queues;\n'
        '    if (!NtQuerySystemInformation( (SYSTEM_INFORMATION_CLASS)0xf00d, &ptr, sizeof(ptr), &len ) && ptr)\n'
        '        ios_shared_queues = ptr;\n'
        '    else\n'
        '        ios_shared_queues = futex_queues;\n'
        '    return ios_shared_queues;\n'
        '}\n'
    )
    new = (
        '/* MADEIRA: retry 0xf00d until unix returns the shared table; never pin private futex_queues. */\n'
        'static struct futex_queue * volatile ios_shared_queues;\n'
        'static LONG ios_futex_fail_logged;\n'
        'static LONG ios_futex_retry_logged;\n'
        'static const char ios_futex_shared_pe_marker[] __attribute__((used)) = "ios-futex-shared-pe rev=ml441+futex-ios";\n'
        '\n'
        'static struct futex_queue *ios_get_futex_table(void)\n'
        '{\n'
        '    struct futex_queue *cached;\n'
        '    void *ptr = NULL;\n'
        '    ULONG len = 0;\n'
        '    NTSTATUS status;\n'
        '\n'
        '    cached = InterlockedCompareExchangePointer((void * volatile *)&ios_shared_queues, NULL, NULL);\n'
        '    if (cached) return cached;\n'
        '    status = NtQuerySystemInformation( (SYSTEM_INFORMATION_CLASS)0xf00d, &ptr, sizeof(ptr), &len );\n'
        '    if (!status && ptr)\n'
        '    {\n'
        '        InterlockedCompareExchangePointer((void * volatile *)&ios_shared_queues, ptr, NULL);\n'
        '        if (InterlockedCompareExchange(&ios_futex_fail_logged, 0, 0) &&\n'
        '            !InterlockedCompareExchange(&ios_futex_retry_logged, 1, 0))\n'
        '            ERR("[futex-ios] 0xf00d retry succeeded: ptr=%p\\n", ptr);\n'
        '        return (struct futex_queue *)ptr;\n'
        '    }\n'
        '    if (!InterlockedCompareExchange(&ios_futex_fail_logged, 1, 0))\n'
        '        ERR("[futex-ios] 0xf00d query failed: status=%#x ptr=%p (using private fallback)\\n",\n'
        '            (unsigned int)status, ptr);\n'
        '    return futex_queues;\n'
        '}\n'
    )
    count = s.count(old)
    assert count == 1, f'ios_get_futex_table pattern matched {count} times in {p}'
    s = s.replace(old, new, 1)
    io.open(p, 'w', encoding='utf-8').write(s)
    print('[patch] applied: ios_get_futex_table retry')
