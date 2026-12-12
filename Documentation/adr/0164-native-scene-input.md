# ADR 0164: Native input for generic snapshot hosts

## Status

Proposed for the native adapter portion of issue #34.

## Decision

A consumer can provide `NativeSceneInput` to the generic scene host and drain its ordered
`ActionInputEvent` batch on each game-controlled simulation tick. The consumer owns its action
IDs, mappings and fixed-step schedule. Keyboard input uses AppKit key codes, ignores repeat
key-down events, and follows window and first-responder focus. Extended Game Controller
profiles receive up to four slots with named logical button and axis codes. Button and axis
callbacks carry each change to the main thread. Controller disconnection clears its slot, and
callbacks from a retired slot generation cannot reach its replacement. The adapter temporarily
owns extended-profile element handlers and restores previous handlers and their queue when it
stops. Other code must not install competing handlers during the session.

The queue accepts at most 256 transitions between drains. If saturated, the incomplete batch
is discarded. The next drain resets focus and all four slots, reconnects the currently present
slots, and restores focus if appropriate. The overflow count lets the game observe this loss.
Inputs must be freshly actuated after such a reset. This policy prevents a dropped release from
leaving an action held, at the cost of losing input during overload. A caller can apply a new
binding map at a tick boundary through the existing `ActionInput` API. Devices beyond the four
available slots wait for a slot. Unsupported controller profiles are not mapped.

## Evidence and remaining work

The reducer and adapter queues have synthetic replay, tap, focus, disconnect, rebinding and
overflow coverage. A native window and physical controllers require separate interactive
verification. Their input latency, availability after sleep, accessibility, teardown with
third-party handler owners, and behavior under sustained event load are unqualified. This
adapter does not establish Level 3 or promise controller support for non-extended profiles.
