//! Accessibility live-announcement helper. GTK 4.24's
//! `gtk_accessible_announce` requires an accessibility bus; without a session
//! bus (or with `GTK_A11Y=none`) GTK's Atspi bridge is unavailable and the
//! call can crash, so only announce when a bus is configured.
const std = @import("std");
const gtk = @import("gtk4");
const glib = @import("glib2");

pub fn canAnnounce() bool {
    if (glib.getenv("GTK_A11Y")) |value| {
        if (std.mem.eql(u8, std.mem.span(value), "none")) return false;
    }
    if (glib.getenv("NO_AT_BRIDGE")) |value| {
        if (std.mem.eql(u8, std.mem.span(value), "1")) return false;
    }
    return glib.getenv("AT_SPI_BUS_ADDRESS") != null or glib.getenv("DBUS_SESSION_BUS_ADDRESS") != null;
}

pub fn announce(accessible: *gtk.Accessible, message: [:0]const u8, priority: gtk.AccessibleAnnouncementPriority) void {
    if (!canAnnounce() or message.len == 0) return;
    accessible.announce(message.ptr, priority);
}
