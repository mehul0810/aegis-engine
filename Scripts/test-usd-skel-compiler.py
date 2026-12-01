#!/usr/bin/env python3
"""Exercise the USD compiler with synthetic stages and the AEGIS rig checker."""
import argparse
import base64
import json
from pathlib import Path
import subprocess
import sys
import tempfile

from pxr import Gf, Sdf, Usd, UsdGeom, UsdSkel, Vt

COMPILER = Path(__file__).with_name('compile-usd-skel.py')


def make_source(path, problem=None):
    stage = Usd.Stage.CreateNew(str(path))
    UsdGeom.SetStageUpAxis(stage, UsdGeom.Tokens.z)
    UsdGeom.SetStageMetersPerUnit(stage, 0.1)
    stage.SetTimeCodesPerSecond(24)
    UsdSkel.Root.Define(stage, '/Root')
    skeleton = UsdSkel.Skeleton.Define(stage, '/Root/Rig')
    skeleton.CreateJointsAttr(['root', 'root/tip'])
    rest = [Gf.Matrix4d(1), Gf.Matrix4d(1).SetTranslate(Gf.Vec3d(1, 0, 0))]
    if problem == 'shear':
        rest[1] = Gf.Matrix4d(1, .25, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 1, 0, 0, 1)
    skeleton.CreateRestTransformsAttr(rest)
    binds = rest.copy()
    if problem == 'bind': binds[1] = Gf.Matrix4d(1)
    skeleton.CreateBindTransformsAttr(binds)
    mesh = UsdGeom.Mesh.Define(stage, '/Root/Panel')
    mesh.CreateSubdivisionSchemeAttr(UsdGeom.Tokens.none)
    mesh.CreatePointsAttr([(-8, 0, -2), (8, 0, -2), (8, 0, 2), (-8, 0, 2)])
    mesh.CreateFaceVertexCountsAttr([4] if problem == 'quad' else [3, 3])
    mesh.CreateFaceVertexIndicesAttr([0, 1, 2, 0, 2, 3])
    mesh.CreateNormalsAttr([(0, -1, 0)] * 4)
    mesh.SetNormalsInterpolation(UsdGeom.Tokens.vertex)
    uv = UsdGeom.PrimvarsAPI(mesh).CreatePrimvar('st', Sdf.ValueTypeNames.TexCoord2fArray, UsdGeom.Tokens.vertex)
    uv.Set([(0, 0), (2 if problem == 'uv' else 1, 0), (1, 1), (0, 1)])
    mesh.CreateDisplayColorAttr([(0.8, 0.2, 0.05)])
    if problem == 'opacity': mesh.CreateDisplayOpacityAttr([float('nan')])
    binding = UsdSkel.BindingAPI.Apply(mesh.GetPrim())
    binding.CreateSkeletonRel().SetTargets(['/Root/Rig'])
    # Reverse the local influence order and require the compiler to remap it.
    binding.CreateJointsAttr(['root/tip', 'root/tip'] if problem == 'duplicate' else ['root/tip', 'root'])
    width = 5 if problem == 'weights' else 1
    indices = binding.CreateJointIndicesPrimvar(False, width)
    weights = binding.CreateJointWeightsPrimvar(False, width)
    indices.Set(([1, 0, 0, 1] if width == 1 else [1]*20))
    weights.Set(([1.0]*4 if width == 1 else [.2]*20))
    animation = UsdSkel.Animation.Define(stage, '/Root/Walk')
    # Reverse animation order independently of the binding order.
    animation.CreateJointsAttr(['root/tip', 'root'])
    translations = animation.CreateTranslationsAttr()
    rotations = animation.CreateRotationsAttr()
    scales = animation.CreateScalesAttr()
    for time, height in [(1, 0), (3, 6)]:
        translations.Set(Vt.Vec3fArray([Gf.Vec3f(1, 0, height), Gf.Vec3f(0)]), time)
        rotations.Set(Vt.QuatfArray([Gf.Quatf(1), Gf.Quatf(1)]), time)
        scales.Set(Vt.Vec3hArray([Gf.Vec3h(1), Gf.Vec3h(1)]), time)
    if problem == 'axis':
        mesh.AddTranslateOp().Set(Gf.Vec3d(1, 0, 0))
    if problem == 'ancestor':
        translate = UsdGeom.Xformable(stage.GetPrimAtPath('/Root')).AddTranslateOp()
        translate.Set(Gf.Vec3d(0), 1)
        translate.Set(Gf.Vec3d(1, 0, 0), 3)
    if problem == 'external':
        stage.GetRootLayer().subLayerPaths.append('other.usda')
    if problem == 'reference':
        stage.DefinePrim('/Referenced').GetReferences().AddReference('other.usdc')
    stage.GetRootLayer().Save()


def run(command, success=True):
    result = subprocess.run(command, text=True, capture_output=True, timeout=60)
    if (result.returncode == 0) != success:
        raise AssertionError(f'Unexpected result {result.returncode}: {result.stdout}\n{result.stderr}')
    return result


def verify(directory, demo):
    source = directory/'source.usda'
    make_source(source)
    out = directory/'rig.json'
    command = [sys.executable, str(COMPILER), str(source), '--mesh', '/Root/Panel',
               '--skeleton', '/Root/Rig', '--animation', '/Root/Walk', '--skeleton-id', '77',
               '--start', '1', '--end', '3', '--output']
    run(command + [str(out)])
    first = out.read_bytes()
    run(command + [str(out)], success=False)
    assert out.read_bytes() == first
    second = directory/'second.json'
    run(command + [str(second)])
    assert second.read_bytes() == first
    binary = directory/'source.usdc'
    source_stage = Usd.Stage.Open(str(source))
    assert source_stage.GetRootLayer().Export(str(binary))
    binary_command = command.copy()
    binary_command[2] = str(binary)
    binary_output = directory/'binary.json'
    run(binary_command + [str(binary_output)])
    assert binary_output.read_bytes() == first
    pack = json.loads(first)
    mesh = json.loads(base64.b64decode(pack['mesh']))
    assert [row[6:] for row in mesh['vertices']] == [[0, 0], [1, 0], [1, 1], [0, 1]]
    assert pack['influences'][0]['joints'][0] == 0
    assert pack['influences'][1]['joints'][0] == 1
    assert abs(pack['clip']['duration'] - 2/24) < 1e-8
    assert abs(pack['clip']['tracks'][1]['keys'][-1]['local'][1] - .6) < 1e-6
    report = json.loads(run([str(demo), '--rig-pack-check', str(out)]).stdout)
    assert (report['joints'], report['vertices'], report['keyframes'], report['endpointsDiffer']) == (2, 4, 6, True)
    for problem in ('bind', 'weights', 'axis', 'quad', 'uv', 'shear', 'opacity', 'duplicate', 'ancestor', 'external', 'reference'):
        bad = directory / (problem+'.usda')
        make_source(bad, problem)
        bad_command = command.copy()
        bad_command[2] = str(bad)
        target = directory / (problem+'.json')
        run(bad_command + [str(target)], success=False)
        assert not target.exists()
    long_command = command.copy()
    long_command[long_command.index('--end')+1] = '3000'
    target = directory/'too-many-keys.json'
    run(long_command + [str(target)], success=False)
    assert not target.exists()
    print(f'USD positive, deterministic, remap, axis, bind and budget checks passed: {out}')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('demo', type=Path)
    parser.add_argument('--output-dir', type=Path)
    args = parser.parse_args()
    if args.output_dir:
        args.output_dir.mkdir()
        verify(args.output_dir.resolve(), args.demo.resolve())
    else:
        with tempfile.TemporaryDirectory() as directory:
            verify(Path(directory), args.demo.resolve())


if __name__ == '__main__':
    main()
