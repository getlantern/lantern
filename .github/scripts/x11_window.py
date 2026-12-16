#!/usr/bin/env python3
"""Find, close and inspect the Lantern window on the current X display."""
import sys

from Xlib import X, display, error, protocol


def _walk(window, out):
    try:
        children = window.query_tree().children
    except error.XError:
        return
    for child in children:
        out.append(child)
        _walk(child, out)


def find(d):
    protocols = d.intern_atom("WM_PROTOCOLS")
    delete = d.intern_atom("WM_DELETE_WINDOW")
    windows = []
    _walk(d.screen().root, windows)
    for w in windows:
        try:
            wm_class = w.get_wm_class()
            if not wm_class or not any("lantern" in c.lower() for c in wm_class):
                continue
            if w.get_attributes().map_state != X.IsViewable:
                continue
            prop = w.get_full_property(protocols, X.AnyPropertyType)
            if prop is None or delete not in prop.value:
                continue
            return w.id
        except error.XError:
            continue
    return None


def close(d, wid):
    # The same WM_DELETE_WINDOW message a window manager sends for the close button.
    w = d.create_resource_object("window", wid)
    event = protocol.event.ClientMessage(
        window=w,
        client_type=d.intern_atom("WM_PROTOCOLS"),
        data=(32, [d.intern_atom("WM_DELETE_WINDOW"), X.CurrentTime, 0, 0, 0]),
    )
    w.send_event(event, event_mask=X.NoEventMask)
    d.sync()


def state(d, wid):
    try:
        attrs = d.create_resource_object("window", wid).get_attributes()
    except error.XError:
        return "gone"
    return "viewable" if attrs.map_state == X.IsViewable else "hidden"


def main():
    d = display.Display()
    command = sys.argv[1]
    if command == "find":
        wid = find(d)
        if wid is None:
            return 1
        print(wid)
    elif command == "close":
        close(d, int(sys.argv[2]))
    elif command == "state":
        print(state(d, int(sys.argv[2])))
    else:
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
