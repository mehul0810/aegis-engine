# Bounded phase-ordered event dispatch

`AegisCore.PhaseEvents<Event>` is a synchronous, single-owner dispatcher for
small mandatory event batches. It does not create a global queue or accept
cross-thread producers. The owner installs and removes receivers only while
the queue is idle, then enqueues and flushes from its own simulation step.

## Contract

- Delivery phases are always `physics`, `gameplay`, then `presentation`.
  Events keep enqueue order; receivers in a phase run in registration order,
  once per event.
- Construction bounds the queue to 1–1,024 events and 1–32 receivers. Event
  values with a stride above 4,096 bytes are rejected. The caller chooses
  bounds appropriate to its workload. These bounds cover inline slots only;
  dynamically retained event payloads and receiver closure captures remain
  caller-owned and must be bounded by the consumer.
- `enqueue` accepts a whole batch or rejects it with `capacity`; a rejected
  batch remains caller-owned for retry or explicit discard. Queue saturation
  never silently drops an accepted event. Enqueue without any receiver reports
  `noReceiver`.
- Subscription tokens are identity-owned by one dispatcher. Unknown or
  already-removed tokens report `stale`.
- Subscribe, unsubscribe, and close require an idle queue. Reentrant flush or
  enqueue during delivery reports `busy`. Close requires an idle queue and
  releases receiver references; later operations report `closed`.
- Delivery callbacks are synchronous. They must not block or retain unbounded
  work. The dispatcher is not thread-safe and does not provide asynchronous
  delivery, cross-thread ordering, or a process-wide event service.

## Pinned consumer evidence

The independent consumer is public Monsoon Republic commit
[`b213737701069570d4d20b7e738f8cd0e81a6376`](https://github.com/mehul0810/monsoon-republic/commit/b213737701069570d4d20b7e738f8cd0e81a6376),
whose `Package.resolved` pins AEGIS at `886122ea78449ddb47c6f5d8c1b344eff8e0a054`.
The test-only integration is
[`Tests/PhaseEventConsumerTests.swift`](https://github.com/mehul0810/monsoon-republic/blob/b213737701069570d4d20b7e738f8cd0e81a6376/Tests/PhaseEventConsumerTests.swift).
It creates real Jolt physics sensor contacts, routes the accepted contact
through the Monsoon room objective, and observes the resulting game-audio
transition through a bounded fake output sink. It repeats the route and
compares traces, rejects foreign, solid, persisted, and ended contacts, tests
atomic overflow and retry, and verifies stale subscription and teardown
behavior. It does not alter the game's live play loop.

Frozen acceptance budgets in the consumer test are a three-phase
`PhysicsContact` dispatch p95 below 5,000,000 ns and logical queue storage below
4,096 bytes. On Apple M1 Max (32 GiB), macOS 27.0.1, the optimized focused run
passed 4/4 tests; the measured p95 was 1,000 ns, logical queue storage was
1,120 bytes, and the focused XCTest process peak RSS was 86,196,224 bytes
against a 4 GiB process cap. One room-entry transition queued five audio
buffers, equal to `TeaAudio.limit`. The complete optimized Monsoon suite passed
607 tests, with 35 existing tests skipped and no failures.

Commands:

```sh
swift test --skip-update -c release --scratch-path /private/tmp/monsoon-phase-events
/usr/bin/time -l xcrun xctest -XCTest 'PhaseEventConsumerTests/testPinnedPhysicsGameplayAndGameAudioAreDeterministicAndRecover,PhaseEventConsumerTests/testMissionRejectsMismatchedSolidPersistedAndEndedContacts,PhaseEventConsumerTests/testNoReceiverAndStaleSubscriptionRecoverAtBoundaries,PhaseEventConsumerTests/testBoundedPhysicsContactDispatchP95' /private/tmp/monsoon-phase-events/out/Products/Release/MonsoonTests.xctest
```

The queue's reported storage is a logical bound for reserved inline event and
receiver slots. It does not include dynamic data retained by event values or
closure captures, and it is not allocator-call instrumentation. The RSS
measurement is a process-level cap and does not attribute allocations to
individual dispatches. This evidence does not qualify runtime use in the
visible Monsoon game, device audio output, physical frame presentation,
multithreaded producers, or Level 3.
