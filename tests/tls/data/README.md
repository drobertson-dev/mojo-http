# TLS test data

- `clienthello_openssl.hex`: the ClientHello handshake message (type, length
  and body, without the record header) sent by `openssl s_client` from
  OpenSSL 3.6.4 (the pixi environment's), run as
  `openssl s_client -connect 127.0.0.1:PORT -servername example.test -alpn h2,http/1.1 -tls1_3`
  against a local listener that saved the first record (2026-10-26).
- `clienthello_bssl.hex`: the same from AWS-LC 5.12.0's `aws-lc-bssl client
  -connect 127.0.0.1:PORT -server-name example.test -alpn-protos h2,http/1.1`.

Both offer X25519MLKEM768 and X25519 key shares, ALPN `h2` and `http/1.1`
and SNI `example.test`; their random values and key shares are one-off.
- `clienthello_openssl_psk.hex`: OpenSSL 3.6.4 resuming (`-sess_in`) a
  session from `examples/hello_server.mojo` (ECDSA certificate), as printed
  by `-msg`: one identity (the server's 80-byte ticket) and one SHA-256
  binder. The session's resumption PSK, from `openssl sess_id -text`, is in
  tests/tls/test_resume.mojo; the binder was checked against it in Python.
- `test_ecdsa_key.pem`, `test_ecdsa_cert.pem` (P-256) and `test_rsa_key.pem`,
  `test_rsa_cert.pem` (RSA-2048): self-signed for `example.test`, made with
  `openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes ...`
  and `-newkey rsa:2048`. **Test keys only, published here; never use them
  for anything real.** `*_cert_der.hex` is each certificate's DER from
  `openssl x509 -outform DER`.
- `test_ecdsa_key_encrypted.pem`: `test_ecdsa_key.pem` encrypted with
  `openssl pkey -aes-256-cbc -passout pass:test`, to check that encrypted keys
  are refused rather than prompting for a password.
