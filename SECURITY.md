# Security Policy

This project is about constrained access — please handle reports accordingly.

## Reporting

- **Do not open a public issue for vulnerabilities.** Use GitHub's private
  vulnerability reporting on this repository (Security → Report a
  vulnerability), or contact the maintainer (`smoke007`) directly on GitHub.
- Include the affected tier (Linux Docker, no-Docker, Windows, Proxmox,
  OpenWrt), the version/commit, reproduction steps, and the security boundary
  that can be crossed.

## Scope

In scope: ways to escape the configured boundary (container mount/privilege
escape, rbash bypass, ForceCommand allowlist bypass, privilege-allowlist argv
injection), secret disclosure, and privilege escalation beyond the documented
tier.

Out of scope: deliberate ADMIN-tier behaviour, issues that require root or an
already-compromised host account, and misconfigurations explicitly documented
as accepted (e.g. `/workspace` disk-fill exposure).

## Hardening notes for operators

- Pin container images by digest and exclude the workspace container from image
  auto-updaters.
- Never add the managed account to the Docker group or grant bare Docker
  subcommands.
- Rotate keys per host; remove staged packages after deployment.
- Review `docs/threat-model.md` before enabling ACT or ADMIN tiers.
