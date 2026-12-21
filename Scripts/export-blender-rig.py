"""Export one trusted Blender mesh, armature, and sampled timeline to an AEGIS rig pack."""

import argparse
import base64
import json
import math
import os
from pathlib import Path
import sys
import tempfile

import bpy
from mathutils import Matrix, Vector

# Right-handed Blender Z-up to AEGIS Y-up. The bind and animated bases change identically.
AXES = Matrix(((1, 0, 0, 0), (0, 0, 1, 0), (0, -1, 0, 0), (0, 0, 0, 1)))
AXES_INVERSE = AXES.inverted()


def near_matrix(lhs, rhs):
    return all(abs(lhs[row][col] - rhs[row][col]) <= 1e-5 for row in range(4) for col in range(4))


def local_row(matrix):
    position, rotation, scale = matrix.decompose()
    if min(scale) <= 0 or not near_matrix(matrix, Matrix.LocRotScale(position, rotation, scale)):
        raise ValueError("Only finite positive-scale TRS joint transforms are supported")
    row = [*position, rotation.x, rotation.y, rotation.z, rotation.w, *scale]
    if not all(math.isfinite(value) for value in row):
        raise ValueError("Joint transform contains a nonfinite component")
    return row


def ordered_bones(armature):
    bones = armature.data.bones
    if not 1 <= len(bones) <= 256:
        raise ValueError("Expected 1 to 256 bones for the lab profile")
    result = []

    def append(bone):
        result.append(bone)
        for child in sorted(bone.children, key=lambda item: item.name):
            append(child)

    for root in sorted((bone for bone in bones if bone.parent is None), key=lambda item: item.name):
        append(root)
    if any(bone.bbone_segments != 1 for bone in result):
        raise ValueError("Segmented B-Bones are outside this export subset")
    return result


def check_geometry(obj):
    mesh = obj.data
    if not 3 <= len(mesh.vertices) <= 4096 or len(mesh.polygons) > 4096:
        raise ValueError("Expected bounded static geometry")
    if len(mesh.materials) != 1 or mesh.materials[0] is None:
        raise ValueError("Expected one opaque material")
    if any(len(face.vertices) != 3 for face in mesh.polygons):
        raise ValueError("Triangulate the source mesh before exporting")


def preset_surface(obj, preset):
    """Read a stored relative key directly, independent of the preview mix."""
    mesh = obj.data
    keys = mesh.shape_keys
    if preset is None:
        if keys:
            raise ValueError(f"Shape keys on {obj.name!r} require --shape-preset")
        return [v.co.copy() for v in mesh.vertices], None
    if not keys or not keys.use_relative or not 2 <= len(keys.key_blocks) <= 65:
        raise ValueError(f"Expected 1 to 64 relative shape presets on {obj.name!r}")
    basis = keys.reference_key
    if basis is None or len(basis.data) != len(mesh.vertices):
        raise ValueError(f"Invalid shape basis on {obj.name!r}")
    key = keys.key_blocks.get(preset)
    if (key is None or key == basis or key.relative_key != basis
            or key.vertex_group or key.mute or len(key.data) != len(mesh.vertices)
            or not key.slider_min <= 1 <= key.slider_max):
        raise ValueError(f"Missing or unsupported preset {preset!r} on {obj.name!r}")
    points = [item.co.copy() for item in key.data]
    reference = [item.co.copy() for item in basis.data]
    for face in mesh.polygons:
        i, j, k = face.vertices
        original = (reference[j] - reference[i]).cross(reference[k] - reference[i])
        if not 1e-10 < original.length < math.inf:
            raise ValueError(f"Invalid basis triangle {face.index} on {obj.name!r}")
        normal = (points[j] - points[i]).cross(points[k] - points[i])
        if not (1e-10 < normal.length < math.inf and 0 < normal.dot(original) < math.inf):
            raise ValueError(f"Collapsed or reversed triangle {face.index} in {preset!r} on {obj.name!r}")
    return points, key.normals_vertex_get()


def mesh_and_influences(obj, bone_indices, preset):
    mesh = obj.data
    check_geometry(obj)
    points, normals = preset_surface(obj, preset)
    mesh.calc_loop_triangles()
    indices = [index for triangle in mesh.loop_triangles for index in triangle.vertices]
    if not 3 <= len(indices) <= 12288:
        raise ValueError("Triangle index count is outside the static mesh budget")

    material = mesh.materials[0]
    color = list(material.diffuse_color)
    if abs(color[3] - 1) > 1e-6:
        raise ValueError("Only opaque material settings are supported")
    vertices = []
    influences = []
    axis = AXES.to_3x3()
    for i, vertex in enumerate(mesh.vertices):
        normal = axis @ (vertex.normal if normals is None else Vector(normals[3*i:3*i+3]))
        if not 1e-8 <= normal.length_squared < math.inf:
            raise ValueError("Mesh has an undefined vertex normal")
        vertices.append([*(axis @ points[i]), *normal.normalized(), 0, 0])
        if len(vertex.groups) > 4:
            raise ValueError("Each vertex can reference at most four groups")
        entries = []
        for group in vertex.groups:
            if not math.isfinite(group.weight) or not 0 <= group.weight <= 1:
                raise ValueError("Invalid skin weight")
            if group.weight == 0:
                continue
            name = obj.vertex_groups[group.group].name
            if name not in bone_indices:
                raise ValueError(f"Vertex group {name!r} does not name a deform bone")
            entries.append((bone_indices[name], group.weight))
        entries.sort()
        total = sum(weight for _, weight in entries)
        if not math.isfinite(total) or total <= 0:
            raise ValueError("Every exported vertex needs at least one positive deform weight")
        padding = [0] * (4 - len(entries))
        influences.append({
            "joints": [index for index, _ in entries] + padding,
            "weights": [weight / total for _, weight in entries] + padding,
        })
    pack = {"version": 3, "vertices": vertices, "indices": indices, "linearColor": color[:3],
            "metallicRoughness": {"metallic": material.metallic, "roughness": material.roughness}}
    encoded = json.dumps(pack, separators=(",", ":"), allow_nan=False).encode()
    if len(encoded) > 768 * 1024:
        raise ValueError("Embedded static mesh exceeds its byte limit")
    return base64.b64encode(encoded).decode("ascii"), influences, points


def check_binding(mesh, armature):
    if mesh is None or mesh.type != "MESH":
        raise ValueError("Expected a mesh in the current scene")
    if len(mesh.modifiers) != 1:
        raise ValueError("Expected exactly one linear armature modifier")
    modifier = mesh.modifiers[0]
    if (modifier.type != "ARMATURE" or modifier.object != armature or not modifier.show_viewport
            or modifier.vertex_group or not modifier.use_vertex_groups or modifier.use_bone_envelopes
            or modifier.use_deform_preserve_volume or modifier.use_multi_modifier):
        raise ValueError("Unsupported armature modifier configuration")
    try:
        relative = armature.matrix_world.inverted() @ mesh.matrix_world
    except ValueError as error:
        raise ValueError("Singular armature transform") from error
    if not near_matrix(relative, Matrix.Identity(4)):
        raise ValueError("Apply or align the mesh transform to the armature before export")


def seam_pairs(mesh, triangles):
    """Bind artist-labelled boundary edges by opposite face winding."""
    tags = mesh.attributes.get("aegis_seam")
    if not tags or tags.data_type != "INT" or tags.domain != "EDGE":
        raise ValueError("Expected integer edge attribute aegis_seam")
    if len(mesh.edges) > 3 * len(triangles):
        raise ValueError("Seam edge budget exceeded")
    boundary = {}
    for a, b, c in triangles:
        for u, v in ((a, b), (b, c), (c, a)):
            key = (min(u, v), max(u, v))
            boundary[key] = None if key in boundary else (u, v)
    groups = {}
    for edge in mesh.edges:
        tag = tags.data[edge.index].value
        if tag == 0:
            continue
        oriented = boundary.get(tuple(sorted(edge.vertices)))
        if tag < 0 or oriented is None:
            raise ValueError(f"Invalid seam ID or non-boundary edge {edge.index}")
        groups.setdefault(tag, []).append(oriented)
    if not groups:
        raise ValueError("No tagged seam edges")
    partners = {}
    pairs = []
    for tag, edges in groups.items():
        if len(edges) != 2:
            raise ValueError(f"Seam {tag} requires two boundary edges")
        (a, b), (c, d) = edges
        if len({a, b, c, d}) != 4:
            raise ValueError(f"Seam {tag} requires disjoint edges")
        for u, v in ((a, d), (b, c)):
            if partners.setdefault(u, v) != v or partners.setdefault(v, u) != u:
                raise ValueError(f"Inconsistent endpoint pairing at seam {tag}")
            pairs.append((tag, u, v))
    return pairs


class GarmentFit:
    """Paired linear surfaces in armature space, with outward body winding."""

    def __init__(self, garment, body, armature, count, low, high, seam_limit):
        check_binding(body, armature)
        check_geometry(body)
        check_geometry(garment)
        a, b = garment.data, body.data
        if (len(a.vertices) != len(b.vertices) or len(a.polygons) != len(b.polygons)
                or any(tuple(x.vertices) != tuple(y.vertices) for x, y in zip(a.polygons, b.polygons))):
            raise ValueError("Fit requires matching indexed triangles")
        per_sample = 262144 // (count + 1)
        surface_cost = len(a.vertices) + len(a.polygons)
        if surface_cost > per_sample:
            raise ValueError("Fit exceeds the posed surface budget")
        self.triangles = [tuple(face.vertices) for face in b.polygons]
        if len({i for face in self.triangles for i in face}) != len(b.vertices):
            raise ValueError("Fit requires every vertex to belong to a triangle")
        self.pairs = seam_pairs(a, self.triangles) if seam_limit is not None else []
        if surface_cost + len(self.pairs) > per_sample:
            raise ValueError("Fit exceeds the posed surface budget with seams")
        self.seam_limit, self.max_seam = seam_limit, 0
        self.low, self.high = low, high
        self.minimum, self.maximum = math.inf, 0
        self.samples = 0

    def sample(self, body, garment, palette, label):
        def deform(surface):
            points, influences = surface
            if palette is None:
                return points
            return [sum(((palette[j] @ p) * w for j, w in zip(row["joints"], row["weights"]) if w),
                        Vector((0, 0, 0))) for p, row in zip(points, influences)]

        skin, cloth = deform(body), deform(garment)
        # Separation along two linear edges cannot exceed its endpoint maximum.
        for tag, u, v in self.pairs:
            gap = (cloth[u] - cloth[v]).length * 1000
            if not gap <= self.seam_limit:
                raise ValueError(f"Seam {tag} open at {label}, vertices {u}/{v}: {gap:.6g} mm")
            self.max_seam = max(self.max_seam, gap)
        for index, (i, j, k) in enumerate(self.triangles):
            normal = (skin[j] - skin[i]).cross(skin[k] - skin[i])
            outer = (cloth[j] - cloth[i]).cross(cloth[k] - cloth[i])
            if not (1e-10 < normal.length < math.inf and 1e-10 < outer.length < math.inf
                    and 0 < normal.dot(outer) < math.inf):
                raise ValueError(f"Collapsed or reversed fit triangle {index} at {label}")
            normal.normalize()
            # Paired displacements are affine inside a triangle. The minimum
            # normal component and maximum length occur at its corners.
            for vertex in (i, j, k):
                offset = cloth[vertex] - skin[vertex]
                clearance, gap = 1000 * offset.dot(normal), 1000 * offset.length
                if not (clearance >= self.low and gap <= self.high):
                    raise ValueError(f"Fit outside limits at {label}, triangle {index}, vertex {vertex}: "
                                     f"clearance {clearance:.6g} mm, gap {gap:.6g} mm")
                self.minimum = min(self.minimum, clearance)
                self.maximum = max(self.maximum, gap)
        self.samples += 1


def export_rig(args):
    scene = bpy.context.scene
    mesh = scene.objects.get(args.mesh)
    armature = scene.objects.get(args.armature)
    if armature is None or armature.type != "ARMATURE":
        raise ValueError("Expected an armature in the current scene")
    check_binding(mesh, armature)
    bones = ordered_bones(armature)
    order = {bone.name: index for index, bone in enumerate(bones)}
    count = args.last_frame - args.first_frame + 1
    if count < 2 or count * len(bones) > 4096:
        raise ValueError("Expected at least two frames and at most 4096 sampled bone keys")
    if not -1048574 <= args.first_frame <= args.last_frame <= 1048574:
        raise ValueError("Frame bounds are outside Blender's timeline limits")
    fps = scene.render.fps / scene.render.fps_base
    if not math.isfinite(fps) or fps <= 0:
        raise ValueError("Invalid scene frame rate")

    def rows(matrices):
        result = []
        for bone in bones:
            local = matrices[bone.name]
            if bone.parent:
                local = matrices[bone.parent.name].inverted() @ local
            result.append(local_row(AXES @ local @ AXES_INVERSE))
        return result

    deform = {bone.name: order[bone.name] for bone in bones if bone.use_deform}
    fit = None
    if args.fit_body is not None:
        body = scene.objects.get(args.fit_body)
        fit = GarmentFit(mesh, body, armature, count, args.min_clearance_mm, args.max_gap_mm,
                         args.max_seam_mm)
        _, weights, body_points = mesh_and_influences(body, deform, args.shape_preset)
        skin = (body_points, weights)
        inverse = [bone.matrix_local.inverted() for bone in bones]
    mesh_bytes, influences, points = mesh_and_influences(mesh, deform, args.shape_preset)
    if fit:
        cloth = (points, influences)
        fit.sample(skin, cloth, None, "bind")
    rest = rows({bone.name: bone.matrix_local.copy() for bone in bones})
    tracks = [{"joint": index, "keys": []} for index in range(len(bones))]
    original_frame = scene.frame_current
    original_subframe = scene.frame_subframe
    try:
        for frame in range(args.first_frame, args.last_frame + 1):
            scene.frame_set(frame)
            graph = bpy.context.evaluated_depsgraph_get()
            evaluated = armature.evaluated_get(graph)
            if fit:
                for obj in (body, mesh):
                    try:
                        check_binding(obj.evaluated_get(graph), evaluated)
                    except ValueError as error:
                        raise ValueError(f"Invalid binding on {obj.name!r} at frame {frame}: {error}") from error
            matrices = {bone.name: evaluated.pose.bones[bone.name].matrix.copy() for bone in bones}
            sampled = rows(matrices)
            if fit:
                palette = [matrices[bone.name] @ inv for bone, inv in zip(bones, inverse)]
                fit.sample(skin, cloth, palette, f"frame {frame}")
            for track, local in zip(tracks, sampled):
                track["keys"].append({"time": (frame - args.first_frame) / fps, "local": local})
    finally:
        scene.frame_set(original_frame, subframe=original_subframe)
    joints = [{"id": index, "parent": order[bone.parent.name] if bone.parent else None, "rest": local}
              for index, (bone, local) in enumerate(zip(bones, rest))]
    pack = {"version": 1, "skeletonID": args.skeleton_id, "mesh": mesh_bytes, "joints": joints,
            "influences": influences, "clip": {"duration": (count - 1) / fps, "tracks": tracks}}
    output = json.dumps(pack, separators=(",", ":"), sort_keys=True, allow_nan=False).encode() + b"\n"
    # Generated strings contain no structural punctuation. This is the same token
    # accounting that the runtime scan uses for this canonical output.
    tokens = sum(output.count(character) for character in (b"{", b"[", b",", b":")) + output.count(b'"') // 2
    if len(output) > 2 * 1024 * 1024 or tokens > 100_000:
        raise ValueError("Rig pack exceeds the lab file or JSON structure budget")
    return output, fit


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mesh", required=True)
    parser.add_argument("--armature", required=True)
    parser.add_argument("--skeleton-id", type=int, required=True)
    parser.add_argument("--first-frame", type=int, required=True)
    parser.add_argument("--last-frame", type=int, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--fit-body")
    parser.add_argument("--min-clearance-mm", type=float)
    parser.add_argument("--max-gap-mm", type=float)
    parser.add_argument("--max-seam-mm", type=float)
    parser.add_argument("--shape-preset")
    args = parser.parse_args(sys.argv[sys.argv.index("--") + 1:] if "--" in sys.argv else [])
    if not 0 <= args.skeleton_id < 2**64:
        parser.error("--skeleton-id must fit UInt64")
    if args.shape_preset is not None and not (args.shape_preset.isascii()
            and 1 <= len(args.shape_preset) <= 63
            and all(c.isalnum() or c in "_-" for c in args.shape_preset)):
        parser.error("Expected a 1-63 character ASCII shape preset ID using letters, digits, _ or -")
    low, high = args.min_clearance_mm, args.max_gap_mm
    if args.max_seam_mm is not None and not (args.fit_body and 0 <= args.max_seam_mm < math.inf):
        parser.error("--max-seam-mm requires --fit-body and a finite nonnegative distance")
    if any(value is not None for value in (args.fit_body, low, high)):
        if not (args.fit_body and args.fit_body != args.mesh and low is not None and high is not None
                and 0 <= low <= high and math.isfinite(high)):
            parser.error("Provide a distinct --fit-body and finite 0 <= --min-clearance-mm <= --max-gap-mm")
    try:
        output, fit = export_rig(args)
    except ValueError as error:
        if args.fit_body:
            raise ValueError(f"Garment {args.mesh!r} against {args.fit_body!r}: {error}") from error
        raise
    with tempfile.NamedTemporaryFile(dir=args.output.parent, prefix=".aegis-rig-", delete=False) as staged:
        staging = Path(staged.name)
        try:
            staged.write(output)
            staged.flush()
            os.link(staging, args.output)
        finally:
            staging.unlink()
    if fit:
        print(f"Fit samples={fit.samples} minClearanceMM={fit.minimum:.8g} maxGapMM={fit.maximum:.8g}")
        if fit.pairs:
            print(f"Seam edgePairs={len(fit.pairs) // 2} maxSeamMM={fit.max_seam:.8g}")
    print(f"Exported {len(output)} bytes to {args.output}")


if __name__ == "__main__":
    main()
