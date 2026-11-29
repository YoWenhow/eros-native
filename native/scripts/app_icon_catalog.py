"""Read the app icon renditions from a CoreUI asset catalog."""

import struct


def inspect_app_icon(data, name):
    if data[:8] != b"BOMStore":
        raise ValueError("asset catalog does not contain a BOM store")

    index, variables = struct.unpack_from(">I4xI", data, 16)
    block_count, = struct.unpack_from(">I", data, index)

    def block(identifier):
        if not 0 < identifier < block_count:
            raise ValueError(f"invalid BOM block {identifier}")
        start, length = struct.unpack_from(">II", data, index + 4 + 8 * identifier)
        if start + length > len(data):
            raise ValueError(f"truncated BOM block {identifier}")
        return data[start:start + length]

    count, = struct.unpack_from(">I", data, variables)
    entries = {}
    position = variables + 4
    for _ in range(count):
        key, size = struct.unpack_from(">IB", data, position)
        position += 5
        label = data[position:position + size].decode("ascii")
        entries[label] = key
        position += size

    def tree(label):
        header = block(entries[label])
        if header[:4] != b"tree":
            raise ValueError(f"{label} is not a BOM tree")
        root, = struct.unpack_from(">I", header, 8)
        leaf = block(root)
        is_leaf, item_count = struct.unpack_from(">HH", leaf)
        if is_leaf != 1:
            raise ValueError(f"expected a single-leaf {label} tree in the app icon catalog")
        for row in range(item_count):
            value, key = struct.unpack_from(">II", leaf, 12 + 8 * row)
            yield block(key), block(value)

    key_format = block(entries["KEYFORMAT"])
    attributes = tuple(value for value, in struct.iter_unpack("<I", key_format[12:]))
    appearances = {int.from_bytes(value, "little"): key.rstrip(b"\0").decode("ascii")
                   for key, value in tree("APPEARANCEKEYS")}
    facets = dict(tree("FACETKEYS"))

    def facet_identifier(info):
        return dict(struct.iter_unpack("<HH", info[6:]))[17]

    icon_id = facet_identifier(facets[name.encode("ascii")])
    stacks = set()
    fallbacks = set()
    multisized = False
    for key, value in tree("RENDITIONS"):
        attributes_by_id = dict(zip(attributes, (v for v, in struct.iter_unpack("<H", key)), strict=True))
        if attributes_by_id[17] != icon_id:
            continue
        part, appearance = attributes_by_id[2], attributes_by_id[7]
        if value[:4] != b"ISTC":
            raise ValueError("primary icon rendition is missing its CSI header")
        layout, = struct.unpack_from("<H", value, 36)
        width, height = struct.unpack_from("<II", value, 12)
        rendition_name = value[40:168].split(b"\0", 1)[0]
        if part == 245 and layout == 1019 and (width, height) == (1024, 1024):
            if rendition_name == f"{name}.iconstack".encode("ascii"):
                stacks.add(appearances[appearance])
        elif part == 220 and (width, height) == (1024, 1024):
            fallbacks.add(appearances[appearance])
        elif part == 218 and layout == 1010 and appearance == 0:
            multisized = True

    expected_stacks = {"UIAppearanceLight", "UIAppearanceDark", "ISAppearanceTintable"}
    expected_fallbacks = {"UIAppearanceAny", "UIAppearanceDark", "ISAppearanceTintable"}
    if stacks != expected_stacks or fallbacks != expected_fallbacks or not multisized:
        raise ValueError("app icon needs Default, Dark and Mono stacks and their fallback images")
    layer_prefix = f"{name}_Assets/".encode("ascii")
    layer_names = sorted(key.decode("ascii").removeprefix(layer_prefix.decode("ascii"))
                         for key in facets
                         if key.startswith(layer_prefix) and key[len(layer_prefix):][:2].isdigit())
    if len(layer_names) != 7:
        raise ValueError("EH app icon needs all seven stroke layers")
    return {"name": name, "stacks": ["default", "dark", "mono"],
            "fallbacks": ["default", "dark", "mono"], "strokeLayers": layer_names}
