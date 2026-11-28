"""Native scalar Thompson automaton for the Rust regex language profile.

The parser owns an indexed tree; emitted instructions own no tree pointers.
Search uses iterative, deduplicated epsilon closure, with O(states * scalars)
work and O(states) working storage. There is no recursive backtracking.
"""
from .regex_sets import (
    Ranges,
    interval,
    unite,
    intersect,
    subtract,
    complement,
    folded,
    perl_set,
    property_set,
)

comptime I = 1
comptime M = 2
comptime S = 4
comptime U = 8
comptime X = 16
comptime R = 32
comptime G = 64
comptime MAX_STATES = 1 << 20
comptime MAX_PATTERN_BYTES = 1 << 20
comptime MAX_INTERVALS = 1 << 18


def next_scalar(text: StringSpan, mut at: Int) -> Int:
    var b = text.as_bytes()
    var c = Int(b[at])
    at += 1
    var n = 0
    if c >= 240:
        c &= 7
        n = 3
    elif c >= 224:
        c &= 15
        n = 2
    elif c >= 192:
        c &= 31
        n = 1
    for _ in range(n):
        if at < len(b):
            c = (c << 6) | (Int(b[at]) & 63)
            at += 1
    return c


def scalars(text: StringSpan) -> List[Int]:
    var out = List[Int]()
    var at = 0
    while at < text.byte_length():
        out.append(next_scalar(text, at))
    return out^


def is_space(c: Int) -> Bool:
    # Rust char::is_whitespace, Unicode White_Space (the pinned UCD).
    return (
        9 <= c <= 13
        or c == 32
        or c == 0x85
        or c == 0xA0
        or c == 0x1680
        or 0x2000 <= c <= 0x200A
        or c == 0x2028
        or c == 0x2029
        or c == 0x202F
        or c == 0x205F
        or c == 0x3000
    )


@fieldwise_init
struct Node(Copyable):
    # empty, class, look, concat, alternate, repeat, group
    var kind: Int
    var value: Int
    var low: Int
    var high: Int
    var depth: Int
    var children: List[Int]


struct Parser:
    var source: List[Int]
    var at: Int
    var flags: Int
    var nodes: List[Node]
    var sets: List[Ranges]
    var names: List[String]
    var interval_count: Int
    var alphabet: Ranges
    var alnum: Ranges

    def __init__(out self, pattern: StringSpan) raises:
        if pattern.byte_length() > MAX_PATTERN_BYTES:
            raise Error("size: pattern exceeds byte limit")
        self.source = scalars(pattern)
        self.at = 0
        self.flags = U
        self.nodes = List[Node]()
        self.sets = List[Ranges]()
        self.names = List[String]()
        self.interval_count = 0
        self.alphabet = property_set("Alphabetic")
        self.alnum = unite(self.alphabet, property_set("Number"))

    def raw(self, offset: Int = 0) -> Int:
        var pos = self.at + offset
        return self.source[pos] if pos < len(self.source) else -1

    def skip(mut self):
        if not self.flags & X:
            return
        while True:
            var c = self.raw()
            if is_space(c):
                self.at += 1
            elif c == 35:
                while self.raw() != -1 and self.raw() != 10:
                    self.at += 1
            else:
                return

    def peek(mut self) -> Int:
        self.skip()
        return self.raw()

    def take(mut self) -> Int:
        var c = self.peek()
        if c != -1:
            self.at += 1
        return c

    def node(
        mut self,
        kind: Int,
        value: Int = 0,
        low: Int = 0,
        high: Int = 0,
        *,
        children: List[Int] = List[Int](),
    ) raises -> Int:
        var depth = 0
        for child in children:
            depth = max(depth, self.nodes[child].depth + 1)
        if depth > 250:
            raise Error("syntax: nesting exceeds 250")
        var id = len(self.nodes)
        self.nodes.append(Node(kind, value, low, high, depth, children.copy()))
        return id

    def group_node(mut self, kind: Int, children: List[Int]) raises -> Int:
        if len(children) == 0:
            return self.node(0)
        if len(children) == 1:
            return children[0]
        return self.node(kind, children=children)

    def expression(mut self, nesting: Int = 0) raises -> Int:
        if nesting > 250:
            raise Error("syntax: nesting exceeds 250")
        var alternatives = List[Int]()
        var sequence = List[Int]()
        while True:
            var c = self.peek()
            if c == -1 or c == 41 or c == 124:
                alternatives.append(self.group_node(3, sequence))
                sequence = List[Int]()
                if c != 124:
                    break
                self.at += 1
                continue
            var atom = self.atom(nesting)
            if atom < 0:
                continue
            while True:
                c = self.peek()
                var lo = 0
                var hi: Int
                if c == 42:
                    hi = -1
                    self.at += 1
                elif c == 43:
                    lo = 1
                    hi = -1
                    self.at += 1
                elif c == 63:
                    hi = 1
                    self.at += 1
                elif c == 123:
                    self.at += 1
                    lo = self.decimal()
                    c = self.count_char()
                    hi = lo
                    if c == 44:
                        self.at += 1
                        c = self.count_char()
                        hi = -1 if c == 125 else self.decimal()
                    if self.count_char() != 125 or (hi >= 0 and hi < lo):
                        raise Error("syntax: invalid repetition")
                    self.at += 1
                else:
                    break
                if self.nodes[atom].kind == 7:
                    raise Error("syntax: repetition has no operand")
                # Greediness has no effect on the existence of a match.
                if self.peek() == 63:
                    self.at += 1
                atom = self.node(5, low=lo, high=hi, children=[atom])
            sequence.append(atom)
        return self.group_node(4, alternatives)

    def count_char(mut self) -> Int:
        self.skip()
        while is_space(self.raw()):
            self.at += 1
            self.skip()
        return self.raw()

    def decimal(mut self) raises -> Int:
        var c = self.count_char()
        if not 48 <= c <= 57:
            raise Error("syntax: expected repetition count")
        var n = 0
        while 48 <= self.raw() <= 57:
            n = n * 10 + self.raw() - 48
            if n > 0xFFFFFFFF:
                raise Error("syntax: repetition count exceeds u32")
            self.at += 1
            self.skip()
        return n

    def folded_set(self, values: Ranges) -> Ranges:
        return (
            folded(values, Bool(self.flags & U)) if self.flags
            & I else values.copy()
        )

    def class_node(
        mut self, values: Ranges, check_ascii: Bool = True
    ) raises -> Int:
        if (
            check_ascii
            and not self.flags & U
            and len(values.values)
            and values.values[len(values.values) - 1].hi > 127
        ):
            raise Error("syntax: byte class can match invalid UTF-8")
        if len(values.values) > MAX_INTERVALS - self.interval_count:
            raise Error("size: character classes exceed interval limit")
        self.interval_count += len(values.values)
        var id = len(self.sets)
        self.sets.append(values.copy())
        return self.node(1, id)

    def literal(mut self, c: Int) raises -> Int:
        return self.class_node(self.folded_set(interval(c, c)), False)

    def look(mut self, kind: Int) raises -> Int:
        # bit 16 marks ASCII word rules.
        return self.node(2, kind | (0 if self.flags & U else 16))

    def atom(mut self, nesting: Int) raises -> Int:
        var c = self.take()
        if c == 40:
            var old = self.flags
            if self.peek() == 63:
                self.at += 1
                c = self.raw()
                if c == 80 and self.raw(1) == 60:
                    self.at += 2
                    self.capture_name()
                elif c == 60:
                    self.at += 1
                    self.capture_name()
                elif c == 58:
                    self.at += 1
                else:
                    self.parse_flags()
                    c = self.take()
                    if c == 41:
                        return self.node(7)
                    if c != 58:
                        raise Error("syntax: expected flag group delimiter")
            var child = self.expression(nesting + 1)
            if self.take() != 41:
                raise Error("syntax: unclosed group")
            self.flags = old
            return self.node(6, children=[child])
        if c == 91:
            var item = self.bracket(nesting + 1)
            var id = self.class_node(item[0])
            self.nodes[id].depth = item[1]
            return id
        if c == 92:
            c = self.raw()
            if c == 65 or c == 122:
                self.at += 1
                return self.look(1 if c == 65 else 2)
            if c == 98 or c == 66 or c == 60 or c == 62:
                self.at += 1
                var kind = 7 if c == 98 else (
                    8 if c == 66 else (9 if c == 60 else 10)
                )
                if c == 98 and self.raw() == 123:
                    var saved = self.at
                    self.at += 1
                    var first = self.peek()
                    if not (
                        65 <= first <= 90 or 97 <= first <= 122 or first == 45
                    ):
                        self.at = saved
                        return self.look(kind)
                    var name = String()
                    while self.peek() != -1 and self.peek() != 125:
                        name += chr(self.take())
                    if self.take() != 125:
                        raise Error("syntax: unclosed boundary")
                    if name == "start":
                        kind = 9
                    elif name == "end":
                        kind = 10
                    elif name == "start-half":
                        kind = 11
                    elif name == "end-half":
                        kind = 12
                    else:
                        raise Error("syntax: unknown boundary")
                return self.look(kind)
            var item = self.escape()
            return self.class_node(item[0], item[1] < 0)
        if c == 46:
            if not self.flags & U:
                raise Error("syntax: byte dot can match invalid UTF-8")
            var chars = complement(Ranges())
            if not self.flags & S:
                chars = subtract(chars, interval(10, 10))
                if self.flags & R:
                    chars = subtract(chars, interval(13, 13))
            return self.class_node(chars)
        if c == 94:
            return self.look(
                (5 if self.flags & R else 3) if self.flags & M else 1
            )
        if c == 36:
            return self.look(
                (6 if self.flags & R else 4) if self.flags & M else 2
            )
        if c == 42 or c == 43 or c == 63 or c == 123:
            raise Error("syntax: repetition has no operand")
        return self.literal(c)

    def capture_name(mut self) raises:
        var name = String()
        var n = 0
        while self.raw() != -1 and self.raw() != 62:
            var c = self.raw()
            var valid = c == 95 or (
                self.alphabet.contains(c) if n == 0 else self.alnum.contains(c)
            )
            if n > 0:
                valid = valid or c == 46 or c == 91 or c == 93
            if not valid:
                raise Error("syntax: invalid capture name")
            name += chr(c)
            n += 1
            self.at += 1
        if self.raw() != 62 or n == 0:
            raise Error("syntax: invalid capture name")
        self.at += 1
        for prior in self.names:
            if prior == name:
                raise Error("syntax: duplicate capture name")
        self.names.append(name^)

    def parse_flags(mut self) raises:
        var seen = 0
        var negative = False
        var after_minus = False
        while True:
            var c = self.raw()
            if c == 58 or c == 41:
                if seen == 0 or (negative and not after_minus):
                    raise Error("syntax: empty flags")
                return
            if c == 45:
                if negative:
                    raise Error("syntax: repeated minus")
                negative = True
                self.at += 1
                continue
            var flag = 0
            if c == 105:
                flag = I
            elif c == 109:
                flag = M
            elif c == 115:
                flag = S
            elif c == 117:
                flag = U
            elif c == 120:
                flag = X
            elif c == 82:
                flag = R
            elif c == 85:
                flag = G
            if flag == 0 or seen & flag:
                raise Error("syntax: unknown or repeated flag")
            seen |= flag
            if negative:
                self.flags &= ~flag
                after_minus = True
            else:
                self.flags |= flag
            self.at += 1

    def escape(mut self) raises -> Tuple[Ranges, Int]:
        var c = self.raw()
        self.at += 1
        if c == -1:
            raise Error("syntax: trailing backslash")
        if c == 100 or c == 68 or c == 115 or c == 83 or c == 119 or c == 87:
            var values = self.folded_set(perl_set(c | 32, Bool(self.flags & U)))
            if c < 97:
                values = complement(values, Bool(self.flags & U))
            return (values^, -1)
        if c == 112 or c == 80:
            if not self.flags & U:
                raise Error("syntax: Unicode property in byte mode")
            var negative = c == 80
            var name = String()
            if self.peek() == 123:
                self.at += 1
                while self.peek() != -1 and self.peek() != 125:
                    name += chr(self.take())
                if self.take() != 125:
                    raise Error("syntax: unclosed Unicode property")
            else:
                c = self.take()
                if c == -1:
                    raise Error("syntax: missing Unicode property")
                name += chr(c)
            var key = String()
            var value = String()
            var separator = False
            var b = name.as_bytes()
            var pos = 0
            while pos < len(b):
                c = Int(b[pos])
                if not separator and (
                    c == 61
                    or c == 58
                    or (c == 33 and pos + 1 < len(b) and b[pos + 1] == 61)
                ):
                    if c == 33:
                        negative = not negative
                        pos += 1
                    separator = True
                elif separator:
                    value += chr(c)
                else:
                    key += chr(c)
                pos += 1
            if separator and value.byte_length() == 0:
                raise Error("syntax: missing Unicode property value")
            var values = self.folded_set(property_set(key, value))
            if negative:
                values = complement(values)
            return (values^, -1)
        if c == 120 or c == 117 or c == 85:
            var digits = 2 if c == 120 else (4 if c == 117 else 8)
            var braced = self.peek() == 123
            if braced:
                self.at += 1
            var n = 0
            var value = 0
            while braced or n < digits:
                c = self.take()
                if braced and c == 125:
                    break
                var d = (
                    c - 48 if 48
                    <= c
                    <= 57 else (
                        (c | 32) - 97 + 10 if 97 <= (c | 32) <= 102 else -1
                    )
                )
                if d < 0 or value > 0x10FFFF:
                    raise Error("syntax: invalid hexadecimal escape")
                value = value * 16 + d
                n += 1
            if n == 0 or value > 0x10FFFF or 0xD800 <= value <= 0xDFFF:
                raise Error("syntax: invalid scalar escape")
            if (
                not self.flags & U
                and not braced
                and digits == 2
                and value > 127
            ):
                raise Error("syntax: byte escape can match invalid UTF-8")
            return (self.folded_set(interval(value, value)), value)
        if c == 110:
            c = 10
        elif c == 114:
            c = 13
        elif c == 116:
            c = 9
        elif c == 97:
            c = 7
        elif c == 102:
            c = 12
        elif c == 118:
            c = 11
        elif (
            (48 <= c <= 57)
            or (65 <= c <= 90)
            or (97 <= c <= 122)
            or c > 127
            or c == 60
            or c == 62
        ):
            raise Error("syntax: unrecognized escape")
        return (self.folded_set(interval(c, c)), c)

    def bracket(mut self, nesting: Int) raises -> Tuple[Ranges, Int]:
        if nesting > 250:
            raise Error("syntax: nesting exceeds 250")
        var negative = self.peek() == 94
        if negative:
            self.at += 1
        var left = Ranges()
        var term = Ranges()
        var operation = 0
        var left_depth = 0
        var term_depth = 0
        var term_count = 0
        while self.peek() == 45:
            self.at += 1
            term = unite(term, interval(45, 45))
            term_count += 1
        if not len(term.values) and self.peek() == 93:
            self.at += 1
            term = interval(93, 93)
            term_count = 1
        while True:
            var c = self.peek()
            if c == -1:
                raise Error("syntax: unclosed class")
            if c == 93:
                self.at += 1
                break
            if (c == 38 or c == 45 or c == 126) and self.raw(1) == c:
                self.at += 2
                left = self.set_operation(left, term, operation)
                var right_depth = term_depth + (1 if term_count > 1 else 0)
                left_depth = max(left_depth, right_depth) + (
                    1 if operation else 0
                )
                term_depth = 0
                term_count = 0
                term = Ranges()
                operation = c
                continue
            var item = self.class_item(nesting)
            term_count += 1
            term_depth = max(term_depth, item[2])
            if c == 91:
                term = unite(term, item[0])
                continue
            if (
                self.peek() == 45
                and self.after_space() != 45
                and self.after_space() != 93
            ):
                self.at += 1
                var end = self.class_item(nesting, True)
                if item[1] < 0 or end[1] < 0 or end[1] < item[1]:
                    raise Error("syntax: invalid class range")
                term = unite(term, self.folded_set(interval(item[1], end[1])))
            else:
                term = unite(term, item[0])
        var out = self.set_operation(left, term, operation)
        var depth = (
            max(left_depth, term_depth + (1 if term_count > 1 else 0))
            + (1 if operation else 0)
            + 1
        )
        if depth > 250:
            raise Error("syntax: nesting exceeds 250")
        if negative:
            out = complement(out, Bool(self.flags & U))
        return (out^, depth)

    def set_operation(
        self, left: Ranges, right: Ranges, operation: Int
    ) -> Ranges:
        if operation == 38:
            return intersect(left, right)
        if operation == 45:
            return subtract(left, right)
        if operation == 126:
            return unite(subtract(left, right), subtract(right, left))
        return unite(left, right)

    def after_space(mut self) -> Int:
        var saved = self.at
        self.at += 1
        var next = self.peek()
        self.at = saved
        return next

    def class_item(
        mut self, nesting: Int, primitive: Bool = False
    ) raises -> Tuple[Ranges, Int, Int]:
        var c = self.take()
        if c == 91 and not primitive:
            var saved = self.at
            if self.raw() == 58:
                self.at += 1
                var negative = self.raw() == 94
                if negative:
                    self.at += 1
                var name = String()
                while self.raw() != -1 and self.raw() != 58:
                    name += chr(self.raw())
                    self.at += 1
                if self.raw() == 58 and self.raw(1) == 93:
                    self.at += 2
                    try:
                        var out = self.folded_set(posix(name))
                        if negative:
                            out = complement(out, Bool(self.flags & U))
                        return (out^, -1, 0)
                    except:
                        pass
            self.at = saved
            var nested = self.bracket(nesting + 1)
            return (nested[0].copy(), -1, nested[1])
        if c == 92:
            var escaped = self.escape()
            return (escaped[0].copy(), escaped[1], 0)
        return (self.folded_set(interval(c, c)), c, 0)


def posix(name: StringSpan) raises -> Ranges:
    var alpha = unite(interval(65, 90), interval(97, 122))
    var digit = interval(48, 57)
    if name == "alnum":
        return unite(alpha, digit)
    if name == "alpha":
        return alpha^
    if name == "ascii":
        return interval(0, 127)
    if name == "blank":
        return unite(interval(9, 9), interval(32, 32))
    if name == "cntrl":
        return unite(interval(0, 31), interval(127, 127))
    if name == "digit":
        return digit^
    if name == "graph":
        return interval(33, 126)
    if name == "lower":
        return interval(97, 122)
    if name == "print":
        return interval(32, 126)
    if name == "punct":
        return subtract(interval(33, 126), unite(alpha, digit))
    if name == "space":
        return perl_set(115, False)
    if name == "upper":
        return interval(65, 90)
    if name == "word":
        return perl_set(119, False)
    if name == "xdigit":
        return unite(digit, unite(interval(65, 70), interval(97, 102)))
    raise Error("syntax: unknown POSIX class")


@fieldwise_init
struct Instruction(Copyable):
    # accept, class, look, split
    var kind: Int
    var value: Int
    var next: Int
    var other: Int


struct Regex(Copyable):
    var program: List[Instruction]
    var sets: List[Ranges]
    var word: Ranges
    var start: Int

    def __init__(out self, pattern: StringSpan) raises:
        var parser = Parser(pattern)
        var root = parser.expression()
        if parser.peek() != -1:
            raise Error("syntax: unexpected closing group")
        var costs = List[Int]()
        for node in parser.nodes:
            var cost = 0
            if node.kind == 1 or node.kind == 2:
                cost = 1
            elif node.kind == 3 or node.kind == 4:
                for child in node.children:
                    cost = min(MAX_STATES, cost + costs[child])
                if node.kind == 4:
                    cost = min(MAX_STATES, cost + len(node.children) - 1)
            elif node.kind == 6:
                cost = costs[node.children[0]]
            elif node.kind == 5:
                var child = costs[node.children[0]]
                if child:
                    cost = min(
                        MAX_STATES,
                        (node.low + 1) * child + 1 if node.high
                        < 0 else node.high * child + node.high - node.low,
                    )
            costs.append(cost)
        if costs[root] >= MAX_STATES:
            raise Error("size: automaton exceeds state limit")
        self.program = List[Instruction]()
        self.sets = List[Ranges]()
        self.word = perl_set(119, True)
        self.start = 0
        _ = self.emit(0)
        self.start = self.compile(parser.nodes, costs, root, 0)
        swap(self.sets, parser.sets)

    def emit(
        mut self, kind: Int, value: Int = 0, next: Int = 0, other: Int = 0
    ) raises -> Int:
        if len(self.program) >= MAX_STATES:
            raise Error("size: automaton exceeds state limit")
        var id = len(self.program)
        self.program.append(Instruction(kind, value, next, other))
        return id

    def compile(
        mut self, nodes: List[Node], costs: List[Int], id: Int, next: Int
    ) raises -> Int:
        ref node = nodes[id]
        if costs[id] == 0:
            return next
        if node.kind == 1 or node.kind == 2:
            return self.emit(node.kind, node.value, next)
        if node.kind == 6:
            return self.compile(nodes, costs, node.children[0], next)
        if node.kind == 3:
            var start = next
            for i in range(len(node.children) - 1, -1, -1):
                start = self.compile(nodes, costs, node.children[i], start)
            return start
        if node.kind == 4:
            var start = self.compile(nodes, costs, node.children[0], next)
            for i in range(1, len(node.children)):
                var rhs = self.compile(nodes, costs, node.children[i], next)
                start = self.emit(3, next=start, other=rhs)
            return start
        var start = next
        if node.high < 0:
            var split = self.emit(3, other=next)
            var body = self.compile(nodes, costs, node.children[0], split)
            self.program[split].next = body
            start = split
        else:
            for _ in range(node.high - node.low):
                var body = self.compile(nodes, costs, node.children[0], start)
                start = self.emit(3, next=body, other=next)
        for _ in range(node.low):
            start = self.compile(nodes, costs, node.children[0], start)
        return start

    def assertion(self, code: Int, prev: Int, next: Int) -> Bool:
        var kind = code & 15
        if kind == 1:
            return prev < 0
        if kind == 2:
            return next < 0
        if kind == 3:
            return prev < 0 or prev == 10
        if kind == 4:
            return next < 0 or next == 10
        if kind == 5:
            return prev < 0 or prev == 10 or (prev == 13 and next != 10)
        if kind == 6:
            return next < 0 or next == 13 or (next == 10 and prev != 13)
        var before = self.word.contains(prev)
        var after = self.word.contains(next)
        if code & 16:
            before = ascii_word(prev)
            after = ascii_word(next)
        if kind == 7:
            return before != after
        if kind == 8:
            return before == after
        if kind == 9:
            return not before and after
        if kind == 10:
            return before and not after
        if kind == 11:
            return not before
        return not after

    def search(self, text: StringSpan) -> Bool:
        var seen = List[Int](length=len(self.program), fill=-1)
        var pending = List[Int]()
        var stack = List[Int]()
        var current = List[Int]()
        var prev = -1
        var pos = 0
        var at = 0
        while True:
            var next = next_scalar(text, at) if at < text.byte_length() else -1
            stack.clear()
            current.clear()
            stack.append(self.start)
            for id in pending:
                stack.append(id)
            pending.clear()
            while len(stack):
                var id = stack.pop()
                if seen[id] == pos:
                    continue
                seen[id] = pos
                ref inst = self.program[id]
                if inst.kind == 0:
                    return True
                if inst.kind == 1:
                    current.append(id)
                elif inst.kind == 2:
                    if self.assertion(inst.value, prev, next):
                        stack.append(inst.next)
                else:
                    stack.append(inst.next)
                    stack.append(inst.other)
            if next < 0:
                break
            for id in current:
                ref inst = self.program[id]
                if self.sets[inst.value].contains(next):
                    pending.append(inst.next)
            prev = next
            pos += 1
        return False


def ascii_word(c: Int) -> Bool:
    return 48 <= c <= 57 or 65 <= c <= 90 or c == 95 or 97 <= c <= 122
