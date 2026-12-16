# Space for the cancel mark

It closes the D40 gap that `TECHNICAL.md` names in "The model and the code's bounds": on a disk that refuses every new write after the turn's first write, the cancel's mark never lands, the turn resumes after a crash, and the screen stays "Cancelling…".

Status: option A is built for Linux as D117 (`tests/tla/session_manager/system-design.md`). macOS waits for the tests in "What needs a Mac"; `apfs_reserve_proven` in `src/core/session_manager/storage.zig` is the one switch that turns it on. Pranit's answers: Q1 yes, Q2 yes, Q3 run the Mac tests, and if APFS fails, keep the gap on macOS and ship A for Linux only.

## What the build found

- fx ends a turn when its own save fails: a failed save of a step's tool calls, or of the record before a request, ends the turn, and a message the person types while the turn runs is delivered into it and saved, so its failure ends the turn too. So a cancel rarely comes after a refused write of its own turn. The common case is the model's `full-today` trace: the disk fills while the turn waits, then the mark itself needs a new block. Today that happens to about one cancel in 25, when the log's end sits near a block's end; the reserve makes it never happen.
- `bun test ./tests/tla/drivers/turn_cancel/full_disk.test.ts` walks that trace on a real full tmpfs: it pads the prompt so the log's end sits a few bytes short of a block's end, fills the disk, and presses Esc twice.

## Goal

When the person cancels a turn that has written, fx can save the cancel even when the disk is full from then on. After a crash, `fx -c` does not start that turn again, and the screen can say "Cancelled".

## Facts

### The code today

- The session log is one file. `Log.append` (`src/core/session_manager/log.zig`) writes each batch with one positional write at `log.end`. A failed write leaves the log `down`.
- A failed body write marks the session failed for the rest of the launch (`Session.markFailed` in `session.zig`, D40). A failed sync does the same through `sync_fault`. After that, no write lands, the cancel mark included: the adapter skips the mark when `failedCause()` is set.
- The D40 rule protects order. A refused batch may leave torn bytes at the end, and a later batch must not land after a gap in the turn's lines.
- `Log.cutBack` (D114) cuts torn bytes off with `setLength` after a failed snapshot write, and goes on. `Log.open` cuts a torn tail that fails its CRC check, then syncs.
- fx keeps no allocated space for any file. `storage.zig` has no allocate call; `setLength` is the only call that changes a file's length other than a write.
- A reader finds the log's end from the file's length (`s.length`) and the CRC of the last lines. It never reads past the length.
- The full-disk E2E tests in `sessions.test.ts` use `ulimit -f`, a file-size limit. That limit refuses a write past a logical size, so it cannot show a reserve: the mark makes the file longer, and the limit refuses it the same way.

### The filesystems

- ext4 and XFS: `fallocate` with `FALLOC_FL_KEEP_SIZE` allocates blocks past the end and leaves the file's length as it was, so a reader never sees them. A later write into those blocks turns an unwritten extent into a written one. That can need a metadata block, and ext4 keeps a pool of reserved clusters (2% or 4096 clusters) so that this write does not fail with ENOSPC ([LWN: ext4: introduce reserved space](https://lwn.net/Articles/546473/), [linux-ext4: metadata reservation for unwritten extent conversion](https://lists.openwall.net/linux-ext4/2013/03/13/24)). A truncate frees every block past the new length, the preallocated ones too.
- APFS: copy-on-write. An overwrite of written blocks needs new blocks, so a padding line that fx writes now and overwrites later can fail on a full disk. `fcntl(F_PREALLOCATE)` with `F_PEOFPOSMODE` and `F_ALLOCATEALL` takes free space from the container for the file, but it places no extents ([Stack Overflow: pre-allocate space on APFS](https://stackoverflow.com/questions/79871134/how-to-pre-allocate-reserve-space-on-disk-for-a-file-on-a-macos-apfs-volume-c)). Its `fst_bytesalloc` result is not reliable on APFS, a request smaller than what the file already holds fails with EINVAL, and the way to know the reserve is `st_blocks` against `st_size` ([filesystem-dev: Unravelling the mysteries of F_PREALLOCATE](https://www.mail-archive.com/filesystem-dev@lists.apple.com/msg00226.html), [fcntl(2)](https://keith.github.io/xcode-man-pages/fcntl.2.html)). On APFS, `ftruncate` may not give the preallocated space back ([bitcoin#17887](https://github.com/bitcoin/bitcoin/pull/17887)). Local snapshots keep deleted blocks, so deleting a file may free nothing.
- XFS keeps a block reserve pool for the same purpose as ext4's reserved clusters (the linux-ext4 message above).
- btrfs and ZFS: copy-on-write. Not checked for this plan: btrfs is said to write the first write into a preallocated extent in place, with copy-on-write metadata from a global reserve, and ZFS is said to keep no reservation for `fallocate`. On these, the reserve is best effort.
- Every filesystem may fail a sync with EIO for reasons that are not space. Nothing in this plan changes that case.

## Assumptions dropped

- "A full disk means no write can land." Wrong where the file already holds allocated blocks past its end: on ext4 and XFS a write into them lands, and the filesystem keeps its own reserve for the metadata.
- "A reserve needs a new format." Wrong: blocks past the file's length are not part of the log. A reader stops at the length. An older fx reads the log the same way.
- "The session must stop all writes after a refused write." Only after a write that may have left torn bytes. A write that fx refuses before it touches the file leaves the log whole, and the one line that does not depend on the lost lines, the open log turn's mark, can still land.
- "An overwrite in place is free." Wrong on APFS and btrfs, where an overwrite of written blocks is a new allocation. Only a first write into blocks that were never written can avoid it, and even that is not proven on APFS.
- "A crash in the middle of the mark's write is a new case." It is today's torn tail: `Log.open` cuts a line that fails its CRC. The turn may resume, and it never showed "Cancelled".

## Options

### A: a reserve past the log's end (recommended, if a Mac proves it)

The log keeps R bytes, at least one block and at least one mark line, allocated past its length: `fallocate(KEEP_SIZE)` on Linux, `F_PREALLOCATE` with `F_ALLOCATEALL` on macOS. The log tracks how far its allocation reaches.

1. Before each append, the log makes sure that its allocation reaches `end + len + R`, in steps of 64 KiB, so most appends make no extra call. When that fails with ENOSPC or EDQUOT, the log refuses the batch before it touches the file. Nothing torn, nothing to cut.
2. A refused batch marks the session failed (D40), as now, with one difference: the session notes that the refusal was clean. A clean failure still lets one line through, the `turn_cancelling` mark of the open log turn, and only if no mark is there yet.
3. The mark goes at `end`, into the reserve, which needs no new block. Then fx syncs, and the screen may say "Cancelled".
4. After a torn write, a failed sync, or a failed `cutBack`, the session is failed as today, and no mark is written: torn bytes before the mark could make the scan read the log as corrupt.
5. After `Log.open` or `cutBack`, the log counts no reserve, because a cut frees it on Linux, so its next append asks again. When that fails, the append is refused cleanly.
6. When the file system has no reserve call (EOPNOTSUPP, a network mount), or refuses it for any reason but space, the log runs as today.

Cost: one new storage call (`reserve`) with a fault hook, one field in `Log`, a check before each append, a clean-refusal note in `Session`, and a narrow door for the mark when the session is failed. About 200 lines and their tests in `src/core/session_manager/`. Hot path: one `fallocate` per 64 KiB of log. Disk: up to 64 KiB more per open session log, given back when the log closes only on filesystems where a truncate frees it.

Risks:
- APFS may still fail the mark's write or its sync on a full container, because its metadata is copy-on-write. A Mac must prove it (below).
- The constraint "do not touch the session manager" in `TECHNICAL.md` must give way for this change.
- D40 gets one exception. `tests/tla/session_manager/` models D40, so its model and `system-design.md` change too.
- APFS's EINVAL on a small request, and its unreliable `fst_bytesalloc`: the log must read `st_blocks`.

### B: a cancel slot file beside the log

Each session gets `cancel.slot`, with allocated blocks that were never written. A cancel that cannot write its mark appends a small record to the slot: magic, version, the log turn's number, and a CRC. The next launch reads the slot before it decides what to resume, treats the named open log turn as marked, writes the real mark into the log when it can, and then empties the slot.

Cost: no change to the hot path, and it also keeps a cancel after a torn write, which A does not. But the slot is a second record of the truth: resume, fork, import, verify, convert, `fx doctor`, and libfx's journal must all read it, or the open must fold it into the log first, which needs a write that a full disk can refuse again. The slot needs the same reserve as A, so it has the same APFS question.

### C: a spare file that fx deletes to free space (rejected)

fx keeps a file of a few MiB and deletes it on ENOSPC, then writes the mark as a normal line. On APFS, a local snapshot can keep the deleted blocks, so the delete frees nothing. On ext4, the blocks come back only after the journal commits. Any other program can take the freed space first. It also needs the same D40 exception as A.

### D: a mark in shared memory (partial)

fx writes the cancel into a POSIX shared memory object, and the next launch reads it. It survives a crash or a kill of fx, not a power loss or a restart of the machine, so it cannot let the screen say "Cancelled" by the rule of `ShownCancelKept`. Useful only as an addition to A or B.

## Pick

A, if the Mac proof passes. It keeps one record of the truth, needs no new format, and lets an older fx read every log. B is the fallback if APFS refuses the write into a reserve but a separate slot file passes, or if Pranit wants a cancel kept after a torn write too.

## What the model shows

`TurnCancel.tla` has a `disk` now: the disk can fill at any step and stays full (`DiskFills`), and from then on only a write into a whole reserve lands. `FullDiskCancelKept` says that a cancel whose mark the marker tried to write on the full disk never resumes.

| Config | Space | Result |
| --- | --- | --- |
| `full-today` | today: a refused write marks the session failed | breaks `FullDiskCancelKept`: first write lands, Esc, the disk fills, the mark is refused, crash, the turn resumes |
| `full-reserved` | A | every rule holds, `ReserveWhole` too |
| `full-poison-on-refusal` | A, but a clean refusal still blocks the mark | breaks `FullDiskCancelKept` |
| `full-reserve-after-write` | A, but a write goes into the reserve and asks for the next reserve after | breaks `FullDiskCancelKept` |

The model does not show the filesystem's own behavior. It assumes that a write into a whole reserve lands. That is what the Mac must prove.

## What needs a Mac

1. On a small APFS disk image (`hdiutil create -size 64m -fs APFS`, no root needed), fill the volume, then: open a file that holds an `F_PREALLOCATE` reserve made before the fill, write a mark's bytes past its length, and `fsync`. Does the write land, and does the sync succeed? Repeat with `F_FULLFSYNC`, which fx does not use today.
2. The same with a local snapshot (`tmutil localsnapshot`) taken before the fill.
3. How `st_blocks` changes after `F_PREALLOCATE`, after a write into the reserve, and after `ftruncate` to a shorter length. Does the reserve stay after the truncate, as bitcoin#17887 reports?
4. Whether `F_PREALLOCATE` with `F_ALLOCATEALL` fails with ENOSPC, not EINVAL, when the volume is full, and its result when the file already holds more than the request.
5. A kill of fx in the middle of the mark's write on the full image, then `fx -c`: the log opens writable, the torn mark is cut, and the turn resumes with no "Cancelled" shown.

On Linux, the same steps run on a small ext4 or XFS loop image, or on tmpfs with a `size=` limit, which supports `fallocate`. They need a mount, so a CI job needs `sudo`. Step 3 on Linux checks that a truncate frees the reserve, which item 5 of option A takes for granted.

## Questions Pranit answered

- Q1: May this change touch `src/core/session_manager/` and add an exception to D40, the clean refusal that lets the mark through? Yes.
- Q2: Is 64 KiB per open session log fine as the reserve step? Yes.
- Q3: If APFS fails item 1, take B, or keep today's "Cancelling…" on a full disk and close the gap as known? Run the Mac tests first; if APFS fails, keep the gap on macOS, and ship A for Linux only.
