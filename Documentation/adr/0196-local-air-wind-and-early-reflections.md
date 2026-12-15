# ADR 0196: Bounded atmosphere, wind and room response

## Decision

Offer independent, opt-in helpers. Integrate an exponential density profile
along each view ray and anchor vegetation displacement at the stem. Inputs
are in metres and radians. The caller owns weather, foliage and lighting.

For ordered stereo blocks, keep two feed-forward delays in one ring bounded
to 100 ms at 192 kHz. Cross the first return and smooth the enclosure
mix over each block. Reset on stream discontinuity. No feedback or model of
late reverberation is implied. Synthesis and device playback stay downstream.
