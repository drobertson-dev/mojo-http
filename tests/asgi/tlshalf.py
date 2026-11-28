"""A TLS client connection that can half-close: it sends its close_notify
and goes on reading what the server sends. OpenSSL allows reads after its
own close_notify (TLS 1.3 half-close); Python's SSLSocket doesn't, so this
drives an SSLObject over memory BIOs on a plain socket.

    c = TlsHalf(host, port, context, "example.test")
    c.sendall(request)
    c.close_notify()          # the alert only; TCP stays open
    reader = c.makefile("rb") # readline() and read(), until the server's
                              # close_notify or FIN

A socket timeout (`settimeout`) raises from the reads, as with a socket.
"""

import io
import socket
import ssl


class TlsHalf:
    def __init__(self, host, port, context, server_hostname, timeout=10):
        self.sock = socket.create_connection((host, port), timeout=timeout)
        self.incoming = ssl.MemoryBIO()
        self.outgoing = ssl.MemoryBIO()
        self.tls = context.wrap_bio(self.incoming, self.outgoing, server_hostname=server_hostname)
        while True:
            try:
                self.tls.do_handshake()
                break
            except ssl.SSLWantReadError:
                self._flush()
                if not self._fill():
                    raise ConnectionError("the server closed during the TLS handshake")
        self._flush()

    def _flush(self):
        data = self.outgoing.read()
        if data:
            self.sock.sendall(data)

    def _fill(self):
        """Feed TLS what the socket has: False at the server's FIN."""
        data = self.sock.recv(65536)
        if data:
            self.incoming.write(data)
        else:
            self.incoming.write_eof()
        return bool(data)

    def settimeout(self, timeout):
        self.sock.settimeout(timeout)

    def sendall(self, data):
        view = memoryview(data)
        while view:
            view = view[self.tls.write(view):]
            self._flush()

    def close_notify(self):
        """Send the close_notify alert without waiting for the server's."""
        try:
            self.tls.unwrap()
        except ssl.SSLWantReadError:
            pass  # the server's alert hasn't come: it may still send data
        self._flush()

    def recv(self, n):
        """Up to `n` bytes of data; b"" once the server closed (its
        close_notify, or a FIN)."""
        while True:
            try:
                return self.tls.read(n)
            except ssl.SSLWantReadError:
                if not self._fill():
                    return b""
            except (ssl.SSLZeroReturnError, ssl.SSLEOFError):
                return b""

    def makefile(self, mode="rb"):
        return io.BufferedReader(_Reader(self))

    def close(self):
        self.sock.close()


class _Reader(io.RawIOBase):
    def __init__(self, conn):
        self.conn = conn

    def readable(self):
        return True

    def readinto(self, buffer):
        data = self.conn.recv(len(buffer))
        buffer[: len(data)] = data
        return len(data)
