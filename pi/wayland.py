import ctypes as c
import logging

import pygame as pg

SDL_SYSWM_WAYLAND = 6


class SDLWindowInfo(c.Structure):
    _fields_ = [('version', c.c_uint8 * 3), ('subsystem', c.c_int), ('handles', c.c_void_p * 8)]


class WaylandWindow:
    @classmethod
    def current(cls):
        if pg.display.get_driver() != 'wayland' or pg.get_sdl_version()[0] != 2 or c.sizeof(c.c_void_p) != 8:
            return None
        try:
            from pygame._sdl2 import Window

            sdl = c.CDLL('libSDL2-2.0.so.0')
            sdl.SDL_GetWindowFromID.argtypes = [c.c_uint32]
            sdl.SDL_GetWindowFromID.restype = c.c_void_p
            sdl.SDL_GetWindowWMInfo.argtypes = [c.c_void_p, c.POINTER(SDLWindowInfo)]
            window = sdl.SDL_GetWindowFromID(Window.from_display_module().id)
            info = SDLWindowInfo()
            info.version[:] = pg.get_sdl_version()
            if not window or not sdl.SDL_GetWindowWMInfo(window, c.byref(info)):
                return None
            if info.subsystem != SDL_SYSWM_WAYLAND or not all(info.handles[:2]):
                return None
            return cls(*info.handles[:2])
        except (AttributeError, ImportError, OSError) as error:
            logging.warning('Cannot embed Wayland video: %s', error)
            return None

    def __init__(self, display, surface):
        self.display = display
        self.surface = surface
        self.lib = c.CDLL('libgstwayland-1.0.so.0')
        self.lib.gst_wl_display_handle_context_new.argtypes = [c.c_void_p]
        self.lib.gst_wl_display_handle_context_new.restype = c.c_void_p
        self.lib.gst_element_set_context.argtypes = [c.c_void_p, c.c_void_p]
        self.lib.gst_element_set_context.restype = None
        self.lib.gst_context_unref.argtypes = [c.c_void_p]
        self.lib.gst_context_unref.restype = None
        self.pointer = c.PYFUNCTYPE(c.c_void_p, c.py_object, c.c_char_p)(('PyCapsule_GetPointer', c.pythonapi))

    def bind(self, sink, rect):
        context = self.lib.gst_wl_display_handle_context_new(self.display)
        try:
            element = self.pointer(sink.__gpointer__, None)
            self.lib.gst_element_set_context(element, context)
        finally:
            self.lib.gst_context_unref(context)
        sink.set_window_handle(self.surface)
        return sink.set_render_rectangle(*rect)
