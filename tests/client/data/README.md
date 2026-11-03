# Outbound client test data

- `ca.pem`: a test CA (P-256, "mojo-http test CA"), valid to 2126. Its key
  was thrown away once it had signed the certificate below.
- `server_cert.pem`, `server_key.pem`: a P-256 server certificate it
  issued, for `localhost`, `127.0.0.1` and `::1` (server authentication
  only), and its key (PKCS#8). Made with `openssl ecparam`, `openssl req`
  and `openssl x509 -req` on 2026-11-02.

**Test keys only, published here; never use them for anything real.**
tests/client/test_client.mojo serves HTTPS with them and checks the
client's handshake, verification and pooling against that server.
