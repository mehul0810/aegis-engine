# ADR 0080: Solve two-segment reach in local space

The existing skeleton and skinning paths evaluate authored poses. A consumer fitting a wrist or ankle to its surroundings needs a way to adjust a joint chain within its anatomical reach. The renderer and asset importer need no dependency on the consumer's contact rules.

`AegisCore.TwoBoneReach` accepts an existing three-point chain and a new local-space target. It keeps the root and the two segment lengths. It chooses the bend plane from a caller-supplied direction, with a fallback to the existing joint if the direction is parallel to the target axis. It clamps the target to the reachable interval. A solve uses fixed arithmetic and returns no pose for degenerate or nonfinite inputs. Consumers choose their own contact query, local origin, limits and deformation path.

Unit tests cover reachable and clamped tips, straight-chain fallback, length preservation and invalid inputs. This API fits one chain at a time. Interacting chains, joint limits, terrain queries and temporal foot locking remain consumer responsibilities.
