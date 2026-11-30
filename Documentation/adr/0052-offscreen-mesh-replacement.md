# 0052 — Account for overlapping mesh registrations offscreen

## Context

Mesh handles are local to an immutable resource table. A retaining Metal
command may finish after its renderer has been dropped. Logical resource
charges must cover any overlap between that command and a replacement table.

## Decision

Keep this reference package-scoped and use the existing renderer and
`SceneMeshResourceTable`. Admit a replacement only when the current and
candidate charges fit together. Build the candidate before publishing it.
A failed check or upload leaves the current renderer available.

Track up to one pending command in each of two generations. After a swap,
a pending command retains its original Metal resources, and the session
keeps their charge. Remove that charge once submission, replacement or a
budget query observes terminal command status. Use retaining commands and
separate caller-owned offscreen target sets.

## Evidence and follow-up

`aegis-benchmark --offscreen-overlap-check` holds an old command behind a
Metal event, draws a different material through its replacement, and
checks the charge before and after command completion. The regression
also checks oversize admission, blocked replacement and stale commands.

The charge covers registered mesh storage estimates. Render targets,
driver allocation, pipelines and other renderer resources are separate.
The whole-table path rebuilds the renderer synchronously. The individual
path replaces one existing handle on the same renderer and queue. It charges
the candidate during staging and retains only the old entry's charge until
the pending command completes. The session stores charges and handles
without keeping source meshes. Other GPU resources remain installed.

Individual replacement also uploads synchronously. The path is exercised
by the offscreen benchmark and is package-scoped. Native scheduling,
physical residency, and creating or evicting individual handles need
separate validation.
