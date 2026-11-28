"""Record Pydantic's answers for times and timedeltas into
tests/api/time_vectors.json, which tests/api/test_types.mojo checks
mojo_http.api's parsers against (as datetime_vectors.py does for dates,
datetimes and UUIDs).

    uv run --no-project --with fastapi==0.162.0 python -I tests/api/time_vectors.py

Each vector: its kind (time, timedelta), the mode ("text", as a query
parameter is read, or "json", a JSON value as FastAPI hands it to Pydantic:
json.loads, then validation), the input, and Pydantic's answer: the value as
it writes it, or the error's type, message and context (or "crash", where
Pydantic raises something that isn't a validation error)."""

import json
import sys
from datetime import time, timedelta

import pydantic
from pydantic import TypeAdapter, ValidationError

TIMES = [
    "00:00", "09:30", "23:59", "12:00:00", "23:59:59", "00:00:00.000000", "12:00:01.5", "12:00:01.123456", "12:00:01.1234567",
    "12:00:01.123456789", "12:00:01.1234567891", "12:00:01,5", "12:00:01.", "12:00:01.x", "12:00:01.000001", "12:00:01.0000001",
    "09:30Z", "09:30z", "09:30:15Z", "09:30:15+02:00", "09:30:15-0530", "09:30:15+0000", "09:30:15-00:00", "09:30+01", "09:30+01:0",
    "09:30:15+23:59", "09:30:15+24:00", "09:30:15+05:60", "09:30:15+x", "09:30:15+0", "09:30:15−05:00", "09:30:15 Z", "09:30:15Z ",
    "09:30:15Zx", "09:30:15+05:00:00", "09:30:15.5+02:00", "09:30:15.5Z",
    "24:00", "24:00:00", "25:00", "23:60", "23:59:60", "9:30", "09:3", "0930", "093000", "09-30", "09:30:", "09:30:1", "09:30:1x",
    "09:30x", "09:x0", "0x:30", "x9:30", "09:30:15x", " 09:30", "09:30 ", "", "noon", "T09:30", "09", "0", "1", "+1", "-1",
    "3600", "86399", "86400", "86401", "3600.5", "1e3", "１２:００", "12:00:00.000000001", "00:00:00Z", "00:00:00+00:00",
    "12:34:56.789", "12:34:56.7890", "01:02:03.000004",
    "23:59:59.9999999", "00:00:00.0000005", "09:30+0100", "09:30-01:00", "09:30:15+01:0x", "09:30:15+2:00", "09:30:15+002:00",
    "09:30:15.123+01:00x", "09:30:15,123Z", "09:30:15.Z", "T", "::", "00:00:60", "00:60:00", "24:00:00.000", "09:30:15z",
]
DELTAS = [
    # ISO 8601
    "PT0S", "PT1S", "PT1M", "PT1H", "P1D", "P1W", "P1M", "P1Y", "P1Y2M3W4DT5H6M7S", "P1DT2H", "P1DT2H3M4S", "PT1H30M", "PT90M",
    "PT3600S", "PT1.5S", "PT0.000001S", "PT0.0000001S", "PT1.123456789S", "PT1,5S", "PT1.5H", "PT1.5M", "P1.5D", "P0.5W", "P1.5Y",
    "-PT5M", "+PT5M", "-P1D", "-P1DT2H", "P-1D", "PT-5M", "P", "PT", "P1", "PT1", "P1S", "PT1D", "P1H", "T1H", "1H", "p1d",
    "pt1h", "P1DT", "P1D1H", "PT1H1D", "PT1S1M", "PT1M1H", "P1W1D", "P1D1W", "P1M1Y", "P 1D", "P1D ", " P1D", "P1Dx", "PxD",
    "P1.D", "P.5D", "PT.5S", "PT5.S", "PT1H2", "P999999999D", "P1000000000D", "P99999999999999999999D", "PT86400S", "PT86399S",
    "PT59M60S", "P0D", "P0Y0M0DT0H0M0S", "PT0.5S", "-PT0.5S", "PT100H", "PT1000000S", "P1M1D", "P1Y1D",
    # days and a clock
    "1 day, 2:03:04", "2 days, 2:03:04", "1 day 2:03:04", "1 days 2:03:04", "3 d 02:03:04", "3d 02:03:04", "3 days", "1 day",
    "1 d", "1d", "0 days, 0:00:00", "-1 day, 23:59:59", "-1 day, 2:03:04", "- 1 day", "+1 day, 2:03:04", "1 day,2:03:04",
    "1 day,  2:03:04", "1 Day, 2:03:04", "1 DAYS", "1 dayz", "1 day, ", "1 day, 2", "1 day, 2:03", "1 day, 2:03:04.5",
    "1 day, 2:03:04.123456", "1 day, 2:03:04.1234567", "1 day, 25:00:00", "1 day, 2:60:00", "1 day, 2:03:60", "1 week",
    "02:03:04", "2:03:04", "2:03", "02:03", "0:00:01", "00:00:00", "23:59:59", "24:00:00", "100:00:00", "2:3:4", "02:03:04.5",
    "02:03:04.123456", "02:03:04.1234567", "-02:03:04", "+02:03:04", "02:03:04Z", "02:03:04+01:00", "02:60:00", "02:03:60",
    "x", "soon", "", " ", "1", "0", "-1", "+1", "1.5", "3600", "90", "1e3", "１", "1 2:03:04", "1 02:03:04", "1, 2:03:04",
    "1 day 1 day", "1 day, 2:03:04 x", "12", "12:", ":12", "1:2:3:4", "999999999 days", "1000000000 days",
    "999999999 days, 23:59:59.999999", "-999999999 days", "-1000000000 days",
    # the edges of the ISO form
    "-P", "+P", "-PT", "+PT", "PT1HT1M", "PTT1H", "P1DT1HT", "P1.5DT1H", "PT1.5H30M", "P1.5Y2D", "PT1.5S1M", "P4294967295D",
    "P4294967296D", "P5000000000D", "PT4294967295S", "PT4294967296S", "PT99999999999S", "PT999999999999999999999S",
    "P999999999DT23H59M59S", "P999999999DT24H", "P999999999DT86400S", "PT86399999913600S", "P1Y1M1W1D", "PT1H1H", "P1D1D",
    "P00000001D", "PT0.9999999S", "PT0.9999995S", "PT59.9999999S", "P0.0000001D", "P1,5D", "P1.5.5D", "PT1..5S", "P1D2",
    "P1DT1", "P1DTS", "PTS", "PDT1S", "P1T1S", "PT1.5", "P+1D", "P1DT-1S", "PT1h", "P1d", "PT1m", "P1w", "P1y", "Pt1H",
    "PT0.1234565S", "PT0.1234564S", "PT0.5M", "PT0.1H", "P0.1D", "P0.001W", "PT1193046H", "PT1193047H", "PT71582788M",
    "PT71582789M", "P11930464W", "P142857143W", "P142857142W", "P2739726Y", "P2739727Y", "P33333333M", "P33333334M",
    # the edges of the days and clock forms
    "1 day, 24:00:00", "1 day, 23:59:59", "0 days, 25:00:00", "1 day, 100:00:00", "25:00:00", "2399999999:00:00",
    "2400000000:00:00", "2400000001:00:00", "99999999999:00:00", "36000", "123456", "12345:", "12:3", "12:34x", "12:34:",
    "12:34:5", "12:34:56.", "12:34:56,5", "12:34:56.x", "12:34:56 ", "0:00", "00:00", "0:00:00", "000:00:00", "d", "1dd",
    "1 d d", "1d2:03:04", "1d,2:03:04", "1 day , 2:03:04", "1  day", "1 days,", "1 dAy", "1 da", "1 das", "1 d 2:03",
    "1 d 02:03", "1 d 02:03:04.5", "1.5 days", "1,5 days", "-1 day", "+1 d", "--1 day", "4294967295 days", "4294967296 days",
    "999999999999 days", "1 day, -2:03:04", "1 day, +2:03:04", "-1 day, -2:03:04", "5 days, 0:00", "day", "days", " 1 day",
    "1 day ", "1 day  ", "1 day, 0:00:00.0000001", "0:00:00.0000005", "0:00:00.0000015", "00:00:00.9999999", "1:00:00:00",
    "00:00:00:", "1 day, 02:03", "1 day, 2:03:04.", "1 day, 2:03:04,5", "999999999 days, 24:00:00", "12:34:56.1234567890123",
    "1234567", "12345", "1234:", "abcde", "ab:cd", "1d ", "1d,", "1d, ", "1 d,", "d1", "1D", "1 DAY, 2:03:04", "1 Days",
    "1 dayS", "1 dAyS, 2:03:04", "0d", "00 days", "007 days", "1 day,\t2:03:04", "1\tday",
]
NUMBERS = [
    "0", "1", "-1", "59", "60", "3600", "3661", "86399", "86400", "86401", "-86400", "1.5", "0.5", "-0.5", "0.000001",
    "0.0000001", "0.0000005", "0.0000015", "1e3", "1e10", "1e20", "-1e20", "86399.9999996", "86399.999999", "1700000000",
    "86400000000000", "1.7976931348623157e308", "-9223372036854775808", "9223372036854775807", "9223372036854775808",
    "999999999", "86399999913600", "86399999913601",
    "86399999913600.5", "-86399999913600", "-86399999913601", "86399999999999", "86400000000000.0", "-0", "-0.0", "0.0",
    "1.0", "86399.5", "86399.9999994", "86399.9999995", "0.9999995", "0.9999994", "2.5e-7", "1e-20", "-1e-20", "-0.0000004",
    "-0.0000005", "1.9999995", "123456.7890125", "123456.7890124", "8.64e13", "8.6399999913600e13",
]
OTHERS = ["true", "false", "null", "[]", "{}", '"09:30"', '"PT1H"', '""']


def answer(tp, value, mode):
    ta = TypeAdapter(tp)
    try:
        # A JSON value as FastAPI hands it over: json.loads, then validation
        # (Pydantic's own validate_json reads some numbers otherwise).
        v = ta.validate_python(json.loads(value) if mode == "json" else value)
        return {"ok": json.loads(ta.dump_json(v))}
    except ValidationError as e:
        x = e.errors(include_url=False)[0]
        out = {"type": x["type"], "msg": x["msg"]}
        if "ctx" in x and "error" in x["ctx"]:
            out["ctx"] = str(x["ctx"]["error"])
        return out
    except OverflowError as e:
        # Pydantic lets Python's own error through for a few numbers at the
        # edge of timedelta's range (a 500 from FastAPI). Recorded as such:
        # this layer answers those with an error of its own.
        return {"type": "crash", "msg": str(e)}


vectors = []
for tp, name, texts in ((time, "time", TIMES), (timedelta, "timedelta", DELTAS)):
    for t in texts:
        vectors.append({"kind": name, "mode": "text", "input": t, **answer(tp, t, "text")})
    for n in NUMBERS + OTHERS:
        vectors.append({"kind": name, "mode": "json", "input": n, **answer(tp, n, "json")})

with open(__file__.rsplit("/", 1)[0] + "/time_vectors.json", "w") as f:
    json.dump({"pydantic": pydantic.VERSION, "vectors": vectors}, f, indent=0, ensure_ascii=False)
    f.write("\n")
print(f"{len(vectors)} vectors from Pydantic {pydantic.VERSION}", file=sys.stderr)
