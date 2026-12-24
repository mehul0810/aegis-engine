# ADR 0259 — Opt in to transfer-protected activity tokens

## Context

An activity token identifies its region, actor, ID, goal, target and step.
After A → B → A, an unchanged legacy token can equal the original. The
existing contract requires the game to cancel old callbacks on every transfer.
An optional durable generation provides an additional fail-closed check without
changing game-defined progress or weakening the existing callback rule.

## Decision

Games opt in for a new activity with `beginTransferProtectedActivity`. The
generation starts at zero, survives advancement and increments on transfer.
An exhausted generation rejects the staged transfer. Legacy activities remain
legacy; a game must end one and start a newly numbered protected activity.

Opting in permanently selects V5 for that page. V5 also follows a protected
activity into its destination page. Older readers cannot open a V5 page or a
group containing it, including a retained fallback generation. Existing pages
and `beginActivity` retain their earlier formats and behavior. Callers must
coordinate reader upgrades before opting in and invalidate callbacks after
rollback or restart. Neither generation nor checksum provides external
exactly-once delivery or authentication.

The V5 header compresses bounded section counts to UInt16, saving 24 bytes;
each actor row adds one byte compared with V4. With 1–14 actors, a V5
page is at least 10 bytes smaller than its corresponding V4 page. Retaining V5
after completion avoids increasing a full group's serialized size. Group
publication remains subject to its existing total payload and stale-write
checks. V1–V4 readers and encodings remain supported by the new reader.

## Alternatives and limits

Reusing the activity step would change game progress. Automatically changing
all transfers to V5 would break existing readers without an explicit opt-in.
Persisting a full generation alongside unchanged V4 rows could exceed the
existing maximum page size. This versioned format avoids those tradeoffs but
cannot make an old binary forward-compatible with a new save.

## Validation

Exercise legacy and V5 round trips, malformed and truncated input, maximum
page and group capacity, generation exhaustion, saved transfer and return,
and the opt-in living-world CLI. These checks are functional evidence, not
independent game or physical presentation qualification.

## Callbacks after rollback

A restored page can contain an identical protected token. For asynchronous
work, keep a single `WorldStatePage.ActivityTimeline` with the active world.
Capture a callback before scheduling work. On successful restore, rollback
or branching, install a fresh timeline with the new pages before accepting
callbacks. Keep the old timeline on failed restore. Pass only the callback
to a worker. On the simulation thread call `advance` or `finish` through the
current timeline, using the new callback returned by a successful advance.

Object identity rejects a callback from the discarded timeline even when
every saved byte matches. Each callback retains one empty owner and one
activity value. The game bounds outstanding work and must still cancel it.
Neither raw activity operations nor dispatch through the old owner provide
this protection. The check is local to the process. It adds no persistent
fields and cannot deduplicate external effects across process restarts.

If the game invalidates a target, call `replan(_:in:id:goal:target:)` on
the current timeline. The new ID must exceed the actor's last ID. A stale
callback or invalid replacement leaves the old activity and relationships
intact. Success cancels without changing relationships and starts a protected
activity at step zero. Only its new callback may advance or finish that task.
The game still owns target selection, observation rules and save publication.
