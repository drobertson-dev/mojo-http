# Forms' summarizer (examples/forms/README.md): a stand-in for a language
# model's API. It takes a form's answers and streams back a summary of
# them, a word at a time, as server-sent events.
#
#   forms_summarizer PORT
#
#   POST /v1/summarize              the answers (a JSON array) in; events out:
#                                   `event: token` a word, then `event: done`
#        ?delay_ms=20               between words
#        ?fail_after=K              break the connection off after K words
#        ?stall_after=K             say nothing more after K words
#   GET  /stats                     {"started":..,"finished":..,"stopped":..}:
#                                   stopped is a stream whose reader left

from std.ffi import _Global
from std.memory import dealloc, Layout, ThinAllocation
from std.memory.alloc import unsafe_alloc
from std.os import abort
from std.sys import argv

from mojo_http.http import Request, Response, Router, serve


def _no_counts() -> List[Int]:
    return List[Int](length=3, fill=0)


@no_inline
def counts() -> Pointer[List[Int], MutUntrackedOrigin]:
    try:
        return _Global["forms_summarizer.counts", _no_counts].get_or_create_ptr()
    except:
        abort("no counts")


def stats(req: Request, res: Response):
    var c = counts()
    res.header("Content-Type", "application/json")
    res.text(String('{"started":', c[][0], ',"finished":', c[][1], ',"stopped":', c[][2], "}"))


struct Summary(Movable):
    var words: List[String]
    var at: Int
    var delay_ms: Int
    var fail_after: Int
    var stall_after: Int

    def __init__(out self, answers: StringSpan, delay_ms: Int, fail_after: Int, stall_after: Int):
        # One answer set per submission: count them by their opening brackets.
        var n = 0
        var depth = 0
        for b in answers.as_bytes():
            if b == 0x5B:
                depth += 1
                if depth == 2:
                    n += 1
            elif b == 0x5D:
                depth -= 1
        self.words = List[String]()
        var text = String("This form has ", n, " submissions so far and its answers were read one by one to say so")
        for w in text.split(" "):
            self.words.append(String(w))
        self.at = 0
        self.delay_ms = delay_ms
        self.fail_after = fail_after
        self.stall_after = stall_after


comptime SummaryPtr = Pointer[Summary, MutUntrackedOrigin]

comptime GO_ON = 0
comptime FINISHED = 1
comptime BROKEN = 2
comptime STOPPED = 3


@no_inline
def begin(req: Request, res: Response) -> Int:
    var p = unsafe_alloc[Summary](1)
    p.unsafe_write(Summary(req.body(), req.query_int("delay_ms", 20), req.query_int("fail_after", -1), req.query_int("stall_after", -1)))
    res.header("Content-Type", "text/event-stream")
    res.header("Cache-Control", "no-cache")
    counts()[][0] += 1
    return Int(p)


@no_inline
def next_event(job: Int) -> String:
    """The next word's event; after the last, the one that says so."""
    var s = SummaryPtr(unsafe_from_address=job)
    var i = s[].at
    s[].at += 1
    if i < len(s[].words):
        return String("event: token\ndata: ", s[].words[i], "\n\n")
    return String('event: done\ndata: {"words":', len(s[].words), "}\n\n")


@no_inline
def pause(job: Int) -> Int:
    var s = SummaryPtr(unsafe_from_address=job)
    return 60000 if s[].at == s[].stall_after else s[].delay_ms


@no_inline
def after(job: Int, sent: Int, slept: Int, req: Request) -> Int:
    var s = SummaryPtr(unsafe_from_address=job)
    if sent != 0 or slept != 0 or req.context().cancelled():
        return STOPPED
    if s[].at == s[].fail_after:
        return BROKEN
    return FINISHED if s[].at > len(s[].words) else GO_ON


@no_inline
def end(job: Int, how: Int) -> Int:
    var s = SummaryPtr(unsafe_from_address=job)
    s.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=s).unsafe_with_layout(Layout[Summary].single()))
    if how == FINISHED:
        counts()[][1] += 1
    elif how == STOPPED:
        counts()[][2] += 1
    return 0 if how == FINISHED else 1  # (1: the server cuts the response short)


__async def summarize(req: Request, res: Response) -> Int:
    if __await req.read_body() != 0:
        return 1
    var job = begin(req, res)
    var how = GO_ON
    while how == GO_ON:
        var sent = __await res.send(next_event(job))
        var st = __await req.context().sleep_ms(pause(job))
        how = after(job, sent, st.code, req)
    return end(job, how)


def main() raises:
    var args = argv()
    if len(args) < 2:
        raise Error("usage: forms_summarizer PORT")
    var r = Router()
    r.post[summarize]("/v1/summarize")
    r.get("/stats", stats)
    serve(r^, "127.0.0.1", Int(String(args[1])), 1)
