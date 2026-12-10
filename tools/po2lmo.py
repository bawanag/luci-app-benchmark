#!/usr/bin/env python3
"""Compile a gettext .po catalog to LuCI's .lmo format without an OpenWrt build tree.

A re-implementation of LuCI's po2lmo (modules/luci-base/src/po2lmo.c, Apache-2.0) for installing the
package by hand; the OpenWrt build (luci.mk) uses the real po2lmo. Usage: po2lmo.py input.po output.lmo
"""
import struct
import sys


def sfh_hash(data: bytes, init: int) -> int:
    """Paul Hsieh's SuperFastHash as in LuCI's lib/lmo.c (bytes past 16-bit pairs are signed chars)."""
    M = 0xFFFFFFFF
    h = init & M
    n = len(data)
    if n == 0:
        return 0
    rem, blocks, i = n & 3, n >> 2, 0

    def g16(j):
        return data[j] | (data[j + 1] << 8)

    def sc(b):
        return b - 256 if b > 127 else b

    for _ in range(blocks):
        h = (h + g16(i)) & M
        tmp = ((g16(i + 2) << 11) ^ h) & M
        h = ((h << 16) ^ tmp) & M
        i += 4
        h = (h + (h >> 11)) & M
    if rem == 3:
        h = (h + g16(i)) & M
        h ^= (h << 16) & M
        h ^= (sc(data[i + 2]) << 18) & M
        h = (h + (h >> 11)) & M
    elif rem == 2:
        h = (h + g16(i)) & M
        h ^= (h << 11) & M
        h = (h + (h >> 17)) & M
    elif rem == 1:
        h = (h + sc(data[i])) & M
        h ^= (h << 10) & M
        h = (h + (h >> 1)) & M
    h ^= (h << 3) & M
    h = (h + (h >> 5)) & M
    h ^= (h << 4) & M
    h = (h + (h >> 17)) & M
    h ^= (h << 25) & M
    h = (h + (h >> 6)) & M
    return h


def unquote(line: str) -> str:
    # po2lmo drops the backslash only before " and \ and keeps other escapes (\n) as written
    s = line[line.index('"') + 1:line.rindex('"')]
    out, i = [], 0
    while i < len(s):
        if s[i] == '\\' and i + 1 < len(s) and s[i + 1] in '"\\':
            out.append(s[i + 1])
            i += 2
        else:
            out.append(s[i])
            i += 1
    return ''.join(out)


def parse(path):
    msgs, cur, field = [], None, None
    for raw in open(path, encoding='utf-8'):
        line = raw.strip()
        if not line or line.startswith('#'):
            continue
        if line.startswith('msgctxt ') or (line.startswith('msgid ') and (cur is None or 'id' in cur)):
            cur = {}
            msgs.append(cur)
        if line.startswith('msgctxt '):
            field = 'ctxt'
        elif line.startswith('msgid_plural '):
            field = 'id_plural'
        elif line.startswith('msgid '):
            field = 'id'
        elif line.startswith('msgstr['):
            field = 'str%d' % int(line[7:line.index(']')])
        elif line.startswith('msgstr '):
            field = 'str0'
        elif not line.startswith('"'):
            continue
        cur[field] = cur.get(field, '') + unquote(line)
    return msgs


def main(src, dst):
    data, index, offset = bytearray(), [], 0

    def add(key_id, val_id, val: bytes):
        nonlocal offset
        index.append((key_id, val_id, offset, len(val)))
        data.extend(val + b'\0' * ((4 - len(val) % 4) % 4))
        offset = len(data)

    for m in parse(src):
        mid, ctxt, plural = m.get('id', ''), m.get('ctxt'), m.get('id_plural')
        forms = sorted(int(k[3:]) for k in m if k.startswith('str'))
        if not mid:
            for field in m.get('str0', '').split('\\n'):
                if field.lower().startswith('plural-forms: '):
                    add(0, 0, field[14:].encode())
                    break
            continue
        n = max(forms) if forms else -1
        for i in forms:
            val = m['str%d' % i]
            if not val:
                continue
            if ctxt is not None and plural is not None:
                key = '%s\1%s\2%d' % (ctxt, mid, i)
            elif ctxt is not None:
                key = '%s\1%s' % (ctxt, mid)
            elif plural is not None:
                key = '%s\2%d' % (mid, i)
            else:
                key = mid
            k, v = key.encode(), val.encode()
            key_id = sfh_hash(k, len(k))
            if key_id != sfh_hash(v, len(v)):
                add(key_id, n + 1, v)
    if not offset:
        return
    with open(dst, 'wb') as f:
        f.write(bytes(data))
        for e in sorted(index, key=lambda e: e[0]):
            f.write(struct.pack('>IIII', *e))
        f.write(struct.pack('>I', offset))


if __name__ == '__main__':
    if len(sys.argv) != 3:
        sys.exit('Usage: po2lmo.py input.po output.lmo')
    main(sys.argv[1], sys.argv[2])
