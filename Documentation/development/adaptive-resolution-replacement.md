# Same-output spatial generation replacement refusal (#130)

The generic `AdaptiveSceneResolution` already renders into a bounded
native or spatial HDR generation and resolves to a separate native output.
The existing reconstructed 4K profile also retains its currently admitted
spatial generation if allocating a different internal extent fails. The
automatic profile previously discarded the usable generation and fell
back to native even on a **replacement** allocation refusal.

The existing actuator now treats the automatic-profile replacement the
same way: when the output extent is unchanged, the scaler is still
available, no cut/abandonment invalidated the generation, and a different
spatial extent could not be allocated, keep the last successfully
admitted generation. Its internal extent and mode are reported truthfully
in the returned Decision alongside `rejectedReplacement`. The replacement
slots are preflighted by the same shared residency ledger; partial new
leases retire without releasing valid existing ones.

Roll the speculative feedback policy back to its previous admitted
tier, clear its timing streaks, discard older in-flight workload feedback
and defer subsequent automatic replacements for five seconds (existing
minimum dwell). Only fresh GPU timing evidence under the existing
four-slow-frame/thirty-fast-frame policy can request another transition.
The pressure veto on quality increases remains intact. Invalid monotonic
time cannot bypass the retry deadline. This bounds allocation retries
without changing automatic's normal no-failure cadence or the existing
reconstructed profile's switch limit and dwell.

Initial scaler refusal still falls back to native; output resize or
explicit reset can clear the previous generation. A disabled/unavailable
scaler and a failed resolve with abandoned command still take their
existing safe paths. This feature neither adds a reconstruction mode nor
changes tone mapping, UI output, temporal history or renderer ownership.

Regression sources cover deterministic retry delay, stale/missing timing,
resize/reset and a MetalFX fixture that allows a current spatial
generation but refuses the final allocation of its next generation.
The rendering fixture checks reported actual/denied dimensions and
released partial leases. No tests/builds or hardware measurements were
executed for this draft.

Independent pinned consumer, native displayed transition measurements,
CPU-vs-GPU bottleneck isolation, temporal reconstruction correctness,
visual floor, pressure recovery across supported hardware and production
qualification remain open under #130 and #5/#93; no maturity promotion.

The reconstructed 4K profile accepts equal clock readings for a batch of
completed frames. A backwards reading clears both timing streaks and cannot
change the active tier or resume a suspended scaler. A failed replacement
starts its dwell no earlier than the last accepted time. Resetting the
output generation clears this clock history.
