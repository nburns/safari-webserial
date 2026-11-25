# ADR 0002: Secure contexts only by default, explicit per-origin exceptions

Status: accepted (2026-11-24); amended by ADR 0015, which removes the per-origin exception: plain-HTTP origins get `navigator.serial`, their chooser warns, and the grant is the only consent

## Context

The Web Serial spec marks the API `[SecureContext]`: `navigator.serial` does not exist on plain-HTTP pages in Chrome. But a major use case — the ESPHome dashboard inside Home Assistant — is commonly served over plain HTTP on the LAN (`http://homeassistant.local:8123`). Since we control polyfill injection, we could expose the API anywhere.

## Decision

The polyfill is exposed only in secure contexts by default, matching the spec. The management app can grant an explicit per-origin insecure-context exception (off by default, with a clear warning). Exceptions are stored alongside grants and revocable in the same UI.

## Consequences

- Safari with this extension is never laxer than the spec without a deliberate, user-visible choice.
- Plain-HTTP LAN Home Assistant works after one explicit toggle.
- The grant store schema must record the exception flag per origin; the test matrix covers both paths.
