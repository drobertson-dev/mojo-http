"""Instructions to parse one HTTP/1.1 request head.

    mojo build -I . bench/parse_cost.mojo -o build/parse_cost
    /usr/bin/time -l build/parse_cost 2     # macOS: "instructions retired"
    perf stat -e instructions:u build/parse_cost 2

The argument picks the request (0 to 3 below; -1 parses nothing, for the
program's own cost). Each is parsed three million times: the difference from
-1, over three million, is the cost of one parse (bench/README.md, "HTTP/1.1:
the request parser")."""

from std.sys import argv

from mojo_http.http.parser import RequestHead, parse_head

comptime ROUNDS = 3_000_000


def main() raises:
    var requests: List[String] = [
        "GET /baseline11?a=1&b=2 HTTP/1.1\r\nHost: localhost:8080\r\n\r\n",
        "POST /baseline11?a=1&b=2 HTTP/1.1\r\nHost: localhost:8080\r\nContent-Type: text/plain\r\nContent-Length: 2\r\n\r\n",
        "GET /pipeline HTTP/1.1\r\nHost: localhost:8080\r\n\r\n",
        "GET /json/50?m=7 HTTP/1.1\r\nHost: localhost:8080\r\nAccept-Encoding: gzip, br\r\nUser-Agent: gcannon\r\nAccept: */*\r\nConnection: keep-alive\r\n\r\n",
    ]
    var args = argv()
    var which = Int(String(args[1])) if len(args) > 1 else 0
    var head = RequestHead()
    var parsed = 0
    if which >= 0 and which < len(requests):
        var p = Int(requests[which].unsafe_ptr())
        var n = requests[which].byte_length()
        for _ in range(ROUNDS):
            parsed += parse_head(p, n, head)
    print(parsed)
    _ = requests^  # alive until here: the parser was given addresses into it
