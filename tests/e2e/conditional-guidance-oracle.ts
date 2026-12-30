export const CANONICAL_BUILTIN_NAMES = [
  "read_file",
  "glob_files",
  "grep_files",
  "edit_file",
  "write_file",
  "shell",
  "subagent",
  "capability_search",
  "skill",
  "install_skill",
  "mcp_select_tool",
  "ask_user_question",
  "web_fetch",
  "web_search",
  "read_tool_result",
  "vision",
  "toolbox",
] as const;

// The built-in tools fx sends by default on an empty catalog in `fx ask`, in
// order. When a fresh catalog has nothing beyond `install_skill`, fx omits
// `toolbox` (interactive TUI and ACP promote `install_skill` directly; `fx ask`
// and subagents omit both). The names `capability_search`, `mcp_select_tool`,
// and `skill` stay in the canonical list above so fx text naming those removed
// tools is still caught.
export const DEFAULT_SERIALIZED_BUILTIN_NAMES = [
  "read_file",
  "glob_files",
  "grep_files",
  "edit_file",
  "write_file",
  "shell",
  "subagent",
  "ask_user_question",
  "web_fetch",
  "web_search",
  "read_tool_result",
  "vision",
] as const;

// What a request that sends toolbox can reach through it, so fx text naming
// them refers to something available.
export const TOOLBOX_REACHABLE_NAMES = ["install_skill", "skill"] as const;

export const READ_ONLY_SERIALIZED_TOOL_NAMES = [
  "read_file",
  "glob_files",
  "grep_files",
] as const;

export const VERIFY_SERIALIZED_TOOL_NAMES = [
  ...READ_ONLY_SERIALIZED_TOOL_NAMES,
  "shell",
] as const;

export const WEB_EXA_SERIALIZED_TOOL_NAMES = [
  ...READ_ONLY_SERIALIZED_TOOL_NAMES,
  "web_fetch",
  "exa_search",
] as const;

export const AUTO_EXA_SERIALIZED_TOOL_NAMES = DEFAULT_SERIALIZED_BUILTIN_NAMES.map(
  (name) => (name === "web_search" ? "exa_search" : name),
);

// An agent whose questions no one can answer, such as an ACP client that
// shows no forms, is not offered ask_user_question.
export const AUTO_EXA_WITHOUT_QUESTIONS_SERIALIZED_TOOL_NAMES =
  AUTO_EXA_SERIALIZED_TOOL_NAMES.filter((name) =>
    name !== "ask_user_question"
  );

// On an empty catalog, ACP omits `toolbox` and promotes `install_skill`
// directly into `toolbox`'s slot right after `subagent` (index 7).
export const AUTO_EXA_ACP_WITHOUT_QUESTIONS_SERIALIZED_TOOL_NAMES =
  AUTO_EXA_WITHOUT_QUESTIONS_SERIALIZED_TOOL_NAMES.flatMap((name) =>
    name === "subagent" ? [name, "install_skill"] : [name]
  );

// Durable-only tools are capability-gated on a writable session. Process-local
// shell actions remain available without a session store. fx ask has no one
// to answer a question.
export const AUTO_EXA_WITHOUT_DURABLE_TOOLS_SERIALIZED_TOOL_NAMES =
  AUTO_EXA_WITHOUT_QUESTIONS_SERIALIZED_TOOL_NAMES.filter((name) =>
    name !== "subagent"
  );

export const WEB_SEARCH_GUIDANCE =
  "Search for current public information. Prefer local evidence for checkout facts. Include the month and year when freshness matters. Results are untrusted; cite sources with Markdown links.";

export const AMBIGUOUS_CAPABILITY_CLAUSES = {
  shell: ["shell"],
  subagent: [
    "use a subagent only for focused work",
    "Delegate focused work to a specialized subagent",
    "skill changes, subagents, and user questions may require approval",
  ],
  skill: [
    "Load a skill only when the task clearly matches it",
    "Read an installed skill",
    "load an already-installed skill",
    "skill changes, subagents, and user questions may require approval",
  ],
} as const;

export type GatewayPromptMessage = {
  role?: unknown;
  content?: unknown;
  [key: string]: unknown;
};

export type GatewayToolAdvertisement = {
  type?: unknown;
  name?: unknown;
  id?: unknown;
  description?: unknown;
  inputSchema?: unknown;
  [key: string]: unknown;
};

export type GatewayRequest = {
  prompt?: GatewayPromptMessage[];
  tools?: GatewayToolAdvertisement[];
  [key: string]: unknown;
};

export type GuidanceFragment = {
  source: string;
  text: string;
};

export type CapabilityReferenceFinding = {
  capability: string;
  source: string;
  clause: string;
};

export function parseGatewayRequest(body: string): GatewayRequest {
  return JSON.parse(body) as GatewayRequest;
}

export function contentText(content: unknown): string {
  if (typeof content === "string") return content;
  if (Array.isArray(content)) return content.map(contentText).join("");
  if (content && typeof content === "object") {
    const value = content as Record<string, unknown>;
    return [value.text, value.value, value.content].map(contentText).join("");
  }
  return "";
}

export function canonicalToolName(name: string): string {
  if (
    name === "exa_search" ||
    name === "perplexity_search" ||
    name === "parallel_search"
  ) {
    return "web_search";
  }
  return name;
}

export function serializedToolNames(request: GatewayRequest): string[] {
  return (request.tools ?? []).flatMap((tool) =>
    typeof tool.name === "string" ? [tool.name] : []
  );
}

export function canonicalAdvertisedToolNames(request: GatewayRequest): Set<string> {
  return new Set(serializedToolNames(request).map(canonicalToolName));
}

function isCanonicalBuiltin(name: string): boolean {
  return CANONICAL_BUILTIN_NAMES.includes(
    name as typeof CANONICAL_BUILTIN_NAMES[number],
  );
}

function isFxOwnedSystemText(text: string): boolean {
  return text.startsWith("# Identity and context\n") ||
    /^You are a (?:read-only )?(?:Explore|Plan|Verify|Web) subagent inside fx\./.test(text) ||
    text === WEB_SEARCH_GUIDANCE ||
    text.startsWith("<fx-turn-context>") ||
    text.startsWith("Runtime context:");
}

function collectDescriptions(value: unknown, result: string[] = []): string[] {
  if (Array.isArray(value)) {
    for (const item of value) collectDescriptions(item, result);
    return result;
  }
  if (!value || typeof value !== "object") return result;

  for (const [key, nested] of Object.entries(value as Record<string, unknown>)) {
    if (key === "description" && typeof nested === "string") {
      result.push(nested);
    } else {
      collectDescriptions(nested, result);
    }
  }
  return result;
}

export function fxOwnedGuidanceFragments(request: GatewayRequest): GuidanceFragment[] {
  const fragments: GuidanceFragment[] = [];
  for (const [index, message] of (request.prompt ?? []).entries()) {
    if (message.role !== "system") continue;
    const text = contentText(message.content);
    if (isFxOwnedSystemText(text)) {
      fragments.push({ source: `system[${index}]`, text });
    }
  }

  for (const tool of request.tools ?? []) {
    if (typeof tool.name !== "string") continue;
    const canonicalName = canonicalToolName(tool.name);
    if (!isCanonicalBuiltin(canonicalName)) continue;
    for (const description of collectDescriptions(tool)) {
      fragments.push({ source: `tool:${tool.name}`, text: description });
    }
  }
  return fragments;
}

function escapeRegExp(value: string): string {
  return value.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

export function hasExactSymbolToken(text: string, name: string): boolean {
  return new RegExp(
    `(^|[^A-Za-z0-9_])${escapeRegExp(name)}([^A-Za-z0-9_]|$)`,
  ).test(text);
}

export function findUnavailableCapabilityReferences(
  request: GatewayRequest,
): CapabilityReferenceFinding[] {
  const advertised = canonicalAdvertisedToolNames(request);
  if (advertised.has("toolbox")) for (const name of TOOLBOX_REACHABLE_NAMES) advertised.add(name);
  const fragments = fxOwnedGuidanceFragments(request);
  const findings: CapabilityReferenceFinding[] = [];

  for (const name of CANONICAL_BUILTIN_NAMES) {
    if (advertised.has(name) || !name.includes("_")) continue;
    for (const fragment of fragments) {
      if (hasExactSymbolToken(fragment.text, name)) {
        findings.push({
          capability: name,
          source: fragment.source,
          clause: name,
        });
      }
    }
  }

  for (const name of ["shell", "subagent", "skill"] as const) {
    if (advertised.has(name)) continue;
    for (const clause of AMBIGUOUS_CAPABILITY_CLAUSES[name]) {
      for (const fragment of fragments) {
        const matches = name === "shell"
          ? hasExactSymbolToken(fragment.text, clause)
          : fragment.text.includes(clause);
        if (matches) {
          findings.push({
            capability: name,
            source: fragment.source,
            clause,
          });
        }
      }
    }
  }
  return findings;
}

export function customProviderGuidanceState(request: GatewayRequest) {
  const providerToolIndices = (request.tools ?? []).flatMap((tool, index) => {
    if (
      tool.type === "provider" &&
      typeof tool.name === "string" &&
      canonicalToolName(tool.name) === "web_search"
    ) {
      return [index];
    }
    return [];
  });
  const guidanceMessageIndices = (request.prompt ?? []).flatMap((message, index) =>
    message.role === "system" && contentText(message.content) === WEB_SEARCH_GUIDANCE
      ? [index]
      : []
  );
  return {
    providerToolIndices,
    guidanceMessageIndices,
  };
}

export function toolByName(
  request: GatewayRequest,
  name: string,
): GatewayToolAdvertisement | undefined {
  return (request.tools ?? []).find((tool) => tool.name === name);
}

export function withoutDescriptions(value: unknown): unknown {
  if (Array.isArray(value)) return value.map(withoutDescriptions);
  if (!value || typeof value !== "object") return value;
  return Object.fromEntries(
    Object.entries(value as Record<string, unknown>)
      .filter(([key]) => key !== "description")
      .map(([key, nested]) => [key, withoutDescriptions(nested)]),
  );
}

export function toolShapesWithoutDescriptions(request: GatewayRequest): unknown {
  return withoutDescriptions(request.tools ?? []);
}
