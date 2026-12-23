import base64
import hashlib
import json
import os
import re
import struct
import zlib
from collections import Counter

SCREEN = [0, 0, 1206, 2622]
INSET = 3
PREFIX = "review-generator-"
NAME = re.compile(
    PREFIX + r"([a-f0-9]{64})(?:(?:_[0-9]{1,9}_[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12})?\.json)?"
)
CONTROLS = ("stepper", "slider")


def require(condition):
    if not condition:
        raise ValueError("Invalid generator capture")


def binding():
    run = os.environ["GITHUB_RUN_ID"]
    attempt = os.environ["GITHUB_RUN_ATTEMPT"]
    revision = os.environ["GITHUB_SHA"]
    phone = os.environ["PRIMARY"].lower()
    require(re.fullmatch("[1-9][0-9]*", run) and re.fullmatch("[1-9][0-9]*", attempt))
    require(re.fullmatch("[0-9a-f]{40}", revision))
    return hashlib.sha256(f"{run}:{attempt}:{revision}:{phone}".encode()).hexdigest()


def unique_fields(fields):
    record = dict(fields)
    if len(record) != len(fields):
        raise ValueError("Duplicate field")
    return record


def read_pair(directory, case):
    manifest = directory / "manifest.json"
    require(not manifest.is_symlink() and manifest.is_file())
    entries = json.loads(manifest.read_bytes(), object_pairs_hook=unique_fields)
    require(isinstance(entries, list) and len(entries) == 1 and entries[0]["testIdentifier"] == case)
    items = entries[0]["attachments"]
    selected = [item for item in items if item["suggestedHumanReadableName"].casefold().startswith(PREFIX)]
    require(len(selected) == 1)
    item = selected[0]
    name = NAME.fullmatch(item["suggestedHumanReadableName"])
    require(name and item.get("isAssociatedWithFailure") is False)
    filename = item["exportedFileName"]
    require(re.fullmatch(r"[a-zA-Z0-9_-]+\.json", filename))
    counts = Counter(entry["exportedFileName"].casefold() for entry in items)
    require(counts[filename.casefold()] == 1)
    path = directory / filename
    require(not path.is_symlink() and path.is_file() and path.stat().st_size <= 6_000_000)
    data = path.read_bytes()
    require(hashlib.sha256(data).hexdigest() == name[1])
    return json.loads(data, object_pairs_hook=unique_fields)


def validate_geometry(geometry):
    require(set(geometry) == {"screen", "output", "regenerate", *CONTROLS})
    for rect in geometry.values():
        require(isinstance(rect, list) and len(rect) == 4 and all(type(n) is int for n in rect))
        left, top, right, bottom = rect
        require(0 <= left < right <= SCREEN[2] and 0 <= top < bottom <= SCREEN[3])
    require(geometry["screen"] == SCREEN)
    stepper = geometry["stepper"]
    slider = geometry["slider"]
    require(780 <= stepper[1] and stepper[3] <= slider[1] and slider[3] <= SCREEN[3] - 255)
    require(max(geometry["output"][3], geometry["regenerate"][3]) + 108 <= stepper[1])
    for key, min_width in (("stepper", 180), ("slider", 600)):
        left, top, right, bottom = geometry[key]
        require(30 <= left and right <= SCREEN[2] - 30)
        require(right - left >= min_width and 48 <= bottom - top <= 204)


def control_pixels(endpoint, key):
    image = endpoint[key]
    rect = endpoint["before"][key]
    require(set(image) == {"width", "height", "pixels", "proof"})
    width, height = image["width"], image["height"]
    left, top, right, bottom = rect
    require(type(width) is int and width == right - left)
    require(type(height) is int and height == bottom - top)
    pixels = base64.b64decode(image["pixels"], validate=True)
    require(len(pixels) == width * height * 4)
    inner_width = right - left - 2 * INSET
    inner_height = bottom - top - 2 * INSET
    coordinates = ":".join(map(str, rect))
    prefix = f"isolated-v1:{endpoint['binding']}:{endpoint['length']}:{key}:{coordinates}:"
    proof = image["proof"]
    require(isinstance(proof, str) and re.fullmatch(re.escape(prefix) + r"[0-9a-f]{64}", proof))
    digest = proof.removeprefix(prefix)
    prefix_bytes = prefix.encode()
    matches = []
    for y in range(height - inner_height + 1):
        for x in range(width - inner_width + 1):
            rows = []
            for row in range(y, y + inner_height):
                offset = 4 * (row * width + x)
                rows.append(pixels[offset:offset + 4 * inner_width])
            interior = b"".join(rows)
            if hashlib.sha256(prefix_bytes + interior).hexdigest() == digest:
                require(x == INSET and y == INSET)
                require(interior[3::4] == b"\xff" * (inner_width * inner_height))
                require(interior != interior[:4] * (inner_width * inner_height))
                matches.append(rows)
    require(len(matches) == 1)
    return matches[0]


def chunk(kind, body):
    return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))


def render(controls, top, bottom):
    width = SCREEN[2]
    height = bottom - top
    rows = [bytearray(b"\0" + b"\xee\xee\xee\xff" * width) for _ in range(height)]
    for rect, pixels in controls.values():
        left = 1 + 4 * (rect[0] + INSET)
        y = rect[1] + INSET - top
        for index, line in enumerate(pixels):
            rows[y + index][left:left + len(line)] = line
    header = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    data = zlib.compress(b"".join(rows))
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", data) + chunk(b"IEND", b"")


def render_pair(pair):
    require(isinstance(pair, list) and len(pair) == 2)
    frames = []
    for endpoint, length in zip(pair, (8, 128)):
        require(set(endpoint) == {"binding", "length", "before", "after", *CONTROLS})
        require(endpoint["binding"] == binding())
        require(type(endpoint["length"]) is int and endpoint["length"] == length)
        geometry = endpoint["before"]
        validate_geometry(geometry)
        validate_geometry(endpoint["after"])
        require(geometry == endpoint["after"])
        controls = {}
        for key in CONTROLS:
            controls[key] = (geometry[key], control_pixels(endpoint, key))
        frames.append(controls)
    require(frames[0]["slider"][1] != frames[1]["slider"][1])
    top = min(endpoint["before"]["stepper"][1] for endpoint in pair) - 24
    bottom = max(endpoint["before"]["slider"][3] for endpoint in pair) + 24
    return [render(frame, top, bottom) for frame in frames]
