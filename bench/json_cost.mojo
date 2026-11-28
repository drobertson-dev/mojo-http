"""Instructions to write one JSON response: fifty items shaped like HttpArena's
(integers, short strings, a Bool, a list of tags, a nested model, a field
flattened in), about 9 KB.

    mojo build -I . bench/json_cost.mojo -o build/json_cost
    /usr/bin/time -l build/json_cost 100000   # macOS: "instructions retired"
    perf stat -e instructions:u build/json_cost 100000

The argument is how many times to write it; the difference from 0, over the
count, is the cost of one response (bench/README.md, "JSON: plain fields
written in place")."""

from std.sys import argv

from mojo_http.api.json import Flatten, encode_bytes
from mojo_http.http.buffer import ByteBuf


@fieldwise_init
struct Rating(Copyable, Movable):
    var score: Int
    var count: Int


@fieldwise_init
struct Item(Copyable, Movable):
    var id: Int
    var name: String
    var category: String
    var price: Int
    var quantity: Int
    var active: Bool
    var tags: List[String]
    var rating: Rating


@fieldwise_init
struct Priced(Copyable, Movable):
    var item: Flatten[Item]
    var total: Int


@fieldwise_init
struct Items(Copyable, Movable):
    var items: List[Priced]
    var count: Int


def main() raises:
    var args = argv()
    var rounds = Int(String(args[1])) if len(args) > 1 else 0
    var names: List[String] = ["Alpha Widget", "Pro Valve", "Core Relay", "Mega Sensor Unit", "Nano Hub", "Ultra Bracket Assembly"]
    var categories: List[String] = ["electronics", "tools", "garden", "home", "toys"]
    var tags: List[String] = ["sale", "heavy-duty", "popular", "fast", "new", "wireless", "eco"]
    var data = List[Item]()
    for i in range(50):
        var t = List[String]()
        for k in range(3 + (i & 1)):
            t.append(tags[(i + 2 * k) % len(tags)].copy())
        data.append(
            Item(i + 1, names[i % len(names)].copy(), categories[i % len(categories)].copy(), 100 + 37 * i, 5 + 9 * (i % 11), (i % 3) != 0, t^, Rating(10 + i, 50 + 23 * i))
        )
    var out = ByteBuf(16384)
    var written = 0
    for r in range(rounds):
        var items = List[Priced](capacity=50)
        for i in range(50):
            items.append(Priced(Flatten(data[i]), data[i].price * data[i].quantity * (1 + (r & 1))))
        var v = Items(items^, 50)
        out.clear()
        encode_bytes(v, out)
        written += out.readable()
    print(written)
    _ = data^  # alive until here: each `Flatten` holds an address into it
