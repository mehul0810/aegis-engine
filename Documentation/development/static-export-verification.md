# Reproducible static v5 export (#6)

Use a clean archive of the consumer commit containing the original generator and reference packs. This check covers self-contained procedural recipes with no external inputs. Inspect ownership and dependencies first. Run the trusted generator twice into distinct new empty directories. Keep the command, interpreter version, upstream commit and private build manifest together.

    python3 Scripts/verify-static-exports.py RECIPE REFERENCE FIRST SECOND --revision COMMIT --tool "Python 3.9.6" --pack object.mesh.json

The caller supplies the revision and tool identity. The verifier reads a regular recipe of at most 1 MiB and 1–16 named regular files per directory, each at most 4 MiB. It requires three distinct files with identical bytes per name, checks the JSON version and emits SHA-256 digests. Use trusted private directories. A successful comparison alone proves neither origin nor loadability. Independently compare the inputs to Git and the bundle, then load the exported packs using the pinned consumer in a disposable copy, check malformed rejection and restore the second export. Retain exit codes and hashes. No glTF provenance, rig, LOD or material deduplication claim follows.
