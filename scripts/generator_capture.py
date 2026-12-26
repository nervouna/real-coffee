import base64
import hashlib
import json
import os
import re
import struct
import zlib
from collections import Counter

SCREEN = [0, 0, 1206, 2622]
MAX_COMPRESSED = 45_000
PREFIX = "review-generator-"
NAME = re.compile(
    PREFIX + r"([a-f0-9]{64})(?:(?:_[0-9]{1,9}_[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12})?\.json)?"
)
CONTROLS = ("stepper", "slider")
HOSTS = ("stepper-host", "slider-host")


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


class AttachmentError(ValueError):
    pass


def require_attachment(condition, stage):
    if not condition:
        raise AttachmentError(stage)


def read_pair(directory, case):
    manifest = directory / "manifest.json"
    require_attachment(not manifest.is_symlink() and manifest.is_file(), "manifest")
    entries = json.loads(manifest.read_bytes(), object_pairs_hook=unique_fields)
    require_attachment(isinstance(entries, list) and len(entries) == 1 and entries[0]["testIdentifier"] == case,
                       "manifest")
    items = entries[0]["attachments"]
    selected = [item for item in items if item["suggestedHumanReadableName"].casefold().startswith(PREFIX)]
    require_attachment(len(selected) == 1, "selection")
    item = selected[0]
    name = NAME.fullmatch(item["suggestedHumanReadableName"])
    filename = item["exportedFileName"]
    require_attachment(name and item.get("isAssociatedWithFailure") is False
                       and re.fullmatch(r"[a-zA-Z0-9_-]+\.json", filename), "format")
    counts = Counter(entry["exportedFileName"].casefold() for entry in items)
    require_attachment(counts[filename.casefold()] == 1, "file")
    path = directory / filename
    require_attachment(not path.is_symlink() and path.is_file() and path.stat().st_size <= 6_000_000, "file")
    data = path.read_bytes()
    require_attachment(hashlib.sha256(data).hexdigest() == name[1], "payload")
    return json.loads(data, object_pairs_hook=unique_fields)


def validate_geometry(geometry):
    require(set(geometry) == {"screen", "output", "regenerate", *CONTROLS, *HOSTS})
    for rect in geometry.values():
        require(isinstance(rect, list) and len(rect) == 4 and all(type(n) is int for n in rect))
        left, top, right, bottom = rect
        require(0 <= left < right <= SCREEN[2] and 0 <= top < bottom <= SCREEN[3])
    require(geometry["screen"] == SCREEN)
    stepper = geometry["stepper-host"]
    slider = geometry["slider-host"]
    require(780 <= stepper[1] and stepper[3] <= slider[1] and slider[3] <= SCREEN[3] - 255)
    require(max(geometry["output"][3], geometry["regenerate"][3]) + 108 <= stepper[1])
    for key, min_width in (("stepper", 180), ("slider", 600)):
        left, top, right, bottom = geometry[key]
        require(30 <= left and right <= SCREEN[2] - 30)
        require(right - left >= min_width and 48 <= bottom - top <= 204)
        host = geometry[f"{key}-host"]
        require(host[0] <= left and host[1] <= top and right <= host[2] and bottom <= host[3])
        require(30 <= host[0] and host[2] <= SCREEN[2] - 30 and host[3] - host[1] <= 204)


def isolated_rows(compressed, width, height):
    byte_count = width * height * 4
    decoder = zlib.decompressobj(wbits=-15)
    try:
        pixels = decoder.decompress(compressed, byte_count + 1)
    except zlib.error:
        raise ValueError("Invalid isolated raster") from None
    require(decoder.eof and not decoder.unused_data and len(pixels) == byte_count)
    require(pixels[3::4] == b"\xff" * (width * height))
    stride = 4 * width
    return [pixels[i:i + stride] for i in range(0, byte_count, stride)]


def control_pixels(endpoint, key):
    image = endpoint[key]
    geometry = endpoint["before"]
    rect = geometry[f"{key}-host"]
    require(set(image) == {"raster", "proof", "axProof"})
    host = ":".join(map(str, rect))
    prefix = f"isolated-plane-v1:{endpoint['binding']}:{endpoint['length']}:{key}:{host}:"
    proof = image["proof"]
    require(isinstance(proof, str) and re.fullmatch(re.escape(prefix) + r"[0-9a-f]{64}", proof))
    require(isinstance(image["raster"], str) and len(image["raster"]) <= MAX_COMPRESSED * 4 // 3)
    compressed = base64.b64decode(image["raster"], validate=True)
    require(0 < len(compressed) <= MAX_COMPRESSED)
    require(proof == prefix + hashlib.sha256(prefix.encode() + compressed).hexdigest())
    control = ":".join(map(str, geometry[key]))
    envelope = f"ui-ax-v1:{control}:{host}:{proof}:"
    require(image["axProof"] == hashlib.sha256(envelope.encode() + compressed).hexdigest())
    left, top, right, bottom = rect
    rows = isolated_rows(compressed, right - left, bottom - top)
    ax_left, ax_top, ax_right, ax_bottom = geometry[key]
    start, end = 4 * (ax_left - left), 4 * (ax_right - left)
    ink = [row[start:end] for row in rows[ax_top - top:ax_bottom - top]]
    flat = ink[0][:4] * (ax_right - ax_left)
    require(any(row != flat for row in ink))
    return ink


def chunk(kind, body):
    return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))


def render(controls, top, bottom):
    width = SCREEN[2]
    height = bottom - top
    rows = [bytearray(b"\0" + b"\xee\xee\xee\xff" * width) for _ in range(height)]
    for rect, pixels in controls.values():
        left = 1 + 4 * rect[0]
        y = rect[1] - top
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
    top = min(endpoint["before"]["stepper-host"][1] for endpoint in pair) - 24
    bottom = max(endpoint["before"]["slider-host"][3] for endpoint in pair) + 24
    return [render(frame, top, bottom) for frame in frames]
