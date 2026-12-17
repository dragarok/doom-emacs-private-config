# /// script
# dependencies = ["shapely>=2"]
# ///
"""Draws the BOOX toolbar's own icons: ink-pen.svg (Write) and sync.svg (Sync).

Drawn as lines, then saved as filled outlines: the BOOX's Emacs draws SVG
strokes much heavier than the Mac does, while filled shapes come out as
drawn.  Same family as add-circle2 (the + button): a 24-unit box, lines
1.5 wide with round ends, colour #1C274C.

    uv run toolbar-assets/make-icons.py
"""
import math
from pathlib import Path

from shapely.geometry import LineString, Point
from shapely.ops import unary_union

HERE = Path(__file__).parent
WIDTH = 1.5
COLOUR = "#1C274C"


def lines(*pts_lists):
    """The union of lines WIDTH wide, round ends and corners."""
    return unary_union([LineString(p).buffer(WIDTH / 2, quad_segs=8) for p in pts_lists])


def arc(cx, cy, r, a0, a1, n=48):
    """Points on a circle from angle a0 to a1 (degrees, y down as in SVG)."""
    return [(cx + r * math.cos(math.radians(a0 + (a1 - a0) * i / n)),
             cy + r * math.sin(math.radians(a0 + (a1 - a0) * i / n))) for i in range(n + 1)]


def path(shape):
    def ring(coords):
        pts = list(coords)[:-1]
        return "M" + "L".join(f"{x:.2f} {y:.2f}" for x, y in pts) + "Z"
    polys = getattr(shape, "geoms", [shape])
    return "".join(ring(p.exterior.coords) + "".join(ring(i.coords) for i in p.interiors) for p in polys)


def save(name, comment, shape):
    (HERE / name).write_text(
        f'<?xml version="1.0" encoding="utf-8"?>\n<!-- {comment} Made by make-icons.py. -->\n'
        '<svg width="800px" height="800px" viewBox="0 0 24 24" fill="none" xmlns="http://www.w3.org/2000/svg">\n'
        f'<path fill-rule="evenodd" clip-rule="evenodd" d="{path(shape)}" fill="{COLOUR}"/>\n</svg>\n')


def pen():
    """A pencil, point down-left, with a band below its end."""
    ax, ay = 1 / math.sqrt(2), -1 / math.sqrt(2)       # along the pencil, towards its end
    px, py = -ay, ax                                    # across it
    tip = (4.6, 19.4)

    def at(along, across):
        return (tip[0] + ax * along + px * across, tip[1] + ay * along + py * across)

    half, cone, length, band = 2.6, 4.2, 18.0, 14.6
    body = [at(0, 0), at(cone, -half), at(length, -half), at(length, half), at(cone, half), at(0, 0)]
    return lines(body, [at(band, -half), at(band, half)])


def sync():
    """Two arrows going round a circle."""
    c, r, head = 12, 7.6, 3.2

    def arrow(a0, a1):
        pts = arc(c, c, r, a0, a1)
        (x, y) = pts[-1]
        # The head: two short lines back from the end, either side of the tangent.
        t = math.radians(a1 + (90 if a1 > a0 else -90))  # direction of travel at the end
        back = t + math.pi
        wings = [(x + head * math.cos(back + s), y + head * math.sin(back + s)) for s in (0.75, -0.75)]
        return [pts, [wings[0], (x, y), wings[1]]]

    return lines(*arrow(200, 330), *arrow(20, 150))


save("ink-pen.svg", "A pencil: the BOOX toolbar's Write (notable-handwrite).", pen())
save("sync.svg", "Two arrows going round: the BOOX toolbar's Sync (boox-sync-now).", sync())
