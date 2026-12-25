# Optional offline service and data extensions (#154)

These two opt-in AegisCore helpers compose the existing LocalPeerIdentity,
LocalAchievementService and LocalDataOverlay interfaces. No executable
mod loader, file/network access, automatic download, external adapter,
vendor account or mandatory online dependency is introduced.

## Local achievement outbox

A trusted game owns achievement eligibility and authorizes recording an
ID locally. LocalAchievementOutbox admits up to 256 distinct nonzero
IDs per identity, with a caller-selected lower capacity. Pending and
acknowledged IDs share this fixed bound. Deduplication persists for
the lifetime of this value even after a successful drain; after capacity
is reached, new IDs fail instead of evicting previous acknowledgments.
For durable progress the game still owns its own save format, event
authority and replay/deduplication policy across restarts.

Record never invokes a service. An explicit flush (at most 16 deliveries)
is confined to a trusted serialized executor outside gameplay/simulation
work. It uses the existing object-identity gate; a different object
with the same label is not authorized. Missing service returns offline,
and a wrong identity returns a distinct reason without delivering.
FIFO processing stops on the first failed adapter call, preserves its
entry and later entries, and acknowledges earlier successful calls.
The adapter must provide its own idempotency if it can commit a remote
side effect and subsequently throw. This is an at-least-once retry
mechanism, not an exactly-once remote transaction. Reentrant drain or
record during an adapter callback is refused. There are no background
retries; consumer decides whether/when to configure, invoke or discard
the helper. No new consent or account permissions are obtained.

## Bounded numeric package overlays

LocalDataExtension composes at most 64 immutable single-key
LocalDataOverlay defaults, copying and removing any previously active
single-key overrides in the supplied input. Its version 2 format
contains:

- 16-byte big-endian header: version UInt8 (2), permission UInt8 (1,
  numeric-only), entry count UInt16, nonzero extension ID UInt64,
  nonzero revision UInt32.
- At most 64 ordered unique nonzero key/value UInt32 pairs (eight bytes
  each), hence a 528-byte maximum manifest.

The host independently provides a bounded set of authorized keys.
Neither ID, revision nor manifest contents grant access. Unknown keys
or permissions, bad versions, malformed lengths/order, duplicate keys
and disallowed value ranges reject the whole replacement. Each entry
is checked through the existing single-key LocalDataOverlay admission;
stage every result before replacing the active set. Replacement starts
from immutable defaults, restoring any omitted keys. The returned
active installation receipt distinguishes replacements even when the
same ID/revision is deliberately reinstalled. A stale receipt cannot
remove a later installation from the same value. Explicit removal with
the current receipt restores the package defaults; no package files
are ever mutated.

The host chooses version compatibility and authorized content itself.
This is not a general executable modding interface, signature verifier,
multi-mod precedence system, remote mod marketplace or rollback
protection across separate process lifetimes.

Regression source covers missing/wrong/mock service and partial
failure/retry, duplicate/capacity bounds, reentrancy, exact permission and
range validation, late-invalid replacement rollback, version/count/ID
failures, omitted defaults, same-revision stale removal and immutable
package copies. Tests were not executed for this draft. Issue #154
remains open for independent pinned consumer, persistent achievement
idempotency/authorization policy and frozen resource, failure and
timing acceptance. No maturity promotion.
