#!/usr/bin/env python3
"""Тонкий geoip.dat: оставляет только указанные коды стран (по умолчанию RU, PRIVATE).

GeoIPList { repeated GeoIP entry = 1 { string country_code = 1; repeated CIDR cidr = 2; bool reverse_match = 3 } }
CIDR { bytes ip = 1; uint32 prefix = 2 }
Записи копируются байт-в-байт, кроме RU: в ней остаются только IPv4 с префиксом /22 и крупнее (без IPv6), чтобы
ядро Xray на телефоне занимало меньше памяти (лимит iOS Network Extension ~50 МБ; замер: 45 -> 39 МБ, ~96% адресов RU).
--full отключает фильтр RU.
Только stdlib. Запуск: slim_geoip.py [--full] in.dat out.dat [RU PRIVATE ...]
Запись атомарная (tmp + rename); при пустом результате или отсутствии RU выходной файл не трогается.
"""
import os
import sys

RU_MIN_V4_PREFIX = 22  # IPv4-сети мельче /22 в RU отбрасываются


def varint(b, i):
    r = s = 0
    while True:
        c = b[i]
        i += 1
        r |= (c & 0x7F) << s
        if not c & 0x80:
            return r, i
        s += 7


def slim(data, keep, full=False):
    out, found, i = bytearray(), set(), 0
    while i < len(data):
        tag, i = varint(data, i)
        if tag & 7 != 2:
            raise ValueError("unexpected wire type at %d" % i)
        ln, i = varint(data, i)
        body = data[i:i + ln]
        if len(body) != ln:
            raise ValueError("truncated")
        i += ln
        if tag >> 3 != 1:
            continue
        code = _country_code(body)
        if code in keep:
            found.add(code)
            if code == "RU" and not full:
                body = _trim_ru(body)
            out += b"\x0a" + _enc(len(body)) + body
    return bytes(out), found


def _trim_ru(body):
    """Entry RU без IPv6 и без IPv4 мельче RU_MIN_V4_PREFIX; прочие поля копируются как есть."""
    out, j = bytearray(), 0
    while j < len(body):
        start = j
        t, j = varint(body, j)
        if t & 7 == 2:
            n, j = varint(body, j)
            j += n
            if t >> 3 == 2 and not _keep_cidr(body[j - n:j]):
                continue
        elif t & 7 == 0:
            _, j = varint(body, j)
        else:
            raise ValueError("unexpected wire type in RU entry")
        out += body[start:j]
    return bytes(out)


def _keep_cidr(c):
    ip, prefix, k = b"", 0, 0
    while k < len(c):
        t, k = varint(c, k)
        if t & 7 == 2:
            n, k = varint(c, k)
            if t >> 3 == 1:
                ip = c[k:k + n]
            k += n
        else:
            v, k = varint(c, k)
            if t >> 3 == 2:
                prefix = v
    return len(ip) == 4 and prefix <= RU_MIN_V4_PREFIX


def _country_code(body):
    """Разбирает поля entry целиком и возвращает country_code (поле 1) независимо от порядка сериализации."""
    j = 0
    try:
        while j < len(body):
            t, j = varint(body, j)
            if t & 7 == 2:
                n, j = varint(body, j)
                if t >> 3 == 1:
                    return body[j:j + n].decode().upper()
                j += n
            elif t & 7 == 0:
                _, j = varint(body, j)
            elif t & 7 == 1:
                j += 8
            elif t & 7 == 5:
                j += 4
            else:
                raise ValueError("unexpected wire type in entry")
    except IndexError:
        raise ValueError("truncated entry in geoip.dat")
    return None


def _enc(n):
    o = bytearray()
    while True:
        b = n & 0x7F
        n >>= 7
        if n:
            o.append(b | 0x80)
        else:
            o.append(b)
            return bytes(o)


def main():
    args = sys.argv[1:]
    full = "--full" in args
    args = [a for a in args if a != "--full"]
    if len(args) < 2:
        sys.exit(__doc__)
    src, dst = args[0], args[1]
    keep = {c.upper() for c in args[2:]} or {"RU", "PRIVATE"}
    out, found = slim(open(src, "rb").read(), keep, full)
    if "RU" not in found or not out:
        sys.exit("ERROR: RU not found in %s, output not written" % src)
    tmp = dst + ".tmp.%d" % os.getpid()
    with open(tmp, "wb") as f:
        f.write(out)
    os.chmod(tmp, 0o644)
    os.replace(tmp, dst)
    print("ok %s -> %s/geoip.dat: %d bytes, codes %s" % (src, os.path.dirname(os.path.dirname(dst)) + "/<token>", len(out), ",".join(sorted(found))))  # токен не печатаем


if __name__ == "__main__":
    main()
