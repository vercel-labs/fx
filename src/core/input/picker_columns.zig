//! Which column of the `/model` and `/provider` pickers the composer text is
//! in. The text is the only record of what was picked: a column follows from
//! the words before it, so every edit, from any key, shows the column its text
//! names. A `/model` column highlights a value, not a row number, so a filter
//! never moves it to another value (`highlightRow`).
//! Pure: the caller looks each word up in the catalog and passes the facts in.

const std = @import("std");

pub const ModelPickerStage = enum {
    model,
    effort,
    fast,
};

/// Columns of the `/provider` picker, left to right.
pub const ProviderPickerStage = enum {
    provider,
    method,
    team,
    /// Which detected key to use, or `new` to paste one.
    key_source,
    /// Not a list: the column is the masked API key field.
    api_key,
};

/// One word of a command's arguments, as byte offsets into the text.
pub const Word = struct {
    start: usize,
    end: usize,
    /// Whitespace follows the word, so the person moved on from it.
    closed: bool,
};

/// `/model` reads its model, effort, and speed words.
pub const model_word_count = 3;

/// The words of `text` from `args_start` on, at most `out.len` of them,
/// stopping after the first word that the text ends in. An empty tail gives
/// one empty open word, so the result always holds at least one.
pub fn leadingWords(text: []const u8, args_start: usize, out: []Word) usize {
    std.debug.assert(out.len > 0);
    var index = skipSpaces(text, args_start);
    var count: usize = 0;
    while (count < out.len) {
        const start = index;
        while (index < text.len and !isSpace(text[index])) : (index += 1) {}
        const end = index;
        index = skipSpaces(text, end);
        out[count] = .{ .start = start, .end = end, .closed = end < text.len };
        count += 1;
        if (!out[count - 1].closed) break;
    }
    return count;
}

/// What the caller found for the words of a `/model` command.
pub const ModelWordFacts = struct {
    /// The first word is a catalog model id.
    model_known: bool = false,
    /// That model has reasoning levels to pick.
    has_effort: bool = false,
    /// That model has a speed to pick.
    has_speed: bool = false,
    /// The second word names a level of that model.
    effort_known: bool = false,
};

pub const ModelPlace = struct {
    stage: ModelPickerStage,
    /// Where the active column's query starts in the text.
    query_start: usize,
};

/// The column the words are in. A word counts as picked only when it is
/// closed and names an option of its column, so erasing into a word, or
/// changing it, makes its own column active with the word as the query.
pub fn modelPlace(args_start: usize, words: []const Word, facts: ModelWordFacts) ModelPlace {
    std.debug.assert(words.len > 0);
    const model_word = words[0];
    const offers_more = facts.has_effort or facts.has_speed;
    if (!model_word.closed or !facts.model_known or !offers_more or words.len < 2) {
        return .{ .stage = .model, .query_start = args_start };
    }
    const effort_word = words[1];
    if (!effort_word.closed or !facts.effort_known or !facts.has_speed or words.len < 3) {
        return .{ .stage = .effort, .query_start = effort_word.start };
    }
    return .{ .stage = .fast, .query_start = words[2].start };
}

/// `/provider` reads its provider and method words. The column after them
/// takes the rest of the text as its query.
pub const provider_word_count = 3;

/// What the caller found for the words of a `/provider` command. A word names
/// an option when it equals the option's label, ignoring case, as Enter reads
/// it.
pub const ProviderWordFacts = struct {
    /// The first word names a provider that has sign-in methods.
    provider_known: bool = false,
    /// The second word names one of that provider's methods.
    method_known: bool = false,
    /// The column that method opens, or null when it opens none that can
    /// show now: Enter on it acts, or loads what its column lists.
    next_stage: ?ProviderPickerStage = null,
};

pub const ProviderPlace = struct {
    stage: ProviderPickerStage,
    /// Where the active column's query starts in the text.
    query_start: usize,
};

/// The `/provider` column the words are in, by the rule `modelPlace` follows:
/// a word counts as picked only when it is closed and names an option of its
/// column, so erasing into a word makes its own column active with the word
/// as the query.
pub fn providerPlace(args_start: usize, words: []const Word, facts: ProviderWordFacts) ProviderPlace {
    std.debug.assert(words.len > 0);
    if (!words[0].closed or !facts.provider_known or words.len < 2) {
        return .{ .stage = .provider, .query_start = args_start };
    }
    const method_word = words[1];
    const next_stage = facts.next_stage orelse return .{ .stage = .method, .query_start = method_word.start };
    if (!method_word.closed or !facts.method_known or words.len < 3) {
        return .{ .stage = .method, .query_start = method_word.start };
    }
    return .{ .stage = next_stage, .query_start = words[2].start };
}

/// The row a column highlights. The value the person moved to with the
/// arrows stays highlighted while a row shows it. Else the row the query
/// names exactly, so Enter and Tab take the row the footer shows. Else the
/// value in use while the query is empty, so Enter keeps it. Else the first
/// row, the best match for the query.
/// `highlighted_row`, `exact_row`, and `current_row` are the rows that show
/// those values.
pub fn highlightRow(highlighted_row: ?usize, exact_row: ?usize, current_row: ?usize, query_empty: bool) usize {
    if (highlighted_row) |row| return row;
    if (exact_row) |row| return row;
    if (query_empty) {
        if (current_row) |row| return row;
    }
    return 0;
}

fn isSpace(byte: u8) bool {
    return byte == ' ' or byte == '\t';
}

fn skipSpaces(text: []const u8, start: usize) usize {
    var index = start;
    while (index < text.len and isSpace(text[index])) : (index += 1) {}
    return index;
}

const known_full: ModelWordFacts = .{ .model_known = true, .has_effort = true, .has_speed = true, .effort_known = true };

fn placeOf(text: []const u8, facts: ModelWordFacts) ModelPlace {
    var words: [model_word_count]Word = undefined;
    const count = leadingWords(text, "/model ".len, &words);
    return modelPlace("/model ".len, words[0..count], facts);
}

test "leading words mark each word closed only when whitespace follows it" {
    var words: [model_word_count]Word = undefined;
    const text = "/model  a/b  high fast";
    const count = leadingWords(text, "/model ".len, &words);
    try std.testing.expectEqual(@as(usize, 3), count);
    try std.testing.expectEqualStrings("a/b", text[words[0].start..words[0].end]);
    try std.testing.expect(words[0].closed);
    try std.testing.expectEqualStrings("high", text[words[1].start..words[1].end]);
    try std.testing.expectEqualStrings("fast", text[words[2].start..words[2].end]);
    try std.testing.expect(!words[2].closed);

    const empty = leadingWords("/model ", "/model ".len, &words);
    try std.testing.expectEqual(@as(usize, 1), empty);
    try std.testing.expectEqual(words[0].start, words[0].end);
    try std.testing.expect(!words[0].closed);
}

test "each picked word moves the active column one to the right" {
    try std.testing.expectEqual(ModelPickerStage.model, placeOf("/model a/b", known_full).stage);
    try std.testing.expectEqual(ModelPickerStage.effort, placeOf("/model a/b ", known_full).stage);
    try std.testing.expectEqual(ModelPickerStage.effort, placeOf("/model a/b hig", known_full).stage);

    const speed = placeOf("/model a/b high ", known_full);
    try std.testing.expectEqual(ModelPickerStage.fast, speed.stage);
    try std.testing.expectEqual("/model a/b high ".len, speed.query_start);
}

test "erasing into a picked word makes that word the query of its own column" {
    const effort = placeOf("/model a/b high", known_full);
    try std.testing.expectEqual(ModelPickerStage.effort, effort.stage);
    try std.testing.expectEqual("/model a/b ".len, effort.query_start);

    const model = placeOf("/model a/b", known_full);
    try std.testing.expectEqual(ModelPickerStage.model, model.stage);
    try std.testing.expectEqual("/model ".len, model.query_start);
}

test "a word the catalog does not name keeps its column open with the whole tail as query" {
    var facts = known_full;
    facts.model_known = false;
    const unknown_model = placeOf("/model nope high ", facts);
    try std.testing.expectEqual(ModelPickerStage.model, unknown_model.stage);
    try std.testing.expectEqual("/model ".len, unknown_model.query_start);

    facts = known_full;
    facts.effort_known = false;
    const unknown_level = placeOf("/model a/b turbo fast", facts);
    try std.testing.expectEqual(ModelPickerStage.effort, unknown_level.stage);
    try std.testing.expectEqual("/model a/b ".len, unknown_level.query_start);
}

test "the highlight follows the person's value, then an exact match, then the value in use, then the best match" {
    try std.testing.expectEqual(@as(usize, 3), highlightRow(3, 2, 1, false));
    try std.testing.expectEqual(@as(usize, 3), highlightRow(3, null, 1, true));
    try std.testing.expectEqual(@as(usize, 2), highlightRow(null, 2, 1, false));
    try std.testing.expectEqual(@as(usize, 1), highlightRow(null, null, 1, true));
    // A typed query ranks its rows, so the best match comes first.
    try std.testing.expectEqual(@as(usize, 0), highlightRow(null, null, 1, false));
    try std.testing.expectEqual(@as(usize, 0), highlightRow(null, null, null, true));
}

fn providerPlaceOf(text: []const u8, facts: ProviderWordFacts) ProviderPlace {
    var words: [provider_word_count]Word = undefined;
    const count = leadingWords(text, "/provider ".len, &words);
    return providerPlace("/provider ".len, words[0..count], facts);
}

const provider_known_full: ProviderWordFacts = .{ .provider_known = true, .method_known = true, .next_stage = .team };

test "each picked provider word moves the active column one to the right" {
    const provider = providerPlaceOf("/provider ", provider_known_full);
    try std.testing.expectEqual(ProviderPickerStage.provider, provider.stage);
    try std.testing.expectEqual("/provider ".len, provider.query_start);
    try std.testing.expectEqual(ProviderPickerStage.provider, providerPlaceOf("/provider vercel", provider_known_full).stage);

    const method = providerPlaceOf("/provider vercel ", provider_known_full);
    try std.testing.expectEqual(ProviderPickerStage.method, method.stage);
    try std.testing.expectEqual("/provider vercel ".len, method.query_start);

    const team = providerPlaceOf("/provider vercel oauth ", provider_known_full);
    try std.testing.expectEqual(ProviderPickerStage.team, team.stage);
    try std.testing.expectEqual("/provider vercel oauth ".len, team.query_start);

    for ([_]ProviderPickerStage{ .key_source, .api_key }) |next_stage| {
        var facts = provider_known_full;
        facts.next_stage = next_stage;
        try std.testing.expectEqual(next_stage, providerPlaceOf("/provider vercel api-key ", facts).stage);
    }
}

test "erasing into a picked provider word makes that word the query of its own column" {
    const method = providerPlaceOf("/provider vercel oaut", provider_known_full);
    try std.testing.expectEqual(ProviderPickerStage.method, method.stage);
    try std.testing.expectEqual("/provider vercel ".len, method.query_start);

    try std.testing.expectEqual(ProviderPickerStage.method, providerPlaceOf("/provider vercel oauth", provider_known_full).stage);

    const provider = providerPlaceOf("/provider verce", provider_known_full);
    try std.testing.expectEqual(ProviderPickerStage.provider, provider.stage);
    try std.testing.expectEqual("/provider ".len, provider.query_start);
}

test "a provider word the column does not name keeps its column open with the whole tail as query" {
    var facts = provider_known_full;
    facts.provider_known = false;
    const unknown_provider = providerPlaceOf("/provider nope oauth ", facts);
    try std.testing.expectEqual(ProviderPickerStage.provider, unknown_provider.stage);
    try std.testing.expectEqual("/provider ".len, unknown_provider.query_start);

    facts = provider_known_full;
    facts.method_known = false;
    const unknown_method = providerPlaceOf("/provider vercel nope acme", facts);
    try std.testing.expectEqual(ProviderPickerStage.method, unknown_method.stage);
    try std.testing.expectEqual("/provider vercel ".len, unknown_method.query_start);
}

test "a method with no column to show keeps the method column open" {
    var facts = provider_known_full;
    facts.next_stage = null;
    const place = providerPlaceOf("/provider vercel oauth ", facts);
    try std.testing.expectEqual(ProviderPickerStage.method, place.stage);
    try std.testing.expectEqual("/provider vercel ".len, place.query_start);
}

test "the last provider column takes the rest of the text, spaces and all" {
    const team = providerPlaceOf("/provider vercel oauth my team", provider_known_full);
    try std.testing.expectEqual(ProviderPickerStage.team, team.stage);
    try std.testing.expectEqual("/provider vercel oauth ".len, team.query_start);

    // A label with a space never reads as a picked word, so its column
    // stays open with every word of it in the query.
    var facts = provider_known_full;
    facts.provider_known = false;
    const connection = providerPlaceOf("/provider my connection", facts);
    try std.testing.expectEqual(ProviderPickerStage.provider, connection.stage);
    try std.testing.expectEqual("/provider ".len, connection.query_start);
}

test "a model offers only the columns it has" {
    const plain = placeOf("/model a/b ", .{ .model_known = true });
    try std.testing.expectEqual(ModelPickerStage.model, plain.stage);

    const no_speed = placeOf("/model a/b high ", .{ .model_known = true, .has_effort = true, .effort_known = true });
    try std.testing.expectEqual(ModelPickerStage.effort, no_speed.stage);

    const no_levels = placeOf("/model a/b default ", .{ .model_known = true, .has_speed = true, .effort_known = true });
    try std.testing.expectEqual(ModelPickerStage.fast, no_levels.stage);
}
