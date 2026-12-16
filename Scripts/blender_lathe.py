"""Blender Python helper for origin-centred, UV-mapped rotational props.

A trusted local author supplies a finite (radius, height) profile in metres.
Creates a mesh datablock only after checking the triangle budget. Caps use
flat normals; side rings share radial normals within each segment of the
profile. Consumers choose tessellation and attach materials before export.
"""
import math


def lathe(name, profile, segments, max_triangles):
    if not isinstance(segments, int) or not 3 <= segments <= 128:
        raise ValueError("invalid radial subdivision")
    if not 2 <= len(profile) <= 64 or not 1 <= max_triangles <= 1365:
        raise ValueError("invalid profile or triangle budget")
    required = 2 * (len(profile) * segments - 2)
    if required > max_triangles:
        raise ValueError("triangle budget exceeded")
    for i, (radius, height) in enumerate(profile):
        if not 0.0001 <= radius <= 100 or not -100 <= height <= 100:
            raise ValueError("invalid profile dimensions")
        if i and height - profile[i - 1][1] < 0.0001:
            raise ValueError("rings must rise in height")

    import bpy
    points, faces, uv = [], [], []
    for i, (radius, height) in enumerate(profile):
        for j in range(segments):
            a = math.tau*j/segments
            points.append((radius*math.cos(a), radius*math.sin(a), height))
            if i:
                start = (i-1)*segments
                x, y = start+j, start+(j+1)%segments
                faces.append((x, y, y+segments, x+segments))
                u, v = j/segments, (j+1)/segments
                lo, hi = (i-1)/(len(profile)-1), i/(len(profile)-1)
                uv.extend([(u,lo), (v,lo), (v,hi), (u,hi)])
    for ring in (tuple(reversed(range(segments))), tuple(range(len(points)-segments, len(points)))):
        faces.append(ring)
        radius = profile[0 if ring[0] < segments else -1][0]
        uv.extend((0.5+points[k][0]/(2*radius), 0.5+points[k][1]/(2*radius)) for k in ring)
    mesh = bpy.data.meshes.new(name)
    mesh.from_pydata(points, [], faces)
    if mesh.validate():
        raise ValueError("invalid generated mesh")
    mesh.update()
    layer = mesh.uv_layers.new(name="UVMap")
    for i, pair in enumerate(uv):
        layer.data[i].uv = pair
    for polygon in mesh.polygons:
        polygon.use_smooth = polygon.index < len(faces)-2
    for edge in mesh.edges:
        edge.use_edge_sharp = edge.vertices[0]//segments == edge.vertices[1]//segments
    return mesh
