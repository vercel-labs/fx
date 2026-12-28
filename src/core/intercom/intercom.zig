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
const doorbell = @import("doorbell.zig");
const spool = @import("spool.zig");
const sys = @import("sys.zig");

pub const supported = sys.supported;
pub const max_scope_bytes = sys.max_scope_bytes;
pub const scopeId = sys.scopeId;
pub const processId = sys.processId;
pub const DirStamp = sys.DirStamp;
pub const dirStamp = sys.dirStamp;
pub const openPrivateDirAt = sys.openPrivateDirAt;
pub const openOrCreatePrivateDirAt = sys.openOrCreatePrivateDirAt;
pub const randomHex32 = sys.randomHex32;

pub const RecordState = core.RecordState;
pub const max_handle_bytes = core.max_handle_bytes;
pub const formatHandle = core.formatHandle;
pub const sameBaseHandle = core.sameBaseHandle;
pub const resolveTarget = core.resolveTarget;
pub const max_pair_messages = core.max_pair_messages;
pub const max_hop = core.max_hop;
pub const max_peer_steps = core.max_peer_steps;
pub const rate_refill_ms = core.rate_refill_ms;
pub const rate_burst_ms = core.rate_burst_ms;
pub const dedup_capacity = core.dedup_capacity;
pub const lru_capacity = core.lru_capacity;
pub const debounce_quiet_ms = core.debounce_quiet_ms;
pub const debounce_max_ms = core.debounce_max_ms;
pub const max_drain_batch_bytes = core.max_drain_batch_bytes;
pub const max_idle_watches = core.max_idle_watches;
pub const idle_watch_ttl_ms = core.idle_watch_ttl_ms;
pub const watch_probe_interval_ms = core.watch_probe_interval_ms;
pub const PeerClass = core.PeerClass;
pub const HoldReason = core.HoldReason;
pub const PeerGrantSet = core.PeerGrantSet;
pub const RejectReason = core.RejectReason;
pub const DedupRing = core.DedupRing;
pub const InboundGuardInput = core.InboundGuardInput;
pub const InboundRejection = core.InboundRejection;
pub const PeerGuardState = core.PeerGuardState;
pub const nextOutboundHop = core.PeerGuardState.nextOutboundHop;
pub const recordOutbound = core.PeerGuardState.recordOutbound;
pub const ReceiptStatus = core.ReceiptStatus;
pub const SentReceipt = core.SentReceipt;
pub const SentReceiptCache = core.SentReceiptCache;
pub const SendPreflight = core.SendPreflight;
pub const evalSendPreflight = core.evalSendPreflight;
pub const ToolInfo = core.ToolInfo;
pub const IdleDebounce = core.IdleDebounce;
pub const WatchState = core.WatchState;
pub const WatchEvent = core.WatchEvent;
pub const IdleWatch = core.IdleWatch;
pub const WatchSet = core.WatchSet;

pub const Contact = contact.Contact;
pub const State = contact.State;
pub const Blocked = contact.Blocked;
pub const validId = contact.validId;
pub const validFolder = contact.validFolder;
pub const recordTitle = contact.recordTitle;
pub const max_id_bytes = contact.max_id_bytes;
pub const max_title_bytes = contact.max_title_bytes;
pub const max_host_bytes = contact.max_host_bytes;
pub const max_doorbell_bytes = contact.max_doorbell_bytes;

pub const stem_buffer_bytes = contacts.stem_buffer_bytes;
pub const ScopeDirs = contacts.ScopeDirs;
pub const OpenScopeResult = contacts.OpenScopeResult;
pub const openScopeFolder = contacts.openScopeFolder;
pub const openScopeFolderReadOnly = contacts.openScopeFolderReadOnly;
pub const unlinkOfferStem = contacts.unlinkOfferStem;
pub const hostName = contacts.hostName;
pub const Offer = contacts.Offer;
pub const scan = contacts.scan;
pub const hasBusyLockForId = contacts.hasBusyLockForId;
pub const DoctorReport = contacts.DoctorReport;
pub const auditOrRepair = contacts.auditOrRepair;

pub const Doorbell = doorbell.Doorbell;
pub const ringDoorbell = doorbell.ring;
pub const ringInScope = doorbell.ringInScope;

pub const pollInboxStamp = spool.pollInboxStamp;
pub const Source = spool.Source;
pub const SenderMode = spool.SenderMode;
pub const SpoolMessage = spool.SpoolMessage;
pub const AckStatus = spool.AckStatus;
pub const AckRecord = spool.AckRecord;
pub const max_total_pending = spool.max_total_pending;
pub const max_sender_pending = spool.max_sender_pending;
pub const max_scan_entries = spool.max_scan_entries;
pub const max_message_bytes = spool.max_message_bytes;
pub const max_reply_to_bytes = spool.max_reply_to_bytes;
pub const msg_id_bytes = spool.msg_id_bytes;
pub const validMsgId = spool.validMsgId;
pub const file_name_bytes = spool.file_name_bytes;
pub const ParsedFileName = spool.ParsedFileName;
pub const EnqueueResult = spool.EnqueueResult;
pub const AckWriteResult = spool.AckWriteResult;
pub const ReadMessageResult = spool.ReadMessageResult;
pub const PendingEntry = spool.PendingEntry;
pub const DrainSession = spool.DrainSession;
pub const hasPendingMail = spool.hasPendingMail;
pub const spoolEnqueue = spool.enqueue;
pub const readAck = spool.readAck;
pub const readAckForSender = spool.readAckForSender;
pub const matchPendingBody = spool.matchPendingBody;
pub const matchPendingBodyForSender = spool.matchPendingBodyForSender;
pub const computeBodyHash = spool.computeBodyHash;
pub const ackBodyHashMatches = spool.ackBodyHashMatches;
pub const saveWatches = spool.saveWatches;
pub const loadWatches = spool.loadWatches;
pub const watcherAlive = spool.watcherAlive;

test {
    _ = contact;
    _ = contacts;
    _ = core;
    _ = doorbell;
    _ = spool;
    _ = sys;
}
