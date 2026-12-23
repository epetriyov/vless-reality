import os, sys, unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "scripts"))
import slim_geoip as S  # noqa: E402


def ld(field, payload):
    return S._enc((field << 3) | 2) + S._enc(len(payload)) + payload


def cidr(ip, prefix):
    return ld(2, ld(1, bytes(ip)) + S._enc(2 << 3) + S._enc(prefix))


def entry(code, *cidrs):
    return ld(1, ld(1, code.encode()) + b"".join(cidrs))


def parse(data):
    """{код: [(len(ip), prefix), ...]} из geoip.dat."""
    res, i = {}, 0
    while i < len(data):
        _, i = S.varint(data, i)
        n, i = S.varint(data, i)
        body, i = data[i:i + n], i + n
        code, nets, j = None, [], 0
        while j < len(body):
            t, j = S.varint(body, j)
            m, j = S.varint(body, j)
            v, j = body[j:j + m], j + m
            if t >> 3 == 1:
                code = v.decode()
            elif t >> 3 == 2:
                ip, pre, k = None, 0, 0
                while k < len(v):
                    tt, k = S.varint(v, k)
                    if tt & 7 == 2:
                        mm, k = S.varint(v, k)
                        ip, k = v[k:k + mm], k + mm
                    else:
                        pre, k = S.varint(v, k)
                nets.append((len(ip), pre))
        res[code] = nets
    return res


SRC = (entry("RU", cidr([5, 0, 0, 0], 13), cidr([77, 88, 0, 0], 18), cidr([91, 1, 2, 0], 22),
             cidr([91, 1, 3, 0], 23), cidr([91, 1, 4, 0], 24), cidr([91, 1, 5, 1], 32),
             cidr([0x2a, 2, 6, 0xb8] + [0] * 12, 32))
       + entry("PRIVATE", cidr([10, 0, 0, 0], 8), cidr([0xfc] + [0] * 15, 7))
       + entry("US", cidr([8, 8, 8, 0], 24)))


class TestSlim(unittest.TestCase):
    def test_ru_without_ipv6_and_small_v4(self):
        out, found = S.slim(SRC, {"RU", "PRIVATE"})
        self.assertEqual(found, {"RU", "PRIVATE"})
        self.assertEqual(parse(out)["RU"], [(4, 13), (4, 18), (4, 22)])

    def test_private_untouched(self):
        out, _ = S.slim(SRC, {"RU", "PRIVATE"})
        self.assertEqual(parse(out)["PRIVATE"], [(4, 8), (16, 7)])

    def test_other_codes_dropped(self):
        out, _ = S.slim(SRC, {"RU", "PRIVATE"})
        self.assertNotIn("US", parse(out))

    def test_full_keeps_everything_byte_for_byte(self):
        out, _ = S.slim(SRC, {"RU", "PRIVATE"}, full=True)
        self.assertEqual(out, SRC[:len(out)])
        self.assertEqual(len(parse(out)["RU"]), 7)


if __name__ == "__main__":
    unittest.main()
