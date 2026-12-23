//! Intercom discovery v2: how an interactive `fx` with
//! `experimental.walkie_talkie` enabled offers open chats under
//! `<fx home>/intercom/v2/<scope>/<id>.<nonce16>.{lock,json}` and scans
//! peers of the same profile, host, and boot/namespace scope.
//!
//! Imports only the Zig standard library (zero `std.c`) so standalone TLA+
//! lab drivers compile without `-lc`.

const contact = @import("contact.zig");
const contacts = @import("contacts.zig");
const core = @import("core.zig");
const spool = @import("spool.zig");
const sys = @import("sys.zig");

pub const supported = sys.supported;
pub const max_scope_bytes = sys.max_scope_bytes;
pub const scopeId = sys.scopeId;
pub const processId = sys.processId;
pub const DirStamp = sys.DirStamp;
pub const openOrCreatePrivateDirAt = sys.openOrCreatePrivateDirAt;

pub const RecordState = core.RecordState;
pub const max_handle_bytes = core.max_handle_bytes;
pub const formatHandle = core.formatHandle;
pub const sameBaseHandle = core.sameBaseHandle;

pub const Contact = contact.Contact;
pub const State = contact.State;
pub const validId = contact.validId;
pub const validFolder = contact.validFolder;
pub const recordTitle = contact.recordTitle;
pub const max_id_bytes = contact.max_id_bytes;
pub const max_title_bytes = contact.max_title_bytes;
pub const max_host_bytes = contact.max_host_bytes;

pub const stem_buffer_bytes = contacts.stem_buffer_bytes;
pub const ScopeDirs = contacts.ScopeDirs;
pub const openScopeFolder = contacts.openScopeFolder;
pub const unlinkOfferStem = contacts.unlinkOfferStem;
pub const hostName = contacts.hostName;
pub const Offer = contacts.Offer;
pub const scan = contacts.scan;
pub const pollInboxStamp = spool.pollInboxStamp;

test {
    _ = contact;
    _ = contacts;
    _ = core;
    _ = spool;
    _ = sys;
}
