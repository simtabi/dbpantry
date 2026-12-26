# Security policy

Where this file is silent, the [Simtabi security policy](https://github.com/simtabi/.github/blob/HEAD/SECURITY.md) applies.

## Reporting a vulnerability

Do not open a public issue for a vulnerability. Report it privately, through
GitHub private vulnerability reporting at
<https://github.com/simtabi/dbpantry/security/advisories/new>. The
report stays attached to the repository, with a draft advisory and a CVE request
path. If you do not use GitHub, email **security@simtabi.com** instead.

Include the affected image or script, the version or digest, reproduction
steps, and the impact you observed. We aim to acknowledge within three working
days and to ship a fix or a documented mitigation before any public
disclosure.

## Supported versions

The most recent minor release of dbpantry is supported. Engine versions follow
[Supported versions](docs/guides/versions.md): the newest supported line of each
engine and the one before it. Removing one is a major release, announced in
`CHANGELOG.md`.

## Verifying what you run

Container images are no longer published; `make build` builds them from
digest-pinned bases, and CI scans every one before a release. Each release's
files carry a build-provenance attestation:

```bash
gh attestation verify dbpantry_X.Y.Z_source.tar.gz --repo simtabi/dbpantry \
  --signer-workflow simtabi/.github/.github/workflows/go-release.yml
```

Images are pinned by digest throughout this repository. If a digest in
`.env.example` or a compose file does not match what you pulled, treat that as
a security issue and report it.

## Security posture

- No database port is published by default; apps join the internal network by service
  name. The browser UIs bind to 127.0.0.1 only.
- Secrets are passed only via the `_FILE` convention or Docker secrets, never as
  plain environment values, and never baked into an image layer.
- `make check-env` refuses to start the stack with sentinel or placeholder
  passwords.
- Containers run with `cap_drop: ALL`, `no-new-privileges`, and resource limits.
- Database TLS uses a toolkit-internal CA created by `make certs`; the prod
  profile enforces TLS and refuses plaintext transport.

Reports of misconfiguration in these defaults are in scope and welcome.
