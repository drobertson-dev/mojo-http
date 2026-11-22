"""Bounded HTTP/2 connection state. No sockets, clock, TLS or scheduler.

The driver supplies complete frames, application body progress and output
acknowledgements. Stream slots carry generations; a slot can be released only
when its handler is joined and its last queued frame has left this codec.
"""
from std.memory import unsafe_memcpy
from .frame import (
    Frame,
    DATA,
    HEADERS,
    PRIORITY,
    RST_STREAM,
    SETTINGS,
    PUSH_PROMISE,
    PING,
    GOAWAY,
    WINDOW_UPDATE,
    CONTINUATION,
    END_STREAM,
    ACK,
    PADDED,
    END_HEADERS,
    MAX_FRAME,
    PROTOCOL_ERROR,
    INTERNAL_ERROR,
    FLOW_CONTROL_ERROR,
    STREAM_CLOSED,
    FRAME_SIZE_ERROR,
    REFUSED_STREAM,
    CANCEL,
    ENHANCE_YOUR_CALM,
    u32,
    put32,
    fragment,
)
from .hpack import (
    Decoder,
    Field,
    encode,
    encode_literal,
    MAX_HEADER_BYTES,
    MAX_FIELDS,
    static_index,
)
from .headers import Request, trailers
from .encoder import Encoder
from net.packet import Packet
from http.fields import (
    valid_response_field_bytes,
    valid_field_name,
    valid_field_value,
)

comptime MAX_STREAMS = 100
comptime LOOKUP_BUCKETS = 128
comptime STREAM_WINDOW = 32768
comptime OUTPUT_LIMIT = 131072
comptime OUTPUT_BATCH_BYTES = 65536
comptime OUTPUT_BATCH_FRAMES = 32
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
        self.id = 0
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
        self.id = 0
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


@fieldwise_init
struct OutputFrame(ImplicitlyCopyable, Movable):
    var slot: Int
    var generation: UInt64
    var end_offset: Int
    var end_stream: Bool


struct Codec(Movable):
    var slots: List[Slot]
    var active_slots: List[Int]
    var free_slots: List[Int]
    var lookup_heads: List[Int]
    var decoder: Decoder
    var encoder: Encoder
    var encoded_head: List[UInt8]
    var control: List[Frame]
    var output: Packet
    var output_frames: List[OutputFrame]
    var output_frame_head: Int
    var output_written: Int
    var block: List[UInt8]
    var block_stream: Int
    var block_admitted_ns: Int
    var block_end: Bool
    var block_error: Int
    var continuations: Int
    var last_stream: Int
    var accepted_stream: Int
    var completed: Int
    var recv_window: Int
    var send_window: Int
    var initial_window: Int
    var credit: Int
    var peer_window: Int
    var queued: Int
    var cursor: Int
    var reset_tokens: Int
    var reset_epoch: Int
    var reset_clock: Int
    var flood_tokens: Int
    var flood_epoch: Int
    var reset_cursor: Int
    var reset_ids: List[Int]
    var error: Int
    var first_settings: Bool
    var settings_acked: Bool
    var draining: Bool
    var fatal: Bool
    var secure: Bool

    def __init__(
        out self, secure: Bool = False, initial_window: Int = STREAM_WINDOW
    ):
        self.slots = List[Slot](capacity=MAX_STREAMS)
        for _ in range(MAX_STREAMS):
            self.slots.append(Slot())
        self.active_slots = List[Int](capacity=MAX_STREAMS)
        self.free_slots = List[Int](capacity=MAX_STREAMS)
        self.lookup_heads = List[Int](length=LOOKUP_BUCKETS, fill=-1)
        for i in range(MAX_STREAMS - 1, -1, -1):
            self.free_slots.append(i)
        self.decoder = Decoder()
        self.encoder = Encoder()
        self.encoded_head = List[UInt8](capacity=256)
        self.control = List[Frame]()
        # A final frame may cross the batch target, but storage stays bounded.
        self.output = Packet(1024, OUTPUT_BATCH_BYTES + MAX_FRAME + 9)
        self.output_frames = List[OutputFrame](capacity=OUTPUT_BATCH_FRAMES)
        self.output_frame_head = 0
        self.output_written = 0
        self.block = List[UInt8]()
        self.block_stream = 0
        self.block_admitted_ns = 0
        self.block_end = False
        self.block_error = 0
        self.continuations = 0
        self.last_stream = 0
        self.accepted_stream = 0
        self.completed = 0
        self.recv_window = 65535
        self.send_window = 65535
        self.initial_window = min(STREAM_WINDOW, max(1, initial_window))
        self.credit = 0
        self.peer_window = 65535
        self.queued = 0
        self.cursor = 0
        self.reset_tokens = 128
        self.reset_epoch = 0
        self.reset_clock = -1
        self.flood_tokens = 1000
        self.flood_epoch = 0
        self.reset_cursor = 0
        self.reset_ids = List[Int](capacity=128)
        self.error = 0
        self.first_settings = False
        self.settings_acked = False
        self.draining = False
        self.fatal = False
        self.secure = secure
        var settings = Frame(SETTINGS)
        var ids: List[Int] = [1, 3, 4, 6]
        for id in ids:
            settings.payload.append(0)
            settings.payload.append(UInt8(id))
            put32(
                settings.payload,
                4096 if id
                == 1 else MAX_STREAMS if id
                == 3 else self.initial_window if id
                == 4 else STREAM_WINDOW,
            )
        self.control.append(settings^)

    def find(self, id: Int) -> Int:
        # Fixed bucket heads and links store slot indexes, never raw pointers.
        # IDs are checked exactly; adversarial collisions remain bounded by
        # MAX_STREAMS, and the application still validates slot generations.
        var slot = self.lookup_heads[(id >> 1) & (LOOKUP_BUCKETS - 1)]
        while slot >= 0:
            if self.slots[slot].id == id:
                return slot
            slot = self.slots[slot].lookup_next
        return -1

    def unindex(mut self, slot: Int):
        var bucket = (self.slots[slot].id >> 1) & (LOOKUP_BUCKETS - 1)
        var current = self.lookup_heads[bucket]
        var previous = -1
        while current >= 0:
            if current == slot:
                if previous < 0:
                    self.lookup_heads[bucket] = self.slots[slot].lookup_next
                else:
                    self.slots[previous].lookup_next = self.slots[
                        slot
                    ].lookup_next
                return
            previous = current
            current = self.slots[current].lookup_next

    def valid(self, slot: Int, generation: UInt64) -> Bool:
        return (
            0 <= slot < MAX_STREAMS
            and self.slots[slot].id != 0
            and self.slots[slot].generation == generation
            and not self.slots[slot].reset
            and not self.fatal
        )

    def active(self) -> Int:
        return len(self.active_slots)

    def queue(mut self, var frame: Frame):
        if len(self.control) >= 64:
            self.fail(ENHANCE_YOUR_CALM)
            return
        self.control.append(frame^)

    def goaway(mut self, error: Int = 0):
        if self.draining and not error:
            return
        self.draining = True
        var frame = Frame(GOAWAY)
        put32(frame.payload, self.accepted_stream)
        put32(frame.payload, error)
        # A bounded emergency slot remains available after a control flood.
        if len(self.control) >= 64:
            self.control.clear()
        self.control.append(frame^)

    def fail(mut self, error: Int):
        if self.fatal:
            return
        self.error = error
        self.fatal = True
        self.goaway(error)

    def discard(mut self, i: Int):
        if self.slots[i].reset:
            return
        self.slots[i].reset = True
        self.credit += self.slots[i].input.readable()
        self.slots[i].input.clear()
        self.queued -= self.slots[i].output.readable() + len(self.slots[i].head)
        self.slots[i].output.clear()
        self.slots[i].head.clear()

    def reset(mut self, id: Int, error: Int, send: Bool = True):
        if not self.reset_tokens:
            self.fail(ENHANCE_YOUR_CALM)
            return
        self.reset_tokens -= 1
        var known = self.was_reset(id)
        var i = self.find(id)
        if i >= 0:
            self.discard(i)
        if not known:
            if len(self.reset_ids) < 128:
                self.reset_ids.append(id)
            else:
                self.reset_ids[self.reset_cursor] = id
                self.reset_cursor = (self.reset_cursor + 1) % 128
        if send and not known:
            var frame = Frame(RST_STREAM, 0, id)
            put32(frame.payload, error)
            self.queue(frame^)

    def was_reset(self, id: Int) -> Bool:
        var slot = self.find(id)
        if slot >= 0 and self.slots[slot].reset:
            return True
        for previous in self.reset_ids:
            if previous == id:
                return True
        return False

    def advance(mut self, now: Int):
        """External monotonic nanoseconds refill independent connection limits.

        The codec has no clock dependency. Reset history independently retains
        128 recent distinct IDs; active reset slots remain known until joined.
        Resets allow a burst of 128 and 32/second. Non-progress frames allow a
        burst of 1000 and 1000/second; fractional refill time is retained.
        """
        if now < 0 or now < self.reset_clock:
            return
        if self.reset_clock < 0:
            self.reset_epoch = now
            self.flood_epoch = now
        self.reset_clock = now
        var refill = (now - self.reset_epoch) // 31_250_000
        if refill:
            self.reset_tokens = min(128, self.reset_tokens + min(128, refill))
            self.reset_epoch += refill * 31_250_000
        var frames = (now - self.flood_epoch) // 1_000_000
        if frames:
            self.flood_tokens = min(1000, self.flood_tokens + min(1000, frames))
            self.flood_epoch += frames * 1_000_000

    def release(mut self, i: Int) -> Bool:
        if self.slots[i].id == 0 or not self.slots[i].joined:
            return False
        if self.slots[i].pending_frames:
            return False
        if not self.slots[i].reset and not (
            self.slots[i].remote_end and self.slots[i].wire_end
        ):
            return False
        self.credit += self.slots[i].input.readable()
        var generation = self.slots[i].generation
        var index = self.slots[i].active_index
        var last = self.active_slots.pop()
        if index < len(self.active_slots):
            self.active_slots[index] = last
            self.slots[last].active_index = index
        self.unindex(i)
        self.slots[i].clear()
        if generation != ~UInt64(0):
            self.free_slots.append(i)
        return True

    def finish_input(mut self, i: Int):
        self.slots[i].remote_end = True
        var expected = self.slots[i].request.content_length
        if expected >= 0 and self.slots[i].received != expected:
            self.reset(self.slots[i].id, PROTOCOL_ERROR)

    def finish_block(mut self):
        var existing = self.find(self.block_stream)
        var available = -1
        var fields = List[Field]()
        if (
            existing < 0
            and not self.block_error
            and len(self.free_slots)
            and not (self.draining and self.block_stream > self.accepted_stream)
        ):
            available = self.free_slots[len(self.free_slots) - 1]
            # Move the retained byte owners out only for this synchronous
            # decode/validation. The slot has no live identity or handler yet.
            swap(fields, self.slots[available].request.fields)
        var code = self.decoder.decode(self.block, fields)
        var id = self.block_stream
        self.block.clear()
        self.block_stream = 0
        if code:
            self.fail(code)
            return
        # GOAWAY closes admission at accepted_stream. Later header blocks still
        # update HPACK, but cannot create a stream or a response (RFC 9113 6.8).
        if self.draining and id > self.accepted_stream:
            return
        if self.block_error:
            if self.block_error > 0:
                self.reset(id, self.block_error)
            return
        var i = existing
        if i >= 0:
            if not self.block_end or trailers(fields):
                self.reset(id, PROTOCOL_ERROR)
            else:
                self.finish_input(i)
            return
        if available < 0:
            var request = Request()
            code = request.parse(fields^, self.secure)
            self.reset(id, code if code else REFUSED_STREAM)
            return
        code = self.slots[available].request.parse(fields^, self.secure)
        if code:
            self.slots[available].request.reset()
            self.reset(id, code)
            return
        if len(self.free_slots):
            var slot = self.free_slots.pop()
            self.slots[slot].generation += 1
            self.slots[slot].id = id
            var bucket = (id >> 1) & (LOOKUP_BUCKETS - 1)
            self.slots[slot].lookup_next = self.lookup_heads[bucket]
            self.lookup_heads[bucket] = slot
            self.slots[slot].active_index = len(self.active_slots)
            self.active_slots.append(slot)
            self.slots[slot].admitted_ns = self.block_admitted_ns
            self.slots[slot].send_window = self.peer_window
            self.slots[
                slot
            ].recv_window = (
                self.initial_window if self.settings_acked else 65535
            )
            self.accepted_stream = id
            if self.block_end:
                self.finish_input(slot)
            return
        self.reset(id, REFUSED_STREAM)

    def header(mut self, frame: Frame):
        var id = frame.stream
        if not id or not (id & 1):
            self.fail(PROTOCOL_ERROR)
            return
        var start = 0
        var end = 0
        var dependency = -1
        var code = fragment(frame, start, end, dependency)
        if code:
            self.fail(code)
            return
        self.block_stream = id
        self.block_admitted_ns = self.reset_clock
        self.block_end = Bool(frame.flags & END_STREAM)
        self.block_error = 0
        self.continuations = 0
        var i = self.find(id)
        if self.draining and id > self.accepted_stream:
            self.last_stream = max(self.last_stream, id)
            self.block_error = -1
        elif i >= 0:
            if (
                self.slots[i].remote_end
                and self.slots[i].wire_end
                and not self.slots[i].reset
            ):
                self.fail(PROTOCOL_ERROR)
                return
            if self.slots[i].remote_end or self.slots[i].reset:
                self.block_error = STREAM_CLOSED
        elif id <= self.last_stream:
            if not self.was_reset(id):
                # A fresh HEADERS block cannot reopen a retired or implicitly
                # closed identifier. Reset streams retain the in-flight-frame
                # exception below, including HPACK processing after reclamation.
                self.fail(PROTOCOL_ERROR)
                return
        else:
            self.last_stream = id
        if dependency == id:
            self.block_error = PROTOCOL_ERROR
        # Late blocks still update HPACK, but never produce another response to
        # a reset stream, including after its handler and slot were reclaimed.
        if self.was_reset(id):
            self.block_error = -1
        for at in range(start, end):
            self.block.append(frame.payload[at])
        if frame.flags & END_HEADERS:
            self.finish_block()

    def settings(mut self, frame: Frame):
        if frame.stream:
            self.fail(PROTOCOL_ERROR)
            return
        var n = len(frame.payload)
        if frame.flags & ACK:
            if n:
                self.fail(FRAME_SIZE_ERROR)
            elif not self.settings_acked:
                for active_at in range(len(self.active_slots)):
                    var i = self.active_slots[active_at]
                    if self.slots[i].id and not self.slots[i].reset:
                        self.slots[i].recv_window += self.initial_window - 65535
                self.settings_acked = True
            return
        if n % 6:
            self.fail(FRAME_SIZE_ERROR)
            return
        for at in range(0, n, 6):
            var id = Int(frame.payload[at]) * 256 + Int(frame.payload[at + 1])
            var value = u32(frame.payload, at + 2)
            if id == 1:
                self.encoder.set_peer_limit(value)
            if id == 2 and value > 1:
                self.fail(PROTOCOL_ERROR)
                return
            if id == 4:
                if value > 0x7FFFFFFF:
                    self.fail(FLOW_CONTROL_ERROR)
                    return
                var delta = value - self.peer_window
                for active_at in range(len(self.active_slots)):
                    var i = self.active_slots[active_at]
                    if (
                        self.slots[i].id
                        and not self.slots[i].reset
                        and not self.slots[i].wire_end
                    ):
                        if self.slots[i].send_window + delta > 0x7FFFFFFF:
                            self.fail(FLOW_CONTROL_ERROR)
                            return
                        self.slots[i].send_window += delta
                self.peer_window = value
            if id == 5 and not 16384 <= value <= 16777215:
                self.fail(PROTOCOL_ERROR)
                return
        self.queue(Frame(SETTINGS, ACK))

    def data(mut self, frame: Frame):
        var id = frame.stream
        if (
            not id
            or not (id & 1)
            or (id > self.last_stream and not self.draining)
        ):
            self.fail(PROTOCOL_ERROR)
            return
        var n = len(frame.payload)
        if n > 0 and n > self.recv_window:
            self.fail(FLOW_CONTROL_ERROR)
            return
        self.recv_window -= n
        if self.draining and id > self.accepted_stream:
            # Discarded DATA still consumes connection flow-control credit.
            self.credit += n
            return
        var i = self.find(id)
        if i < 0 or self.slots[i].reset or self.slots[i].remote_end:
            self.credit += n
            if not self.was_reset(id):
                self.reset(id, STREAM_CLOSED)
            return
        if n > 0 and n > self.slots[i].recv_window:
            self.credit += n
            self.reset(id, FLOW_CONTROL_ERROR)
            return
        self.slots[i].recv_window -= n
        var start = 0
        var end = 0
        var dependency = -1
        var code = fragment(frame, start, end, dependency)
        if code:
            self.fail(code)
            return
        var body = end - start
        self.credit += n - body
        self.slots[i].credit += n - body
        self.slots[i].received += body
        var expected = self.slots[i].request.content_length
        if expected >= 0 and self.slots[i].received > expected:
            self.credit += body
            self.reset(id, PROTOCOL_ERROR)
            return
        self.slots[i].input.append(
            Int(frame.payload.unsafe_ptr()) + start, body
        )
        if self.slots[i].input.failed:
            self.fail(INTERNAL_ERROR)
            return
        if frame.flags & END_STREAM:
            self.finish_input(i)

    def window(mut self, frame: Frame):
        if len(frame.payload) != 4:
            self.fail(FRAME_SIZE_ERROR)
            return
        var id = frame.stream
        var n = u32(frame.payload) & 0x7FFFFFFF
        if id == 0:
            if n == 0:
                self.fail(PROTOCOL_ERROR)
            elif n > 0x7FFFFFFF - self.send_window:
                self.fail(FLOW_CONTROL_ERROR)
            else:
                self.send_window += n
            return
        if not (id & 1) or id > self.last_stream:
            self.fail(PROTOCOL_ERROR)
            return
        var i = self.find(id)
        if i < 0 or self.slots[i].reset or self.slots[i].wire_end:
            return
        if n == 0:
            self.reset(id, PROTOCOL_ERROR)
        elif n > 0x7FFFFFFF - self.slots[i].send_window:
            self.reset(id, FLOW_CONTROL_ERROR)
        else:
            self.slots[i].send_window += n

    def receive(mut self, frame: Frame):
        if self.fatal:
            return
        if self.block_stream:
            if frame.kind != CONTINUATION or frame.stream != self.block_stream:
                self.fail(PROTOCOL_ERROR)
                return
            self.continuations += 1
            if self.continuations > 32 or len(
                frame.payload
            ) > MAX_HEADER_BYTES - len(self.block):
                self.fail(ENHANCE_YOUR_CALM)
                return
            self.block.extend(Span(frame.payload))
            if frame.flags & END_HEADERS:
                self.finish_block()
            return
        if not self.first_settings:
            if frame.kind != SETTINGS or (frame.flags & ACK):
                self.fail(PROTOCOL_ERROR)
                return
            self.first_settings = True
        if (
            self.draining
            and frame.stream > self.accepted_stream
            and frame.kind in (RST_STREAM, WINDOW_UPDATE, PRIORITY)
        ):
            return
        var empty_data = (
            frame.kind == DATA
            and not (frame.flags & END_STREAM)
            and (
                len(frame.payload) == 0
                or (
                    frame.flags & PADDED
                    and len(frame.payload) > 0
                    and Int(frame.payload[0]) == len(frame.payload) - 1
                )
            )
        )
        if frame.kind in (PING, SETTINGS, PRIORITY) or empty_data:
            if self.flood_tokens == 0:
                self.fail(ENHANCE_YOUR_CALM)
                return
            self.flood_tokens -= 1
        if frame.kind == SETTINGS:
            self.settings(frame)
        elif frame.kind == HEADERS:
            self.header(frame)
        elif frame.kind == DATA:
            self.data(frame)
        elif frame.kind == WINDOW_UPDATE:
            self.window(frame)
        elif frame.kind == PING:
            if frame.stream:
                self.fail(PROTOCOL_ERROR)
            elif len(frame.payload) != 8:
                self.fail(FRAME_SIZE_ERROR)
            elif not (frame.flags & ACK):
                var reply = Frame(PING, ACK)
                reply.payload = frame.payload.copy()
                self.queue(reply^)
        elif frame.kind == RST_STREAM:
            if len(frame.payload) != 4:
                self.fail(FRAME_SIZE_ERROR)
            elif (
                not frame.stream
                or not (frame.stream & 1)
                or frame.stream > self.last_stream
            ):
                self.fail(PROTOCOL_ERROR)
            else:
                var slot = self.find(frame.stream)
                if slot >= 0:
                    self.slots[slot].peer_reset = True
                self.reset(frame.stream, u32(frame.payload), False)
        elif frame.kind == PRIORITY:
            if not frame.stream:
                self.fail(PROTOCOL_ERROR)
            elif len(frame.payload) != 5:
                self.fail(FRAME_SIZE_ERROR)
            elif (u32(frame.payload) & 0x7FFFFFFF) == frame.stream:
                self.reset(frame.stream, PROTOCOL_ERROR)
        elif frame.kind == GOAWAY:
            if frame.stream:
                self.fail(PROTOCOL_ERROR)
            elif len(frame.payload) < 8:
                self.fail(FRAME_SIZE_ERROR)
            else:
                self.goaway()
        elif frame.kind == CONTINUATION or frame.kind == PUSH_PROMISE:
            self.fail(PROTOCOL_ERROR)
        # Unknown frames are ignored, except during a header block above.

    def continue_request(mut self, i: Int) -> Int:
        if self.slots[i].started or self.slots[i].reset:
            return INVALID
        var fields = List[Field]()
        fields.append(Field(":status", "100"))
        var frame = Frame(HEADERS, END_HEADERS, self.slots[i].id)
        if not encode(fields, frame.payload):
            return INVALID
        self.queue(frame^)
        return INVALID if self.fatal else 0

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
        var suppress = (
            self.slots[i].request.head or status == 204 or status == 304
        )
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
            var name_bytes = Span(
                unsafe_ptr=field.name.unsafe_ptr(), length=len(field.name)
            )
            if not valid_field_name(name_bytes):
                return INVALID
            var name = StringSpan(
                unsafe_from_utf8=Span[UInt8, ImmUntrackedOrigin](
                    unsafe_ptr=field.name.unsafe_ptr().unsafe_origin_cast[
                        ImmUntrackedOrigin
                    ](),
                    length=len(field.name),
                )
            )
            var value = Span(
                unsafe_ptr=field.value.unsafe_ptr(), length=len(field.value)
            )
            if not valid_response_field_bytes(name, value):
                return INVALID
            for b in field.name:
                if 65 <= Int(b) <= 90:
                    return INVALID
            total += field.size()
            if total > MAX_HEADER_BYTES:
                return INVALID
        # Encode into retained slot storage; do not expose a head on a failed
        # or backpressured start. No input pointer survives this synchronous copy.
        self.slots[i].head.clear()
        self.slots[i].head.append(0x20)
        encode_literal(
            self.slots[i].head, 8, ":status".as_bytes(), code.as_bytes()
        )
        if include_length:
            encode_literal(
                self.slots[i].head,
                28,
                "content-length".as_bytes(),
                size.as_bytes(),
            )
        if content_type.byte_length():
            encode_literal(
                self.slots[i].head,
                31,
                "content-type".as_bytes(),
                content_type.as_bytes(),
            )
        for field in extra:
            encode_literal(
                self.slots[i].head,
                static_index(field.name),
                Span(
                    unsafe_ptr=field.name.unsafe_ptr(), length=len(field.name)
                ),
                Span(
                    unsafe_ptr=field.value.unsafe_ptr(), length=len(field.value)
                ),
                field.never_index,
            )
        var encoded_size = len(self.slots[i].head)
        if total > MAX_HEADER_BYTES or encoded_size > MAX_HEADER_BYTES:
            self.slots[i].head.clear()
            return INVALID
        if encoded_size > OUTPUT_LIMIT - self.queued:
            self.slots[i].head.clear()
            return WOULD_BLOCK
        self.queued += encoded_size
        self.slots[i].started = True
        self.slots[i].response_status = status
        self.slots[i].length = length
        self.slots[i].suppress = suppress
        return 0

    def read(
        mut self, i: Int, address: Int, capacity: Int, credit: Bool = True
    ) -> Int:
        var n = min(capacity, self.slots[i].input.readable())
        if n == 0:
            return 0 if self.slots[i].remote_end else WOULD_BLOCK
        var src = Pointer[UInt8, ImmUntrackedOrigin](
            unsafe_from_address=self.slots[i].input.read_ptr()
        )
        var dst = Pointer[UInt8, MutUntrackedOrigin](
            unsafe_from_address=address
        )
        for at in range(n):
            dst[unsafe_offset=at] = src[unsafe_offset=at]
        self.slots[i].input.consume(n)
        self.credit += n
        if credit:
            self.slots[i].credit += n
        return n

    def write(mut self, i: Int, address: Int, count: Int) -> Int:
        if not self.slots[i].started or self.slots[i].finished:
            return INVALID
        if self.slots[i].suppress:
            return count
        var length = self.slots[i].length
        if length >= 0 and count > length - self.slots[i].sent:
            return INVALID
        var n = min(
            count,
            min(
                STREAM_WINDOW - self.slots[i].output.readable(),
                OUTPUT_LIMIT - self.queued,
            ),
        )
        if count and not n:
            return WOULD_BLOCK
        self.slots[i].output.append(address, n)
        if self.slots[i].output.failed:
            return INVALID
        self.slots[i].sent += n
        self.queued += n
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

    def emit(mut self, frame: Frame, slot: Int = -1, end: Bool = False):
        self.emit_bytes(
            frame.kind,
            frame.flags,
            frame.stream,
            Int(frame.payload.unsafe_ptr()),
            len(frame.payload),
            slot,
            end,
        )

    def emit_bytes(
        mut self,
        kind: Int,
        flags: Int,
        stream: Int,
        address: Int,
        count: Int,
        slot: Int = -1,
        end: Bool = False,
    ):
        # address borrows a retained slot/control payload, distinct from output.
        # Only the synchronous append uses it; no view escapes to transport I/O.
        if (
            count < 0
            or count > MAX_FRAME
            or (
                count
                and (
                    not address
                    or self.output.ptr()
                    <= address
                    < self.output.ptr() + self.output.storage.size()
                )
            )
            or not self.output.reserve(count + 9)
        ):
            self.fail(INTERNAL_ERROR)
            return
        # Reserve once for the complete frame. The retained output owner is
        # unchanged through these synchronous stores and the final commit.
        var dst = Pointer[UInt8, MutUntrackedOrigin](
            unsafe_from_address=self.output.write_ptr()
        )
        dst[unsafe_offset=0] = UInt8((count >> 16) & 255)
        dst[unsafe_offset=1] = UInt8((count >> 8) & 255)
        dst[unsafe_offset=2] = UInt8(count & 255)
        dst[unsafe_offset=3] = UInt8(kind)
        dst[unsafe_offset=4] = UInt8(flags)
        for i in range(4):
            dst[unsafe_offset=5 + i] = UInt8((stream >> (24 - 8 * i)) & 255)
        if count:
            unsafe_memcpy(
                dest=dst.unsafe_offset(9),
                src=Pointer[UInt8, ImmUntrackedOrigin](
                    unsafe_from_address=address
                ),
                count=count,
            )
        self.output.commit(count + 9)
        if slot >= 0:
            self.output_frames.append(
                OutputFrame(
                    slot,
                    self.slots[slot].generation,
                    self.output.readable(),
                    end,
                )
            )
            self.slots[slot].pending_frames += 1
            self.slots[slot].end_queued |= end

    def next_output(mut self, frame_limit: Int = 1) -> Bool:
        """Prepare a bounded batch; acknowledgements still follow frame edges.

        A partial transport write retains the whole batch and its slot leases.
        No batch grows after its first byte is acknowledged, so offsets remain
        relative to its beginning even when Packet.consume clears its indices.
        The default single-frame mode is useful for codec consumers and probes.
        """
        if self.output.readable():
            return True
        self.output_frames.clear()
        self.output_frame_head = 0
        self.output_written = 0
        for _ in range(min(OUTPUT_BATCH_FRAMES, max(1, frame_limit))):
            if (
                not self._next_frame()
                or self.output.readable() >= OUTPUT_BATCH_BYTES
            ):
                break
        return self.output.readable() != 0

    def _next_frame(mut self) -> Bool:
        if len(self.control):
            var frame = self.control.pop(0)
            if frame.kind == HEADERS:
                if not self.encoder.encode(frame.payload, self.encoded_head):
                    self.fail(INTERNAL_ERROR)
                    return False
                self.emit_bytes(
                    frame.kind,
                    frame.flags,
                    frame.stream,
                    Int(self.encoded_head.unsafe_ptr()),
                    len(self.encoded_head),
                )
            else:
                self.emit(frame)
            return True
        if self.fatal:
            return False
        if self.credit:
            var frame = Frame(WINDOW_UPDATE)
            put32(frame.payload, self.credit)
            self.recv_window += self.credit
            self.credit = 0
            self.emit(frame)
            return True
        var active_count = len(self.active_slots)
        for step in range(active_count):
            var position = (self.cursor + step) % active_count
            var i = self.active_slots[position]
            if (
                not self.slots[i].id
                or self.slots[i].reset
                or self.slots[i].end_queued
            ):
                continue
            if self.slots[i].credit and not self.slots[i].remote_end:
                var frame = Frame(WINDOW_UPDATE, 0, self.slots[i].id)
                put32(frame.payload, self.slots[i].credit)
                self.slots[i].recv_window += self.slots[i].credit
                self.slots[i].credit = 0
                self.emit(frame, i)
                self.cursor = (position + 1) % active_count
                return True
            var n = self.slots[i].output.readable()
            var end = self.slots[i].finished and n == 0
            if len(self.slots[i].head):
                self.queued -= len(self.slots[i].head)
                # Compression state follows emitted blocks, not handler order.
                if not self.encoder.encode(
                    self.slots[i].head, self.encoded_head
                ):
                    self.fail(INTERNAL_ERROR)
                    return False
                self.emit_bytes(
                    HEADERS,
                    END_HEADERS | (END_STREAM if end else 0),
                    self.slots[i].id,
                    Int(self.encoded_head.unsafe_ptr()),
                    len(self.encoded_head),
                    i,
                    end,
                )
                self.slots[i].head.clear()
                self.cursor = (position + 1) % active_count
                return True
            if not self.slots[i].started or self.slots[i].wire_end:
                continue
            var count = min(
                MAX_FRAME,
                min(n, min(self.send_window, self.slots[i].send_window)),
            )
            if count <= 0 and not end:
                continue
            count = max(0, count)
            end = self.slots[i].finished and count == n
            self.emit_bytes(
                DATA,
                END_STREAM if end else 0,
                self.slots[i].id,
                self.slots[i].output.read_ptr(),
                count,
                i,
                end,
            )
            self.slots[i].output.consume(count)
            self.slots[i].send_window -= count
            self.send_window -= count
            self.queued -= count
            self.cursor = (position + 1) % active_count
            return True
        return False

    def written(mut self, count: Int):
        if count < 0 or count > self.output.readable():
            self.fail(INTERNAL_ERROR)
            return
        self.output_written += count
        self.output.consume(count)
        while self.output_frame_head < len(self.output_frames):
            var frame = self.output_frames[self.output_frame_head]
            if frame.end_offset > self.output_written:
                break
            self.output_frame_head += 1
            var i = frame.slot
            if self.slots[i].generation != frame.generation:
                continue
            self.slots[i].pending_frames -= 1
            if frame.end_stream:
                if not self.slots[i].reset and not self.slots[i].wire_end:
                    self.completed += 1
                    self.slots[i].wire_order = self.completed
                self.slots[i].wire_end = True

    def discard_output(mut self):
        """Drop unsent bytes on connection close without reporting completion.
        """
        self.output.clear()
        self.output_frames.clear()
        self.output_frame_head = 0
        self.output_written = 0
        for i in range(MAX_STREAMS):
            self.slots[i].pending_frames = 0
