//! Intercom discovery: how an fx with `experimental.intercom` on offers the
//! chat it has open to the other fx processes of the same profile on this
//! computer, and finds theirs, before either chat holds a turn (FXC-4547).
//!
//! Who can be found: a chat open in an interactive fx (the terminal app)
//! that has Intercom on, after it painted its first frame, under the same fx
//! home (`~/.fx` or `FX_HOME`) and on the same computer. Never the reader's
//! own chat, a subagent, `fx ask`, `fx acp`, libfx, an fx with Intercom off,
//! or a record of another computer or format. A chat is found by its
//! session id, which stays the same through a rename and the first save, so
//! a chat that holds no turn yet is found as well as a saved one.
//!
//! Discovery is only knowing: a record carries a chat's title, id, folder,
//! permission mode, working or idle, and last activity, and nothing of what
//! it holds. Offering a chat saves nothing and starts no turn.
//!
//! `contacts.zig` owns the folder and its locks, `contact.zig` the record,
//! and `availability.zig` what a reader knows of each chat across scans.
//! `tests/tla/intercom/IntercomDiscovery.tla` models them, and
//! `tests/tla/drivers/intercom/discovery.ts` walks the built fx and this
//! module along the model. The module imports only the standard library,
//! so the driver's lab builds it alone.

const contact = @import("contact.zig");
const contacts = @import("contacts.zig");
const availability = @import("availability.zig");

pub const Contact = contact.Contact;
pub const State = contact.State;
pub const validId = contact.validId;
pub const recordTitle = contact.recordTitle;
pub const max_id_bytes = contact.max_id_bytes;
pub const max_title_bytes = contact.max_title_bytes;
pub const max_folder_bytes = contact.max_folder_bytes;
pub const max_host_bytes = contact.max_host_bytes;

pub const folder_name = contacts.folder_name;
pub const openFolder = contacts.openFolder;
pub const hostName = contacts.hostName;
pub const Offer = contacts.Offer;
pub const TakeError = contacts.TakeError;
pub const WriteError = contacts.WriteError;
pub const Scan = contacts.Scan;
pub const ScanOptions = contacts.ScanOptions;
pub const scan = contacts.scan;

pub const Status = availability.Status;
pub const Launch = availability.Launch;
pub const Peer = availability.Peer;
pub const Peers = availability.Peers;

/// What `Peers.fold` takes from a scan.
pub fn view(result: *const Scan) availability.View {
    return .{ .found = result.found, .unreadable = result.unreadable, .stale = result.stale, .truncated = result.truncated };
}

test {
    _ = contact;
    _ = contacts;
    _ = availability;
}

test "a scan that stopped at its file limit leaves the chats it never reached lost, not closed" {
    const alloc = @import("std").testing.allocator;
    var peers: Peers = .{};
    defer peers.deinit(alloc);
    const offered = [_]Contact{.{ .id = "aaa", .title = "", .folder = "/w", .mode = "ask", .state = .idle, .activity_ms = 0, .pid = 1, .started_ms = 1, .host = "h" }};
    var first: Scan = .{ .arena = .init(alloc), .found = &offered };
    defer first.deinit();
    try peers.fold(alloc, view(&first), null);
    var truncated: Scan = .{ .arena = .init(alloc), .truncated = true };
    defer truncated.deinit();
    try peers.fold(alloc, view(&truncated), null);
    try @import("std").testing.expectEqual(Status.lost, peers.get("aaa").?.status);
}
