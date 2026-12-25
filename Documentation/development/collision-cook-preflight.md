# Collision topology preflight (#75)

Stationary cooked mesh creation and replacement now reject invalid index
references and repeated indices in each face before converting the source
vertices to bridge payloads. The C bridge independently checks the same
bounded index table and rejects exactly collinear faces before allocating
native vertex/triangle lists or adding a native body. The numeric check
uses Double differences/products from finite Float inputs; downstream Jolt
validation still owns near-degenerate geometry and duplicate-face rejection.

No extra topology buffers are allocated. The mesh index limit remains 12,288
(4,096 triangle checks), with at most 2,048 local-metre vertices.
For malformed inputs with invalid references or repeated indices the Swift
result is invalidInput even when the world is full; valid geometry still uses
the original capacity and staged replacement path. Existing collision bodies
are not removed on input validation failure. Native shape admission, material
rules, filtering and high-speed contact are unchanged.

Regression source checks malformed inputs at full occupancy, retained
collision ray query, exact collinearity and successful retry. Compilation,
functional execution, collision soak, representative road/contact envelopes
and physical consumer evidence remain outstanding; no maturity promotion.
