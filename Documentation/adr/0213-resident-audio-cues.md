# ADR 0213: Mix short gameplay cues as bounded PCM

Use the existing synchronous event phases. A consumer interprets a successful
rule action during presentation and submits an immutable mono clip to
`AegisCore.AudioCueMixer`. The consumer owns the mapping, the source samples
and when to pull stereo output. This keeps game rules, audio devices and
platform frameworks out of the mixer. Timeline identifiers and captions
remain independent of sound admission.

One mixer has at most sixteen one-second voices and no queue. A full mixer
can replace its lowest-priority voice so a consumer can reserve higher
priorities for important cues. Refused audio never delays gameplay. On
teardown, drop all voices and discard any client-held PCM. Mixing may
allocate and release memory. A future device backend will need its own
callback-safe buffering, clock and failure policy.

The [runtime probe](../development/runtime-probe.md) covers the bounded
offline contract. Spatial processing, a streaming decoder and hardware
playback remain outside this decision.
