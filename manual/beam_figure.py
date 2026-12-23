"""Draw the result of the example from cantilever.frd: python beam_figure.py cantilever.frd OUT.png"""
import sys

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np
from matplotlib.collections import LineCollection, PolyCollection

SCALE = 60
nodes, elements, fields = {}, [], {}
block = None
with open(sys.argv[1]) as frd:
    for line in frd:
        if line.startswith("    2C"):
            block = nodes
        elif line.startswith("    3C"):
            block = elements
        elif line.startswith(" -4"):
            block = fields.setdefault(line.split()[1], {})
        elif line.startswith(" -3"):
            block = None
        elif line.startswith(" -1") and block is not None and block is not elements:
            values = line[13:].rstrip("\n")
            block[int(line[3:13])] = np.array([float(values[i:i + 12]) for i in range(0, len(values), 12)])
        elif line.startswith(" -1") and block is elements:
            elements.append([])
        elif line.startswith(" -2") and block is elements:
            elements[-1] += map(int, line[3:].split())

moved = {n: x + SCALE * fields["DISP"][n][:3] for n, x in nodes.items()}


def mises(node):
    xx, yy, zz, xy, yz, zx = fields["STRESS"][node]
    return np.sqrt(((xx - yy) ** 2 + (yy - zz) ** 2 + (zz - xx) ** 2) / 2 + 3 * (xy ** 2 + yz ** 2 + zx ** 2))


# The corners and the nodes halfway the edges of each face of a 20-node brick, as an .frd lists them.
FACES = [(0, 8, 1, 9, 2, 10, 3, 11), (4, 16, 5, 17, 6, 18, 7, 19), (0, 8, 1, 13, 5, 16, 4, 12),
         (1, 9, 2, 14, 6, 17, 5, 13), (2, 10, 3, 15, 7, 18, 6, 14), (3, 11, 0, 12, 4, 19, 7, 15)]
colors = plt.get_cmap("turbo")
top = max(mises(n) for n in nodes)
patches, shades, start = [], [], []
steps = np.linspace(-1, 1, 13)


def shape(r, s):
    """The value of each node of an 8-node face at (r, s), in the order of FACES."""
    return np.array([(1 - r) * (1 - s) * (-r - s - 1) / 4, (1 - r * r) * (1 - s) / 2,
                     (1 + r) * (1 - s) * (r - s - 1) / 4, (1 + r) * (1 - s * s) / 2,
                     (1 + r) * (1 + s) * (r + s - 1) / 4, (1 - r * r) * (1 + s) / 2,
                     (1 - r) * (1 + s) * (-r + s - 1) / 4, (1 - r) * (1 - s * s) / 2])


for element in elements:
    for face in FACES:
        ring = [element[i] for i in face]
        points = np.array([moved[n] for n in ring])
        stress = np.array([mises(n) for n in ring])
        for r0, r1 in zip(steps, steps[1:]):
            for s0, s1 in zip(steps, steps[1:]):
                patches.append([shape(r, s) @ points for r, s in ((r0, s0), (r1, s0), (r1, s1), (r0, s1))])
                shades.append(colors((shape((r0 + r1) / 2, (s0 + s1) / 2) @ stress) / top))
        for i in range(0, 8, 2):
            start.append([nodes[ring[i]], nodes[ring[(i + 2) % 8]]])

# Look at the beam from the front, a little from the right and from above.
turn, tilt = np.radians(28), np.radians(20)
right = np.array([np.cos(turn), np.sin(turn), 0])
depth = np.array([-np.sin(turn) * np.cos(tilt), np.cos(turn) * np.cos(tilt), -np.sin(tilt)])
view = np.array([right, np.cross(right, depth)])
patches, start = np.array(patches), np.array(start)
order = np.argsort(-(patches.mean(axis=1) @ depth))

figure = plt.figure(figsize=(9, 3.9), dpi=220)
axes = figure.add_axes([0.01, 0.01, 0.98, 0.98])
axes.add_collection(LineCollection(start @ view.T, colors="#9aa5b1", linewidths=0.8))
axes.add_collection(PolyCollection((patches @ view.T)[order], facecolors=np.array(shades)[order],
                                   edgecolors=np.array(shades)[order], linewidths=0.3))
axes.autoscale_view()
axes.set_aspect("equal")
axes.set_axis_off()
bar = figure.add_axes([0.08, 0.20, 0.34, 0.035])
scale = matplotlib.colorbar.ColorbarBase(bar, cmap=colors, norm=matplotlib.colors.Normalize(0, top),
                                         orientation="horizontal")
scale.set_label("Von Mises stress (MPa)", fontsize=9)
bar.tick_params(labelsize=8)
figure.savefig(sys.argv[2])
print(f"largest von Mises stress {top:.1f} MPa, tip {min(d[2] for d in fields['DISP'].values()):.3f} mm")
