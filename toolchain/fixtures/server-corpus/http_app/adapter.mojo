"""Application dispatch at the existing H1 connection / H2 stream boundary."""
from std.time import perf_counter_ns
from runtime.executor import TaskContext
from http.h2.driver import StreamJob
from http.h2.codec import STREAM_WINDOW, OUTPUT_LIMIT, WOULD_BLOCK
from http.h2.hpack import MAX_HEADER_BYTES
from http.connection import Request as NativeRequest, BodyReader, ResponseWriter
from http.h2.stream import Stream
from http.h3.stream import Stream as H3Stream
from http.h3.job import StreamJob as H3StreamJob
from http.h3.codec import STREAM_WINDOW as H3_STREAM_WINDOW, OUTPUT_LIMIT as H3_OUTPUT_LIMIT
from http.h3.frames import H3_MESSAGE_ERROR
from http.h2.frame import PROTOCOL_ERROR
from .cleanup import finish_request
from .core import (
    App,
    Options,
    ControlPool,
    Ref,
    Request,
    Response,
    ResponseInfo,
    response_bytes,
    Endpoint,
    ERR_CLOSED,
    ERR_CANCELLED,
    ERR_TIMED_OUT,
    ERR_TOO_LARGE,
    valid_utf8,
    text_view,
    finish_response,
    prepare_compression,
    finish_websocket,
    map_output,
    body_complete,
    body_suppressed,
    _empty_handler,
)


struct Local[A: App]:
    var app: Self.A
    var options: Options
    var controls: ControlPool

    def __init__(out self, var app: Self.A, options: Options):
        self.app = app^
        self.options = options
        self.controls = ControlPool()


def resolve[A: App](address: Int, req: Request) -> Endpoint:
    # Local[A] is retained by the worker root through every connection join.
    # This exclusive app borrow ends before invoking or awaiting the endpoint.
    return Pointer[Local[A], MutUntrackedOrigin](
        unsafe_from_address=address
    )[].app.endpoint(req)


def completed[A: App](address: Int, handle: Ref, code: Int):
    var status = 0
    var complete = False
    var delivered = False
    if handle.p[].h1:
        var state = handle.p[].h1.value().pointer
        status = state[].response_status
        complete = state[].finished
        delivered = complete and not state[].queued_bytes
        if state[].upgraded:
            status = 101
    elif handle.p[].h2:
        var native = handle.p[].h2.value()
        status = (
            native.reference.pointer[].codec.slots[native.slot].response_status
        )
        delivered = native.response_flushed()
        complete = delivered or (
            native.reference.pointer[].codec.slots[native.slot].finished
            and not native.reference.pointer[].codec.slots[native.slot].reset
        )
    elif handle.p[].h3:
        var native = handle.p[].h3.value()
        status = (
            native.reference.pointer[].codec.slots[native.slot].response_status
        )
        delivered = native.response_flushed()
        complete = delivered or (
            native.reference.pointer[].codec.slots[native.slot].finished
            and not native.reference.pointer[].codec.slots[native.slot].reset
        )
    var info = ResponseInfo(
        status,
        response_bytes(handle),
        max(0, perf_counter_ns() - handle.p[].began),
        complete
        and code == 0
        and (delivered or not handle.p[].context.value().is_cancelled()),
    )
    # Worker root owns Local until every dispatch has returned. The exclusive
    # App borrow is synchronous and ends before control invalidation or reuse.
    handle.p[].observing = True
    handle.p[].committed = True
    Pointer[Local[A], MutUntrackedOrigin](
        unsafe_from_address=address
    )[].app.on_response(Request(handle), info)
    handle.p[].observing = False


def rejected[
    A: App
](
    address: Int,
    context: TaskContext[Int],
    status: Int,
    began: Int,
    complete: Bool,
):
    var local = Pointer[Local[A], MutUntrackedOrigin](
        unsafe_from_address=address
    )
    var handle = local[].controls.acquire(context, local[].options, began)
    # No valid parsed head exists. Expose an empty request, never unchecked
    # text/ranges from a malformed or partially received head.
    handle.p[].observing = True
    handle.p[].committed = True
    local[].app.on_response(
        Request(handle),
        ResponseInfo(status, 0, max(0, perf_counter_ns() - began), complete),
    )
    handle.p[].observing = False
    handle.p[].active = False
    _ = handle^


def bind_h1_head(handle: Ref) -> Bool:
    var native = handle.p[].h1.value()
    var state = native.pointer
    # The parser has validated method, target and field names as ASCII.
    # Field values are arbitrary permitted octets; text views validate UTF-8
    # only when requested, rather than rejecting the complete request head.
    # H1Ref retains the connection and its separate head buffer. Parsing is
    # complete before dispatch, and next_request cannot clear/grow this buffer
    # until dispatch returns. No head copy is needed across handler awaits or
    # body input. Inactive facade handles never follow a recycled head.
    handle.p[].version = state[].parser.head.version_minor
    handle.p[].admission_deadline = state[].head_deadline
    # The facade owns allocations beyond the direct-handler counters.
    state[].worker[].allocations_complete = False
    return True


def bind_h2_head(handle: Ref) -> Bool:
    var native = handle.p[].h2.value()
    var state = native.reference.pointer
    var slot = native.slot
    handle.p[].admission_deadline = (
        state[].codec.slots[slot].admitted_ns + handle.p[].options.request_ns
    )
    if not valid_utf8(
        Int(state[].codec.slots[slot].request.path.unsafe_ptr()),
        len(state[].codec.slots[slot].request.path),
    ):
        return False
    # The retained Stream owns State, and dispatch retains this generation
    # until invalidation. Parsed head storage is immutable throughout handler
    # and response hooks, including after reset. Accessors borrow it directly.
    return True


def bind_h3_head(handle: Ref) -> Bool:
    var native = handle.p[].h3.value()
    var state = native.reference.pointer
    var slot = native.slot
    handle.p[].admission_deadline = (
        state[].codec.slots[slot].admitted_ns + handle.p[].options.request_ns
    )
    if not valid_utf8(
        Int(state[].codec.slots[slot].request.path.unsafe_ptr()),
        len(state[].codec.slots[slot].request.path),
    ):
        return False
    # The retained Stream owns State, and dispatch retains this generation
    # until invalidation. Parsed head storage is immutable throughout handler
    # and response hooks, including after reset. Accessors borrow it directly.
    return True


def skip_buffered_body(handle: Ref):
    if not handle.p[].h1:
        return
    var native = handle.p[].h1.value()
    # Only consume data already in the native input buffer. Never wait for an
    # unread remainder, and never reinterpret its bytes as a new request.
    while not native.pointer[].body_finished and not native.pointer[].fatal:
        var chunk = BodyReader(native).poll()
        if chunk.err or chunk.done:
            break
    if not native.pointer[].body_finished:
        native.pointer[].close_after = True


__async def flush_cleanup_response(handle: Ref) -> Int:
    """Wait for a cleanup route's queued response to reach its transport."""
    var code = 0
    if handle.p[].h1 and handle.p[].h1.value().pointer[].queued_bytes:
        code = __await ResponseWriter(handle.p[].h1.value()).flush(
            handle.p[].context.value()
        )
    elif handle.p[].h2:
        code = (
            __await handle.p[]
            .h2.value()
            .flush_response(handle.p[].context.value())
        )
    elif handle.p[].h3:
        code = (
            __await handle.p[]
            .h3.value()
            .flush_response(handle.p[].context.value())
        )
    # The flush result records completed transport work. A peer may leave
    # before this continuation resumes; that cannot turn a successful final
    # write into cancellation. Other operations still use live map_output.
    return 0 if code == 0 else map_output(handle, code)


# Fuse the adapter into its connection/stream coroutine. The control remains
# independently allocated and retained; inlining only removes forwarding frames.
@always_inline
__async def dispatch[
    A: App
](address: Int, handle: Ref, endpoint: Endpoint, called: Bool = False) -> Int:
    var req = Request(handle)
    var res = Response(handle)
    var code = 0
    if called:
        pass
    elif endpoint.is_task():
        if handle.p[].h1 and handle.p[].h1.value().pointer[].queued_bytes:
            var flushed = __await ResponseWriter(handle.p[].h1.value()).flush(
                handle.p[].context.value()
            )
            if flushed:
                completed[A](address, handle, flushed)
                handle.p[].active = False
                return flushed
        # Runtime async function values use the selected compiler's ordinary
        # call/await support. No detached task or spawning thunk is involved.
        if handle.p[].h1 and not endpoint._manages_departure:
            handle.p[].h1.value().watch_departure(handle.p[].context.value())
        code = __await endpoint._task(req, res)
        if handle.p[].h1 and not endpoint._manages_departure:
            handle.p[].h1.value().unwatch_departure()
    else:
        handle.p[].sync_body = True
        if body_complete(handle):
            # No body input or 100 Continue can be needed. Avoid constructing
            # three collecting/read coroutines just to observe end-of-body.
            code = (
                ERR_CANCELLED if handle.p[]
                .context.value()
                .is_cancelled() else 0
            )
            handle.p[].buffered = code == 0
        else:
            code = __await req.read_body()
        handle.p[].sync_body = False
        if code:
            if code != ERR_CANCELLED and code != ERR_CLOSED:
                res.status(
                    413 if code
                    == ERR_TOO_LARGE else 408 if code
                    == ERR_TIMED_OUT else 400
                )
                code = 0
        else:
            endpoint._call(req, res)
    if (
        handle.p[].context.value().is_cancelled()
        or handle.p[].io_error == ERR_CANCELLED
    ):
        code = ERR_CANCELLED
    elif handle.p[].io_error == ERR_CLOSED:
        code = ERR_CLOSED
    if (
        code
        and code != ERR_CANCELLED
        and code != ERR_CLOSED
        and not handle.p[].committed
    ):
        handle.p[].status = 500
        handle.p[].response.clear()
        handle.p[].response_field_count = 0
        handle.p[].declared_length = -1
        code = 0
    if handle.p[].ws:
        code = __await finish_websocket(handle, code)
    elif not code:
        skip_buffered_body(handle)
        code = __await finish_response(handle)
    if not code and handle.p[].await_response_flush:
        code = __await flush_cleanup_response(handle)
    var committed = handle.p[].committed
    completed[A](address, handle, code)
    # Invalidate the independent control before the driver advances/recycles.
    # Any escaped request/context still owns this control and sees it inactive.
    handle.p[].active = False
    if handle.p[].finalizer:
        code = __await finish_request(handle, code, committed)
    if handle.p[].h2:
        handle.p[].h2.value().reference.pointer[].buffered_body_bytes -= (
            handle.p[].body_charge
        )
        handle.p[].body_charge = 0
    if handle.p[].h3:
        handle.p[].h3.value().reference.pointer[].buffered_body_bytes -= (
            handle.p[].body_charge
        )
        handle.p[].body_charge = 0
    return code


@always_inline
__async def http1[
    A: App
](
    native: NativeRequest,
    body: BodyReader,
    writer: ResponseWriter,
    context: TaskContext[Int],
) -> Int:
    var address = native._ref.pointer[].worker[].application
    var options = Pointer[Local[A], MutUntrackedOrigin](
        unsafe_from_address=address
    )[].options
    # H1 already took a fresh timestamp when the complete head was admitted.
    var handle = Pointer[Local[A], MutUntrackedOrigin](
        unsafe_from_address=address
    )[].controls.acquire(context, options, native._ref.pointer[].request_began)
    handle.p[].h1 = native._ref
    if not bind_h1_head(handle):
        native._ref.pointer[].close_after = True
        var result = __await writer.send(context, 400, "")
        rejected[A](
            address,
            context,
            native._ref.pointer[].response_status,
            handle.p[].began,
            result == 0,
        )
        handle.p[].active = False
        # p is untracked: retain the owning Ref beyond the final raw store.
        _ = handle^
        return result
    return __await dispatch[A](
        address, handle, resolve[A](address, Request(handle))
    )


__async def http2[A: App](native: Stream, context: TaskContext[Int]) -> Int:
    var address = native.reference.pointer[].service.value()[].application
    var options = Pointer[Local[A], MutUntrackedOrigin](
        unsafe_from_address=address
    )[].options
    var handle = Pointer[Local[A], MutUntrackedOrigin](
        unsafe_from_address=address
    )[].controls.acquire(context, options, perf_counter_ns())
    handle.p[].h2 = native
    if not bind_h2_head(handle):
        native.reference.pointer[].codec.reset(
            native.reference.pointer[].codec.slots[native.slot].id,
            PROTOCOL_ERROR,
        )
        native.reference.pointer[].signal.notify()
        native.reference.pointer[].codec.slots[
            native.slot
        ].request.method.clear()
        native.reference.pointer[].codec.slots[native.slot].request.path.clear()
        native.reference.pointer[].codec.slots[
            native.slot
        ].request.fields.clear()
        native.reference.pointer[].codec.slots[
            native.slot
        ].request.regular_start = 0
        completed[A](address, handle, ERR_CLOSED)
        handle.p[].active = False
        _ = handle^
        return ERR_CLOSED
    return __await dispatch[A](
        address, handle, resolve[A](address, Request(handle))
    )


struct H2AppJob[A: App](StreamJob):
    """The same retained request moves from inline dispatch to a child if needed.
    """

    comptime Result = Int
    var handle: Ref
    var endpoint: Endpoint
    var address: Int
    var called: Bool
    var invalid: Bool

    def __init__(out self, native: Stream, context: TaskContext[Int]):
        self.address = native.reference.pointer[].service.value()[].application
        var local = Pointer[Local[Self.A], MutUntrackedOrigin](
            unsafe_from_address=self.address
        )
        self.handle = local[].controls.acquire(
            context, local[].options, perf_counter_ns()
        )
        self.handle.p[].h2 = native
        self.called = False
        self.invalid = not bind_h2_head(self.handle)
        self.endpoint = Endpoint.call(_empty_handler)
        if not self.invalid:
            self.endpoint = resolve[Self.A](self.address, Request(self.handle))

    def poll(mut self, context: TaskContext[Int]) -> Bool:
        var handle = self.handle
        var native = handle.p[].h2.value()
        if self.invalid:
            native.reference.pointer[].codec.reset(
                native.reference.pointer[].codec.slots[native.slot].id,
                PROTOCOL_ERROR,
            )
            native.reference.pointer[].codec.slots[
                native.slot
            ].request.method.clear()
            native.reference.pointer[].codec.slots[
                native.slot
            ].request.path.clear()
            native.reference.pointer[].codec.slots[
                native.slot
            ].request.fields.clear()
            native.reference.pointer[].codec.slots[
                native.slot
            ].request.regular_start = 0
            completed[Self.A](self.address, handle, ERR_CLOSED)
            handle.p[].active = False
            native.handler_finished(ERR_CLOSED)
            return True
        if self.endpoint.is_task() or not body_complete(handle):
            return False
        handle.p[].buffered = True
        self.endpoint._call(Request(handle), Response(handle))
        self.called = True
        if (
            handle.p[].finalizer
            or handle.p[].await_response_flush
            or handle.p[].ws
            or handle.p[].committed
            or context.is_cancelled()
            or handle.p[].io_error
        ):
            return False
        if (
            handle.p[].declared_length >= 0
            and not body_suppressed(handle)
            and handle.p[].response.length != handle.p[].declared_length
        ):
            handle.p[].overflow = True
        if handle.p[].overflow:
            handle.p[].status = 500
            handle.p[].response.clear()
            handle.p[].response_field_count = 0
            handle.p[].declared_length = -1
        prepare_compression(handle, False)
        var count = handle.p[].response.length
        # Conservative preflight: no partial body write can require a child
        # after this response begins. start itself is atomic on WOULD_BLOCK.
        if (
            count > STREAM_WINDOW
            or MAX_HEADER_BYTES + 128 + count
            > OUTPUT_LIMIT - native.reference.pointer[].codec.queued
        ):
            return False
        handle.p[].response_fields.shrink(handle.p[].response_field_count)
        var length = (
            handle.p[].declared_length if handle.p[].declared_length
            >= 0 else count
        )
        var result = native.poll_start(
            context, handle.p[].status, length, "", handle.p[].response_fields
        )
        if result == WOULD_BLOCK:
            return False
        handle.p[].committed = True
        if result == 0 and count:
            result = native.poll_write(
                context, handle.p[].response.bytes, count, 0
            )
            if result >= 0:
                result = 0 if result == count else -2
        if not result:
            result = native.finish(context)
        result = map_output(handle, result)
        completed[Self.A](self.address, handle, result)
        handle.p[].active = False
        native.handler_finished(result)
        return True

    __async def run(mut self, context: TaskContext[Int]) -> Int:
        # Driver has installed the child's identity before it can be resumed.
        self.handle.p[].context = context
        var result = __await dispatch[Self.A](
            self.address, self.handle, self.endpoint, self.called
        )
        self.handle.p[].h2.value().handler_finished(result)
        return result


struct H3AppJob[A: App](H3StreamJob):
    """The same retained request moves from inline dispatch to a child if needed.
    """

    comptime Result = Int
    var handle: Ref
    var endpoint: Endpoint
    var address: Int
    var called: Bool
    var invalid: Bool

    def __init__(out self, native: H3Stream, context: TaskContext[Int]):
        self.address = native.reference.pointer[].service.value()[].application
        var local = Pointer[Local[Self.A], MutUntrackedOrigin](
            unsafe_from_address=self.address
        )
        self.handle = local[].controls.acquire(
            context, local[].options, perf_counter_ns()
        )
        self.handle.p[].h3 = native
        self.called = False
        self.invalid = not bind_h3_head(self.handle)
        self.endpoint = Endpoint.call(_empty_handler)
        if not self.invalid:
            self.endpoint = resolve[Self.A](self.address, Request(self.handle))

    def poll(mut self, context: TaskContext[Int]) -> Bool:
        var handle = self.handle
        var native = handle.p[].h3.value()
        if self.invalid:
            native.reference.pointer[].codec.reset(
                native.reference.pointer[].codec.slots[native.slot].id,
                H3_MESSAGE_ERROR,
            )
            native.reference.pointer[].codec.slots[
                native.slot
            ].request.method.clear()
            native.reference.pointer[].codec.slots[
                native.slot
            ].request.path.clear()
            native.reference.pointer[].codec.slots[
                native.slot
            ].request.fields.clear()
            native.reference.pointer[].codec.slots[
                native.slot
            ].request.regular_start = 0
            completed[Self.A](self.address, handle, ERR_CLOSED)
            handle.p[].active = False
            native.handler_finished(ERR_CLOSED)
            return True
        if self.endpoint.is_task() or not body_complete(handle):
            return False
        handle.p[].buffered = True
        self.endpoint._call(Request(handle), Response(handle))
        self.called = True
        if (
            handle.p[].finalizer
            or handle.p[].await_response_flush
            or handle.p[].ws
            or handle.p[].committed
            or context.is_cancelled()
            or handle.p[].io_error
        ):
            return False
        if (
            handle.p[].declared_length >= 0
            and not body_suppressed(handle)
            and handle.p[].response.length != handle.p[].declared_length
        ):
            handle.p[].overflow = True
        if handle.p[].overflow:
            handle.p[].status = 500
            handle.p[].response.clear()
            handle.p[].response_field_count = 0
            handle.p[].declared_length = -1
        prepare_compression(handle, False)
        var count = handle.p[].response.length
        # Conservative preflight: no partial body write can require a child
        # after this response begins. start itself is atomic on WOULD_BLOCK.
        # Field.size includes 32 bytes beyond literal name/value lengths,
        # covering QPACK integer prefixes. The fixed part bounds status,
        # content-length and frame headers without consuming a full window.
        var head_bound = 128
        for i in range(handle.p[].response_field_count):
            head_bound += handle.p[].response_fields[i].size()
        if (
            head_bound + count
            > H3_STREAM_WINDOW
            - native.reference.pointer[].codec.slots[native.slot].output.readable()
            or head_bound + count
            > H3_OUTPUT_LIMIT - native.reference.pointer[].codec.queued
        ):
            return False
        handle.p[].response_fields.shrink(handle.p[].response_field_count)
        var length = (
            handle.p[].declared_length if handle.p[].declared_length
            >= 0 else count
        )
        var result = native.poll_start(
            context, handle.p[].status, length, "", handle.p[].response_fields
        )
        if result == WOULD_BLOCK:
            return False
        handle.p[].committed = True
        if result == 0 and count:
            result = native.poll_write(
                context, handle.p[].response.bytes, count, 0
            )
            if result >= 0:
                result = 0 if result == count else -2
        if not result:
            result = native.finish(context)
        result = map_output(handle, result)
        completed[Self.A](self.address, handle, result)
        handle.p[].active = False
        native.handler_finished(result)
        return True

    __async def run(mut self, context: TaskContext[Int]) -> Int:
        # Driver has installed the child's identity before it can be resumed.
        self.handle.p[].context = context
        var result = __await dispatch[Self.A](
            self.address, self.handle, self.endpoint, self.called
        )
        self.handle.p[].h3.value().handler_finished(result)
        return result


__async def http3[A: App](native: H3Stream, context: TaskContext[Int]) -> Int:
    var address = native.reference.pointer[].service.value()[].application
    var options = Pointer[Local[A], MutUntrackedOrigin](
        unsafe_from_address=address
    )[].options
    var handle = Pointer[Local[A], MutUntrackedOrigin](
        unsafe_from_address=address
    )[].controls.acquire(context, options, perf_counter_ns())
    handle.p[].h3 = native
    if not bind_h3_head(handle):
        native.reference.pointer[].codec.reset(
            native.reference.pointer[].codec.slots[native.slot].id,
            H3_MESSAGE_ERROR,
        )
        native.reference.pointer[].signal.notify()
        native.reference.pointer[].codec.slots[
            native.slot
        ].request.method.clear()
        native.reference.pointer[].codec.slots[native.slot].request.path.clear()
        native.reference.pointer[].codec.slots[
            native.slot
        ].request.fields.clear()
        native.reference.pointer[].codec.slots[
            native.slot
        ].request.regular_start = 0
        completed[A](address, handle, ERR_CLOSED)
        handle.p[].active = False
        _ = handle^
        return ERR_CLOSED
    return __await dispatch[A](
        address, handle, resolve[A](address, Request(handle))
    )
