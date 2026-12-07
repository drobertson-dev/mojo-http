# Security

mojo-http contains its own implementations of HTTP/1.1, HTTP/2, WebSockets
and the TLS 1.3 protocol (cryptographic primitives come from AWS-LC).
Before 0.0.6 it went through a security audit by Anthropic's Claude Mythos
model (below); no security firm has audited it. On a network you don't
control, [deploy it](docs/DEPLOYING.md) behind a mature reverse proxy.

## What has been checked

The checks behind the code:
- a security audit and adversarial review of the whole project, with the
  compiler and standard library it is built with, by Anthropic's Claude
  Mythos model in an isolated environment under Anthropic's Cyber
  Verification Program (28 November to 1 December 2026): its findings
  were fixed with tests, and later rounds checked the findings and their
  fixes again;
- protocol conformance suites:
  - h2spec for HTTP/2;
  - tlsfuzzer and BoringSSL's BoGo runner for TLS 1.3;
  - this repository's raw-frame WebSocket checks;
  - independent TLS clients (`pixi run tls-interop`).
- the test suite under AddressSanitizer (`pixi run sanitize`), on Linux;
- long mixed-traffic soaks with memory and descriptor sampling
  (`pixi run soak`);
- fuzzers of the parsers and codecs, run by hand, not continuously
  (`pixi run fuzz`, `proto-fuzz`, `net-fuzz`; tests/fuzz/README.md says
  what each covers and against which reference).
[Protocols](docs/PROTOCOLS.md) lists the implemented profiles, limits and
omissions.

## Reporting a vulnerability

Please report a security problem privately, through GitHub's private
vulnerability reporting for this repository (the Security tab, "Report a
vulnerability"), not in a public issue. Include the commit, the platform, and
a reproducer if you have one.
