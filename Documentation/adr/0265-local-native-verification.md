# ADR 0265: Run native verification locally and portable checks on Ubuntu

## Status

Accepted. Supersedes the hosted runner placement in
[ADR 0092](0092-defensive-quality-gates.md). The sanitizer scope is unchanged.

> Note: Co-numbered with [ADR 0265: Serial adaptive rendering policy](0265-serial-adaptive-rendering-policy.md). Filenames are preserved to avoid breaking existing cross-references.

## Context

Every push and pull request scheduled three hosted Mac jobs. The developer
Mac can run the Swift, Jolt, sanitizer and Metal checks locally. Repository
policy, manifest inspection and portable regression fixtures can run on Linux.

## Decision

Run one [Ubuntu job](../../.github/workflows/verify.yml) on pull requests
only. Updating an open pull request no longer starts a second run on push.
Direct pushes without a pull request rely on local verification.
Restrict every job to the reviewed Ubuntu 24.04 image.
Keep the existing checkout SHA, read-only permissions, disabled credential
persistence and workflow syntax restrictions.

Run [native verification](../../Scripts/verify-macos.py) separately on a
trusted Mac. Keep the three 25-minute budgets, run phases serially, and
separate instrumented products from normal ones. Use an explicit Metal
flag for demo checks and pin the candidate archive to the tested commit.
Never dispatch pull request code to a developer machine automatically.

## Consequences

The hosted check cannot enforce native success. Before integration, reviewers
need the [local results](../../TESTING.md#native-checks-on-a-local-mac)
for the same commit, including skips and failures. Rerun affected checks
on a changed commit. Preserve unsupported MetalFX as a reported skip and
require the pilot when supported. Interactive display, hardware qualification
and distribution remain separate. No speed or cost saving is quantified.
