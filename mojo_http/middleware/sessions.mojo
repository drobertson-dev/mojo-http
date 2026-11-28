"""`Sessions`: a few values kept for a browser between its requests, in a
signed cookie.

    api.add_middleware(Sessions(secret_key))
    ...
    var s = session(req)            # in a handler (a route: `session(self.req)`)
    var user = s.get("user")        # "" if there is none
    _ = s.set("user", "ada")        # False if the session would not fit its cookie
    s.pop("cart")
    s.clear()

- **The cookie holds the values themselves,** signed, not encrypted: the
  browser's user can read them, and cannot change them without the key.
  Keep ids and small settings there; nothing secret.
- **`secret_key`** signs (HMAC-SHA-256); use 32 random bytes, the same for
  every server that should accept the cookie. To change it, put the new
  key first and the old ones in `fallback_keys`: sessions signed with an
  old key are still read, and are signed with the new one when next
  written.
- **A session is good for `max_age` seconds** from when it was last
  written (14 days by default; 0: until the browser closes, with no limit
  here). The cookie is sent only when the session changed, so reading a
  session does not renew it. (Starlette's SessionMiddleware sends it on
  every response.)
- **A cookie that does not verify** (changed, signed with another key, or
  too old) is no session: the request starts with an empty one.
- **At most 3,000 bytes** of keys and values, so that the cookie stays
  under the 4,096 browsers allow; `set` refuses what would not fit.
- The cookie is `HttpOnly`, `SameSite=lax` and `Path=/` unless told
  otherwise (`same_site`, `path`, `domain`), and `Secure` with
  `https_only`. Its format is this project's own (`v1`); it is not
  Starlette's.
- A response sent in pieces gets its cookie too, if the session was
  changed before the first piece went out.
"""

from std.memory import alloc, dealloc, Layout, ThinAllocation

from mojo_http.http import Middleware, Request, Response, ResponseInfo
from mojo_http.http.response import unix_time_seconds

from .digest import base64url, base64url_decode, hmac_sha256, same_bytes

comptime _NOTE = "*session"
"""The request's session: where its values are (`Request._note`)."""
comptime _LIMIT = 3000
"""The most a session's keys and values may take, in bytes, with eight a
value for their framing."""


struct _Data(Movable):
    """One request's session: this worker's, used again for the next."""

    var keys: List[String]
    var values: List[String]
    var changed: Bool
    var came: Bool
    """The request brought a cookie (valid or not): clearing has one to expire."""
    var size: Int

    def __init__(out self):
        self.keys = List[String]()
        self.values = List[String]()
        self.changed = False
        self.came = False
        self.size = 0


comptime _DataPtr = Pointer[_Data, MutUntrackedOrigin]


@fieldwise_init
struct Session(ImplicitlyCopyable, TrivialRegisterPassable):
    """A request's session (`session(req)`): valid until the request is
    over. Without `Sessions` in front of the caller it is not `available`:
    it reads as empty, and keeps nothing."""

    var _data: Int

    def available(self) -> Bool:
        return self._data != 0

    def _find(self, key: StringSpan) -> Int:
        if self._data == 0:
            return -1
        var d = _DataPtr(unsafe_from_address=self._data)
        for i in range(len(d[].keys)):
            if StringSpan(d[].keys[i]) == key:
                return i
        return -1

    def has(self, key: StringSpan) -> Bool:
        return self._find(key) >= 0

    def get(self, key: StringSpan) -> String:
        """The value kept under `key`, or "" if there is none."""
        var i = self._find(key)
        if i < 0:
            return String()
        return _DataPtr(unsafe_from_address=self._data)[].values[i].copy()

    def set(self, key: StringSpan, value: StringSpan) -> Bool:
        """Keep `value` under `key`. False, with the session as it was, if
        it would then not fit its cookie (or there is no session)."""
        if self._data == 0:
            return False
        var d = _DataPtr(unsafe_from_address=self._data)
        var i = self._find(key)
        if i >= 0:
            if StringSpan(d[].values[i]) == value:
                return True
            var size = d[].size - d[].values[i].byte_length() + value.byte_length()
            if size > _LIMIT:
                return False
            d[].values[i] = String(value)
            d[].size = size
        else:
            var size = d[].size + key.byte_length() + value.byte_length() + 8
            if size > _LIMIT:
                return False
            d[].keys.append(String(key))
            d[].values.append(String(value))
            d[].size = size
        d[].changed = True
        return True

    def pop(self, key: StringSpan) -> String:
        """Forget `key`: the value it had, or ""."""
        var i = self._find(key)
        if i < 0:
            return String()
        var d = _DataPtr(unsafe_from_address=self._data)
        var k = d[].keys.pop(i)
        var v = d[].values.pop(i)
        d[].size -= k.byte_length() + v.byte_length() + 8
        d[].changed = True
        return v^

    def clear(self):
        """Forget everything: the cookie is taken back."""
        if self._data == 0:
            return
        var d = _DataPtr(unsafe_from_address=self._data)
        if len(d[].keys) > 0 or d[].came:
            d[].changed = True
        d[].keys.clear()
        d[].values.clear()
        d[].size = 0

    def keys(self) -> List[String]:
        if self._data == 0:
            return List[String]()
        return _DataPtr(unsafe_from_address=self._data)[].keys.copy()


def session(req: Request) -> Session:
    """The request's session, with `Sessions` among the middleware in front
    of the caller."""
    var data = 0
    var unused = 0
    if req._noted(_NOTE, 0, data, unused):
        return Session(data)
    return Session(0)


def _cookie(req: Request, name: String) -> String:
    """The value of cookie `name` among the request's Cookie fields, or ""."""
    for i in range(req.header_count()):
        var field = req.header_name(i).as_bytes()
        # "cookie", in either case, without making a string of every name.
        if len(field) != 6 or (field[0] | 32) != 99 or (field[1] | 32) != 111 or (field[2] | 32) != 111:
            continue
        if (field[3] | 32) != 107 or (field[4] | 32) != 105 or (field[5] | 32) != 101:
            continue
        for part in String(req.header_value(i)).split(";"):
            var pair = String(part.strip())
            if pair.byte_length() > name.byte_length() and pair.startswith(name) and pair.as_bytes()[name.byte_length()] == 61:
                return String(pair[byte = name.byte_length() + 1 :])
    return String()


def _digits(text: StringSpan) -> Int:
    """A decimal number of at most 18 digits, or -1."""
    var n = 0
    if text.byte_length() == 0 or text.byte_length() > 18:
        return -1
    for b in text.as_bytes():
        if b < 48 or b > 57:
            return -1
        n = n * 10 + Int(b) - 48
    return n


struct Sessions(Copyable, Middleware):
    """See the module docs."""

    var _secrets: List[String]
    """The key that signs, then the ones still read."""
    var _name: String
    var _max_age: Int
    var _attributes: String
    var _slots: List[Int]
    """This worker's `_Data` records (its own)."""
    var _free: List[Int]

    def __init__(
        out self,
        secret_key: String,
        *,
        cookie: String = "session",
        max_age: Int = 14 * 24 * 60 * 60,
        path: String = "/",
        same_site: String = "lax",
        https_only: Bool = False,
        domain: String = "",
        fallback_keys: List[String] = List[String](),
    ):
        self._secrets = List[String]()
        self._secrets.append(secret_key.copy())
        for k in fallback_keys:
            self._secrets.append(k.copy())
        self._name = cookie
        self._max_age = max(max_age, 0)
        self._attributes = String("; Path=", path, "; HttpOnly; SameSite=", same_site)
        if https_only:
            self._attributes += "; Secure"
        if domain.byte_length() > 0:
            self._attributes += String("; Domain=", domain)
        self._slots = List[Int]()
        self._free = List[Int]()

    def __init__(out self, *, copy: Self):
        self._secrets = copy._secrets.copy()
        self._name = copy._name.copy()
        self._max_age = copy._max_age
        self._attributes = copy._attributes.copy()
        self._slots = List[Int]()
        self._free = List[Int]()

    def __deinit__(deinit self):
        for slot in self._slots:
            var p = _DataPtr(unsafe_from_address=slot)
            p.unsafe_deinit_pointee()
            dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[_Data].single()))

    def _read(self, token: String, d: _DataPtr):
        """`token`'s values into `d`, if it verifies and is not too old."""
        var parts = token.split(".")
        if len(parts) != 4 or not (parts[0] == "v1"):
            return
        var mac = List[UInt8]()
        if not base64url_decode(parts[3].as_bytes(), mac) or len(mac) != 32:
            return
        var signed = String(token[byte = 0 : token.byte_length() - parts[3].byte_length() - 1])
        var good = False
        for key in self._secrets:
            if same_bytes(Span(hmac_sha256(key.as_bytes(), signed.as_bytes())), Span(mac)):
                good = True
                break
        if not good:
            return
        var written = _digits(parts[2])
        if written < 0 or (self._max_age > 0 and unix_time_seconds() > written + self._max_age):
            return
        var payload = List[UInt8]()
        if not base64url_decode(parts[1].as_bytes(), payload):
            return
        # Entries: a key's length, ":", the key, the value's length, ":", the value.
        var keys = List[String]()
        var values = List[String]()
        var at = 0
        var size = 0
        while at < len(payload):
            for which in range(2):
                var n = 0
                var digits = 0
                while at < len(payload) and payload[at] >= 48 and payload[at] <= 57 and digits < 6:
                    n = n * 10 + Int(payload[at]) - 48
                    at += 1
                    digits += 1
                if digits == 0 or at >= len(payload) or payload[at] != 58 or at + 1 + n > len(payload):
                    return
                var text = String(StringSlice(unsafe_from_utf8=Span(payload)[at + 1 : at + 1 + n]))
                at += 1 + n
                size += n
                if which == 0:
                    keys.append(text^)
                else:
                    values.append(text^)
            size += 8
        d[].keys = keys^
        d[].values = values^
        d[].size = size

    def _write(self, d: _DataPtr) -> String:
        """The cookie's value for `d`'s values, signed now."""
        var payload = String()
        for i in range(len(d[].keys)):
            payload += String(d[].keys[i].byte_length(), ":", d[].keys[i], d[].values[i].byte_length(), ":", d[].values[i])
        var signed = String("v1.", base64url(payload.as_bytes()), ".", unix_time_seconds())
        var mac = hmac_sha256(self._secrets[0].as_bytes(), signed.as_bytes())
        return String(signed, ".", base64url(Span(mac)))

    def before(mut self, req: Request, res: Response) -> Bool:
        var slot: Int
        if len(self._free) > 0:
            slot = self._free.pop()
        else:
            var mem = alloc(Layout[_Data].single())
            mem.unsafe_ptr().unsafe_write(_Data())
            slot = Int(mem^.unsafe_leak())
            self._slots.append(slot)
        var d = _DataPtr(unsafe_from_address=slot)
        d[].keys.clear()
        d[].values.clear()
        d[].changed = False
        d[].size = 0
        var token = _cookie(req, self._name)
        d[].came = token.byte_length() > 0
        if d[].came:
            self._read(token, d)
        req._note(_NOTE, slot, 0)
        return True

    def on_head(mut self, req: Request, res: Response):
        var s = session(req)
        if not s.available():
            return
        var d = _DataPtr(unsafe_from_address=s._data)
        if not d[].changed:
            return
        d[].changed = False
        if len(d[].keys) == 0:
            res.header("Set-Cookie", String(self._name, "=; Max-Age=0", self._attributes))
        elif self._max_age > 0:
            res.header("Set-Cookie", String(self._name, "=", self._write(d), "; Max-Age=", self._max_age, self._attributes))
        else:
            res.header("Set-Cookie", String(self._name, "=", self._write(d), self._attributes))

    def after(mut self, req: Request, info: ResponseInfo):
        var slot = 0
        var unused = 0
        if req._noted(_NOTE, 0, slot, unused):
            self._free.append(slot)
