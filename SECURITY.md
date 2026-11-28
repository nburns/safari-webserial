# Security policy

This project's whole purpose is to hand web pages access to serial hardware safely, so security reports matter.

## Reporting a vulnerability

Open a regular issue (https://github.com/nburns/safari-webserial/issues). Public reports are fine for this project;
there is no private disclosure channel.

Please include the version, macOS and Safari versions, and the smallest reproduction you can.

## Scope

The invariants in [AGENTS.md](AGENTS.md#hard-rules) are the security contract. A report is in scope if it breaks one:

- a page enumerates devices, or reaches a port it was never granted;
- an origin is taken from anything other than browser-asserted `sender` metadata;
- the native side acts on extension input without validating it as untrusted;
- the XPC listener accepts a peer whose code signature it has not checked;
- a plain-HTTP (or otherwise insecure) origin reaches a device without the warning chooser;
- any network code exists in the project.

Issues in Safari, WebKit or macOS themselves belong to Apple; report those to Apple, though a note here is welcome
if our code can harden against them.

## Supported versions

The latest release receives security fixes.
