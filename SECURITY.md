# Security Policy

## Supported Versions

Security fixes are applied to the `main` branch and published in rolling releases of `Folio.dmg` and `folio-markdown-outline`.

| Version / Channel | Supported |
| :--- | :--- |
| `main` / latest rolling release | Yes |
| Older snapshots | No (please update to latest) |

## Reporting a Vulnerability

Please **do not** open a public GitHub issue for security vulnerabilities.

Instead, report vulnerabilities privately through **GitHub Security Advisories** (`Security → Advisories → Report a vulnerability` on [`lukeredmore/folio`](https://github.com/lukeredmore/folio/security/advisories/new)).

When reporting, please include:

- A clear description of the vulnerability and affected component (macOS app, remote SSH sync, media/curl loader, HTML block webview, Rust `folio_engine`, Zed WASI extension, or CI/build scripts).
- Steps to reproduce or a minimal proof-of-concept.
- Potential impact (e.g., path traversal, credential leak, arbitrary file read, command injection).

We aim to acknowledge reports within 72 hours and coordinate a fix before public disclosure.
