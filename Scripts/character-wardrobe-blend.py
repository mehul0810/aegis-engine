"""Rebuild editable bind-pose geometry from a trusted local --wardrobe cook.

Use background Blender with --factory-startup --disable-autoexec, then pass
-- DIRECTORY NEW_OUTPUT_DIRECTORY. Textures are embedded. No source meshes,
unmasked skin, scene data or external references are loaded from the user.
"""
import hashlib
import math
from pathlib import Path
import runpy
import struct
import sys

import bpy
import numpy as np
from mathutils import Vector

cook = runpy.run_path(str(Path(__file__).with_name('cook-character-lab.py')))
wardrobe = runpy.run_path(str(Path(__file__).with_name('character-wardrobe.py')))
SLOTS = ('Face', 'Skin', 'Outfit', 'Shoes', 'Eyes', 'Hair', 'Brows', 'Hands', 'Lashes')
LAYOUTS = {
    b'ACL2': (1024, 512, 1024, 512, 256, 512, 0),
    b'ACL3': (1024, 512, 1024, 512, 512, 1024, 512, 1024, 0),
}


def decode(path, actor):
    if not path.is_file() or path.stat().st_size > 32 << 20:
        raise ValueError('Expected a local ACL2 or ACL3 file')
    with path.open('rb') as stream:
        data = stream.read((32 << 20)+1)
    layout = LAYOUTS.get(data[:4])
    if (not layout or not 368 <= len(data) <= 32 << 20 or data[4:7] != actor.encode()
            or not 145 <= struct.unpack_from('<f', data, 8)[0] <= 205
            or not 7 <= data[7] <= 24 or hashlib.sha256(data[:-32]).digest() != data[-32:]):
        raise ValueError('Unexpected wardrobe file')
    view = memoryview(data)[:-32]
    joints = list(struct.iter_unpack('<3f', view[12:336]))
    if not all(abs(v) <= 220 for joint in joints for v in joint):
        raise ValueError('Invalid joint')
    offset, maps, parts = 336, [], []
    for required in layout:
        if offset+20+4*required*required > len(view):
            raise ValueError('Incomplete material')
        edge, *factors = struct.unpack_from('<I4f', view, offset)
        if edge != required or not all(0 <= v <= 1 for v in factors):
            raise ValueError('Invalid material')
        end = offset+20+4*edge*edge
        maps.append((edge, factors, view[offset+20:end]))
        offset = end
    for _ in range(data[7]):
        if offset+12 > len(view):
            raise ValueError('Missing mesh header')
        _, vertices, indices = struct.unpack_from('<3I', view, offset)
        end = offset+12+52*vertices+2*indices
        if end > len(view):
            raise ValueError('Incomplete mesh')
        parts.append(view[offset:end])
        offset = end
    if offset != len(view):
        raise ValueError('Unexpected data')
    wardrobe['surfaces'](parts, len(layout))
    return joints, maps, parts


def blender_point(p):
    return Vector((p[0], -p[2], p[1]))*.01


def armature(scene, name, joints, x):
    # Same parent order as CharacterLabAsset. The roll and lengths of
    # terminal bones are display aids. The pack stores joint positions only.
    parents = [None, 0, 1, 2, 3]
    for i in (5, 15):
        parents.extend((0, i, i+1, 2, i+3, i+4, 4, 4, 4, 4))
    parents.extend((4, 4))
    rig = bpy.data.objects.new(name, bpy.data.armatures.new(name))
    scene.collection.objects.link(rig)
    rig.location.x = x
    bpy.context.view_layer.objects.active = rig
    bpy.ops.object.mode_set(mode='EDIT')
    bones = []
    for i, joint in enumerate(joints):
        bone = rig.data.edit_bones.new(cook['JOINTS'][i])
        bone.head = blender_point(joint)
        bone.tail = (blender_point(joints[parents.index(i)]) if i in parents
                     else bone.head + Vector((0, 0, .012)))
        if parents[i] is not None:
            bone.parent = bones[parents[i]]
        bones.append(bone)
    bpy.ops.object.mode_set(mode='OBJECT')
    rig.data.display_type = 'STICK'
    return rig


def material(name, slot, detailed, edge, factors, pixels):
    mat = bpy.data.materials.new(name)
    nodes, links = mat.node_tree.nodes, mat.node_tree.links
    shader = nodes.get('Principled BSDF')
    shader.inputs['Roughness'].default_value = factors[3]
    shader.inputs['Base Color'].default_value = (*factors[:3], 1)
    if edge:
        fiber = detailed and slot in ('Hair', 'Brows')
        skin = detailed and slot in ('Face', 'Skin', 'Hands')
        eye = detailed and slot == 'Eyes'
        image = bpy.data.images.new(name, width=edge, height=edge, alpha=fiber or skin or eye)
        if skin or eye:
            image.alpha_mode = 'CHANNEL_PACKED'
        # Byte-backed generated sRGB images use normalized channel values.
        rows = np.frombuffer(pixels, np.uint8).reshape(edge, edge, 4)
        image.pixels.foreach_set((rows[::-1].astype(np.float32)/255).ravel())
        image.pack()
        texture = nodes.new('ShaderNodeTexImage')
        texture.image = image
        texture.location = (-920, 300)
        texture.extension = 'EXTEND'
        nodes.active = texture
        tint = nodes.new('ShaderNodeMixRGB')
        tint.location = (-480, 300)
        tint.blend_type = 'MULTIPLY'
        tint.inputs[0].default_value = 1
        tint.inputs[2].default_value = (*factors[:3], 1)
        links.new(texture.outputs['Color'], tint.inputs[1])
        links.new(tint.outputs[0], shader.inputs['Base Color'])
        # Translate the packed channels in Portrait.metal to editable
        # Principled controls. Cycles lighting is a separate review path.
        if fiber:
            cut = nodes.new('ShaderNodeMath')
            cut.operation = 'LESS_THAN'
            cut.label = 'Discard below 0.31'
            cut.location = (-520, -40)
            cut.inputs[1].default_value = .31
            links.new(texture.outputs['Alpha'], cut.inputs[0])
            keep = nodes.new('ShaderNodeMath')
            keep.operation = 'SUBTRACT'
            keep.location = (-320, -40)
            keep.inputs[0].default_value = 1
            links.new(cut.outputs[0], keep.inputs[1])
            links.new(keep.outputs[0], shader.inputs['Alpha'])
            shader.inputs['Sheen Weight'].default_value = .08
        elif skin:
            roughness = nodes.new('ShaderNodeClamp')
            roughness.location = (-480, -40)
            roughness.label = 'Skin roughness'
            roughness.inputs['Min'].default_value = .32
            roughness.inputs['Max'].default_value = .85
            links.new(texture.outputs['Alpha'], roughness.inputs['Value'])
            links.new(roughness.outputs[0], shader.inputs['Roughness'])
            shader.inputs['Subsurface Weight'].default_value = .065
            shader.inputs['Subsurface Scale'].default_value = .0015
            relief = nodes.new('ShaderNodeBump')
            relief.location = (-480, -280)
            relief.inputs['Strength'].default_value = .15
            relief.inputs['Distance'].default_value = .00008
            links.new(texture.outputs['Alpha'], relief.inputs['Height'])
            links.new(relief.outputs[0], shader.inputs['Normal'])
        elif eye:
            links.new(texture.outputs['Alpha'], shader.inputs['Coat Weight'])
            shader.inputs['Coat Roughness'].default_value = .17
        elif slot == 'Outfit':
            shader.inputs['Sheen Weight'].default_value = .12
    return mat


def add_part(collection, rig, materials, part):
    slot, count, _ = struct.unpack_from('<3I', part)
    rows = list(struct.iter_unpack('<6f4B6f', part[12:12+52*count]))
    faces = list(struct.iter_unpack('<3H', part[12+52*count:]))
    if any(max(row[6:10]) >= 27 or not all(0 <= v <= 1 for v in row[10:])
           or abs(sum(row[10:14])-1) > .0001 or
           not .99 <= math.sqrt(sum(v*v for v in row[3:6])) <= 1.01 for row in rows):
        raise ValueError('Invalid normals, UV or influences')
    mesh = bpy.data.meshes.new(collection.name+' '+SLOTS[slot])
    mesh.from_pydata([blender_point(row) for row in rows], [], faces)
    mesh.materials.append(materials[slot])
    uv = mesh.uv_layers.new()
    for loop in mesh.loops:
        row = rows[loop.vertex_index]
        uv.data[loop.index].uv = (row[14], 1-row[15])
    mesh.polygons.foreach_set('use_smooth', [True]*len(faces))
    mesh.normals_split_custom_set_from_vertices([(r[3], -r[5], r[4]) for r in rows])
    mesh.update()
    obj = bpy.data.objects.new(mesh.name, mesh)
    collection.objects.link(obj)
    obj.parent = rig
    groups = [obj.vertex_groups.new(name=name) for name in cook['JOINTS']]
    for index, row in enumerate(rows):
        for joint, weight in zip(row[6:10], row[10:14]):
            if weight:
                groups[joint].add([index], weight, 'REPLACE')
    obj.modifiers.new('ACL skin', 'ARMATURE').object = rig


def studio(scene):
    # One shared light rig and two fixed cameras for comparison across outfits.
    scene.render.engine = 'CYCLES'
    scene.cycles.device = 'CPU'
    scene.cycles.samples = 32
    scene.cycles.use_denoising = True
    scene.render.resolution_x = 1920
    scene.render.resolution_y = 1080
    scene.render.resolution_percentage = 100
    scene.world = bpy.data.worlds.new('Slate')
    scene.world.color = (.066, .084, .11)
    def aim(data, position, target):
        obj = bpy.data.objects.new(data.name, data)
        scene.collection.objects.link(obj)
        obj.location = position
        obj.rotation_euler = (Vector(target)-obj.location).to_track_quat('-Z', 'Y').to_euler()
        return obj
    for name, position, energy, size, color in [
            ('Softbox', (-2.1, -3.1, 3.7), 370, 3.5, (1, .89, .79)),
            ('Fill', (2.6, -2.8, 2.1), 205, 3.0, (.76, .87, 1)),
            ('Rim', (1, 2, 3.5), 480, 2.7, (.83, .91, 1))]:
        lamp = bpy.data.lights.new(name, 'AREA')
        lamp.energy, lamp.size, lamp.color = energy, size, color
        aim(lamp, position, (0, 0, 1.15))
    full = bpy.data.cameras.new('Wardrobe')
    full.type, full.ortho_scale = 'ORTHO', 4.45
    scene.camera = aim(full, (0, -7, .94), (0, 0, .94))
    close = bpy.data.cameras.new('F00 portrait')
    close.lens = 90
    aim(close, (.44, -1.46, 1.57), (0, 0, 1.53))


def main(source, output):
    if not bpy.app.background:
        raise ValueError('Use a separate background Blender process')
    # Start with new, empty in-memory data so saving a normal project
    # cannot include unrelated files or startup objects.
    bpy.ops.wm.read_factory_settings(use_empty=True)
    scene = bpy.context.scene
    scene.name = 'AEGIS Character Lab'
    slot_count = None
    for index, actor in enumerate(wardrobe['ALTERNATES']):
        for suffix in ('', '-alt'):
            name = actor+suffix
            joints, maps, parts = decode(source/(name+'.acl'), actor)
            if slot_count is not None and len(maps) != slot_count:
                raise ValueError('Mixed ACL2 and ACL3 wardrobes')
            slot_count = len(maps)
            if not suffix:
                rest = joints
                rig = armature(scene, actor, rest, (index-1)*1.45)
            elif joints != rest:
                raise ValueError('Incompatible wardrobe rig')
            collection = bpy.data.collections.new(name)
            scene.collection.children.link(collection)
            materials = [material(name+' '+slot, slot, slot_count == 9, *values)
                         for slot, values in zip(SLOTS, maps)]
            for part in parts:
                add_part(collection, rig, materials, part)
            collection.hide_render = collection.hide_viewport = bool(suffix)
    studio(scene)
    for area in bpy.context.screen.areas:
        if area.type == 'VIEW_3D':
            view = area.spaces.active
            view.overlay.show_overlays = False
            view.shading.type = 'MATERIAL'
            view.shading.use_scene_lights = True
            view.shading.use_scene_world = True
            view.region_3d.view_rotation = (.70710678, .70710678, 0, 0)
            view.region_3d.view_location = (0, 0, .95)
            view.region_3d.view_distance = 3.4
            view.region_3d.view_perspective = 'ORTHO'
    output.mkdir()
    # Background factory session only. Avoid writing desktop thumbnails.
    bpy.context.preferences.filepaths.file_preview_type = 'NONE'
    result = bpy.ops.wm.save_as_mainfile(filepath=str(output/'Character Lab.blend'),
                                         compress=True, check_existing=True)
    if 'FINISHED' not in result:
        raise ValueError('Unable to save the editable wardrobe')


if __name__ == '__main__':
    main(*map(Path, sys.argv[sys.argv.index('--')+1:]))
