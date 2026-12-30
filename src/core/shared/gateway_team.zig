//! Whether a Vercel team name can go to AI Gateway. Imports only `std`, so
//! modules that must build alone, such as `src/usage/`, can use it.

/// Team identifiers reach the gateway as a query value, so reject anything that
/// would need percent-encoding rather than build a malformed URL. Accepts both
/// the `team_` id form and the slug form.
pub fn valid(team: []const u8) bool {
    if (team.len == 0 or team.len > 128) return false;
    for (team) |char| switch (char) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_' => {},
        else => return false,
    };
    return true;
}
