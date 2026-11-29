"""Whose certificate a client takes for a name: `verify_chain`."""

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.tls.crypto import PublicKey, certificate_chain_der
from mojo_http.tls.x509 import TrustStore, verify_chain

comptime D = "tests/tls/data/"


def read_text(name: StringSpan) raises -> String:
    with open(String(D, name), "r") as f:
        return f.read()


def refusal(cert: StringSpan, host: StringSpan, check_name: Bool = True, ip: List[UInt8] = List[UInt8]()) raises -> String:
    """Why the certificate in `cert` (self-signed, and trusted as its own
    root) isn't taken for `host` or `ip`; "" if it is."""
    var trust = TrustStore(String(D, cert))
    var chain = certificate_chain_der(read_text(cert))
    var out = verify_chain(trust.store, chain, String(host), ip, check_name)
    _ = trust^  # alive until here: `verify_chain` was given its store's address
    if out[0] == 0:
        return out[1]
    _ = PublicKey(owned_pkey=out[0])  # frees it
    return String()


def test_its_name_is_taken() raises:
    assert_equal(refusal("test_ecdsa_cert.pem", "example.test"), "")
    assert_equal(refusal("localhost_cert.pem", "localhost"), "")


def test_another_name_is_refused() raises:
    assert_true("mismatch" in refusal("test_ecdsa_cert.pem", "other.test"))
    assert_true("mismatch" in refusal("test_ecdsa_cert.pem", "example.test.other"))
    assert_true("mismatch" in refusal("test_ecdsa_cert.pem", "xample.test"))
    assert_true("mismatch" in refusal("localhost_cert.pem", "example.test"))


def test_no_name_is_refused() raises:
    # The library underneath takes an empty name as "check no name".
    assert_equal(refusal("test_ecdsa_cert.pem", ""), "can't check the certificate for that name")
    assert_equal(refusal("localhost_cert.pem", ""), "can't check the certificate for that name")


def test_a_name_with_a_zero_byte_is_refused() raises:
    var name = String("example.test")
    name += chr(0)
    name += ".other.test"
    assert_true(refusal("test_ecdsa_cert.pem", name).byte_length() > 0)


def test_any_name_when_none_is_to_be_checked() raises:
    # (`sslmode=verify-ca`: the chain, by request not the name.)
    assert_equal(refusal("test_ecdsa_cert.pem", "other.test", check_name=False), "")
    assert_equal(refusal("test_ecdsa_cert.pem", "", check_name=False), "")


def test_an_address_is_matched_as_an_address() raises:
    var home: List[UInt8] = [127, 0, 0, 1]
    var other: List[UInt8] = [127, 0, 0, 2]
    assert_equal(refusal("localhost_cert.pem", "127.0.0.1", ip=home), "")
    assert_true(refusal("localhost_cert.pem", "127.0.0.2", ip=other).byte_length() > 0)
    # A certificate with names only is for no address.
    assert_true(refusal("test_ecdsa_cert.pem", "127.0.0.1", ip=home).byte_length() > 0)


def test_the_common_name_names_nothing() raises:
    # Names come from subjectAltName (RFC 9110 4.3.4, RFC 9525): this
    # certificate has none, and "cnonly.example.test" as its common name.
    assert_true("mismatch" in refusal("cn_only_cert.pem", "cnonly.example.test"))
    assert_equal(refusal("cn_only_cert.pem", "cnonly.example.test", check_name=False), "")


def test_a_wildcard_stands_for_one_label_that_is_there() raises:
    assert_equal(refusal("wildcard_cert.pem", "a.wild.example.test"), "")
    assert_true("mismatch" in refusal("wildcard_cert.pem", "wild.example.test"))
    assert_true("mismatch" in refusal("wildcard_cert.pem", "a.b.wild.example.test"))
    # Not for a label that isn't: a name that begins with a dot is no host.
    assert_true(refusal("wildcard_cert.pem", ".wild.example.test").byte_length() > 0)
    assert_true(refusal("test_ecdsa_cert.pem", ".test").byte_length() > 0)
    assert_true(refusal("test_ecdsa_cert.pem", ".example.test").byte_length() > 0)


def test_an_address_is_never_matched_as_a_name() raises:
    # This certificate has the text "192.0.2.7" as a DNS name. Asked about
    # that address, with its bytes or (a caller that didn't work them out)
    # without, only an address in the certificate would do.
    var bytes: List[UInt8] = [192, 0, 2, 7]
    assert_true(refusal("address_as_name_cert.pem", "192.0.2.7", ip=bytes).byte_length() > 0)
    assert_true(refusal("address_as_name_cert.pem", "192.0.2.7").byte_length() > 0)
    # And an address in the certificate does, either way.
    assert_equal(refusal("localhost_cert.pem", "127.0.0.1"), "")
    assert_true(refusal("localhost_cert.pem", "127.0.0.2").byte_length() > 0)
    assert_true(refusal("localhost_cert.pem", "::1").byte_length() > 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
