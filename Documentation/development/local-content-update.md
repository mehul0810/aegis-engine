# Optional local content generation updates

Issue [#181](https://github.com/mehul0810/aegis-engine/issues/181) |
Implementation candidate, not qualified.

This is an opt-in local admission and generation selection path in AegisAssets.
It does not download, sign, install, deploy or remove any files. A game owns
its trusted signing key, content domain, immutable directories, save schema
and durable selection record. The engine has no required update service.

## Signed manifest, version 1

The caller supplies the exact manifest bytes, 64-byte detached Ed25519
signature and its pre-existing trusted 32-byte Ed25519 public key. CryptoKit
authenticates the complete byte sequence before parsing. The caller-specific
domain is signed; key rotation, revocation and trust establishment are out
of scope. All integer fields are unsigned big-endian, with no padding.

| Field | Bytes |
| --- | --- |
| ASCII magic AEGCUPD1 | 8 |
| Format version (1) | 2 |
| Content domain | 8 |
| Base revision | 8 |
| New revision, strictly greater than base | 8 |
| Minimum compatible save schema | 2 |
| Maximum compatible save schema | 2 |
| Entry count | 2 |
| Repeat: asset ID, byte count, path length | 8, 4, 2 |
| Repeat: path bytes, lowercase canonical ASCII | path length |
| Repeat: SHA-256 of exact cooked file bytes | 32 |

The entries are a complete new index, ordered by strictly increasing asset
ID. Paths must be unique lowercase ASCII relative paths, slash-separated
components of at most 255 bytes; reject empty, dot and dot-dot components,
absolute paths, backslashes, Unicode aliases and trailing bytes. Only
letters a–z, ASCII digits, slash, dash, dot and underscore are allowed. The
format describes raw cooked files, not archive extraction or executable
updates. Existing cook decoders remain responsible for asset format and
semantic validation before GPU/runtime use.

Byte, entry and path limits reuse AssetFileStore's existing ceilings
(1,024 entries, 16 MiB per asset, 1,024 bytes per path). The game also supplies
a total signed asset-byte ceiling; the manifest itself is bounded before
cryptographic or variable-length entry parsing.

## Prepared generation and activation

1. Keep the currently selected generation readable. Download/extraction
   (if separately implemented by the game) belongs outside this API; never
   extract over the live root. Prepare a separately owned local directory.
2. Authenticate the manifest, then call PreparedContentGeneration.verify
   with the prepared root and existing EngineJobSystem. Every exact file
   is resolved descriptor-relative and checked against the signed length
   and digest using AssetFileStore. Verify one file at a time under the
   existing scheduler's allocation/admission and cancellation/deadline
   rules. Missing, corrupt, incomplete, or interrupted staging cannot
   produce a prepared generation.
3. At the simulation owner's idle boundary, use LocalContentUpdate.stage
   then activate after confirming the current save schema. An existing
   staged offer must be abandoned explicitly before replacement. Stage
   admits only the active generation's domain and signer, exact base
   revision, and a strictly greater revision than the trusted high-water
   mark. Activation switches the in-memory owner to the prepared store
   as a single serialized operation and retains the prior generation.
   Any failed precondition leaves the live store unchanged.
4. On an explicitly chosen rollback, recheck save schema, then restore the
   retained prior generation. Do not reset the high-water mark: the already
   accepted newer offer cannot be presented again as a forward update.
   Abandoning a candidate or replacing the retained rollback keeps all
   filesystem content untouched. External references keep their existing
   stores alive until readers drain.

The store rechecks every read, but the game must preserve immutable roots
and never recycle a directory while another reader owns it. The API does
not guarantee crash-durable filesystem publication, anti-rollback across
a process restart, root-directory immutability, a save migration, signing
authority, concurrent owner serialization or update release policy.
A durable, authenticated consumer selection record must persist the
active revision and highest accepted revision together (including explicit
rollback), and select the exact matching verified generation at startup.
Do not discover the highest revision from untrusted local files. Reuse
the existing save/checkpoint owner for related durable transactions
rather than duplicate it here.

The new regression source uses the publicly known RFC 8032 test vector
seed only in synthetic fixtures (not a production credential). It
covers signatures, manifest bounds, unsafe paths, wrong domains, missing
and corrupted staged data, save mismatch, abandonment and rollback with
forward-version replay refusal. Tests/builds have not run for this draft.
A consumer still needs independently pinned, authorized signing fixtures,
fault-injected durable activation and interrupted transport, compatible
save transactions, resource measurements and recovery evidence. No
publication, qualification or capability promotion is claimed.
