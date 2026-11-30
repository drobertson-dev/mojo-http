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
- `localhost_key.pem`, `localhost_cert.pem` (P-256): self-signed for
  `localhost` and 127.0.0.1, the server the outbound client reaches in
  scripts/mtls-check.sh:
  `openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 36500 -subj "/O=mojo-http tests/CN=localhost" -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" -addext "extendedKeyUsage=serverAuth" -keyout localhost_key.pem -out localhost_cert.pem`.
- `cn_only_cert.pem` (P-256; its key was not kept): self-signed with
  `CN=cnonly.example.test` and no subjectAltName, which names no host
  (tests/tls/test_names.mojo). Made with OpenSSL 3.6.5 on 2026-11-28:
  `openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 36500 -subj "/O=mojo-http tests/CN=cnonly.example.test" -addext "extendedKeyUsage=serverAuth" -keyout /dev/null -out cn_only_cert.pem`
- `wildcard_cert.pem` and `address_as_name_cert.pem` (P-256; keys not
  kept), made the same way and day: the first with
  `subjectAltName=DNS:*.wild.example.test`, the second with
  `subjectAltName=DNS:192.0.2.7`, an address written as a name, which is
  for no address (tests/tls/test_names.mojo).
- `numbers_as_names_cert.pem` (P-256; its key was not kept): self-signed
  for `numbers.example.test`, with `*.2.1` and `127.1` as DNS names
  beside it: text that a host the resolver reads as an address
  (`192.2.1`, `127.1`) would match as a name
  (tests/tls/test_names.mojo). Made with OpenSSL 3.6.5 on 2026-11-29:
  `openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 36500 -subj "/O=mojo-http tests/CN=numbers.example.test" -addext "subjectAltName=DNS:numbers.example.test,DNS:*.2.1,DNS:127.1" -addext "extendedKeyUsage=serverAuth" -keyout /dev/null -out numbers_as_names_cert.pem`
- `cn_and_address_cert.pem` (P-256; its key was not kept): self-signed
  with `CN=cnip.example.test` and a subjectAltName that holds an address
  and no name, so it is for that address and for no name
  (tests/tls/test_names.mojo). Made with OpenSSL 3.6.5 on 2026-11-29:
  `openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 36500 -subj "/O=mojo-http tests/CN=cnip.example.test" -addext "subjectAltName=IP:192.0.2.9" -addext "extendedKeyUsage=serverAuth" -keyout /dev/null -out cn_and_address_cert.pem`

## Client certificates (mutual TLS)

Made with OpenSSL 3.6.4 on 2026-11-05 (tests/tls/test_mtls.mojo,
scripts/mtls-check.sh). Test keys only, as above.

| Files | What |
|---|---|
| `client_ca_cert.pem`, `client_ca_key.pem` | the client roots: "CN=client_ca test root,O=mojo-http tests", P-256 |
| `client_cert.pem`, `client_key.pem` | alice, from it: P-256, clientAuth, SANs `DNS:alice.example.test`, `email:alice@example.test`, `URI:spiffe://example.test/alice` |
| `client_rsa_*` | bob, from it: RSA-2048 (RSA-PSS signatures) |
| `client_p384_*` | carol, from it: P-384 |
| `client_expired_*` | erin, from it: valid for one day in 2020 |
| `client_server_only_*` | dave, from it: serverAuth only (the wrong purpose) |
| `other_ca_*`, `other_client_*` | a second, unrelated root, and mallory from it |
| `client_chain_*` | frank, from an intermediate under the client CA (below) |

Run in this directory:

```sh
DAYS=36500
TMP=$(mktemp -d)
for CA in client_ca other_ca; do
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days $DAYS \
        -subj "/O=mojo-http tests/CN=${CA} test root" \
        -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
        -keyout "${CA}_key.pem" -out "${CA}_cert.pem"
done
leaf() { # name ca key-args subject extension-lines...; VALIDITY overrides -days
    name=$1 ca=$2 newkey=$3 subj=$4
    shift 4
    openssl req -new -newkey $newkey -nodes -subj "$subj" -keyout "${name}_key.pem" -out "$TMP/$name.csr"
    printf '%s\n' "$@" >"$TMP/ext.cnf"
    openssl x509 -req -in "$TMP/$name.csr" -CA "${ca}_cert.pem" -CAkey "${ca}_key.pem" -CAcreateserial \
        -extfile "$TMP/ext.cnf" ${VALIDITY:--days $DAYS} -out "${name}_cert.pem"
}
CLIENT="basicConstraints=CA:FALSE
keyUsage=critical,digitalSignature
extendedKeyUsage=clientAuth"
leaf client client_ca "ec -pkeyopt ec_paramgen_curve:P-256" "/O=mojo-http tests/CN=alice" \
    "$CLIENT" "subjectAltName=DNS:alice.example.test,email:alice@example.test,URI:spiffe://example.test/alice"
leaf client_rsa client_ca "rsa:2048" "/O=mojo-http tests/CN=bob" \
    "$CLIENT" "subjectAltName=DNS:bob.example.test,email:bob@example.test"
leaf client_p384 client_ca "ec -pkeyopt ec_paramgen_curve:P-384" "/O=mojo-http tests/CN=carol" "$CLIENT"
leaf other_client other_ca "ec -pkeyopt ec_paramgen_curve:P-256" "/O=mojo-http tests/CN=mallory" "$CLIENT"
leaf client_server_only client_ca "ec -pkeyopt ec_paramgen_curve:P-256" "/O=mojo-http tests/CN=dave" \
    "basicConstraints=CA:FALSE" "keyUsage=critical,digitalSignature" "extendedKeyUsage=serverAuth"
VALIDITY="-not_before 20200101000000Z -not_after 20200102000000Z" \
    leaf client_expired client_ca "ec -pkeyopt ec_paramgen_curve:P-256" "/O=mojo-http tests/CN=erin" "$CLIENT"
rm -rf "$TMP" ./*.srl
```

Regenerating changes alice's fingerprint, which tests/tls/test_mtls.mojo
names (`ALICE_SHA256`, from `openssl x509 -noout -fingerprint -sha256`)
along with her DER's length.

And a chain through an intermediate (frank's `client_chain_cert.pem` holds
his certificate, then the intermediate's; `client_chain_leaf_cert.pem`
his alone):

```sh
openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/O=mojo-http tests/CN=client intermediate" \
    -keyout "$TMP/ica_key.pem" -out "$TMP/ica.csr"
printf '%s\n' "basicConstraints=critical,CA:TRUE,pathlen:0" "keyUsage=critical,keyCertSign,cRLSign" >"$TMP/ica.cnf"
openssl x509 -req -in "$TMP/ica.csr" -CA client_ca_cert.pem -CAkey client_ca_key.pem -CAcreateserial \
    -extfile "$TMP/ica.cnf" -days $DAYS -out "$TMP/ica_cert.pem"
openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/O=mojo-http tests/CN=frank" \
    -keyout client_chain_key.pem -out "$TMP/frank.csr"
printf '%s\n' "basicConstraints=CA:FALSE" "keyUsage=critical,digitalSignature" "extendedKeyUsage=clientAuth" >"$TMP/leaf.cnf"
openssl x509 -req -in "$TMP/frank.csr" -CA "$TMP/ica_cert.pem" -CAkey "$TMP/ica_key.pem" -CAcreateserial \
    -extfile "$TMP/leaf.cnf" -days $DAYS -out "$TMP/frank_cert.pem"
cat "$TMP/frank_cert.pem" "$TMP/ica_cert.pem" >client_chain_cert.pem
cp "$TMP/frank_cert.pem" client_chain_leaf_cert.pem
```
