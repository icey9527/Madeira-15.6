#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 125hz
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
#
# ml2108: a build-time copy of wine/dlls/ntdll/unix/file.c with NtWriteFile
# source probes, in the same pattern as prepare-sync.py: the wine submodule is
# never modified, only $OBJ_DIR/file.c is written.
#
# Why: on device a 32-bit game's main thread was reported by [srv-stuck] as
# waiting for more than two minutes on an *async* object (h[0], NO-WAIT) with
# the PC at invoke_system_apc and the stack at NtWriteFile+0x7b0. That is the
# wait handle returned by server_write_file()'s server `write` request and
# waited on by wait_async(); the missing fact is which handle it is and what
# kind of object it names, because each answer points at a different fix.
# ml955 already does exactly this for NtReadFile.
#
# Three probes, each bounded by a per-thread __thread counter (Wine's clang
# supports __thread; a new game thread therefore gets its own 64-line budget
# instead of sharing one global counter already drained by Steam startup) and
# capped at 64 lines per thread. No dedup tables: a static "seen" array raced
# across threads and a per-link cap could miss the game's handle entirely. Every line
# carries the wine tid and the handle, so a wait-begin without a wait-end is
# the pending write.
#
# Privacy: handle/fd numbers, the server fd type enum, options, length, offset
# and status only. Never buffer contents, account names, Steam IDs or paths.
#
# Anchors are required exactly once. Any drift is a hard error.

import pathlib
import sys

source_root = pathlib.Path(sys.argv[1])
output = pathlib.Path(sys.argv[2])
relative = 'dlls/ntdll/unix/file.c'

text = (source_root / relative).read_text(encoding='utf-8')

# ---------------------------------------------------------------- anchor 1
# NtWriteFile only (FILE_WRITE_DATA). Logs handles the server classified so
# fd/type/options are real. A BAD_DEVICE_TYPE handle has no client fd and no
# valid type/options (server_ios.c stores the error with FD_TYPE_INVALID), so
# it is reported by anchor 2 instead of printing uninitialised values.
anchor1 = (
    '    status = server_get_unix_fd( handle, FILE_WRITE_DATA, &unix_handle, &needs_close, &type, &options );\n'
)

replacement1 = (
    '    status = server_get_unix_fd( handle, FILE_WRITE_DATA, &unix_handle, &needs_close, &type, &options );\n'
    '#ifdef WINE_IOS\n'
    '    /* ml2108 [write-src]: successful classification. enum server_fd_type\n'
    '     * (include/wine/server_protocol.h) really has INVALID/FILE/DIR/\n'
    '     * SOCKET/SERIAL/CHAR/DEVICE/NB_TYPES; no names are invented here. */\n'
    '    {\n'
    '        /* ml2108: 线程局部预算。每次调用自增，每个线程各自有 64 行上限；\n'
    '         * 之前是全局 InterlockedIncrement，Steam 启动就把额度耗光了。 */\n'
    '        static __thread unsigned int ml2108_fd_n;\n'
    '        unsigned int ml2108_n = ++ml2108_fd_n;\n'
    '\n'
    '        if (!status && ml2108_n <= 64)\n'
    '        {\n'
    '            /* One-time const table in the real enum order (server_protocol.h):\n'
    '             * INVALID, FILE, DIR, SOCKET, SERIAL, CHAR, DEVICE, NB_TYPES.\n'
    '             * No per-call writes, so no data race. */\n'
    '            static const char * const ml2108_types[FD_TYPE_NB_TYPES] =\n'
    '            {\n'
    '                [FD_TYPE_INVALID] = "INVALID",\n'
    '                [FD_TYPE_FILE]    = "FILE",\n'
    '                [FD_TYPE_DIR]     = "DIR",\n'
    '                [FD_TYPE_SOCKET]  = "SOCKET",\n'
    '                [FD_TYPE_SERIAL]  = "SERIAL",\n'
    '                [FD_TYPE_CHAR]    = "CHAR",\n'
    '                [FD_TYPE_DEVICE]  = "DEVICE",\n'
    '            };\n'
    '            ERR( "ml2108 [write-src] fd #%d tid=%04x handle=%p fd=%d type=%s(%d) options=%08x len=%u async=%d\\n",\n'
    '                 (int)ml2108_n, (unsigned)(ULONG_PTR)NtCurrentTeb()->ClientId.UniqueThread, handle, unix_handle,\n'
    '                 ((int)type >= 0 && (int)type < FD_TYPE_NB_TYPES) ? ml2108_types[(int)type] : "?",\n'
    '                 (int)type, options, length,\n'
    '                 !(options & (FILE_SYNCHRONOUS_IO_ALERT | FILE_SYNCHRONOUS_IO_NONALERT)) );\n'
    '        }\n'
    '    }\n'
    '#endif\n'
)

# ---------------------------------------------------------------- anchor 2
# The only NtWriteFile path that calls server_write_file() and thus wait_async().
# status == STATUS_BAD_DEVICE_TYPE means the server object has no client fd
# (server_ios.c caches it as FD_TYPE_INVALID + the status), so type/options are
# deliberately not read here.
anchor2 = (
    '    if (status == STATUS_BAD_DEVICE_TYPE)\n'
    '        return server_write_file( handle, event, apc, apc_user, io, buffer, length, offset, key );\n'
)

replacement2 = (
    '    if (status == STATUS_BAD_DEVICE_TYPE)\n'
    '    {\n'
    '#ifdef WINE_IOS\n'
    '        /* ml2108: 线程局部预算，新游戏线程不再受 Steam 已消耗的全局计数影响。 */\n'
    '        static __thread unsigned int ml2108_server_n;\n'
    '        unsigned int ml2108_n = ++ml2108_server_n;\n'
    '\n'
    '        if (ml2108_n <= 64)\n'
    '            ERR( "ml2108 [write-src] server-path #%d tid=%04x handle=%p len=%u offset=%s%I64x no-client-fd caller=%p\\n",\n'
    '                 (int)ml2108_n, (unsigned)(ULONG_PTR)NtCurrentTeb()->ClientId.UniqueThread, handle, length,\n'
    '                 offset ? "" : "(none) ", offset ? offset->QuadPart : 0,\n'
    '                 (void *)__builtin_return_address( 0 ) );\n'
    '#endif\n'
    '        return server_write_file( handle, event, apc, apc_user, io, buffer, length, offset, key );\n'
    '    }\n'
)

# ---------------------------------------------------------------- anchor 3
# server_write_file()'s request + wait tail. SERVER_START_REQ( write ) makes
# this block unique (the read/ioctl tails are otherwise identical). wait-begin
# without wait-end is a write whose async completion never arrived.
anchor3 = (
    '    SERVER_START_REQ( write )\n'
    '    {\n'
    '        req->async = server_async( handle, &async->io, event, apc, apc_context, iosb_client_ptr(io) );\n'
    '        req->pos   = offset ? offset->QuadPart : 0;\n'
    '        wine_server_add_data( req, buffer, size );\n'
    '        status = wine_server_call( req );\n'
    '        wait_handle = wine_server_ptr_handle( reply->wait );\n'
    '        options     = reply->options;\n'
    '        if (wait_handle && status != STATUS_PENDING)\n'
    '            set_sync_iosb( io, status, reply->size, options );\n'
    '    }\n'
    '    SERVER_END_REQ;\n'
    '\n'
    '    if (status != STATUS_PENDING) free( async );\n'
    '\n'
    '    if (wait_handle) status = wait_async( wait_handle, (options & FILE_SYNCHRONOUS_IO_ALERT) );\n'
    '    return status;\n'
    '}\n'
)

replacement3 = (
    '    SERVER_START_REQ( write )\n'
    '    {\n'
    '        req->async = server_async( handle, &async->io, event, apc, apc_context, iosb_client_ptr(io) );\n'
    '        req->pos   = offset ? offset->QuadPart : 0;\n'
    '        wine_server_add_data( req, buffer, size );\n'
    '        status = wine_server_call( req );\n'
    '        wait_handle = wine_server_ptr_handle( reply->wait );\n'
    '        options     = reply->options;\n'
    '        if (wait_handle && status != STATUS_PENDING)\n'
    '            set_sync_iosb( io, status, reply->size, options );\n'
    '    }\n'
    '    SERVER_END_REQ;\n'
    '\n'
    '    if (status != STATUS_PENDING) free( async );\n'
    '\n'
    '    if (wait_handle)\n'
    '    {\n'
    '        /* ml2108 [write-src]: the wait point. 线程局部预算，每个线程\n'
    '         * 各 64 行，避免 Steam 启动耗尽全局额度后游戏线程没有探针。\n'
    '         * 无去重；每行都带 wine tid 和 handle。 */\n'
    '        static __thread unsigned int ml2108_wait_n;\n'
    '        unsigned int ml2108_n = ++ml2108_wait_n;\n'
    '\n'
    '        if (ml2108_n <= 64)\n'
    '            ERR( "ml2108 [write-src] wait-begin #%d tid=%04x handle=%p wait=%p size=%u options=%08x alertable=%d\\n",\n'
    '                 (int)ml2108_n, (unsigned)(ULONG_PTR)NtCurrentTeb()->ClientId.UniqueThread, handle, wait_handle, size, options,\n'
    '                 !!(options & FILE_SYNCHRONOUS_IO_ALERT) );\n'
    '        status = wait_async( wait_handle, (options & FILE_SYNCHRONOUS_IO_ALERT) );\n'
    '        if (ml2108_n <= 64)\n'
    '            ERR( "ml2108 [write-src] wait-end #%d tid=%04x handle=%p status=%08x\\n",\n'
    '                 (int)ml2108_n, (unsigned)(ULONG_PTR)NtCurrentTeb()->ClientId.UniqueThread, handle, status );\n'
    '    }\n'
    '    return status;\n'
    '}\n'
)

# ---------------------------------------------------------------- anchors 4/5
# ml2112 [iosb-src]: the IOSB cookie the caller hands to server_async(), in
# both server_read_file() and server_write_file().  On device a 32-bit write
# faulted in set_async_iosb writing the IO_STATUS_BLOCK32 at x19=0x10000; this
# pins whether the cookie is already wrong at REQUEST time (host cookies are
# wow_guest_base + raw, per wow64_private.h), or only on the completion side.
# Bounded per thread (32 lines); no buffer contents, no paths.
iosb_probe = (
    '#ifdef WINE_IOS\n'
    '        {\n'
    '            static __thread unsigned int ml2108_iosb_n;\n'
    '            unsigned int ml2108_n = ++ml2108_iosb_n;\n'
    '\n'
    '            if (ml2108_n <= 32)\n'
    '            {\n'
    '                ULONG_PTR ml2108_base = ios_wow_host_base();\n'
    '                ULONG_PTR ml2108_ptr  = (ULONG_PTR)iosb_client_ptr( io );\n'
    '\n'
    '                ERR( "[iosb-src] tid=%04x handle=%p io=%p ptr=%p wowcall=%d hostbase=%p io_in_window=%d ptr_in_window=%d buf=%p caller=%p\\n",\n'
    '                     (unsigned)(ULONG_PTR)NtCurrentTeb()->ClientId.UniqueThread, handle, (void *)io, (void *)ml2108_ptr,\n'
    '                     (int)in_wow64_call(), (void *)ml2108_base,\n'
    '                     ml2108_base && (ULONG_PTR)io >= ml2108_base && (ULONG_PTR)io < ml2108_base + 0x100000000ULL,\n'
    '                     ml2108_base && ml2108_ptr >= ml2108_base && ml2108_ptr < ml2108_base + 0x100000000ULL,\n'
    '                     (void *)buffer,\n'
    '                     (void *)__builtin_return_address( 0 ) );\n'
    '            }\n'
    '        }\n'
    '#endif\n'
)

anchor4 = '    SERVER_START_REQ( read )\n'
replacement4 = iosb_probe + anchor4

anchor5 = '    SERVER_START_REQ( write )\n'
replacement5 = iosb_probe + anchor5

# ---------------------------------------------------------------- anchor 6
# ARM64 weak-memory-order fix for set_sync_iosb(): store Information before
# Status with a release barrier (WriteRelease), matching set_async_iosb() in
# unix_private.h so a thread polling GetOverlappedResult / ReadAcquire(&Status)
# cannot observe completion before Information (or the I/O buffer) is visible.
anchor6 = (
    'static void set_sync_iosb( IO_STATUS_BLOCK *io, NTSTATUS status, ULONG_PTR info, unsigned int options )\n'
    '{\n'
    '    if (in_wow64_call() && !(options & (FILE_SYNCHRONOUS_IO_ALERT | FILE_SYNCHRONOUS_IO_NONALERT)))\n'
    '    {\n'
    '        IO_STATUS_BLOCK32 *io32 = io->Pointer;\n'
    '\n'
    '        io32->Status = status;\n'
    '        io32->Information = info;\n'
    '    }\n'
    '    else\n'
    '    {\n'
    '        io->Status = status;\n'
    '        io->Information = info;\n'
    '    }\n'
    '}\n'
)

replacement6 = (
    'static void set_sync_iosb( IO_STATUS_BLOCK *io, NTSTATUS status, ULONG_PTR info, unsigned int options )\n'
    '{\n'
    '    if (in_wow64_call() && !(options & (FILE_SYNCHRONOUS_IO_ALERT | FILE_SYNCHRONOUS_IO_NONALERT)))\n'
    '    {\n'
    '        IO_STATUS_BLOCK32 *io32 = io->Pointer;\n'
    '#ifdef WINE_IOS\n'
    '        ULONG_PTR ml_base = ios_wow_host_base();\n'
    '        ULONG_PTR ml_addr = (ULONG_PTR)io32;\n'
    '        if (ml_base && (ml_addr < ml_base || ml_addr >= ml_base + 0x100000000ULL))\n'
    '        {\n'
    '            static volatile unsigned int ml_sync_iosb_dropped;\n'
    '            unsigned int n = __sync_add_and_fetch( &ml_sync_iosb_dropped, 1 );\n'
    '            if (n <= 8 || !(n & (n - 1)))\n'
    '                ERR( "[sync-iosb-guard] #%u ptr=%p outside wow window [%p, %p) io=%p status=%08x info=%#lx -- writing host io instead\\n",\n'
    '                     n, io32, (void *)ml_base, (void *)(ml_base + 0x100000000ULL), io, (unsigned)status, (unsigned long)info );\n'
    '            io->Information = info;\n'
    '            WriteRelease( &io->Status, status );\n'
    '            return;\n'
    '        }\n'
    '#endif\n'
    '\n'
    '        io32->Information = info;\n'
    '        WriteRelease( &io32->Status, status );\n'
    '    }\n'
    '    else\n'
    '    {\n'
    '        io->Information = info;\n'
    '        WriteRelease( &io->Status, status );\n'
    '    }\n'
    '}\n'
)

anchor7 = (
    '#ifdef WINE_IOS\n'
    '/* madeira-bcd: [file-trace] (tools/patch-wine-file-trace.py). */\n'
    'static void madeira_file_trace( const char *what, unsigned int status, const UNICODE_STRING *nt,\n'
    '                                const OBJECT_ATTRIBUTES *attr, unsigned int disp, unsigned int access )\n'
    '{\n'
    '    static int on = -1, limit;\n'
    '    static volatile int n;\n'
    '    const WCHAR *w = NULL;\n'
    '    unsigned int wl = 0, k = 0;\n'
    '    char nb[300];\n'
    '    int i;\n'
    '\n'
    '    if (on < 0)\n'
    '    {\n'
    '        const char *e = getenv( "MADEIRA_FILE_TRACE" ), *l = getenv( "MADEIRA_FILE_TRACE_LIMIT" );\n'
    '        limit = l ? atoi( l ) : 4000;\n'
    '        if (limit <= 0 || limit > 100000) limit = 4000;\n'
    '        on = e && e[0] == \'1\';\n'
    '        if (on) dprintf( 2, "[file-trace] madeira-bcd on: every guest open / attribute query, %d lines (MADEIRA_FILE_TRACE)\\n", limit );\n'
    '    }\n'
    '    if (!on || n >= limit) return;\n'
    '    if (nt && nt->Buffer) { w = nt->Buffer; wl = nt->Length / sizeof(WCHAR); }\n'
    '    else if (attr && attr->ObjectName && attr->ObjectName->Buffer)\n'
    '    { w = attr->ObjectName->Buffer; wl = attr->ObjectName->Length / sizeof(WCHAR); }\n'
    '    if (w) while (k < wl && k < sizeof(nb) - 1) { nb[k] = (w[k] < 32 || w[k] > 126) ? \'?\' : (char)w[k]; k++; }\n'
    '    nb[k] = 0;\n'
)

replacement7 = (
    '#ifdef WINE_IOS\n'
    '/* Format nt->Buffer (else attr->ObjectName->Buffer) from UTF-16 into UTF-8\n'
    ' * for log output, replacing control characters and unpaired surrogates with \'?\'.\n'
    ' * Never splits a multi-byte UTF-8 sequence at the buffer boundary. */\n'
    'static unsigned int madeira_nt_name_utf8( const UNICODE_STRING *nt, const OBJECT_ATTRIBUTES *attr,\n'
    '                                          char *dst, unsigned int cap )\n'
    '{\n'
    '    const WCHAR *w = NULL;\n'
    '    unsigned int wl = 0, i = 0, k = 0;\n'
    '\n'
    '    if (!cap) return 0;\n'
    '    if (nt && nt->Buffer) { w = nt->Buffer; wl = nt->Length / sizeof(WCHAR); }\n'
    '    else if (attr && attr->ObjectName && attr->ObjectName->Buffer)\n'
    '    { w = attr->ObjectName->Buffer; wl = attr->ObjectName->Length / sizeof(WCHAR); }\n'
    '\n'
    '    while (i < wl && k < cap - 1)\n'
    '    {\n'
    '        unsigned int cp = w[i++];\n'
    '        if (cp < 0x20 || cp == 0x7f)\n'
    '        {\n'
    '            dst[k++] = \'?\';\n'
    '        }\n'
    '        else if (cp < 0x80)\n'
    '        {\n'
    '            dst[k++] = (char)cp;\n'
    '        }\n'
    '        else if (cp < 0x800)\n'
    '        {\n'
    '            if (k + 2 > cap - 1) break;\n'
    '            dst[k++] = (char)(0xC0 | (cp >> 6));\n'
    '            dst[k++] = (char)(0x80 | (cp & 0x3F));\n'
    '        }\n'
    '        else if (cp >= 0xD800 && cp <= 0xDBFF)\n'
    '        {\n'
    '            if (i < wl && w[i] >= 0xDC00 && w[i] <= 0xDFFF)\n'
    '            {\n'
    '                unsigned int lo = w[i++];\n'
    '                cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);\n'
    '                if (k + 4 > cap - 1) break;\n'
    '                dst[k++] = (char)(0xF0 | (cp >> 18));\n'
    '                dst[k++] = (char)(0x80 | ((cp >> 12) & 0x3F));\n'
    '                dst[k++] = (char)(0x80 | ((cp >> 6) & 0x3F));\n'
    '                dst[k++] = (char)(0x80 | (cp & 0x3F));\n'
    '            }\n'
    '            else\n'
    '            {\n'
    '                dst[k++] = \'?\';\n'
    '            }\n'
    '        }\n'
    '        else if (cp >= 0xDC00 && cp <= 0xDFFF)\n'
    '        {\n'
    '            dst[k++] = \'?\';\n'
    '        }\n'
    '        else\n'
    '        {\n'
    '            if (k + 3 > cap - 1) break;\n'
    '            dst[k++] = (char)(0xE0 | (cp >> 12));\n'
    '            dst[k++] = (char)(0x80 | ((cp >> 6) & 0x3F));\n'
    '            dst[k++] = (char)(0x80 | (cp & 0x3F));\n'
    '        }\n'
    '    }\n'
    '    dst[k] = 0;\n'
    '    return k;\n'
    '}\n'
    '\n'
    '/* madeira-bcd: [file-trace] (tools/patch-wine-file-trace.py). */\n'
    'static void madeira_file_trace( const char *what, unsigned int status, const UNICODE_STRING *nt,\n'
    '                                const OBJECT_ATTRIBUTES *attr, unsigned int disp, unsigned int access )\n'
    '{\n'
    '    static int on = -1, limit;\n'
    '    static volatile int n;\n'
    '    unsigned int k = 0;\n'
    '    char nb[512];\n'
    '    int i;\n'
    '\n'
    '    if (on < 0)\n'
    '    {\n'
    '        const char *e = getenv( "MADEIRA_FILE_TRACE" ), *l = getenv( "MADEIRA_FILE_TRACE_LIMIT" );\n'
    '        limit = l ? atoi( l ) : 4000;\n'
    '        if (limit <= 0 || limit > 100000) limit = 4000;\n'
    '        on = e && e[0] == \'1\';\n'
    '        if (on) dprintf( 2, "[file-trace] madeira-bcd on: every guest open / attribute query, %d lines (MADEIRA_FILE_TRACE)\\n", limit );\n'
    '    }\n'
    '    if (!on || n >= limit) return;\n'
    '    k = madeira_nt_name_utf8( nt, attr, nb, sizeof(nb) );\n'
)

anchor8 = (
    '        if (status && is_write && ios_file_wfail_logged < 192)\n'
    '        {\n'
    '            const WCHAR *w = nt_name.Buffer ? nt_name.Buffer : (attr && attr->ObjectName ? attr->ObjectName->Buffer : NULL);\n'
    '            unsigned int wl = nt_name.Buffer ? nt_name.Length / 2\n'
    '                                             : (attr && attr->ObjectName ? attr->ObjectName->Length / 2 : 0);\n'
    '            char nb[300];\n'
    '            unsigned int k = 0;\n'
    '            if (w) while (k < wl && k < sizeof(nb) - 1) { nb[k] = (w[k] < 32 || w[k] > 126) ? \'?\' : (char)w[k]; k++; }\n'
    '            nb[k] = 0;\n'
)

replacement8 = (
    '        if (status && is_write && ios_file_wfail_logged < 192)\n'
    '        {\n'
    '            char nb[512];\n'
    '            madeira_nt_name_utf8( &nt_name, attr, nb, sizeof(nb) );\n'
)

anchor9 = (
    '    if (status && ios_file_fail_logged < 64)\n'
    '    {\n'
    '        const WCHAR *w = nt_name.Buffer ? nt_name.Buffer : (attr && attr->ObjectName ? attr->ObjectName->Buffer : NULL);\n'
    '        unsigned int wl = nt_name.Buffer ? nt_name.Length / 2\n'
    '                                         : (attr && attr->ObjectName ? attr->ObjectName->Length / 2 : 0);\n'
    '        char nb[300];\n'
    '        unsigned int k = 0;\n'
    '        if (w) while (k < wl && k < sizeof(nb) - 1) { nb[k] = (w[k] < 32 || w[k] > 126) ? \'?\' : (char)w[k]; k++; }\n'
    '        nb[k] = 0;\n'
)

replacement9 = (
    '    if (status && ios_file_fail_logged < 64)\n'
    '    {\n'
    '        char nb[512];\n'
    '        madeira_nt_name_utf8( &nt_name, attr, nb, sizeof(nb) );\n'
)

for name, anchor in (('NtWriteFile get_unix_fd', anchor1),
                     ('NtWriteFile server path', anchor2),
                     ('server_write_file tail', anchor3),
                     ('server_read_file request', anchor4),
                     ('server_write_file request', anchor5),
                     ('set_sync_iosb', anchor6),
                     ('madeira_file_trace', anchor7),
                     ('file-wfail', anchor8),
                     ('file-fail', anchor9)):
    count = text.count(anchor)
    if count != 1:
        raise SystemExit(
            f'file.c anchor drift: expected 1 occurrence of {name}, found {count}')

patched = text.replace(anchor1, replacement1, 1)
patched = patched.replace(anchor2, replacement2, 1)
patched = patched.replace(anchor3, replacement3, 1)
patched = patched.replace(anchor4, replacement4, 1)
patched = patched.replace(anchor5, replacement5, 1)
patched = patched.replace(anchor6, replacement6, 1)
patched = patched.replace(anchor7, replacement7, 1)
patched = patched.replace(anchor8, replacement8, 1)
patched = patched.replace(anchor9, replacement9, 1)

# Source validation: each probe exists exactly once and the patch changed the
# text. __thread and NtCurrentTeb are already used in this tree.
checks = (
    ('ml2108 [write-src] fd #%d tid=%04x handle=%p fd=%d', 1),
    ('ml2108 [write-src] server-path #%d tid=%04x handle=%p', 1),
    ('ml2108 [write-src] wait-begin #%d tid=%04x handle=%p', 1),
    ('ml2108 [write-src] wait-end #%d tid=%04x handle=%p', 1),
    ('[iosb-src] tid=%04x handle=%p io=%p ptr=%p', 2),
    ('WriteRelease( &io32->Status, status );', 1),
    ('WriteRelease( &io->Status, status );', 1),
    ('madeira_nt_name_utf8(', 4),
)
for needle, expected in checks:
    found = patched.count(needle)
    if found != expected:
        raise SystemExit(f'source validation failed: {needle!r} x{found}, expected {expected}')
if patched == text:
    raise SystemExit('source validation failed: patch produced no change')
if 'ml2108_seen' in patched or 'ml2108_wait_handles' in patched:
    raise SystemExit('source validation failed: dedup table still present')
if 'io32->Status = status;' in patched:
    raise SystemExit('source validation failed: non-release io32->Status store still present')
sync_iosb_start = patched.index('static void set_sync_iosb(')
sync_iosb_end = patched.index('\n}\n', sync_iosb_start)
sync_iosb_body = patched[sync_iosb_start:sync_iosb_end]
if 'io->Status = status;' in sync_iosb_body:
    raise SystemExit('source validation failed: non-release io->Status store still in set_sync_iosb')
if sync_iosb_body.index('io32->Information = info;') > sync_iosb_body.index('WriteRelease( &io32->Status, status );'):
    raise SystemExit('source validation failed: io32 Information not stored before WriteRelease(Status)')
if sync_iosb_body.index('io->Information = info;') > sync_iosb_body.index('WriteRelease( &io->Status, status );'):
    raise SystemExit('source validation failed: io Information not stored before WriteRelease(Status)')

output.parent.mkdir(parents=True, exist_ok=True)
output.write_text(patched, encoding='utf-8')
print(f'NtWriteFile source probes + set_sync_iosb barrier + UTF-8 path logging applied to {relative}: 9 anchors, {len(patched) - len(text):+d} bytes')
