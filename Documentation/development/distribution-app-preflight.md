# Read-only native package distribution preflight

The existing pinned sample packager builds and verifies a local ad-hoc app.
The relocation harness separately checks that app's runtime entry points.
This optional inspection slice under #28/#180 accepts an existing flat
native bundle and collects exact artifact and local signature metadata:

```sh
python3 Samples/PinnedScene/Scripts/preflight-distribution-app.py /private/path/PinnedScene.app
# After preserving the reviewed manifest digest in a trusted external record:
python3 Samples/PinnedScene/Scripts/preflight-distribution-app.py /private/relocated/PinnedScene.app \
  --expected-manifest-sha256 "$REVIEWED_APP_MANIFEST_SHA256"
```

The read-only path uses the existing bounded app-tree manifest, plist and
Mach-O inspection, strict local signature verification and local signature/
entitlement display. It rejects changed bytes, non-flat linked resources,
unexpected architecture, mismatched deployment metadata and anchor mismatch.
It reports signature classification and hardened-runtime flag evidence,
not private signing authority/team names or entitlement values. A short list
of permissive entitlements is highlighted for review; their appropriateness
requires consumer context. A notice filename count is inventory only, not
license coverage. Retain the digest independently; an unanchored inventory
is not a previous-artifact comparison. The command neither executes the
app nor queries credentials, signs, submits for notarization, invokes
Gatekeeper assessment, distributes or publishes anything.

A zero exit means structural inspection completed, not release authorization.
Physical launch, minimum-OS runtime, notarization, Gatekeeper and notice
coverage remain explicitly unverified. The existing relocation smoke and
actual macOS 14/newer consumer evidence remain #28; owner-authorized
distribution signing and notarization qualification remain #180. Synthetic
source regressions use mocked tool metadata, not credentials or an artifact
launch. No test/build/signing was executed for this draft.

## Owner-controlled legal gate (#33)

At the reviewed engine revision, the root README states that no project
license has been selected, and no root LICENSE or NOTICE exists. Public
source visibility is not a redistribution grant. The existing
[dependency inventory](../security/quality-gates.md) records the exact
JoltPhysics remote pin `31563d34c249147beadee0eb61994dc3b65b57bf` as MIT and
links its pinned LICENSE; the pin-specific notice still needs to be
verified and staged with any actual distributable artifact. Engine and
sample/shader artifact licensing is an owner decision, and game-owned
assets need their own rights/provenance. Do not select/change terms or
publish artifacts in this preflight. The remaining gate is an explicit
owner license/distribution decision followed by a revision-bound inventory
and verified packaged notices for that exact artifact; #33 remains open.
