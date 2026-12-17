# ADR 0216: Position each short contact sound when it starts

[ADR 0213](0213-resident-audio-cues.md) gives a synchronous consumer control
of voice admission and stereo PCM pulls. Extend this path so a client can
place a sound at a confirmed support contact without coupling the mixer
to physics, device playback or a specific game's surface table.

## Decision

Construct a `SpatialAudioCue` from source minus listener position in metres,
a unit listener-right axis and velocities in the same frame. Both velocities
must be finite with magnitudes at most 85 m/s. Reject invalid frames, levels
or pitch before admission. Keep position and rate fixed for that sound.

- Pan by the projection onto the right axis, with equal-power stereo gains.
  Within 1 mm, center the cue and disable Doppler.
- Scale linear amplitude by the reciprocal of distance beyond 1 m. A caller
  supplies obstruction in 0…1. The mix interpolates linearly between full
  transmission and 20% amplitude. This is a gain model for a blocked path.
- Use the ratio of 343 m/s plus listener radial velocity to 343 m/s plus
  source radial velocity along the listener-to-source axis. Multiply by the
  caller's pitch in 0.5…2 and constrain the resulting rate to 0.5…2.
- A natural-rate voice keeps the original direct sample loop. Other rates
  linearly interpolate adjacent samples, reading zero beyond the end.
  Retain a Double cursor across pulls. A one-second clip can now last up to
  96,000 output frames. The voice, block and resident source limits from
  ADR 0213 still apply. Clients should band-limit sources before pitching up.

The client owns ray filters, sample synthesis, sound priority and invalid
source recovery. It can skip a rejected cue and continue mixing existing
voices. Physics and animation can publish the same strike more than once.
Use a stable, increasing per-actor contact ID with `SurfaceStep`. A missing
material falls back to stone. The same seed and accepted contacts reproduce
the same variations.

## Consequences

The [runtime probe](../development/runtime-probe.md#spatial-contact-cues-69-193)
checks synthetic offline stereo. This does not track moving emitters within
a sound, model diffraction, apply an HRTF or room response, measure device
latency or establish independent production use. Leave device rendering,
callback-safe streaming and adaptive music separate.
