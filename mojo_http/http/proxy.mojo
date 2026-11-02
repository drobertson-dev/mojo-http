"""Which peers may say who the client is: `X-Forwarded-For` and
`X-Forwarded-Proto` from a trusted proxy (uvicorn's `--proxy-headers` and
`--forwarded-allow-ips`).

    var proxy = ProxyHeaders("127.0.0.1,10.0.0.0/8")
    var who = proxy.resolve(req)      # who.client: "203.0.113.7", or empty

A request's own TCP peer must be trusted for its headers to count. The
client is then the rightmost `X-Forwarded-For` address that isn't a trusted
proxy (each proxy appends the address it got the request from), or the
leftmost if they all are; a malformed address anywhere discards the whole
chain. `X-Forwarded-Proto` counts if there is one, `http` or `https`. The
policy follows mojo-native-http's ASGI runner (`proxy.py`).

Peers and trusted entries are IPv4 or IPv6 (`fd00::/8`); an IPv4-mapped
peer (a listener on `::`) is IPv4. A forwarded client may be either.
"""

from mojo_http.platform.socket import Ipv6, format_ipv4, parse_ipv4, parse_ipv6

from .server import Request

comptime SCHEME_HTTP = 1
comptime SCHEME_HTTPS = 2


@fieldwise_init
struct Forwarded(Movable):
    """What a trusted proxy said. Empty `client`: use the TCP peer; `scheme`
    0: keep the connection's, else `SCHEME_HTTP` or `SCHEME_HTTPS`."""

    var client: String
    var scheme: Int


struct ProxyHeaders(Copyable, Defaultable, Movable):
    var all: Bool
    """`*`: every peer is trusted."""
    var nets: List[Int]
    """Pairs: an IPv4 network (host order) and its mask."""
    var nets6: List[UInt64]
    """Fours: an IPv6 network's halves, then its mask's."""

    def __init__(out self):
        """Trusts no one: forwarded headers never count."""
        self.all = False
        self.nets = List[Int]()
        self.nets6 = List[UInt64]()

    def __init__(out self, trusted: StringSpan) raises:
        """`trusted`: comma-separated addresses and networks, IPv4
        (`10.0.0.0/8`) or IPv6 (`fd00::/8`), or `*` alone for every peer."""
        self.all = False
        self.nets = List[Int]()
        self.nets6 = List[UInt64]()
        var star = False
        var count = 0
        var text = String(trusted)
        for part in text.split(","):
            var entry = part.strip()
            if entry.byte_length() == 0:
                continue
            count += 1
            if entry == "*":
                star = True
                continue
            var six = _ipv6(entry.split("/")[0])
            var slash = entry.find("/")
            var most = 128 if six else 32
            var bits = most
            var addr_text = entry
            if slash >= 0:
                addr_text = entry[byte=:slash]
                var digits = entry[byte = slash + 1 :]
                bits = -1
                if digits.byte_length() > 0 and digits.byte_length() <= 3 and _digits(digits):
                    bits = Int(String(digits))
                if bits < 0 or bits > most:
                    raise Error("trusted proxies: bad network '" + String(entry) + "'")
            if six:
                var a6 = Ipv6(0, 0)
                if not parse_ipv6(addr_text, a6):
                    raise Error("trusted proxies: '" + String(entry) + "' isn't an IP address or network")
                var m = _mask6(bits)
                self.nets6.append(a6.hi & m.hi)
                self.nets6.append(a6.lo & m.lo)
                self.nets6.append(m.hi)
                self.nets6.append(m.lo)
                continue
            var addr = _ipv4(addr_text)
            if addr < 0:
                raise Error("trusted proxies: '" + String(entry) + "' isn't an IP address or network")
            var mask = 0 if bits == 0 else (0xFFFFFFFF << (32 - bits)) & 0xFFFFFFFF
            self.nets.append(addr & mask)
            self.nets.append(mask)
        if star:
            if count > 1:
                raise Error("trusted proxies: use '*' alone, or a list of addresses and networks")
            self.all = True

    def trusts(self, addr: UInt32) -> Bool:
        """Whether a peer at `addr` (host order; 0: unknown) is trusted."""
        if addr == 0:
            return False
        if self.all:
            return True
        var a = Int(addr)
        for k in range(0, len(self.nets), 2):
            if a & self.nets[k + 1] == self.nets[k]:
                return True
        return False

    def trusts6(self, addr: Ipv6) -> Bool:
        """Whether a peer at IPv6 `addr` is trusted."""
        if self.all:
            return True
        for k in range(0, len(self.nets6), 4):
            if addr.hi & self.nets6[k + 2] == self.nets6[k] and addr.lo & self.nets6[k + 3] == self.nets6[k + 1]:
                return True
        return False

    def trusts_peer(self, req: Request) -> Bool:
        """Whether `req`'s peer is trusted, of either family. One without an
        address (a Unix-domain socket's) only under `*`, as in uvicorn."""
        var v6 = req.peer_ipv6()
        if v6.hi != 0 or v6.lo != 0:
            return self.trusts6(v6)
        if req.peer_ip() == 0 and req.peer_port() == 0:
            return self.all
        return self.trusts(req.peer_ip())

    def active(self) -> Bool:
        """Whether any peer is trusted."""
        return self.all or len(self.nets) > 0 or len(self.nets6) > 0

    def resolve(self, req: Request) -> Forwarded:
        """What `req`'s headers say, if its peer is trusted."""
        var none = Forwarded(String(), 0)
        if not self.active() or not self.trusts_peer(req):
            return none^
        var chain = String()
        var proto = StringSpan[ImmUntrackedOrigin]()
        var protos = 0
        for i in range(req.header_count()):
            var name = req.header_name(i)
            if _named(name, "x-forwarded-for"):
                if chain.byte_length() > 0:
                    chain += ","
                chain += req.header_value(i)
            elif _named(name, "x-forwarded-proto"):
                proto = req.header_value(i)
                protos += 1
        var scheme = 0
        if protos == 1:
            var p = String(proto.strip()).lower()
            scheme = SCHEME_HTTPS if p == "https" else (SCHEME_HTTP if p == "http" else 0)
        return Forwarded(self.client(chain), scheme)

    def client(self, chain: StringSpan) -> String:
        """The client named by an `X-Forwarded-For` chain (several fields
        joined with commas) that reached us through trusted proxies; empty
        if there is none or it is malformed. IPv4 addresses come back in
        canonical form, IPv6 lowercased."""
        if chain.byte_length() == 0:
            return String()
        var text = String(chain)
        var hops = List[String]()
        var v6 = Ipv6(0, 0)
        for part in text.split(","):
            var entry = part.strip()
            var v4 = _ipv4(entry)
            if v4 >= 0:
                hops.append(format_ipv4(UInt32(v4)))
            elif _ipv6(entry) and parse_ipv6(entry, v6):
                hops.append(String(entry).lower())
            else:
                return String()
        var k = len(hops) - 1
        while k > 0:
            var v4 = _ipv4(hops[k])
            if v4 >= 0:
                if not self.trusts(UInt32(v4)):
                    return hops[k].copy()
            elif not parse_ipv6(hops[k], v6) or not self.trusts6(v6):
                return hops[k].copy()
            k -= 1
        return hops[0].copy()


def _mask6(bits: Int) -> Ipv6:
    """An IPv6 network mask of `bits` (0 to 128) leading ones."""
    var ones = ~UInt64(0)
    if bits <= 0:
        return Ipv6(0, 0)
    if bits < 64:
        return Ipv6(ones << UInt64(64 - bits), 0)
    if bits == 64:
        return Ipv6(ones, 0)
    if bits < 128:
        return Ipv6(ones, ones << UInt64(128 - bits))
    return Ipv6(ones, ones)


def _named(name: StringSpan, lower: StringSpan) -> Bool:
    """`name` is `lower` in any case."""
    if name.byte_length() != lower.byte_length():
        return False
    var a = name.as_bytes()
    var b = lower.as_bytes()
    for i in range(len(a)):
        var x = a[i]
        if x >= 65 and x <= 90:
            x += 32
        if x != b[i]:
            return False
    return True


def _digits(text: StringSpan) -> Bool:
    for b in text.as_bytes():
        if b < 48 or b > 57:
            return False
    return True


def _ipv4(text: StringSpan) -> Int:
    """A dotted quad's address (host order), or -1 (unlike `parse_ipv4`,
    `localhost` isn't one)."""
    if text.byte_length() < 7 or text.byte_length() > 15:
        return -1
    var first = text.as_bytes()[0]
    if first < 48 or first > 57:
        return -1
    return parse_ipv4(text)


def _ipv6(text: StringSpan) -> Bool:
    """Whether `text` looks like an IPv6 address: hex digits, colons (two
    at least) and the dots of an embedded IPv4 tail."""
    var colons = 0
    if text.byte_length() < 2 or text.byte_length() > 45:
        return False
    for b in text.as_bytes():
        if b == 58:
            colons += 1
        elif not (b >= 48 and b <= 57 or b >= 97 and b <= 102 or b >= 65 and b <= 70 or b == 46):
            return False
    return colons >= 2
