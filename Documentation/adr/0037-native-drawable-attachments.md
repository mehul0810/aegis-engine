# ADR 0037 — Validate native drawable attachments per draw

MetalKit supplies a current pass and drawable for a draw callback. Validate the native lab's
single-sample color and depth attachments together before creating a command. The color attachment
must be the drawable texture and the depth target must match its dimensions. Derive the camera aspect
from the texture being rendered. Record an attachment rejection separately from unavailable drawables,
encoding failures and GPU or presentation outcomes.

The descriptor is borrowed for the current callback. MetalKit still owns drawable and depth allocation
and resize. The existing submitted-frame limit and Metal retaining command buffers own the existing
work through completion. No shared offscreen binding rules are applied to framebuffer-only drawables.

Metal tests present old and new resource dimensions to the validator in mixed combinations. A background
probe exercises the regular MetalKit path. Visible interactive resize, image parity and native pass-plan
migration remain separate. See [MetalKit current render pass](https://developer.apple.com/documentation/metalkit/mtkview/currentrenderpassdescriptor).
