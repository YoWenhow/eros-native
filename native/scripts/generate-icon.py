#!/usr/bin/env python3
"""Render the approved default SVG into xtool's opaque 1024px AppIcon.png."""
from ctypes import CDLL, POINTER, Structure, byref, c_char_p, c_double, c_int, c_size_t, c_void_p
import os
from pathlib import Path
from tempfile import TemporaryDirectory


class Viewport(Structure):
    _fields_ = [("x", c_double), ("y", c_double), ("width", c_double), ("height", c_double)]


def bind(library, name, return_type, *argument_types):
    function = getattr(library, name)
    function.restype = return_type
    function.argtypes = argument_types
    return function


def render_png(svg, output):
    try:
        cairo = CDLL("libcairo.so.2")
        librsvg = CDLL("librsvg-2.so.2")
        gobject = CDLL("libgobject-2.0.so.0")
    except OSError as exc:
        raise SystemExit(f"Icon rendering requires Cairo and librsvg on WSL: {exc}") from None

    open_svg = bind(librsvg, "rsvg_handle_new_from_data", c_void_p, c_char_p, c_size_t, c_void_p)
    draw_svg = bind(librsvg, "rsvg_handle_render_document", c_int, c_void_p, c_void_p, POINTER(Viewport), c_void_p)
    release_svg = bind(gobject, "g_object_unref", None, c_void_p)

    open_surface = bind(cairo, "cairo_image_surface_create", c_void_p, c_int, c_int, c_int)
    open_context = bind(cairo, "cairo_create", c_void_p, c_void_p)
    save_png = bind(cairo, "cairo_surface_write_to_png", c_int, c_void_p, c_char_p)
    close_context = bind(cairo, "cairo_destroy", None, c_void_p)
    close_surface = bind(cairo, "cairo_surface_destroy", None, c_void_p)

    document = open_svg(svg, len(svg), None)
    if not document:
        raise SystemExit("The default icon SVG could not be opened")
    cairo_format_rgb24 = 1
    size = 1024
    surface = open_surface(cairo_format_rgb24, size, size)
    context = open_context(surface)
    try:
        if not draw_svg(document, context, byref(Viewport(0, 0, size, size)), None):
            raise SystemExit("The default icon SVG could not be rendered")
        if save_png(surface, os.fsencode(output)) != 0:
            raise SystemExit("The rendered icon PNG could not be written")
    finally:
        close_context(context)
        close_surface(surface)
        release_svg(document)


def main():
    resources = Path(__file__).resolve().parents[1] / "Resources"
    source = resources / "AppIconArtwork/eh-default.svg"
    output = resources / "AppIcon.png"
    with TemporaryDirectory(prefix="eros-icon-", dir=resources) as temporary:
        candidate = Path(temporary) / output.name
        render_png(source.read_bytes(), candidate)
        candidate.replace(output)
    print(output)


if __name__ == "__main__":
    main()
