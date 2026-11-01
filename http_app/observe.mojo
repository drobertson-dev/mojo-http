"""Optional native helpers for App.on_response; all state is worker-local."""
from mojo_http.http import Request, ResponseInfo


struct ResponseMetrics(ImplicitlyCopyable):
    var requests: Int
    var complete: Int
    var incomplete: Int
    var client_errors: Int
    var server_errors: Int
    var body_bytes: Int
    var duration_ns: Int

    def __init__(out self):
        self.requests = 0
        self.complete = 0
        self.incomplete = 0
        self.client_errors = 0
        self.server_errors = 0
        self.body_bytes = 0
        self.duration_ns = 0

    def record(mut self, info: ResponseInfo):
        self.requests += 1
        self.complete += Int(info.complete)
        self.incomplete += Int(not info.complete)
        self.client_errors += Int(400 <= info.status < 500)
        self.server_errors += Int(info.status >= 500)
        self.body_bytes += info.body_bytes
        self.duration_ns += info.duration_ns

    def text(self) -> String:
        """An unlabeled text snapshot for one worker; no hidden aggregation."""
        return String(
            "native_http_requests_total ",
            self.requests,
            "\n",
            "native_http_responses_complete_total ",
            self.complete,
            "\n",
            "native_http_responses_incomplete_total ",
            self.incomplete,
            "\n",
            "native_http_client_errors_total ",
            self.client_errors,
            "\n",
            "native_http_server_errors_total ",
            self.server_errors,
            "\n",
            "native_http_response_body_bytes_total ",
            self.body_bytes,
            "\n",
            "native_http_response_duration_nanoseconds_total ",
            self.duration_ns,
            "\n",
        )


def log_response(req: Request, info: ResponseInfo):
    """Opt-in synchronous stdout logging; use a custom hook for another sink.

    Includes method and URI path, omits query, headers and body. Validated
    method/path bytes contain no raw whitespace or control characters. Rejected
    heads have empty views. A slow stdout consumer can block this worker.
    """
    print(
        String(
            req.method(),
            " ",
            req.path(),
            " ",
            info.status,
            " ",
            info.body_bytes,
            " ",
            info.duration_ns,
            " ",
            "complete" if info.complete else "incomplete",
        ),
        flush=True,
    )
