"""Fit the local M00 short cut to the clothed F00 alternate template.
Only hair surfaces and scalp pigments cross between the two ACL3 packs.
Use the resulting template with master-human.py in background Blender.
"""
import hashlib
from pathlib import Path
import runpy
import struct
import sys

import bpy
import numpy as np


def fit(source, target):
    lib = runpy.run_path(str(Path(__file__).with_name("character-wardrobe-blend.py")))
    recipient = source / 'F00-alt.acl'
    rest, maps, original = lib['decode'](recipient, 'F00')
    donor, other, short = lib['decode'](source/'M00.acl', 'M00')
    if len(maps) != 9 or len(other) != 9:
        raise ValueError('Use detailed wardrobe fits')

    def scalp(part):
        slot, n, size = struct.unpack_from('<3I',part)
        return slot == 5 or (slot == 6 and n % 34 == 0 and size == n//34*96)

    def pivot(j):
        return (np.array(j[11])+j[21])*.5

    def reshape(part):
        data = bytearray(part)
        _, count, _ = struct.unpack_from('<3I',data)
        rows = np.ndarray((count,6),'<f4',buffer=data,offset=12,strides=(52,4))
        # Align orbital centres. Preserve root weights and scalp clearance.
        scale = np.array([.975,.94,.958])
        rows[:,:3] = (rows[:,:3]-pivot(donor))*scale + pivot(rest) + [0,.09,-.12]
        normal = rows[:,3:]/scale
        rows[:,3:] = normal/np.linalg.norm(normal,axis=1)[:,None]
        return data

    hair = [reshape(p) for p in short if scalp(p)]
    if len(hair)!=sum(map(scalp,original)):
        raise ValueError('Incompatible groom')
    out = bytearray(recipient.read_bytes()[:336])
    for i,(edge,factors,pixels) in enumerate(maps):
        if i == 5:
            edge,factors,pixels = other[i]
        if i == 6:
            # Slot six shares scalp and brow. Only the top strip supplies hair.
            cut = 152*edge*4
            pixels = bytes(other[i][2][:cut])+bytes(pixels[cut:])
        out.extend(struct.pack('<I4f',edge,*factors))
        out.extend(pixels)
    pieces = iter(hair)
    for part in original:
        out.extend(next(pieces) if scalp(part) else part)
    out.extend(hashlib.sha256(out).digest())
    with (target/'F00-alt.acl').open('xb') as file:
        file.write(out)


if __name__ == '__main__':
    if not bpy.app.background:
        raise ValueError('Background only')
    fit(*map(Path,sys.argv[sys.argv.index('--')+1:]))
