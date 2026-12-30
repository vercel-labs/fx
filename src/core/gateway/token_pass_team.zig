//! What the process knows of its AI Gateway team's Token Pass: whether the
//! team has one, and the models AI Gateway marks as paid by it in the model
//! catalog. This facade holds a single default entry in `default_store`
//! (`token_pass_store.Store`), serving callers that still track one AI Gateway
//! credential at a time; any thread reads, such as the permission reviewer and
//! the vision tool, which run off the main thread.
const std = @import("std");
const model_catalog = @import("model_catalog.zig");
const token_pass = @import("token_pass.zig");
const token_pass_store = @import("token_pass_store.zig");

/// The source an owner names for an answer it reads from the catalog's
/// marks, which is fx's reading rather than AI Gateway answering.
pub const catalog_source = "catalog";

var default_store: token_pass_store.Store = .init();

/// Takes the team's answer. `heard` is true for one AI Gateway gave in this
/// run, and false for the answer saved from an earlier run.
pub fn publishAnswer(new_answer: ?token_pass.Answer, heard: bool) void {
    default_store.publishAnswerFor(token_pass_store.default_key, new_answer, heard);
}

/// Takes the Token Pass models an AI Gateway catalog fetched in this run
/// marks. It does not set the answer; see `catalogAnswers`.
pub fn publishCatalog(entries: []const model_catalog.ModelCatalogEntry) void {
    default_store.publishCatalogFor(token_pass_store.default_key, entries);
}

/// Takes the Token Pass models a catalog copy an earlier run saved marks.
/// They name the models, but answer for the team only once this run fetches
/// a catalog, so the answer saved for the team stands until then.
pub fn publishSavedCatalog(entries: []const model_catalog.ModelCatalogEntry) void {
    default_store.publishSavedCatalogFor(token_pass_store.default_key, entries);
}

/// Whether the catalog's marks answer for the team: AI Gateway marks models
/// only for a team with an active pass, so a catalog with marks says the team
/// has Token Pass until AI Gateway answers otherwise in this run. An answer
/// from this run wins when the two disagree, and a catalog without marks, or
/// a copy an earlier run saved, says nothing.
pub fn catalogAnswers() bool {
    return default_store.catalogAnswersFor(token_pass_store.default_key);
}

/// Forgets the team, for a new credential or provider.
pub fn clear() void {
    default_store.clearFor(token_pass_store.default_key);
}

/// A copy of what the process knows of the team.
pub fn snapshot() token_pass.Team {
    return default_store.snapshotFor(token_pass_store.default_key);
}

/// Whether the process's team has Token Pass, as `snapshot` says.
pub fn hasPass() bool {
    return default_store.hasPassFor(token_pass_store.default_key);
}

/// fx's Token Pass model for a side call, as `token_pass.modelForSideCall`
/// chooses it for the process's team.
pub fn modelForSideCall(call: token_pass.SideCall, session_model: []const u8, fallback_model: []const u8) []const u8 {
    return default_store.modelForSideCall(token_pass_store.default_key, call, session_model, fallback_model);
}

/// The Token Pass model that retries a summary, as
/// `token_pass.compactionFallback` chooses it for the process's team.
pub fn compactionFallback(primary: []const u8) ?[]const u8 {
    return default_store.compactionFallback(token_pass_store.default_key, primary);
}

/// Whether the team's Token Pass pays for `model`.
pub fn paysFor(model: []const u8) bool {
    return default_store.paysFor(token_pass_store.default_key, model);
}

test "token pass team: marks answer until AI Gateway does, and an answer from this run wins" {
    defer clear();
    clear();
    var entries = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("zai/glm-5.3"), .model_type = @constCast("language"), .token_pass = true },
        .{ .id = @constCast("acme/new-pass-model"), .model_type = @constCast("language"), .token_pass = true },
        .{ .id = @constCast("openai/gpt-6-sol"), .model_type = @constCast("language") },
    };

    // A saved "no pass" from an earlier run gives way to this run's marks.
    publishAnswer(.no_pass, false);
    publishCatalog(&entries);
    try std.testing.expect(catalogAnswers());
    try std.testing.expect(paysFor("zai/glm-5.3"));
    try std.testing.expect(paysFor("acme/new-pass-model"));
    try std.testing.expect(!paysFor("openai/gpt-6-sol"));

    // AI Gateway saying "no pass" in this run wins over the marks, which then
    // only name the models.
    publishAnswer(.no_pass, true);
    try std.testing.expect(!catalogAnswers());
    try std.testing.expect(!snapshot().has_pass);
    try std.testing.expect(!paysFor("zai/glm-5.3"));
    try std.testing.expectEqual(@as(u8, 2), snapshot().models.count);

    // A catalog without marks says nothing: a saved "has pass" stands.
    clear();
    publishAnswer(.has_pass, false);
    entries[0].token_pass = false;
    entries[1].token_pass = false;
    publishCatalog(&entries);
    try std.testing.expect(!catalogAnswers());
    try std.testing.expect(snapshot().has_pass);
    try std.testing.expect(!paysFor("zai/glm-5.3"));

    clear();
    try std.testing.expect(!snapshot().has_pass);
    try std.testing.expectEqual(@as(u8, 0), snapshot().models.count);
}

test "token pass team: a saved catalog copy's marks name the models but never answer over a saved answer" {
    defer clear();
    clear();
    var entries = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("zai/glm-5.3"), .model_type = @constCast("language"), .token_pass = true },
    };
    publishAnswer(.no_pass, false);
    publishSavedCatalog(&entries);
    try std.testing.expect(!catalogAnswers());
    try std.testing.expect(!snapshot().has_pass);
    try std.testing.expectEqual(@as(u8, 1), snapshot().models.count);

    // This run's fetch marks the same models, and then the marks answer.
    publishCatalog(&entries);
    try std.testing.expect(catalogAnswers());
    try std.testing.expect(paysFor("zai/glm-5.3"));
}
