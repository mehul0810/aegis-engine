# ADR 0252 — Commit all wheel impulses in one bounded vehicle batch

## Decision

For #76 and #83, reuse the [four-wheel controller](../../Sources/Physics/Swift/VehicleController.swift)
to prepare contacts in stable game-ID order. Keep the original entry order
for publication. Validate the grouped impulses against each distinct dynamic
body under one native lock before applying any of them. Single-vehicle
calls use the same cumulative velocity and spin checks.

## Consequences

Applying cars one by one can leave an earlier car advanced when a later
surface query fails. Preparing up to 32 controllers and 128 contacts adds
bounded temporary storage. Chassis must be distinct so every cumulative
check starts from the same state used for submission. No wheel or impulse
changes survive rejection. The caller still serializes sampling and owns
recovery from a later solver failure. Atomicity ends at one batch.
The [interaction lab](../development/interaction-lab.md#coordinated-vehicle-batches)
compares the resulting trajectories with serial submission.
