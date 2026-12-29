"""把 IP 国家库的 CSV 压成应用直接内存映射的 countries.bin。

用法：python3 -I scripts/build-countries.py <ipv4-num.csv> <ipv6-num.csv> <输出文件>
数据：@ip-location-db/dbip-country（DB-IP Lite，CC BY 4.0，界面须附 https://db-ip.com 链接）

格式（小端）：魔数 "MNC1"，国家数、IPv4 段数、IPv6 段数各 4 字节，国家代码表（每个 2 字节），补零到 8 的倍数，
然后依次是 IPv6 起点（高 64 位）、IPv4 起点（32 位）、IPv6 国家编号、IPv4 国家编号。编号 0 表示没有数据。
"""
import ipaddress
import struct
import sys
from array import array


# Cloudflare 的地址全球共用，没有固定位置，库里标的加拿大会误导，统一按登记地。
# 来源：https://www.cloudflare.com/ips/
ANYCAST = [ipaddress.ip_network(text) for text in (
    "173.245.48.0/20 103.21.244.0/22 103.22.200.0/22 103.31.4.0/22 141.101.64.0/18 108.162.192.0/18 190.93.240.0/20 "
    "188.114.96.0/20 197.234.240.0/22 198.41.128.0/17 162.158.0.0/15 104.16.0.0/13 104.24.0.0/14 172.64.0.0/13 131.0.72.0/22 "
    "2400:cb00::/32 2606:4700::/32 2803:f800::/32 2405:b500::/32 2405:8100::/32 2a06:98c0::/29 2c0f:f248::/32").split()]


def rows(path, version):
    fixed = [(int(net[0]), int(net[-1]), "US") for net in ANYCAST if net.version == version]
    result = list(fixed)
    with open(path) as file:
        for line in file:
            first, last, code = line.strip().split(",")
            pieces = [(int(first), int(last))]
            for low, high, _ in fixed:
                pieces = [part for a, b in pieces for part in ((a, min(b, low - 1)), (max(a, high + 1), b)) if part[0] <= part[1]] \
                    if any(a <= high and b >= low for a, b in pieces) else pieces
            result += [(a, b, code) for a, b in pieces]
    return sorted(result)


def ranges(path, version, shift, bits):
    starts, codes, following = [], [], 0

    def add(start, code):
        # 比 /64 更细的分段落在同一个起点上，保留先出现的。
        if starts and starts[-1] == start:
            if codes[-1] == "":
                codes[-1] = code
            return
        if not codes or codes[-1] != code:
            starts.append(start)
            codes.append(code)

    add(0, "")
    for first, last, code in rows(path, version):
        first, last = first >> shift, last >> shift
        if first > following:
            add(following, "")
        add(first, code)
        following = max(following, last + 1)
    if following < 1 << bits:
        add(following, "")
    assert starts == sorted(set(starts))
    return starts, codes


v4, v6 = ranges(sys.argv[1], 4, 0, 32), ranges(sys.argv[2], 6, 64, 64)
names = [""] + sorted({code for _, codes in (v4, v6) for code in codes if code})
assert len(names) <= 256 and all(len(name) == 2 and name.isascii() for name in names[1:])
index = {name: number for number, name in enumerate(names)}
header = b"MNC1" + struct.pack("<III", len(names) - 1, len(v4[0]), len(v6[0])) + "".join(names).encode()
header += b"\0" * (-len(header) % 8)
with open(sys.argv[3], "wb") as output:
    output.write(header)
    output.write(struct.pack(f"<{len(v6[0])}Q", *v6[0]))
    output.write(struct.pack(f"<{len(v4[0])}I", *v4[0]))
    output.write(array("B", (index[code] for code in v6[1])).tobytes())
    output.write(array("B", (index[code] for code in v4[1])).tobytes())
print(len(names) - 1, "个国家或地区，IPv4", len(v4[0]), "段，IPv6", len(v6[0]), "段")
