"""A query's parameters and its result.

Both travel as text, PostgreSQL's own format for every type: a parameter
is the text the server would accept in SQL (`42`, `t`, `2026-11-03`), its
type taken from the statement; a result column is the server's text for
the value (`42`, `t`, `{"a": 1}` for jsonb). `Rows` keeps them as they
came, one copy per row, and converts on access.

    var params = Params()
    params.add_int(10)
    params.add_text("widget")
    ...
    for r in range(len(rows)):
        var id = rows.int(r, 0)
        var name = rows.text(r, 1)        # a view of the rows' bytes
"""

from mojo_http.http.buffer import copy_bytes

from .wire import get_i16, get_i32, get_u8, text_at


struct Params(Copyable, Defaultable, Movable, Sized):
    """Parameters `$1`, `$2`, ... in order, as text (`lens[i]` -1: NULL)."""

    var data: List[UInt8]
    var lens: List[Int]

    def __init__(out self):
        self.data = List[UInt8]()
        self.lens = List[Int]()

    def __len__(self) -> Int:
        return len(self.lens)

    def add_text(mut self, v: StringSpan):
        self.data.extend(v.as_bytes())
        self.lens.append(v.byte_length())

    def add_int(mut self, v: Int):
        var s = String(v)
        self.add_text(s)

    def add_float(mut self, v: Float64):
        var s = String(v)
        self.add_text(s)

    def add_bool(mut self, v: Bool):
        self.add_text("t" if v else "f")

    def add_null(mut self):
        self.lens.append(-1)


@no_inline
def rows_add(rows: Int, p: Int, n: Int, expected: Int) -> Bool:
    """`Rows.add_row` for the rows at an address: the client's own way in,
    for every row of every result. (As a method reached through a pointer
    to the query, the call moved each of the struct's fields into place and
    back around it; here the fields are touched where they are.) Room for
    the row's cells is made once and they are written in place, as its
    bytes are; a row found malformed part-way takes its cells back out."""
    var r = Pointer[Rows, MutUntrackedOrigin](unsafe_from_address=rows)
    if n < 2:
        return False
    var cols = get_i16(p)
    if cols < 0 or (r[].count > 0 and cols != r[].columns) or (expected >= 0 and cols != expected):
        return False
    var size = n - 2
    var base = len(r[].data)
    var held = len(r[].cells)
    r[].cells.resize(unsafe_uninit_length=held + 2 * cols)  # (growing, it at least doubles)
    var cell = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=Int(r[].cells.unsafe_ptr()) + 8 * held)
    var at = 2
    for k in range(cols):
        var l = -2
        if at + 4 <= n:
            l = get_i32(p + at)
            at += 4
        if l < -1 or (l > 0 and at + l > n):
            r[].cells.resize(unsafe_uninit_length=held)
            return False
        cell[unsafe_offset=2 * k] = base + at - 2
        cell[unsafe_offset=2 * k + 1] = l
        if l > 0:
            at += l
    # One copy of the whole row; the cells point into it.
    r[].data.resize(unsafe_uninit_length=base + size)
    copy_bytes(Int(r[].data.unsafe_ptr()) + base, p + 2, size)
    r[].columns = cols
    r[].count += 1
    return True


struct Rows(Movable, Sized):
    """The rows a statement returned, its columns' names and types, and its
    command tag (`SELECT 3`, `INSERT 0 1`). Cells are text; NULL is told
    apart by `is_null`."""

    var data: List[UInt8]
    """Every cell's bytes, row after row."""
    var cells: List[Int]
    """Two per cell: its offset in `data` and its length (-1: NULL)."""
    var columns: Int
    var count: Int
    var desc: List[UInt8]
    """The RowDescription's payload, read on demand."""
    var tag: String

    def __init__(out self):
        self.data = List[UInt8]()
        self.cells = List[Int]()
        self.columns = 0
        self.count = 0
        self.desc = List[UInt8]()
        self.tag = String()

    def __len__(self) -> Int:
        return self.count

    def add_row(mut self, p: Int, n: Int, expected: Int = -1) -> Bool:
        """A DataRow's payload: its column count, then each column's length
        and bytes. False if it's malformed, or has other than `expected`
        columns (the RowDescription's count; -1: not known): the rows are
        then as they were."""
        return rows_add(Int(Pointer(to=self)), p, n, expected)

    def expect(mut self, bytes: Int, cells: Int):
        """Room for a result of about this size before its first row: what
        the statement returned last time, so its rows are stored without
        the storage growing under them."""
        if bytes > self.data.capacity():
            self.data.reserve(bytes)
        if cells > self.cells.capacity():
            self.cells.reserve(cells)

    def size(self) -> Int:
        """The bytes the rows hold."""
        return len(self.data)

    @always_inline
    def _cell(self, r: Int, c: Int) -> Int:
        """Where the cell's two entries are in `cells`, or -1 for a row or
        a column the result doesn't have: the statement says how many
        columns the application expects, the server how many there are."""
        if r < 0 or r >= self.count or c < 0 or c >= self.columns:
            return -1
        # Both entries are there: `add_row` appends two for each column of
        # each row it counts, so the accessors read them unchecked.
        return 2 * (r * self.columns + c)

    def is_null(self, r: Int, c: Int) -> Bool:
        """Whether the cell is NULL. A cell the result doesn't have (a row
        past the last, a column past the row's) reads as NULL through
        every accessor."""
        var at = self._cell(r, c)
        return at < 0 or self.cells.unsafe_get(at + 1) < 0

    def cell_ptr(self, r: Int, c: Int) -> Int:
        """The address of the cell's text (valid while the rows are)."""
        var at = self._cell(r, c)
        return Int(self.data.unsafe_ptr()) + (self.cells.unsafe_get(at) if at >= 0 else 0)

    def cell_len(self, r: Int, c: Int) -> Int:
        """The length of the cell's text; 0 for NULL."""
        var at = self._cell(r, c)
        return max(self.cells.unsafe_get(at + 1), 0) if at >= 0 else 0

    def bytes(ref self, r: Int, c: Int) -> Span[UInt8, origin_of(self.data)]:
        """The cell's bytes (none for NULL): a view that keeps the rows
        alive while it's used."""
        var at = self._cell(r, c)
        var start = 0
        var n = 0
        if at >= 0:
            start = self.cells.unsafe_get(at)
            n = max(self.cells.unsafe_get(at + 1), 0)
        return Span[UInt8, origin_of(self.data)](unsafe_ptr=self.data.unsafe_ptr().unsafe_offset(start), length=n)

    def text(ref self, r: Int, c: Int) -> StringSpan[origin_of(self.data)]:
        """The cell as text ("" for NULL), a view as `bytes` is."""
        return StringSpan[origin_of(self.data)](unsafe_from_utf8=self.bytes(r, c))

    def int(self, r: Int, c: Int) -> Int:
        """The cell as an integer (int2, int4, int8, oid, ...); 0 for NULL
        or for text that isn't one."""
        var at = self._cell(r, c)
        if at < 0:
            return 0
        var p = Int(self.data.unsafe_ptr()) + self.cells.unsafe_get(at)
        var n = self.cells.unsafe_get(at + 1)
        var i = 0
        var negative = False
        if n > 0 and (get_u8(p) == 45 or get_u8(p) == 43):
            negative = get_u8(p) == 45
            i = 1
        if i >= n:
            return 0
        var v = 0
        while i < n:
            var d = get_u8(p + i) - 48
            if d < 0 or d > 9:
                return 0
            v = v * 10 + d
            i += 1
        return -v if negative else v

    def float(self, r: Int, c: Int) -> Float64:
        """The cell as a float (float4, float8, numeric); 0 for NULL or for
        text that isn't one (NaN and the infinities are read)."""
        if self.is_null(r, c):
            return 0.0
        try:
            return Float64(String(self.text(r, c)))
        except:
            return 0.0

    def bool(self, r: Int, c: Int) -> Bool:
        """The cell as a boolean: `t` is True."""
        return self.cell_len(r, c) == 1 and get_u8(self.cell_ptr(r, c)) == 116

    def _desc_field(self, i: Int) -> Int:
        """Where column `i`'s entry starts in the RowDescription, or -1."""
        var n = len(self.desc)
        if n < 2 or i < 0 or i >= get_i16(Int(self.desc.unsafe_ptr())):
            return -1
        var p = Int(self.desc.unsafe_ptr())
        var at = 2
        for _ in range(i):
            while at < n and get_u8(p + at) != 0:
                at += 1
            at += 1 + 18
        return at if at < n else -1

    def column_count(self) -> Int:
        """Columns in the description, which a statement with no rows has
        too; `columns` is the rows' own count."""
        return get_i16(Int(self.desc.unsafe_ptr())) if len(self.desc) >= 2 else self.columns

    def column_name(self, i: Int) -> String:
        var at = self._desc_field(i)
        if at < 0:
            return String()
        var p = Int(self.desc.unsafe_ptr())
        var end = at
        while end < len(self.desc) and get_u8(p + end) != 0:
            end += 1
        return String(text_at(p + at, end - at))

    def column_type(self, i: Int) -> Int:
        """Column `i`'s type OID (23 int4, 25 text, 16 bool, 3802 jsonb...),
        or 0 if unknown."""
        var at = self._desc_field(i)
        if at < 0:
            return 0
        var p = Int(self.desc.unsafe_ptr())
        while at < len(self.desc) and get_u8(p + at) != 0:
            at += 1
        at += 1 + 6  # the table's OID and the column's number
        return get_i32(p + at) & 0xFFFFFFFF if at + 4 <= len(self.desc) else 0

    def column(self, name: StringSpan) -> Int:
        """The index of the column called `name` (the first, if two are),
        or -1."""
        var read = 0
        return self._find(name, read)

    def _find(self, name: StringSpan, mut read: Int) -> Int:
        """`column`, in one pass over the description: each name is read
        where the one before it ended. `read` grows by the bytes of the
        description looked at."""
        var n = len(self.desc)
        if n < 2:
            return -1
        var p = Int(self.desc.unsafe_ptr())
        var want = name.as_bytes()
        var at = 2
        for i in range(get_i16(p)):
            if at >= n:
                break
            var k = 0
            var same = True
            while at + k < n and get_u8(p + at + k) != 0:
                same = same and k < len(want) and Int(want[k]) == get_u8(p + at + k)
                k += 1
            read += k + 1
            if same and k == len(want):
                return i
            at += k + 1 + 18
        return -1

    def affected(self) -> Int:
        """The tag's row count: rows inserted, updated, deleted, selected
        (its last number); 0 if it has none."""
        var b = self.tag.as_bytes()
        var i = len(b)
        var v = 0
        var scale = 1
        while i > 0 and b[i - 1] >= 48 and b[i - 1] <= 57:
            v += Int(b[i - 1] - 48) * scale
            scale *= 10
            i -= 1
        return v if i < len(b) else 0


struct Batch(Movable, Sized):
    """Statements to run as one transaction (`Postgres.transaction`): all
    of them, or, if one fails, none. Each with its own parameters.

        var b = Batch()
        b.add("UPDATE accounts SET balance = balance - $1 WHERE id = $2", debit)
        b.add("UPDATE accounts SET balance = balance + $1 WHERE id = $2", credit)
        var done = __await db.transaction(b)
    """

    var sql: List[String]
    var params: List[Params]

    def __init__(out self):
        self.sql = List[String]()
        self.params = List[Params]()

    def __len__(self) -> Int:
        return len(self.sql)

    def add(mut self, sql: StringSpan, params: Params):
        self.sql.append(String(sql))
        self.params.append(params.copy())

    def add(mut self, sql: StringSpan):
        """A statement that takes no parameters."""
        self.sql.append(String(sql))
        self.params.append(Params())


struct BatchRows(Movable, Sized):
    """What a transaction's statements returned, one `Rows` each, in
    order. A statement the transaction doesn't have (an index past the
    last) reads as one that returned nothing: no tag, no rows."""

    var results: List[Rows]

    def __init__(out self):
        self.results = List[Rows]()

    def __len__(self) -> Int:
        return len(self.results)

    def tag(self, i: Int) -> String:
        """Statement `i`'s command tag (`UPDATE 1`)."""
        if i < 0 or i >= len(self.results):
            return String()
        return self.results[i].tag.copy()

    def take(mut self, i: Int) -> Rows:
        """Statement `i`'s rows, moved out (an empty `Rows` stays)."""
        var r = Rows()
        if i >= 0 and i < len(self.results):
            swap(r, self.results[i])
        return r^
