"""Repeat both direct raising-root outcomes in a separate compilation unit."""

from tests.test_coroutines import test_errors


def main() raises:
    for _ in range(1_000):
        test_errors()
    print("PASS 1,000 raising-root success/error lifetime pairs")
