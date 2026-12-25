# Native input session retirement (#34)

NativeSceneInput.stop releases all fixed controller slots before the focus
reset, rather than relying on only the native adapter's currently connected
set. When a pending disconnect has not been drained or has been lost to
overflow, the consumer can otherwise retain an obsolete connection after
stop clears the queued events. The retirement reset is at most five events
(four supported slots and focus loss), already below the existing per-tick
capacity. Duplicate disconnects are inert in ActionInput.

The normal session, binding maps, native controller profile and focus
recovery behavior are unchanged; retirement deliberately drops unconsumed
presses and requires new input after an explicit connection. Returning
foreground does not by itself authorize an old controller slot. Regression
source covers pending disconnect and overflowing queue followed by stop;
existing tests cover ordinary tap, remapping, axis deduplication, focus
and lifecycle events. No build or tests were executed. Physical controller
latency, real reconnect, pinned consumer and foreground tests remain.
