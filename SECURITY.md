# Security

Please report a security problem privately, not in a public issue: open the
repository's **Security** tab and choose **Report a vulnerability**
(<https://github.com/ramsrib/abra/security/advisories/new>).

Say what you found, how to reproduce it, and which release of Abra you
installed (`brew info --cask abra` shows it). You'll get a reply there; a fix
ships in a new release, and the advisory is published once it is out.

Only the latest release is supported.

## Verifying a download

Releases are built, signed and notarized by this repository's release
workflow, and cannot be changed once published. GitHub can check that a file
you downloaded is the one it published:

```sh
gh release verify-asset vX.Y.Z Abra-X.Y.Z-darwin-arm64.zip -R ramsrib/abra
```
