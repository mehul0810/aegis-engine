#!/usr/bin/env python3
"""Compile a trusted local, single-layer UsdSkel subset to an AEGIS rig pack."""
import argparse
import base64
import hashlib
import json
import math
import os
from pathlib import Path
import sys
import tempfile

from pxr import Gf, Sdf, Usd, UsdGeom, UsdSkel

MAX_SOURCE_BYTES = 64 * 1024 * 1024
MAX_OUTPUT_BYTES = 2 * 1024 * 1024
MAX_TOKENS = 100_000
IDENTITY = Gf.Matrix4d(1)


def close(a, b, tolerance=1e-5):
    return max(abs(a[i][j] - b[i][j]) for i in range(4) for j in range(4)) <= tolerance


def finite(values):
    return all(math.isfinite(float(value)) for value in values)


def transform_row(matrix, axes, unit):
    # Gf uses row vectors. Conjugate the basis before decomposing to AEGIS TRS.
    matrix = axes.GetInverse() * matrix * axes
    matrix.SetTranslateOnly(matrix.ExtractTranslation() * unit)
    if not finite(matrix[i][j] for i in range(4) for j in range(4)):
        raise ValueError('Nonfinite joint transform')
    transform = Gf.Transform(matrix)
    scale = transform.GetScale()
    reconstructed = Gf.Transform()
    reconstructed.SetTranslation(transform.GetTranslation())
    reconstructed.SetRotation(transform.GetRotation())
    reconstructed.SetScale(scale)
    if min(scale) <= 0 or not close(matrix, reconstructed.GetMatrix()):
        raise ValueError('Joint transform must be positive-scale TRS without shear')
    quaternion = transform.GetRotation().GetQuat()
    imaginary = quaternion.GetImaginary()
    row = [*transform.GetTranslation(), *imaginary, quaternion.GetReal(), *scale]
    if not finite(row):
        raise ValueError('Nonfinite joint transform')
    return [float(value) for value in row]


def static_attr(attribute, label):
    if attribute.GetNumTimeSamples():
        raise ValueError(f'{label} must not be time varying')
    value = attribute.Get()
    if value is None:
        raise ValueError(f'Missing {label}')
    return value


def compile_stage(args):
    source = args.source.resolve(strict=True)
    if source.suffix.lower() not in ('.usd', '.usda', '.usdc') or not source.is_file():
        raise ValueError('Expected a local USD, USDA or USDC file')
    if source.stat().st_size > MAX_SOURCE_BYTES:
        raise ValueError('Source exceeds 64 MiB')
    digest = hashlib.sha256(source.read_bytes()).hexdigest()
    layer = Sdf.Layer.FindOrOpen(str(source))
    if not layer:
        raise ValueError('Cannot open USD layer')
    if layer.subLayerPaths or layer.GetExternalReferences():
        raise ValueError('External layers and assets are outside this subset')
    stage = Usd.Stage.Open(layer, load=Usd.Stage.LoadNone)
    if not stage:
        raise ValueError('Cannot open USD stage')
    mesh = UsdGeom.Mesh.Get(stage, args.mesh)
    skeleton = UsdSkel.Skeleton.Get(stage, args.skeleton)
    animation = UsdSkel.Animation.Get(stage, args.animation)
    if not mesh or not skeleton or not animation:
        raise ValueError('Mesh, Skeleton and SkelAnimation paths must name matching prims')
    if mesh.GetSubdivisionSchemeAttr().Get() != UsdGeom.Tokens.none:
        raise ValueError('Mesh must be triangulated with subdivisionScheme none')
    if mesh.GetOrientationAttr().Get() != UsdGeom.Tokens.rightHanded:
        raise ValueError('Only right-handed face winding is supported')
    if mesh.GetHoleIndicesAttr().Get():
        raise ValueError('Mesh holes are outside this subset')
    if mesh.GetNormalsInterpolation() not in (UsdGeom.Tokens.vertex, UsdGeom.Tokens.varying):
        raise ValueError('Normals must use vertex interpolation')
    for prim in (mesh.GetPrim(), skeleton.GetPrim()):
        while prim and not prim.IsPseudoRoot():
            xformable = UsdGeom.Xformable(prim)
            if xformable and xformable.TransformMightBeTimeVarying():
                raise ValueError('Animated prim or ancestor transforms are outside this subset')
            prim = prim.GetParent()
    xforms = UsdGeom.XformCache()
    if not close(xforms.GetLocalToWorldTransform(mesh.GetPrim()),
                 xforms.GetLocalToWorldTransform(skeleton.GetPrim())):
        raise ValueError('Mesh and skeleton transforms must be aligned')
    binding = UsdSkel.BindingAPI(mesh.GetPrim())
    target = binding.GetInheritedSkeleton()
    if not target or target.GetPath() != skeleton.GetPath():
        raise ValueError('Mesh must bind to the named skeleton')
    geom_bind = binding.GetGeomBindTransformAttr().Get() or IDENTITY
    if not close(geom_bind, IDENTITY):
        raise ValueError('Only identity geomBindTransform is supported')
    method = binding.GetSkinningMethodAttr().Get()
    if method and method != UsdSkel.Tokens.classicLinear:
        raise ValueError('Only classic linear skinning is supported')
    if binding.GetBlendShapesAttr().Get() or binding.GetBlendShapeTargetsRel().GetTargets():
        raise ValueError('Blend shapes are outside this subset')

    up = UsdGeom.GetStageUpAxis(stage)
    if up not in (UsdGeom.Tokens.y, UsdGeom.Tokens.z):
        raise ValueError('Expected Y-up or Z-up stage')
    unit = UsdGeom.GetStageMetersPerUnit(stage)
    if not math.isfinite(unit) or not 1e-6 <= unit <= 1000:
        raise ValueError('Invalid stage metres-per-unit')
    axes = IDENTITY if up == UsdGeom.Tokens.y else Gf.Matrix4d(
        1, 0, 0, 0, 0, 0, -1, 0, 0, 1, 0, 0, 0, 0, 0, 1)

    joints = list(static_attr(skeleton.GetJointsAttr(), 'skeleton joints'))
    rests = list(static_attr(skeleton.GetRestTransformsAttr(), 'rest transforms'))
    binds = list(static_attr(skeleton.GetBindTransformsAttr(), 'bind transforms'))
    if not 1 <= len(joints) <= 256 or len(rests) != len(joints) or len(binds) != len(joints):
        raise ValueError('Expected 1 to 256 joints and matching rest and bind transforms')
    lookup = {str(name): i for i, name in enumerate(joints)}
    if len(lookup) != len(joints):
        raise ValueError('Duplicate skeleton joint paths')
    parents = []
    globals_ = []
    for index, (name, rest, bind) in enumerate(zip(joints, rests, binds)):
        name = str(name)
        path = Sdf.Path(name)
        if not path.IsPrimPath() or path.IsAbsolutePath() or not name:
            raise ValueError('Joint names must be relative prim paths')
        parent_name = name.rpartition('/')[0]
        parent = lookup.get(parent_name) if parent_name else None
        if parent_name and (parent is None or parent >= index):
            raise ValueError('Joint parents must precede children')
        parents.append(parent)
        global_ = rest * globals_[parent] if parent is not None else rest
        globals_.append(global_)
        if not close(global_, bind):
            raise ValueError('Bind transforms must match the global rest pose')
    rest_rows = [transform_row(matrix, axes, unit) for matrix in rests]

    points = static_attr(mesh.GetPointsAttr(), 'points')
    normals = static_attr(mesh.GetNormalsAttr(), 'normals')
    counts = static_attr(mesh.GetFaceVertexCountsAttr(), 'face counts')
    indices = static_attr(mesh.GetFaceVertexIndicesAttr(), 'face indices')
    if not 3 <= len(points) <= 4096 or len(normals) != len(points):
        raise ValueError('Expected 3 to 4096 vertices with matching normals')
    if not 1 <= len(counts) <= 4096 or any(count != 3 for count in counts) or len(indices) != len(counts)*3:
        raise ValueError('Expected 1 to 4096 triangles')
    if any(index < 0 or index >= len(points) for index in indices):
        raise ValueError('Face index out of range')
    uv_primvar = UsdGeom.PrimvarsAPI(mesh).GetPrimvar('st')
    uv = None
    if uv_primvar and uv_primvar.HasValue():
        if uv_primvar.IsIndexed() or uv_primvar.GetInterpolation() != UsdGeom.Tokens.vertex:
            raise ValueError('Texture coordinates must be non-indexed per vertex')
        uv = static_attr(uv_primvar.GetAttr(), 'texture coordinates')
        if len(uv) != len(points) or any(not finite(pair) or any(x < 0 or x > 1 for x in pair) for pair in uv):
            raise ValueError('Texture coordinates must match vertices and lie within 0...1')
    vertices = []
    for index, (point, normal) in enumerate(zip(points, normals)):
        p = axes.TransformDir(Gf.Vec3d(*point)) * unit
        n = axes.TransformDir(Gf.Vec3d(*normal))
        if not finite([*p, *n]) or n.GetLength() < 1e-8:
            raise ValueError('Invalid position or normal')
        n.Normalize()
        vertices.append([*p, *n, *(uv[index] if uv is not None else (0, 0))])
    for a, b, c in zip(indices[::3], indices[1::3], indices[2::3]):
        va, vb, vc = (Gf.Vec3d(*vertices[i][:3]) for i in (a, b, c))
        if Gf.Cross(vb - va, vc - va).GetLength() ** 2 <= 1e-10:
            raise ValueError('Degenerate triangle')

    joint_indices = binding.GetJointIndicesPrimvar()
    joint_weights = binding.GetJointWeightsPrimvar()
    if (not joint_indices or not joint_weights or joint_indices.IsIndexed() or joint_weights.IsIndexed()
            or joint_indices.GetInterpolation() != UsdGeom.Tokens.vertex
            or joint_weights.GetInterpolation() != UsdGeom.Tokens.vertex):
        raise ValueError('Expected non-indexed per-vertex skin primvars')
    width = joint_indices.GetElementSize()
    if width != joint_weights.GetElementSize() or not 1 <= width <= 4:
        raise ValueError('Expected one to four influences per vertex')
    ji = static_attr(joint_indices.GetAttr(), 'joint indices')
    jw = static_attr(joint_weights.GetAttr(), 'joint weights')
    if len(ji) != len(points) * width or len(jw) != len(ji):
        raise ValueError('Skin primvar lengths do not match vertices')
    joint_order = binding.GetJointsAttr().Get()
    if joint_order:
        if (len(joint_order) > 256 or len(set(map(str, joint_order))) != len(joint_order)
                or any(str(name) not in lookup for name in joint_order)):
            raise ValueError('Duplicate or unknown skin joint path')
        remap = [lookup[str(name)] for name in joint_order]
    else:
        remap = list(range(len(joints)))
    influences = []
    for vertex in range(len(points)):
        pairs = []
        for index, weight in zip(ji[vertex*width:(vertex+1)*width], jw[vertex*width:(vertex+1)*width]):
            if index < 0 or index >= len(remap) or not math.isfinite(weight) or weight < 0:
                raise ValueError('Invalid joint index or weight')
            if weight > 0:
                pairs.append((remap[index], float(weight)))
        total = sum(weight for _, weight in pairs)
        if total <= 0 or not math.isfinite(total):
            raise ValueError('Vertex has no positive joint influence')
        influences.append({'joints': [index for index, _ in pairs] + [0]*(4-len(pairs)),
                           'weights': [weight/total for _, weight in pairs] + [0]*(4-len(pairs))})

    color = mesh.GetDisplayColorAttr().Get() or [Gf.Vec3f(1, 1, 1)]
    opacity = mesh.GetDisplayOpacityAttr().Get() or [1]
    if (len(color) != 1 or len(opacity) != 1 or not finite(opacity)
            or abs(opacity[0]-1) > 1e-6 or not finite(color[0])):
        raise ValueError('Expected one opaque display color')
    if any(value < 0 or value > 1 for value in color[0]):
        raise ValueError('Display color must be within 0...1')
    static = {'version':3, 'vertices':vertices, 'indices':list(indices), 'linearColor':list(color[0]),
              'metallicRoughness':{'metallic':0, 'roughness':0.8}}
    encoded = json.dumps(static, separators=(',', ':'), allow_nan=False).encode()
    if len(encoded) > 768 * 1024:
        raise ValueError('Static mesh exceeds its byte limit')
    count = args.end - args.start + 1
    if count < 2 or count * len(joints) > 4096:
        raise ValueError('Expected at least two samples and at most 4096 sampled joint keys')
    tcps = stage.GetTimeCodesPerSecond()
    if not math.isfinite(tcps) or tcps <= 0:
        raise ValueError('Invalid stage timeCodesPerSecond')
    cache = UsdSkel.Cache()
    query = cache.GetAnimQuery(animation)
    if not query:
        raise ValueError('Cannot evaluate animation')
    animation_order = [str(name) for name in query.GetJointOrder()]
    if len(set(animation_order)) != len(animation_order) or any(name not in lookup for name in animation_order):
        raise ValueError('Animation contains duplicate or unknown joints')
    tracks = [{'joint':i, 'keys':[]} for i in range(len(joints))]
    for sample in range(args.start, args.end+1):
        evaluated = query.ComputeJointLocalTransforms(Usd.TimeCode(sample))
        if len(evaluated) != len(animation_order):
            raise ValueError('Animation sample does not match its joint order')
        local = list(rests)
        for name, matrix in zip(animation_order, evaluated):
            local[lookup[name]] = matrix
        for track, matrix in zip(tracks, local):
            track['keys'].append({'time':(sample-args.start)/tcps, 'local':transform_row(matrix, axes, unit)})
    pack = {'version':1, 'skeletonID':args.skeleton_id,
            'mesh':base64.b64encode(encoded).decode('ascii'),
            'joints':[{'id':i, 'parent':parents[i], 'rest':rest_rows[i]} for i in range(len(joints))],
            'influences':influences,
            'clip':{'duration':(count-1)/tcps, 'tracks':tracks}}
    output = json.dumps(pack, separators=(',', ':'), sort_keys=True, allow_nan=False).encode() + b'\n'
    tokens = sum(output.count(character) for character in (b'{', b'[', b',', b':')) + output.count(b'"')//2
    if len(output) > MAX_OUTPUT_BYTES or tokens > MAX_TOKENS:
        raise ValueError('Output exceeds the lab byte or JSON structure budget')
    return output, digest


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', type=Path)
    parser.add_argument('--mesh', required=True, help='Absolute USD Mesh prim path')
    parser.add_argument('--skeleton', required=True, help='Absolute USD Skeleton prim path')
    parser.add_argument('--animation', required=True, help='Absolute USD SkelAnimation prim path')
    parser.add_argument('--skeleton-id', type=int, required=True)
    parser.add_argument('--start', type=int, required=True, help='First inclusive USD time code')
    parser.add_argument('--end', type=int, required=True, help='Last inclusive USD time code')
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    if not 0 <= args.skeleton_id < 2**64 or not -1_000_000 <= args.start <= args.end <= 1_000_000:
        parser.error('Invalid skeleton ID or sample range')
    try:
        output, digest = compile_stage(args)
        with tempfile.NamedTemporaryFile(dir=args.output.parent, prefix='.aegis-usd-', delete=False) as staged:
            staging = Path(staged.name)
            try:
                staged.write(output)
                staged.flush()
                os.link(staging, args.output)
            finally:
                staging.unlink()
        print(json.dumps({'output':str(args.output), 'sourceSHA256':digest, 'bytes':len(output)}))
    except (OSError, ValueError, RuntimeError) as error:
        print(f'USD rig compilation failed: {error}', file=sys.stderr)
        raise SystemExit(1)


if __name__ == '__main__':
    main()
