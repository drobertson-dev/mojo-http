"""Bounded HTTP/3 framing and application stream storage, without I/O or TLS.

The QUIC driver supplies ordered stream bytes, consumes the returned count,
and transfers framed output under its own send-buffer bound. Application
handles retain generational slots until their handler has joined.
"""
from std.memory import unsafe_memcpy
from net.packet import Packet
from net.byte_queue import ByteBuf
from net.quic.packet import get_varint, put_varint
from http.h2.headers import Request, trailers
from http.h2.hpack import Field, MAX_FIELDS, MAX_HEADER_BYTES
from http.fields import (
    valid_field_name,
    valid_field_value,
    valid_response_field_bytes,
)
from .qpack import (
    QpackTables,
    qpack_decode,
    qpack_begin,
    qpack_status,
    qpack_field,
    QPACK_TOO_LARGE,
    _int,
)
from .frames import *

comptime MAX_STREAMS = 100
comptime STREAM_WINDOW = 32768
comptime OUTPUT_LIMIT = 131072
comptime WOULD_BLOCK = -1
comptime INVALID = -2


struct Slot(Movable):
    var generation: UInt64
    var admitted_ns: Int
    var id: Int
    var active_index: Int
    var lookup_next: Int
    var request: Request
    var input: Packet
    var output: Packet
    var head: List[UInt8]
    var recv_window: Int
    var send_window: Int
    var credit: Int
    var received: Int
    var sent: Int
    var response_status: Int
    var length: Int
    var remote_end: Bool
    var started: Bool
    var finished: Bool
    var wire_order: Int
    var wire_end: Bool
    var end_queued: Bool
    var pending_frames: Int
    var reset: Bool
    var peer_reset: Bool
    var joined: Bool
    var suppress: Bool

    def __init__(out self, generation: UInt64 = 0):
        self.generation = generation
        self.admitted_ns = 0
        self.id = -1
        self.active_index = -1
        self.lookup_next = -1
        self.request = Request()
        # The peer may send the default window before seeing our smaller one.
        self.input = Packet(0, 65535)
        self.output = Packet(0, STREAM_WINDOW)
        self.head = List[UInt8]()
        self.recv_window = STREAM_WINDOW
        self.send_window = 65535
        self.credit = 0
        self.received = 0
        self.sent = 0
        self.response_status = 0
        self.length = -1
        self.remote_end = False
        self.started = False
        self.finished = False
        self.wire_order = 0
        self.wire_end = False
        self.end_queued = False
        self.pending_frames = 0
        self.reset = False
        self.peer_reset = False
        self.joined = False
        self.suppress = False

    def clear(mut self):
        """Recycle only after dispatch and every staged frame release this slot.

        Keep at most 4 KiB per byte buffer; a large response must not leave
        every subsequently idle connection holding the peak stream footprint.
        """
        self.admitted_ns = 0
        self.id = -1
        self.active_index = -1
        self.lookup_next = -1
        self.request.reset()
        if self.input.storage.size() > 4096:
            self.input = Packet(0, 65535)
        else:
            self.input.clear()
            self.input.failed = False
        if self.output.storage.size() > 4096:
            self.output = Packet(0, STREAM_WINDOW)
        else:
            self.output.clear()
            self.output.failed = False
        if self.head.capacity() > 4096:
            self.head = List[UInt8]()
        else:
            self.head.clear()
        self.recv_window = STREAM_WINDOW
        self.send_window = 65535
        self.credit = 0
        self.received = 0
        self.sent = 0
        self.response_status = 0
        self.length = -1
        self.remote_end = False
        self.started = False
        self.finished = False
        self.wire_order = 0
        self.wire_end = False
        self.end_queued = False
        self.pending_frames = 0
        self.reset = False
        self.peer_reset = False
        self.joined = False
        self.suppress = False


struct Inbound(Movable):
    var id: Int
    var kind: Int
    var frame: Int
    var remaining: Int
    var headers: Int
    var settings: Bool
    var began_ns: Int
    var expired: Bool
    var block: ByteBuf

    def __init__(out self, id: Int, now: Int):
        self.id = id
        self.kind = -1 if id & 2 else -2  # unknown uni type / request
        self.frame = -1
        self.remaining = 0
        self.headers = 0
        self.settings = False
        self.began_ns = now
        self.expired = False
        self.block = ByteBuf(0)


struct Codec(Movable):
    var slots: List[Slot]
    var active_slots: List[Int]
    var free_slots: List[Int]
    var inputs: List[Inbound]
    var tables: QpackTables
    var peer: H3Settings
    var control: ByteBuf
    var resets: List[Int]
    var control_seen: Bool
    var encoder_seen: Bool
    var decoder_seen: Bool
    var draining: Bool
    var fatal: Bool
    var error: Int
    var queued: Int
    var accepted_stream: Int
    var now: Int
    var peer_push: Int
    var peer_goaway: Int

    def __init__(out self):
        self.slots = List[Slot](capacity=MAX_STREAMS)
        self.free_slots = List[Int](capacity=MAX_STREAMS)
        self.active_slots = List[Int]()
        for i in range(MAX_STREAMS):
            self.slots.append(Slot())
            self.free_slots.append(MAX_STREAMS - 1 - i)
        self.inputs = List[Inbound]()
        self.tables = QpackTables()
        self.peer = H3Settings()
        self.control = ByteBuf(64)
        put_varint_buf(self.control, STREAM_CONTROL)
        put_settings(self.control, MAX_HEADER_BYTES)
        self.resets = List[Int]()
        self.control_seen = False
        self.encoder_seen = False
        self.decoder_seen = False
        self.draining = False
        self.fatal = False
        self.error = 0
        self.queued = 0
        self.accepted_stream = -4
        self.now = 0
        self.peer_push = -1
        self.peer_goaway = (1 << 62) - 1

    def find(self, id: Int) -> Int:
        for i in self.active_slots:
            if self.slots[i].id == id:
                return i
        return -1

    def valid(self, i: Int, generation: UInt64) -> Bool:
        return (
            0 <= i < MAX_STREAMS
            and self.slots[i].id >= 0
            and self.slots[i].generation == generation
            and not self.slots[i].reset
            and not self.fatal
        )

    def fail(mut self, code: Int):
        if not self.fatal:
            self.error = code
            self.fatal = True

    def reset(mut self, id: Int, code: Int):
        for j in range(len(self.inputs)):
            if self.inputs[j].id == id:
                self.inputs[j].expired = True
        var i = self.find(id)
        if i >= 0:
            if self.slots[i].reset:
                return
            self.queued -= self.slots[i].output.readable()
            self.slots[i].output.clear()
            self.slots[i].input.clear()
            self.slots[i].reset = True
        self.resets.append(id)
        self.resets.append(code)

    def peer_reset(mut self, id: Int):
        var i = self.find(id)
        if i >= 0:
            self.slots[i].peer_reset = True
        if not (id & 2):
            self.reset(id, H3_REQUEST_CANCELLED)
        for index in range(len(self.inputs)):
            if self.inputs[index].id == id and self.inputs[index].kind in (
                STREAM_CONTROL,
                STREAM_QPACK_ENCODER,
                STREAM_QPACK_DECODER,
            ):
                self.fail(H3_CLOSED_CRITICAL_STREAM)

    def release(mut self, i: Int) -> Bool:
        if self.slots[i].id < 0 or not self.slots[i].joined:
            return False
        if not self.slots[i].reset and not (
            self.slots[i].wire_end and self.slots[i].remote_end
        ):
            return False
        var id = self.slots[i].id
        var generation = self.slots[i].generation
        var index = self.slots[i].active_index
        var last = self.active_slots.pop()
        if index < len(self.active_slots):
            self.active_slots[index] = last
            self.slots[last].active_index = index
        self.slots[i].clear()
        if generation != ~UInt64(0):
            self.free_slots.append(i)
        self.forget(id)
        return True

    def forget(mut self, id: Int):
        for i in range(len(self.inputs)):
            if self.inputs[i].id == id:
                _ = self.inputs.pop(i)
                break

    def goaway(mut self):
        if self.draining:
            return
        self.draining = True
        var body = ByteBuf(16)
        put_varint_buf(body, self.accepted_stream + 4)
        put_frame_header(self.control, H3_GOAWAY, body.readable())
        self.control.append(body.read_ptr(), body.readable())
        _ = body^

    def _headers(mut self, index: Int):
        var bytes = ByteBuf(0)
        var positions = List[Int]()
        var code = qpack_decode(
            self.tables,
            self.inputs[index].block.read_ptr(),
            self.inputs[index].block.readable(),
            bytes,
            positions,
            MAX_HEADER_BYTES,
        )
        var id = self.inputs[index].id
        if code:
            if code == QPACK_TOO_LARGE:
                self.reset(id, H3_EXCESSIVE_LOAD)
            else:
                self.fail(code)
            return
        if len(positions) // 4 > MAX_FIELDS:
            self.reset(id, H3_EXCESSIVE_LOAD)
            return
        var fields = List[Field]()
        for i in range(0, len(positions), 4):
            var f = Field()
            f.assign(
                Span(
                    unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](
                        unsafe_from_address=bytes.ptr() + positions[i]
                    ),
                    length=positions[i + 1],
                ),
                Span(
                    unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](
                        unsafe_from_address=bytes.ptr() + positions[i + 2]
                    ),
                    length=positions[i + 3],
                ),
            )
            fields.append(f^)
        _ = bytes^
        var existing = self.find(id)
        if existing >= 0:
            if self.inputs[index].headers != 1 or trailers(fields):
                self.reset(id, H3_MESSAGE_ERROR)
            self.inputs[index].headers += 1
            return
        if self.draining or not len(self.free_slots):
            self.reset(id, H3_REQUEST_REJECTED)
            return
        var slot = self.free_slots[len(self.free_slots) - 1]
        if self.slots[slot].request.parse(fields^, True):
            self.slots[slot].request.reset()
            self.reset(id, H3_MESSAGE_ERROR)
            return
        _ = self.free_slots.pop()
        self.slots[slot].generation += 1
        self.slots[slot].id = id
        self.slots[slot].admitted_ns = self.now
        self.slots[slot].active_index = len(self.active_slots)
        self.active_slots.append(slot)
        self.accepted_stream = max(self.accepted_stream, id)
        self.inputs[index].headers = 1

    def _control(mut self, index: Int):
        var kind = self.inputs[index].frame
        var n = self.inputs[index].block.readable()
        var p = self.inputs[index].block.read_ptr()
        if kind == H3_SETTINGS:
            if self.inputs[index].settings:
                self.fail(H3_FRAME_UNEXPECTED)
                return
            var code = read_settings(p, n, self.peer)
            if code:
                self.fail(code)
            self.inputs[index].settings = True
        elif (
            kind == H3_GOAWAY
            or kind == H3_MAX_PUSH_ID
            or kind == H3_CANCEL_PUSH
        ):
            var value = 0
            if get_varint(p, n, value) != n:
                self.fail(H3_FRAME_ERROR)
            elif kind == H3_CANCEL_PUSH:
                self.fail(H3_ID_ERROR)  # this server never creates a push
            elif kind == H3_MAX_PUSH_ID:
                if value < self.peer_push:
                    self.fail(H3_ID_ERROR)
                self.peer_push = value
            elif kind == H3_GOAWAY:
                if value > self.peer_goaway:
                    self.fail(H3_ID_ERROR)
                self.peer_goaway = value

    def head_deadline(self, head_ns: Int) -> Int:
        var result = 0x7FFFFFFFFFFFFFFF
        for i in range(len(self.inputs)):
            ref input = self.inputs[i]
            if not input.expired and (
                input.kind == -1
                or (input.kind == -2 and not input.headers)
                or (input.kind == STREAM_CONTROL and not input.settings)
            ):
                result = min(result, input.began_ns + head_ns)
        return result

    def expire_heads(mut self, now: Int, head_ns: Int):
        for i in range(len(self.inputs)):
            if (
                self.inputs[i].expired
                or now < self.inputs[i].began_ns + head_ns
            ):
                continue
            var kind = self.inputs[i].kind
            if kind == -2 and not self.inputs[i].headers:
                self.inputs[i].expired = True
                self.reset(self.inputs[i].id, H3_REQUEST_CANCELLED)
            elif kind == -1 or (
                kind == STREAM_CONTROL and not self.inputs[i].settings
            ):
                self.inputs[i].expired = True
                self.fail(H3_EXCESSIVE_LOAD)

    def receive(
        mut self, id: Int, p: Int, n: Int, ended: Bool, now: Int
    ) -> Int:
        """Consume a bounded prefix of ordered QUIC bytes; zero means wait.

        The driver keeps the QUIC receive owner alive through this call. No
        address into it is retained. Unknown frames are skipped incrementally.
        """
        self.now = now
        if self.fatal or n < 0 or (n and not p):
            return 0
        var index = -1
        for i in range(len(self.inputs)):
            if self.inputs[i].id == id:
                index = i
                break
        if index < 0:
            if len(self.inputs) >= MAX_STREAMS + 16:
                self.fail(H3_EXCESSIVE_LOAD)
                return 0
            self.inputs.append(Inbound(id, now))
            index = len(self.inputs) - 1
        if self.inputs[index].expired:
            return n
        var at = 0
        if self.inputs[index].kind == -1:
            var kind = 0
            var k = get_varint(p, n, kind)
            if not k:
                if ended:
                    self.fail(H3_STREAM_CREATION_ERROR)
                return 0
            if kind == STREAM_PUSH:
                self.fail(H3_STREAM_CREATION_ERROR)
                return 0
            if (
                (kind == STREAM_CONTROL and self.control_seen)
                or (kind == STREAM_QPACK_ENCODER and self.encoder_seen)
                or (kind == STREAM_QPACK_DECODER and self.decoder_seen)
            ):
                self.fail(H3_STREAM_CREATION_ERROR)
                return 0
            self.control_seen |= kind == STREAM_CONTROL
            self.encoder_seen |= kind == STREAM_QPACK_ENCODER
            self.decoder_seen |= kind == STREAM_QPACK_DECODER
            self.inputs[index].kind = kind
            at = k
        var stream_type = self.inputs[index].kind
        if stream_type >= 0 and stream_type != STREAM_CONTROL:
            if (
                stream_type == STREAM_QPACK_ENCODER
                or stream_type == STREAM_QPACK_DECODER
            ):
                while at < n:
                    var first = Int(
                        Pointer[UInt8, ImmUntrackedOrigin](
                            unsafe_from_address=p + at
                        )[]
                    )
                    var pos = at
                    var value = 0
                    if stream_type == STREAM_QPACK_ENCODER:
                        if (first & 0xE0) != 0x20:
                            self.fail(0x201)
                            return at
                        if not _int(p, n, pos, 5, value):
                            if n - at >= 10 or ended:
                                self.fail(0x201)
                            break
                        if value != 0:
                            self.fail(0x201)
                            return at
                    else:
                        # No insertion ever occurs. Only Stream Cancellation
                        # can be meaningful on the peer decoder stream.
                        if (first & 0xC0) != 0x40:
                            self.fail(0x202)
                            return at
                        if not _int(p, n, pos, 6, value):
                            if n - at >= 10 or ended:
                                self.fail(0x202)
                            break
                    at = pos
                if ended and at == n:
                    self.fail(H3_CLOSED_CRITICAL_STREAM)
            else:
                at = n  # unknown unidirectional stream type is ignored
            return at
        var frames = 0
        while at < n and frames < 32 and not self.fatal:
            if self.inputs[index].frame < 0:
                var kind = 0
                var length = 0
                var k = frame_header(p + at, n - at, kind, length)
                if not k:
                    break
                if is_http2_frame(kind) or kind == H3_PUSH_PROMISE:
                    self.fail(H3_FRAME_UNEXPECTED)
                    break
                if stream_type == STREAM_CONTROL:
                    if not self.inputs[index].settings and kind != H3_SETTINGS:
                        self.fail(H3_MISSING_SETTINGS)
                        break
                    if kind == H3_HEADERS or kind == H3_DATA:
                        self.fail(H3_FRAME_UNEXPECTED)
                        break
                elif (
                    kind == H3_SETTINGS
                    or kind == H3_GOAWAY
                    or kind == H3_MAX_PUSH_ID
                    or kind == H3_CANCEL_PUSH
                    or (kind == H3_DATA and self.inputs[index].headers != 1)
                ):
                    self.fail(H3_FRAME_UNEXPECTED)
                    break
                if (
                    kind == H3_HEADERS
                    or (
                        stream_type == STREAM_CONTROL
                        and kind
                        in (
                            H3_SETTINGS,
                            H3_GOAWAY,
                            H3_MAX_PUSH_ID,
                            H3_CANCEL_PUSH,
                        )
                    )
                ) and length > MAX_HEADER_BYTES:
                    self.fail(H3_EXCESSIVE_LOAD)
                    break
                self.inputs[index].frame = kind
                self.inputs[index].remaining = length
                self.inputs[index].block.clear()
                at += k
            var kind = self.inputs[index].frame
            var take = min(n - at, self.inputs[index].remaining)
            if kind == H3_DATA:
                var slot = self.find(id)
                if slot < 0 or self.slots[slot].reset:
                    return n
                take = min(
                    take, STREAM_WINDOW - self.slots[slot].input.readable()
                )
                if not take and self.inputs[index].remaining:
                    break
                self.slots[slot].input.append(p + at, take)
                self.slots[slot].received += take
                if (
                    self.slots[slot].request.content_length >= 0
                    and self.slots[slot].received
                    > self.slots[slot].request.content_length
                ):
                    self.reset(id, H3_MESSAGE_ERROR)
                    return n
            elif kind == H3_HEADERS or (
                stream_type == STREAM_CONTROL
                and kind
                in (H3_SETTINGS, H3_GOAWAY, H3_MAX_PUSH_ID, H3_CANCEL_PUSH)
            ):
                self.inputs[index].block.append(p + at, take)
            at += take
            self.inputs[index].remaining -= take
            if self.inputs[index].remaining:
                break
            if kind == H3_HEADERS:
                self._headers(index)
            elif stream_type == STREAM_CONTROL:
                self._control(index)
            self.inputs[index].frame = -1
            frames += 1
        if ended and at == n:
            if stream_type == STREAM_CONTROL:
                self.fail(H3_CLOSED_CRITICAL_STREAM)
            elif self.inputs[index].frame >= 0:
                self.fail(H3_FRAME_ERROR)
            else:
                var slot = self.find(id)
                if slot < 0:
                    self.reset(id, H3_REQUEST_INCOMPLETE)
                else:
                    self.slots[slot].remote_end = True
                    var expected = self.slots[slot].request.content_length
                    if expected >= 0 and self.slots[slot].received != expected:
                        self.reset(id, H3_MESSAGE_ERROR)
        elif ended and frames < 32 and self.inputs[index].frame < 0 and at < n:
            self.fail(H3_FRAME_ERROR)  # truncated frame header at FIN
        return at

    def read(
        mut self, i: Int, address: Int, capacity: Int, credit: Bool = True
    ) -> Int:
        var n = min(capacity, self.slots[i].input.readable())
        if not n:
            return 0 if self.slots[i].remote_end else WOULD_BLOCK
        if capacity < 0 or not address:
            return INVALID
        unsafe_memcpy(
            dest=Pointer[UInt8, MutUntrackedOrigin](
                unsafe_from_address=address
            ),
            src=Pointer[UInt8, ImmUntrackedOrigin](
                unsafe_from_address=self.slots[i].input.read_ptr()
            ),
            count=n,
        )
        self.slots[i].input.consume(n)
        return n

    def _append_head(mut self, i: Int, block: ByteBuf) -> Int:
        var frame = ByteBuf(16)
        put_frame_header(frame, H3_HEADERS, block.readable())
        var total = frame.readable() + block.readable()
        if (
            total > OUTPUT_LIMIT - self.queued
            or total > STREAM_WINDOW - self.slots[i].output.readable()
        ):
            return WOULD_BLOCK
        self.slots[i].output.append(frame.read_ptr(), frame.readable())
        self.slots[i].output.append(block.read_ptr(), block.readable())
        _ = frame^
        self.queued += total
        return 0

    def continue_request(mut self, i: Int) -> Int:
        if self.slots[i].started or self.slots[i].reset:
            return INVALID
        var block = ByteBuf(16)
        qpack_begin(block)
        qpack_status(block, self.tables, 100)
        return self._append_head(i, block)

    def start(
        mut self,
        i: Int,
        status: Int,
        length: Int,
        content_type: StringSpan,
        extra: List[Field] = List[Field](),
    ) -> Int:
        if (
            self.slots[i].started
            or not 200 <= status <= 599
            or length < -1
            or content_type.byte_length() > 8192
        ):
            return INVALID
        var code = String(status)
        var size = String(length)
        var include_length = length >= 0 and status != 204 and status != 304
        var total = 32 + 7 + code.byte_length()
        var count = (
            1
            + Int(include_length)
            + Int(content_type.byte_length() != 0)
            + len(extra)
        )
        if count > MAX_FIELDS:
            return INVALID
        if include_length:
            total += 32 + 14 + size.byte_length()
        if content_type.byte_length():
            if not valid_field_value(content_type.as_bytes()):
                return INVALID
            total += 32 + 12 + content_type.byte_length()
        for field in extra:
            var name = Span(
                unsafe_ptr=field.name.unsafe_ptr(), length=len(field.name)
            )
            if not valid_field_name(name):
                return INVALID
            var text = StringSpan(unsafe_from_utf8=name)
            if not valid_response_field_bytes(text, Span(field.value)):
                return INVALID
            for b in field.name:
                if 65 <= Int(b) <= 90:
                    return INVALID
            total += field.size()
        if total > MAX_HEADER_BYTES or (
            self.peer.max_field_section_size >= 0
            and total > self.peer.max_field_section_size
        ):
            return INVALID
        var block = ByteBuf(64)
        qpack_begin(block)
        qpack_status(block, self.tables, status)
        if include_length:
            qpack_field(
                block,
                self.tables,
                Int("content-length".ptr()),
                14,
                Int(size.unsafe_ptr()),
                size.byte_length(),
            )
        if content_type.byte_length():
            qpack_field(
                block,
                self.tables,
                Int("content-type".ptr()),
                12,
                Int(content_type.unsafe_ptr()),
                content_type.byte_length(),
            )
        for field in extra:
            qpack_field(
                block,
                self.tables,
                Int(field.name.unsafe_ptr()),
                len(field.name),
                Int(field.value.unsafe_ptr()),
                len(field.value),
                field.never_index,
            )
        var result = self._append_head(i, block)
        if result:
            return result
        self.slots[i].started = True
        self.slots[i].response_status = status
        self.slots[i].length = length
        self.slots[i].suppress = (
            self.slots[i].request.head or status == 204 or status == 304
        )
        return 0

    def write(mut self, i: Int, address: Int, count: Int) -> Int:
        if (
            not self.slots[i].started
            or self.slots[i].finished
            or count < 0
            or (count and not address)
        ):
            return INVALID
        if self.slots[i].suppress:
            return count
        if (
            self.slots[i].length >= 0
            and count > self.slots[i].length - self.slots[i].sent
        ):
            return INVALID
        if not count:
            return 0
        var n = min(
            count,
            min(
                STREAM_WINDOW - self.slots[i].output.readable() - 16,
                OUTPUT_LIMIT - self.queued - 16,
            ),
        )
        if n <= 0:
            return WOULD_BLOCK
        var head = ByteBuf(16)
        put_frame_header(head, H3_DATA, n)
        self.slots[i].output.append(head.read_ptr(), head.readable())
        self.slots[i].output.append(address, n)
        self.queued += head.readable() + n
        self.slots[i].sent += n
        _ = head^
        return n

    def finish(mut self, i: Int) -> Int:
        if not self.slots[i].started or self.slots[i].finished:
            return INVALID
        if (
            not self.slots[i].suppress
            and self.slots[i].length >= 0
            and self.slots[i].sent != self.slots[i].length
        ):
            return INVALID
        self.slots[i].finished = True
        return 0

    def output_consumed(mut self, i: Int, n: Int):
        self.slots[i].output.consume(n)
        self.queued -= n
