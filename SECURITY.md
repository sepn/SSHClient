# Security policy

This is an SSH client, so vulnerabilities here can affect users'
credentials and private keys. Please report them responsibly rather than
through public issues.

## Reporting a vulnerability

**Don't open a public GitHub issue.**

Preferred: use GitHub's Private Vulnerability Reporting — there's a
"Report a vulnerability" button under the repo's **Security** tab.
Alternative: email sep@twilightmedia.com.

I'll acknowledge reports within a few days. This is a hobby project, not
a commercial product with an SLA, but I'll work on fixes promptly and
coordinate public disclosure with you once one ships.

## Scope

In scope: anything in this repo that could leak credentials or private
keys, bypass known-hosts verification, or allow MITM / command injection.

Out of scope: the `test-servers/` docker fixtures (intentionally weak,
for local testing only).
