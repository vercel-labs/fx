const web_search_contract = @import("../host/tools/web_search_contract.zig");

pub const Request = web_search_contract.ProviderRequest;
pub const Progress = web_search_contract.Progress;
pub const ProgressFn = web_search_contract.ProgressFn;
pub const Response = web_search_contract.ProviderResponse;
