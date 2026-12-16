# ADR 0205: Offer opt-in serial resolution feedback

AegisCore accepts completed GPU durations in milliseconds and suggests an input
extent. The consumer owns capability checks, allocation and the unchanged
drawable. Start native. Four consecutive over-budget samples lower each axis
to 75%, then 50%. Skip 75% where that would change aspect. Require 30
consecutive samples with 20% projected headroom at the next pixel count to
increase. This estimate ignores fixed costs. Missing samples interrupt a streak.

The limits mirror the HDR spatial path. Resize starts fresh. On scaler failure,
abandon that command, discard the pass and call rejectScaler before attempting
native rendering on a fresh command. Use one completed submission at a time.
This experiment trades queue depth for simple scaler lifetime management.
GPU time alone cannot qualify presentation cadence or select a production
hardware profile. Keep the default backend and capture policy unchanged.
