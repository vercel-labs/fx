//! The ACP v1 types that a message in `spec/acp/v1/schema.json` reaches, each with the `shape.Type` table that `codec.zig` walks.
//!
//! Written by `scripts/gen_acp_types.py` from the schema; do not edit by hand.

const std = @import("std");
const shape = @import("shape.zig");
const jsonrpc_codec = @import("../jsonrpc_codec.zig");

pub const RequestId = jsonrpc_codec.RequestId;

/// Typed identifier used for auth method values on the wire.
pub const AuthMethodId = []const u8;
/// Unique identifier for a context compaction within a session.
pub const CompactionId = []const u8;
/// Lifecycle state of a context compaction. Known values: `in_progress`, `completed`, `failed`, `cancelled`; any other string is kept.
pub const CompactionStatus = []const u8;
/// Unique identifier for an elicitation.
pub const ElicitationId = []const u8;
/// Unique identifier for a message within a session.
pub const MessageId = []const u8;
/// Severity hint for a session notice. Known values: `info`, `warning`, `error`; any other string is kept.
pub const NoticeSeverity = []const u8;
/// Unique identifier for a permission option.
pub const PermissionOptionId = []const u8;
/// Protocol version identifier.
pub const ProtocolVersion = u16;
/// Unique identifier for a session configuration option value group.
pub const SessionConfigGroupId = []const u8;
/// Unique identifier for a session configuration option.
pub const SessionConfigId = []const u8;
/// Semantic category for a session configuration option. Known values: `mode`, `model`, `model_config`, `thought_level`; any other string is kept.
pub const SessionConfigOptionCategory = []const u8;
/// Unique identifier for a session configuration option value.
pub const SessionConfigValueId = []const u8;
/// A unique identifier for a conversation session between a client and agent.
pub const SessionId = []const u8;
/// Unique identifier for a Session Mode.
pub const SessionModeId = []const u8;
/// How the Agent combines a client-provided system prompt with its own instructions. Known values: `append`, `override`; any other string is kept.
pub const SystemPromptMode = []const u8;
/// Typed identifier used for terminal values on the wire.
pub const TerminalId = []const u8;
/// Unique identifier for a tool call within a session.
pub const ToolCallId = []const u8;

/// Authentication-related capabilities supported by the agent.
pub const AgentAuthCapabilities = struct {
    /// Whether the agent supports the logout method.
    logout: ?*const LogoutCapabilities = null,
    meta: ?std.json.Value = null,

    pub const zero: AgentAuthCapabilities = .{};
    pub const table: *const shape.Type = &agent_auth_capabilities_type;
};

/// Capabilities supported by the agent.
pub const AgentCapabilities = struct {
    /// Whether the agent supports `session/load`.
    load_session: bool = false,
    /// Prompt capabilities supported by the agent.
    prompt_capabilities: PromptCapabilities = .{},
    /// MCP capabilities supported by the agent.
    mcp_capabilities: McpCapabilities = .{},
    /// Session lifecycle and prompt capabilities advertised by the agent.
    session_capabilities: SessionCapabilities = .{},
    /// Authentication-related capabilities supported by the agent.
    auth: AgentAuthCapabilities = .{},
    meta: ?std.json.Value = null,

    pub const zero: AgentCapabilities = .{};
    pub const table: *const shape.Type = &agent_capabilities_type;
};

/// Optional annotations for the client.
pub const Annotations = struct {
    /// Intended recipients for this content, such as the user or assistant.
    audience: ?[]const Role = null,
    /// Timestamp indicating when the underlying resource was last modified.
    last_modified: ?[]const u8 = null,
    /// Relative importance of this content when clients choose what to surface.
    priority: ?f64 = null,
    meta: ?std.json.Value = null,

    pub const zero: Annotations = .{};
    pub const table: *const shape.Type = &annotations_type;
};

/// Audio provided to or from an LLM.
pub const AudioContent = struct {
    /// Optional annotations that help clients decide how to display or route this content.
    annotations: ?*const Annotations = null,
    /// Base64-encoded media payload.
    data: []const u8 = "",
    /// MIME type describing the encoded media payload.
    mime_type: []const u8 = "",
    meta: ?std.json.Value = null,

    pub const zero: AudioContent = .{};
    pub const table: *const shape.Type = &audio_content_type;
};

/// Authentication capabilities supported by the client.
pub const AuthCapabilities = struct {
    /// Whether the client supports `terminal` authentication methods.
    terminal: bool = false,
    meta: ?std.json.Value = null,

    pub const zero: AuthCapabilities = .{};
    pub const table: *const shape.Type = &auth_capabilities_type;
};

/// Describes an available authentication method.
pub const AuthMethod = struct {
    kind: Kind = .terminal,
    value: Value = .{ .terminal = &AuthMethodTerminal.zero },

    pub const Kind = enum(u8) { terminal, agent };
    pub const Value = extern union {
        terminal: *const AuthMethodTerminal,
        agent: *const AuthMethodAgent,
    };
    pub const zero: AuthMethod = .{};
    pub const table: *const shape.Type = &auth_method_type;
};

/// Agent handles authentication itself through `authenticate`.
pub const AuthMethodAgent = struct {
    /// Unique identifier for this authentication method.
    id: AuthMethodId = "",
    /// Human-readable name of the authentication method.
    name: []const u8 = "",
    /// Optional human-readable description of this authentication method.
    description: ?[]const u8 = null,
    meta: ?std.json.Value = null,

    pub const zero: AuthMethodAgent = .{};
    pub const table: *const shape.Type = &auth_method_agent_type;
};

/// Terminal-based authentication method.
pub const AuthMethodTerminal = struct {
    /// Unique identifier for this authentication method.
    id: AuthMethodId = "",
    /// Human-readable name of the authentication method.
    name: []const u8 = "",
    /// Optional human-readable description of this authentication method.
    description: ?[]const u8 = null,
    /// Additional arguments to append to the configured agent invocation for terminal auth.
    args: ?[]const []const u8 = null,
    /// Additional environment variables to set on the configured agent invocation for terminal auth.
    env: ?[]const AuthMethodTerminal.EnvEntry = null,
    meta: ?std.json.Value = null,

    pub const zero: AuthMethodTerminal = .{};
    pub const table: *const shape.Type = &auth_method_terminal_type;

    /// One member of `env`.
    pub const EnvEntry = struct {
        key: []const u8 = "",
        value: []const u8 = "",

        pub const zero: AuthMethodTerminal.EnvEntry = .{};
        pub const table: *const shape.Type = &auth_method_terminal_env_entry_type;
    };
};

/// Request parameters for the authenticate method.
pub const AuthenticateRequest = struct {
    /// The ID of the authentication method to use.
    method_id: AuthMethodId = "",
    meta: ?std.json.Value = null,

    pub const zero: AuthenticateRequest = .{};
    pub const table: *const shape.Type = &authenticate_request_type;
};

/// Response to the `authenticate` method.
pub const AuthenticateResponse = struct {
    meta: ?std.json.Value = null,

    pub const zero: AuthenticateResponse = .{};
    pub const table: *const shape.Type = &authenticate_response_type;
};

/// Information about a command.
pub const AvailableCommand = struct {
    /// Command name (e.g., `create_plan`, `research_codebase`).
    name: []const u8 = "",
    /// Human-readable description of what the command does.
    description: []const u8 = "",
    /// Input for the command if required
    input: ?*const AvailableCommandInput = null,
    meta: ?std.json.Value = null,

    pub const zero: AvailableCommand = .{};
    pub const table: *const shape.Type = &available_command_type;
};

/// The input specification for a command.
pub const AvailableCommandInput = struct {
    kind: Kind = .unstructured,
    value: Value = .{ .unstructured = &UnstructuredCommandInput.zero },

    pub const Kind = enum(u8) { unstructured };
    pub const Value = extern union {
        unstructured: *const UnstructuredCommandInput,
    };
    pub const zero: AvailableCommandInput = .{};
    pub const table: *const shape.Type = &available_command_input_type;
};

/// Available commands are ready or have changed
pub const AvailableCommandsUpdate = struct {
    /// Commands the agent can execute
    available_commands: []const AvailableCommand = &.{},
    meta: ?std.json.Value = null,

    pub const zero: AvailableCommandsUpdate = .{};
    pub const table: *const shape.Type = &available_commands_update_type;
};

/// Binary resource contents.
pub const BlobResourceContents = struct {
    /// Base64-encoded bytes for a binary resource payload.
    blob: []const u8 = "",
    /// MIME type describing the encoded media payload.
    mime_type: ?[]const u8 = null,
    /// URI associated with this resource or media payload.
    uri: []const u8 = "",
    meta: ?std.json.Value = null,

    pub const zero: BlobResourceContents = .{};
    pub const table: *const shape.Type = &blob_resource_contents_type;
};

/// Capabilities for boolean session configuration options.
pub const BooleanConfigOptionCapabilities = struct {
    meta: ?std.json.Value = null,

    pub const zero: BooleanConfigOptionCapabilities = .{};
    pub const table: *const shape.Type = &boolean_config_option_capabilities_type;
};

/// Schema for boolean properties in an elicitation form.
pub const BooleanPropertySchema = struct {
    /// Optional title for the property.
    title: ?[]const u8 = null,
    /// Human-readable description.
    description: ?[]const u8 = null,
    /// Default value.
    default: ?bool = null,
    meta: ?std.json.Value = null,

    pub const zero: BooleanPropertySchema = .{};
    pub const table: *const shape.Type = &boolean_property_schema_type;
};

/// Notification to cancel ongoing operations for a session.
pub const CancelNotification = struct {
    /// The ID of the session to cancel operations for.
    session_id: SessionId = "",
    meta: ?std.json.Value = null,

    pub const zero: CancelNotification = .{};
    pub const table: *const shape.Type = &cancel_notification_type;
};

/// Notification to cancel an ongoing request.
pub const CancelRequestNotification = struct {
    /// The ID of the request to cancel.
    request_id: RequestId = .null,
    meta: ?std.json.Value = null,

    pub const zero: CancelRequestNotification = .{};
    pub const table: *const shape.Type = &cancel_request_notification_type;
};

/// Capabilities supported by the client.
pub const ClientCapabilities = struct {
    /// File system capabilities supported by the client.
    fs: FileSystemCapabilities = .{},
    /// Whether the Client support all `terminal/*` methods.
    terminal: bool = false,
    /// Session-related capabilities supported by the client.
    session: ?*const ClientSessionCapabilities = null,
    /// Authentication capabilities supported by the client.
    auth: AuthCapabilities = .{},
    /// Elicitation capabilities supported by the client.
    elicitation: ?*const ElicitationCapabilities = null,
    meta: ?std.json.Value = null,

    pub const zero: ClientCapabilities = .{};
    pub const table: *const shape.Type = &client_capabilities_type;
};

/// Session-related capabilities supported by the client.
pub const ClientSessionCapabilities = struct {
    /// Support for ID-addressed context compaction updates.
    compaction: ?*const CompactionCapabilities = null,
    /// Config option capabilities supported by the client.
    config_options: ?*const SessionConfigOptionsCapabilities = null,
    /// Support for live user-facing `notice` session updates.
    notices: ?*const NoticeCapabilities = null,
    meta: ?std.json.Value = null,

    pub const zero: ClientSessionCapabilities = .{};
    pub const table: *const shape.Type = &client_session_capabilities_type;
};

/// Request parameters for closing an active session.
pub const CloseSessionRequest = struct {
    /// The ID of the session to close.
    session_id: SessionId = "",
    meta: ?std.json.Value = null,

    pub const zero: CloseSessionRequest = .{};
    pub const table: *const shape.Type = &close_session_request_type;
};

/// Response from closing a session.
pub const CloseSessionResponse = struct {
    meta: ?std.json.Value = null,

    pub const zero: CloseSessionResponse = .{};
    pub const table: *const shape.Type = &close_session_response_type;
};

/// Client support for ID-addressed context compaction updates.
pub const CompactionCapabilities = struct {
    pub const zero: CompactionCapabilities = .{};
    pub const table: *const shape.Type = &compaction_capabilities_type;
};

/// A content block appended to a compaction's summary.
pub const CompactionSummaryChunk = struct {
    /// ID of the compaction whose summary receives this content.
    compaction_id: CompactionId = "",
    /// One content block to append.
    content: ContentBlock = .{},
    meta: ?std.json.Value = null,

    pub const zero: CompactionSummaryChunk = .{};
    pub const table: *const shape.Type = &compaction_summary_chunk_type;
};

/// A context compaction upsert.
pub const CompactionUpdate = struct {
    /// The Agent-owned ID of this compaction, unique within the session.
    compaction_id: CompactionId = "",
    /// Current lifecycle status.
    status: CompactionStatus = "",
    /// Complete replacement user-displayable summary content for the compaction.
    summary: ?[]const ContentBlock = null,
    /// Human-readable error details for the compaction.
    @"error": ?[]const u8 = null,
    meta: ?std.json.Value = null,

    pub const zero: CompactionUpdate = .{};
    pub const table: *const shape.Type = &compaction_update_type;
};

/// Notification sent by the agent when a URL-based elicitation is complete.
pub const CompleteElicitationNotification = struct {
    /// The ID of the elicitation that completed.
    elicitation_id: ElicitationId = "",
    meta: ?std.json.Value = null,

    pub const zero: CompleteElicitationNotification = .{};
    pub const table: *const shape.Type = &complete_elicitation_notification_type;
};

/// Session configuration options have been updated.
pub const ConfigOptionUpdate = struct {
    /// The full set of configuration options and their current values.
    config_options: []const SessionConfigOption = &.{},
    meta: ?std.json.Value = null,

    pub const zero: ConfigOptionUpdate = .{};
    pub const table: *const shape.Type = &config_option_update_type;
};

/// Standard content block (text, images, resources).
pub const Content = struct {
    /// The actual content block.
    content: ContentBlock = .{},
    meta: ?std.json.Value = null,

    pub const zero: Content = .{};
    pub const table: *const shape.Type = &content_type;
};

/// Content blocks represent displayable information in the Agent Client Protocol.
pub const ContentBlock = struct {
    kind: Kind = .text,
    value: Value = .{ .text = &TextContent.zero },

    pub const Kind = enum(u8) { text, image, audio, resource_link, resource };
    pub const Value = extern union {
        text: *const TextContent,
        image: *const ImageContent,
        audio: *const AudioContent,
        resource_link: *const ResourceLink,
        resource: *const EmbeddedResource,
    };
    pub const zero: ContentBlock = .{};
    pub const table: *const shape.Type = &content_block_type;
};

/// A streamed item of content
pub const ContentChunk = struct {
    /// A single item of content
    content: ContentBlock = .{},
    /// A unique identifier for the message this chunk belongs to.
    message_id: ?MessageId = null,
    meta: ?std.json.Value = null,

    pub const zero: ContentChunk = .{};
    pub const table: *const shape.Type = &content_chunk_type;
};

/// Cost information for a session.
pub const Cost = struct {
    /// Total cumulative cost for session.
    amount: f64 = 0,
    /// Unit of `amount`: an ISO 4217 currency code (e.g., "USD", "EUR") for money, or another unit such as "credits".
    currency: []const u8 = "",
    meta: ?std.json.Value = null,

    pub const zero: Cost = .{};
    pub const table: *const shape.Type = &cost_type;
};

/// Request from the agent to elicit structured user input.
pub const CreateElicitationRequest = struct {
    /// A human-readable message describing what input is needed.
    message: []const u8 = "",
    meta: ?std.json.Value = null,
    variant: CreateElicitationRequest.Variant = .{},

    pub const zero: CreateElicitationRequest = .{};
    pub const table: *const shape.Type = &create_elicitation_request_type;

    pub const Variant = struct {
        kind: Kind = .form,
        value: Value = .{ .form = &ElicitationFormMode.zero },

        pub const Kind = enum(u8) { form, url, other };
        pub const Value = extern union {
            form: *const ElicitationFormMode,
            url: *const ElicitationUrlMode,
            /// The members of an unknown variant, beside its object's own fields.
            other: *const std.json.Value,
        };
        pub const zero: CreateElicitationRequest.Variant = .{};
        pub const table: *const shape.Type = &create_elicitation_request_variant_type;
    };
};

/// Response from the client to an elicitation request.
pub const CreateElicitationResponse = struct {
    meta: ?std.json.Value = null,
    variant: CreateElicitationResponse.Variant = .{},

    pub const zero: CreateElicitationResponse = .{};
    pub const table: *const shape.Type = &create_elicitation_response_type;

    pub const Variant = struct {
        kind: Kind = .accept,
        value: Value = .{ .accept = &ElicitationAcceptAction.zero },

        pub const Kind = enum(u8) { accept, decline, cancel, other };
        pub const Value = extern union {
            accept: *const ElicitationAcceptAction,
            decline: *const shape.Empty,
            cancel: *const shape.Empty,
            /// The members of an unknown variant, beside its object's own fields.
            other: *const std.json.Value,
        };
        pub const zero: CreateElicitationResponse.Variant = .{};
        pub const table: *const shape.Type = &create_elicitation_response_variant_type;
    };
};

/// Request to create a new terminal and execute a command.
pub const CreateTerminalRequest = struct {
    /// The session ID for this request.
    session_id: SessionId = "",
    /// The command to execute.
    command: []const u8 = "",
    /// Array of command arguments.
    args: ?[]const []const u8 = null,
    /// Environment variables for the command.
    env: ?[]const EnvVariable = null,
    /// Working directory for the command.
    cwd: ?[]const u8 = null,
    /// Maximum number of output bytes to retain.
    output_byte_limit: ?u64 = null,
    meta: ?std.json.Value = null,

    pub const zero: CreateTerminalRequest = .{};
    pub const table: *const shape.Type = &create_terminal_request_type;
};

/// Response containing the ID of the created terminal.
pub const CreateTerminalResponse = struct {
    /// The unique identifier for the created terminal.
    terminal_id: TerminalId = "",
    meta: ?std.json.Value = null,

    pub const zero: CreateTerminalResponse = .{};
    pub const table: *const shape.Type = &create_terminal_response_type;
};

/// The current mode of the session has changed
pub const CurrentModeUpdate = struct {
    /// The ID of the current mode
    current_mode_id: SessionModeId = "",
    meta: ?std.json.Value = null,

    pub const zero: CurrentModeUpdate = .{};
    pub const table: *const shape.Type = &current_mode_update_type;
};

/// Request parameters for deleting an existing session from `session/list`.
pub const DeleteSessionRequest = struct {
    /// The ID of the session to delete.
    session_id: SessionId = "",
    meta: ?std.json.Value = null,

    pub const zero: DeleteSessionRequest = .{};
    pub const table: *const shape.Type = &delete_session_request_type;
};

/// Response from deleting a session.
pub const DeleteSessionResponse = struct {
    meta: ?std.json.Value = null,

    pub const zero: DeleteSessionResponse = .{};
    pub const table: *const shape.Type = &delete_session_response_type;
};

/// A diff representing file modifications.
pub const Diff = struct {
    /// The absolute file path being modified.
    path: []const u8 = "",
    /// The original content (omitted or `null` for new files).
    old_text: ?[]const u8 = null,
    /// The new content after modification.
    new_text: []const u8 = "",
    meta: ?std.json.Value = null,

    pub const zero: Diff = .{};
    pub const table: *const shape.Type = &diff_type;
};

/// The user accepted the elicitation and provided content.
pub const ElicitationAcceptAction = struct {
    /// The user-provided content, if any, as an object matching the requested schema.
    content: ?[]const ElicitationAcceptAction.ContentEntry = null,

    pub const zero: ElicitationAcceptAction = .{};
    pub const table: *const shape.Type = &elicitation_accept_action_type;

    /// One member of `content`.
    pub const ContentEntry = struct {
        key: []const u8 = "",
        value: ?std.json.Value = null,

        pub const zero: ElicitationAcceptAction.ContentEntry = .{};
        pub const table: *const shape.Type = &elicitation_accept_action_content_entry_type;
    };
};

/// Elicitation capabilities supported by the client.
pub const ElicitationCapabilities = struct {
    /// Whether the client supports form-based elicitation.
    form: ?*const ElicitationFormCapabilities = null,
    /// Whether the client supports URL-based elicitation.
    url: ?*const ElicitationUrlCapabilities = null,
    meta: ?std.json.Value = null,

    pub const zero: ElicitationCapabilities = .{};
    pub const table: *const shape.Type = &elicitation_capabilities_type;
};

/// Form-based elicitation capabilities.
pub const ElicitationFormCapabilities = struct {
    meta: ?std.json.Value = null,

    pub const zero: ElicitationFormCapabilities = .{};
    pub const table: *const shape.Type = &elicitation_form_capabilities_type;
};

/// Form-based elicitation mode where the client renders a form from the provided schema.
pub const ElicitationFormMode = struct {
    /// A JSON Schema describing the form fields to present to the user.
    requested_schema: ElicitationSchema = .{},
    variant: ElicitationFormMode.Variant = .{},

    pub const zero: ElicitationFormMode = .{};
    pub const table: *const shape.Type = &elicitation_form_mode_type;

    pub const Variant = struct {
        kind: Kind = .session,
        value: Value = .{ .session = &ElicitationSessionScope.zero },

        pub const Kind = enum(u8) { session, request };
        pub const Value = extern union {
            session: *const ElicitationSessionScope,
            request: *const ElicitationRequestScope,
        };
        pub const zero: ElicitationFormMode.Variant = .{};
        pub const table: *const shape.Type = &elicitation_form_mode_variant_type;
    };
};

/// Property schema for elicitation form fields.
pub const ElicitationPropertySchema = struct {
    kind: Kind = .string,
    value: Value = .{ .string = &StringPropertySchema.zero },

    pub const Kind = enum(u8) { string, number, integer, boolean, array, other };
    pub const Value = extern union {
        string: *const StringPropertySchema,
        number: *const NumberPropertySchema,
        integer: *const IntegerPropertySchema,
        boolean: *const BooleanPropertySchema,
        array: *const MultiSelectPropertySchema,
        /// The members of an unknown variant, beside its object's own fields.
        other: *const std.json.Value,
    };
    pub const zero: ElicitationPropertySchema = .{};
    pub const table: *const shape.Type = &elicitation_property_schema_type;
};

/// Request-scoped elicitation, tied to a specific JSON-RPC request outside of a session (e.g., during auth/configuration phases before any session is started).
pub const ElicitationRequestScope = struct {
    /// The request this elicitation is tied to.
    request_id: RequestId = .null,

    pub const zero: ElicitationRequestScope = .{};
    pub const table: *const shape.Type = &elicitation_request_scope_type;
};

/// Type-safe elicitation schema for requesting structured user input.
pub const ElicitationSchema = struct {
    /// Type discriminator.
    type: ElicitationSchemaType = .object,
    /// Optional title for the schema.
    title: ?[]const u8 = null,
    /// Property definitions (must be primitive types).
    properties: []const ElicitationSchema.PropertiesEntry = &.{},
    /// List of required property names.
    required: ?[]const []const u8 = null,
    /// Optional description of what this schema represents.
    description: ?[]const u8 = null,
    meta: ?std.json.Value = null,

    pub const zero: ElicitationSchema = .{};
    pub const table: *const shape.Type = &elicitation_schema_type;

    /// One member of `properties`.
    pub const PropertiesEntry = struct {
        key: []const u8 = "",
        value: ElicitationPropertySchema = .{},

        pub const zero: ElicitationSchema.PropertiesEntry = .{};
        pub const table: *const shape.Type = &elicitation_schema_properties_entry_type;
    };
};

/// Type discriminator for elicitation schemas.
pub const ElicitationSchemaType = enum(u8) {
    object,

    pub const zero: ElicitationSchemaType = .object;
};

/// Session-scoped elicitation, optionally tied to a specific tool call.
pub const ElicitationSessionScope = struct {
    /// The session this elicitation is tied to.
    session_id: SessionId = "",
    /// Optional tool call within the session.
    tool_call_id: ?ToolCallId = null,

    pub const zero: ElicitationSessionScope = .{};
    pub const table: *const shape.Type = &elicitation_session_scope_type;
};

/// URL-based elicitation capabilities.
pub const ElicitationUrlCapabilities = struct {
    meta: ?std.json.Value = null,

    pub const zero: ElicitationUrlCapabilities = .{};
    pub const table: *const shape.Type = &elicitation_url_capabilities_type;
};

/// URL-based elicitation mode where the client directs the user to a URL.
pub const ElicitationUrlMode = struct {
    /// The unique identifier for this elicitation.
    elicitation_id: ElicitationId = "",
    /// The URL to direct the user to.
    url: []const u8 = "",
    variant: ElicitationUrlMode.Variant = .{},

    pub const zero: ElicitationUrlMode = .{};
    pub const table: *const shape.Type = &elicitation_url_mode_type;

    pub const Variant = struct {
        kind: Kind = .session,
        value: Value = .{ .session = &ElicitationSessionScope.zero },

        pub const Kind = enum(u8) { session, request };
        pub const Value = extern union {
            session: *const ElicitationSessionScope,
            request: *const ElicitationRequestScope,
        };
        pub const zero: ElicitationUrlMode.Variant = .{};
        pub const table: *const shape.Type = &elicitation_url_mode_variant_type;
    };
};

/// The contents of a resource, embedded into a prompt or tool call result.
pub const EmbeddedResource = struct {
    /// Optional annotations that help clients decide how to display or route this content.
    annotations: ?*const Annotations = null,
    /// Embedded resource payload, either text or binary data.
    resource: EmbeddedResourceResource = .{},
    meta: ?std.json.Value = null,

    pub const zero: EmbeddedResource = .{};
    pub const table: *const shape.Type = &embedded_resource_type;
};

/// Resource content that can be embedded in a message.
pub const EmbeddedResourceResource = struct {
    kind: Kind = .text_resource_contents,
    value: Value = .{ .text_resource_contents = &TextResourceContents.zero },

    pub const Kind = enum(u8) { text_resource_contents, blob_resource_contents };
    pub const Value = extern union {
        text_resource_contents: *const TextResourceContents,
        blob_resource_contents: *const BlobResourceContents,
    };
    pub const zero: EmbeddedResourceResource = .{};
    pub const table: *const shape.Type = &embedded_resource_resource_type;
};

/// A titled enum option with a const value, human-readable title, and optional description.
pub const EnumOption = struct {
    /// The constant value for this option.
    @"const": []const u8 = "",
    /// Human-readable title for this option.
    title: []const u8 = "",
    /// Human-readable description.
    description: ?[]const u8 = null,
    meta: ?std.json.Value = null,

    pub const zero: EnumOption = .{};
    pub const table: *const shape.Type = &enum_option_type;
};

/// An environment variable to set when launching an MCP server.
pub const EnvVariable = struct {
    /// The name of the environment variable.
    name: []const u8 = "",
    /// The value to set for the environment variable.
    value: []const u8 = "",
    meta: ?std.json.Value = null,

    pub const zero: EnvVariable = .{};
    pub const table: *const shape.Type = &env_variable_type;
};

/// File system capabilities that a client may support.
pub const FileSystemCapabilities = struct {
    /// Whether the Client supports `fs/read_text_file` requests.
    read_text_file: bool = false,
    /// Whether the Client supports `fs/write_text_file` requests.
    write_text_file: bool = false,
    meta: ?std.json.Value = null,

    pub const zero: FileSystemCapabilities = .{};
    pub const table: *const shape.Type = &file_system_capabilities_type;
};

/// An HTTP header to set when making requests to the MCP server.
pub const HttpHeader = struct {
    /// The name of the HTTP header.
    name: []const u8 = "",
    /// The value to set for the HTTP header.
    value: []const u8 = "",
    meta: ?std.json.Value = null,

    pub const zero: HttpHeader = .{};
    pub const table: *const shape.Type = &http_header_type;
};

/// An image provided to or from an LLM.
pub const ImageContent = struct {
    /// Optional annotations that help clients decide how to display or route this content.
    annotations: ?*const Annotations = null,
    /// Base64-encoded media payload.
    data: []const u8 = "",
    /// MIME type describing the encoded media payload.
    mime_type: []const u8 = "",
    /// URI associated with this resource or media payload.
    uri: ?[]const u8 = null,
    meta: ?std.json.Value = null,

    pub const zero: ImageContent = .{};
    pub const table: *const shape.Type = &image_content_type;
};

/// Metadata about the implementation of the client or agent.
pub const Implementation = struct {
    /// Intended for programmatic or logical use, but can be used as a display name fallback if title isn't present.
    name: []const u8 = "",
    /// Intended for UI and end-user contexts and optimized to be human-readable and easily understood.
    title: ?[]const u8 = null,
    /// Version of the implementation.
    version: []const u8 = "",
    meta: ?std.json.Value = null,

    pub const zero: Implementation = .{};
    pub const table: *const shape.Type = &implementation_type;
};

/// Request parameters for the initialize method.
pub const InitializeRequest = struct {
    /// The latest protocol version supported by the client.
    protocol_version: ProtocolVersion = 0,
    /// Capabilities supported by the client.
    client_capabilities: ClientCapabilities = .{},
    /// Information about the Client name and version sent to the Agent.
    client_info: ?*const Implementation = null,
    meta: ?std.json.Value = null,

    pub const zero: InitializeRequest = .{};
    pub const table: *const shape.Type = &initialize_request_type;
};

/// Response to the `initialize` method.
pub const InitializeResponse = struct {
    /// The protocol version the client specified if supported by the agent, or the latest protocol version supported by the agent.
    protocol_version: ProtocolVersion = 0,
    /// Capabilities supported by the agent.
    agent_capabilities: AgentCapabilities = .{},
    /// Authentication methods supported by the agent.
    auth_methods: []const AuthMethod = &.{},
    /// Information about the Agent name and version sent to the Client.
    agent_info: ?*const Implementation = null,
    meta: ?std.json.Value = null,

    pub const zero: InitializeResponse = .{};
    pub const table: *const shape.Type = &initialize_response_type;
};

/// Schema for integer properties in an elicitation form.
pub const IntegerPropertySchema = struct {
    /// Optional title for the property.
    title: ?[]const u8 = null,
    /// Human-readable description.
    description: ?[]const u8 = null,
    /// Minimum value (inclusive).
    minimum: ?i64 = null,
    /// Maximum value (inclusive).
    maximum: ?i64 = null,
    /// Default value.
    default: ?i64 = null,
    meta: ?std.json.Value = null,

    pub const zero: IntegerPropertySchema = .{};
    pub const table: *const shape.Type = &integer_property_schema_type;
};

/// Request to kill a terminal without releasing it.
pub const KillTerminalRequest = struct {
    /// The session ID for this request.
    session_id: SessionId = "",
    /// The ID of the terminal to kill.
    terminal_id: TerminalId = "",
    meta: ?std.json.Value = null,

    pub const zero: KillTerminalRequest = .{};
    pub const table: *const shape.Type = &kill_terminal_request_type;
};

/// Response to `terminal/kill` method
pub const KillTerminalResponse = struct {
    meta: ?std.json.Value = null,

    pub const zero: KillTerminalResponse = .{};
    pub const table: *const shape.Type = &kill_terminal_response_type;
};

/// Request parameters for listing existing sessions.
pub const ListSessionsRequest = struct {
    /// Filter sessions by working directory.
    cwd: ?[]const u8 = null,
    /// Opaque cursor token from a previous response's nextCursor field for cursor-based pagination
    cursor: ?[]const u8 = null,
    meta: ?std.json.Value = null,

    pub const zero: ListSessionsRequest = .{};
    pub const table: *const shape.Type = &list_sessions_request_type;
};

/// Response from listing sessions.
pub const ListSessionsResponse = struct {
    /// Array of session information objects
    sessions: []const SessionInfo = &.{},
    /// Opaque cursor token.
    next_cursor: ?[]const u8 = null,
    meta: ?std.json.Value = null,

    pub const zero: ListSessionsResponse = .{};
    pub const table: *const shape.Type = &list_sessions_response_type;
};

/// Request parameters for loading an existing session.
pub const LoadSessionRequest = struct {
    /// List of MCP servers to connect to for this session.
    mcp_servers: []const McpServer = &.{},
    /// The working directory for this session.
    cwd: []const u8 = "",
    /// Additional workspace roots to activate for this session.
    additional_directories: ?[]const []const u8 = null,
    /// The ID of the session to load.
    session_id: SessionId = "",
    /// System-level instructions for the loaded session.
    system_prompt: ?*const SystemPrompt = null,
    meta: ?std.json.Value = null,

    pub const zero: LoadSessionRequest = .{};
    pub const table: *const shape.Type = &load_session_request_type;
};

/// Response from loading an existing session.
pub const LoadSessionResponse = struct {
    /// Initial mode state if supported by the Agent
    modes: ?*const SessionModeState = null,
    /// Initial session configuration options if supported by the Agent.
    config_options: ?[]const SessionConfigOption = null,
    meta: ?std.json.Value = null,

    pub const zero: LoadSessionResponse = .{};
    pub const table: *const shape.Type = &load_session_response_type;
};

/// Logout capabilities supported by the agent.
pub const LogoutCapabilities = struct {
    meta: ?std.json.Value = null,

    pub const zero: LogoutCapabilities = .{};
    pub const table: *const shape.Type = &logout_capabilities_type;
};

/// Request parameters for the logout method.
pub const LogoutRequest = struct {
    meta: ?std.json.Value = null,

    pub const zero: LogoutRequest = .{};
    pub const table: *const shape.Type = &logout_request_type;
};

/// Response to the `logout` method.
pub const LogoutResponse = struct {
    meta: ?std.json.Value = null,

    pub const zero: LogoutResponse = .{};
    pub const table: *const shape.Type = &logout_response_type;
};

/// MCP capabilities supported by the agent
pub const McpCapabilities = struct {
    /// Agent supports `http` MCP servers.
    http: bool = false,
    /// Agent supports `sse` MCP servers.
    sse: bool = false,
    meta: ?std.json.Value = null,

    pub const zero: McpCapabilities = .{};
    pub const table: *const shape.Type = &mcp_capabilities_type;
};

/// Configuration for connecting to an MCP (Model Context Protocol) server.
pub const McpServer = struct {
    kind: Kind = .http,
    value: Value = .{ .http = &McpServerHttp.zero },

    pub const Kind = enum(u8) { http, sse, stdio };
    pub const Value = extern union {
        http: *const McpServerHttp,
        sse: *const McpServerSse,
        stdio: *const McpServerStdio,
    };
    pub const zero: McpServer = .{};
    pub const table: *const shape.Type = &mcp_server_type;
};

/// HTTP transport configuration for MCP.
pub const McpServerHttp = struct {
    /// Human-readable name identifying this MCP server.
    name: []const u8 = "",
    /// URL to the MCP server.
    url: []const u8 = "",
    /// HTTP headers to set when making requests to the MCP server.
    headers: []const HttpHeader = &.{},
    meta: ?std.json.Value = null,

    pub const zero: McpServerHttp = .{};
    pub const table: *const shape.Type = &mcp_server_http_type;
};

/// SSE transport configuration for MCP.
pub const McpServerSse = struct {
    /// Human-readable name identifying this MCP server.
    name: []const u8 = "",
    /// URL to the MCP server.
    url: []const u8 = "",
    /// HTTP headers to set when making requests to the MCP server.
    headers: []const HttpHeader = &.{},
    meta: ?std.json.Value = null,

    pub const zero: McpServerSse = .{};
    pub const table: *const shape.Type = &mcp_server_sse_type;
};

/// Stdio transport configuration for MCP.
pub const McpServerStdio = struct {
    /// Human-readable name identifying this MCP server.
    name: []const u8 = "",
    /// Absolute path to the MCP server executable.
    command: []const u8 = "",
    /// Command-line arguments to pass to the MCP server.
    args: []const []const u8 = &.{},
    /// Environment variables to set when launching the MCP server.
    env: []const EnvVariable = &.{},
    meta: ?std.json.Value = null,

    pub const zero: McpServerStdio = .{};
    pub const table: *const shape.Type = &mcp_server_stdio_type;
};

/// Items for a multi-select (array) property schema.
pub const MultiSelectItems = struct {
    kind: Kind = .string,
    value: Value = .{ .string = &StringMultiSelectItems.zero },

    pub const Kind = enum(u8) { string, titled, other };
    pub const Value = extern union {
        string: *const StringMultiSelectItems,
        titled: *const TitledMultiSelectItems,
        /// The members of an unknown variant, beside its object's own fields.
        other: *const std.json.Value,
    };
    pub const zero: MultiSelectItems = .{};
    pub const table: *const shape.Type = &multi_select_items_type;
};

/// Schema for multi-select (array) properties in an elicitation form.
pub const MultiSelectPropertySchema = struct {
    /// Optional title for the property.
    title: ?[]const u8 = null,
    /// Human-readable description.
    description: ?[]const u8 = null,
    /// Minimum number of items to select.
    min_items: ?u64 = null,
    /// Maximum number of items to select.
    max_items: ?u64 = null,
    /// The items definition describing allowed values.
    items: MultiSelectItems = .{},
    /// Default selected values.
    default: ?[]const []const u8 = null,
    meta: ?std.json.Value = null,

    pub const zero: MultiSelectPropertySchema = .{};
    pub const table: *const shape.Type = &multi_select_property_schema_type;
};

/// Request parameters for creating a new session.
pub const NewSessionRequest = struct {
    /// The working directory for this session.
    cwd: []const u8 = "",
    /// Additional workspace roots for this session.
    additional_directories: ?[]const []const u8 = null,
    /// List of MCP (Model Context Protocol) servers the agent should connect to.
    mcp_servers: []const McpServer = &.{},
    /// System-level instructions for the new session.
    system_prompt: ?*const SystemPrompt = null,
    meta: ?std.json.Value = null,

    pub const zero: NewSessionRequest = .{};
    pub const table: *const shape.Type = &new_session_request_type;
};

/// Response from creating a new session.
pub const NewSessionResponse = struct {
    /// Unique identifier for the created session.
    session_id: SessionId = "",
    /// Initial mode state if supported by the Agent
    modes: ?*const SessionModeState = null,
    /// Initial session configuration options if supported by the Agent.
    config_options: ?[]const SessionConfigOption = null,
    meta: ?std.json.Value = null,

    pub const zero: NewSessionResponse = .{};
    pub const table: *const shape.Type = &new_session_response_type;
};

/// Fire-and-forget information for the user.
pub const Notice = struct {
    /// Presentation severity hint.
    severity: NoticeSeverity = "",
    /// Required non-empty plain-text title that can stand alone.
    title: []const u8 = "",
    /// Optional plain-text detail or guidance.
    description: ?[]const u8 = null,
    meta: ?std.json.Value = null,

    pub const zero: Notice = .{};
    pub const table: *const shape.Type = &notice_type;
};

/// Client support for presenting live notices to the user.
pub const NoticeCapabilities = struct {
    pub const zero: NoticeCapabilities = .{};
    pub const table: *const shape.Type = &notice_capabilities_type;
};

/// Schema for number (floating-point) properties in an elicitation form.
pub const NumberPropertySchema = struct {
    /// Optional title for the property.
    title: ?[]const u8 = null,
    /// Human-readable description.
    description: ?[]const u8 = null,
    /// Minimum value (inclusive).
    minimum: ?f64 = null,
    /// Maximum value (inclusive).
    maximum: ?f64 = null,
    /// Default value.
    default: ?f64 = null,
    meta: ?std.json.Value = null,

    pub const zero: NumberPropertySchema = .{};
    pub const table: *const shape.Type = &number_property_schema_type;
};

/// An option presented to the user when requesting permission.
pub const PermissionOption = struct {
    /// Unique identifier for this permission option.
    option_id: PermissionOptionId = "",
    /// Human-readable label to display to the user.
    name: []const u8 = "",
    /// Hint about the nature of this permission option.
    kind: PermissionOptionKind = .allow_once,
    meta: ?std.json.Value = null,

    pub const zero: PermissionOption = .{};
    pub const table: *const shape.Type = &permission_option_type;
};

/// The type of permission option being presented to the user.
pub const PermissionOptionKind = enum(u8) {
    allow_once,
    allow_always,
    reject_once,
    reject_always,

    pub const zero: PermissionOptionKind = .allow_once;
};

/// An execution plan for accomplishing complex tasks.
pub const Plan = struct {
    /// The list of tasks to be accomplished.
    entries: []const PlanEntry = &.{},
    meta: ?std.json.Value = null,

    pub const zero: Plan = .{};
    pub const table: *const shape.Type = &plan_type;
};

/// A single entry in the execution plan.
pub const PlanEntry = struct {
    /// Human-readable description of what this task aims to accomplish.
    content: []const u8 = "",
    /// The relative importance of this task.
    priority: PlanEntryPriority = .high,
    /// Current execution status of this task.
    status: PlanEntryStatus = .pending,
    meta: ?std.json.Value = null,

    pub const zero: PlanEntry = .{};
    pub const table: *const shape.Type = &plan_entry_type;
};

/// Priority levels for plan entries.
pub const PlanEntryPriority = enum(u8) {
    high,
    medium,
    low,

    pub const zero: PlanEntryPriority = .high;
};

/// Status of a plan entry in the execution flow.
pub const PlanEntryStatus = enum(u8) {
    pending,
    in_progress,
    completed,

    pub const zero: PlanEntryStatus = .pending;
};

/// Prompt capabilities supported by the agent in `session/prompt` requests.
pub const PromptCapabilities = struct {
    /// Agent supports `image` content blocks.
    image: bool = false,
    /// Agent supports `audio` content blocks.
    audio: bool = false,
    /// Agent supports embedded context in `session/prompt` requests.
    embedded_context: bool = false,
    meta: ?std.json.Value = null,

    pub const zero: PromptCapabilities = .{};
    pub const table: *const shape.Type = &prompt_capabilities_type;
};

/// Request parameters for sending a user prompt to the agent.
pub const PromptRequest = struct {
    /// The ID of the session to send this user message to
    session_id: SessionId = "",
    /// The blocks of content that compose the user's message.
    prompt: []const ContentBlock = &.{},
    meta: ?std.json.Value = null,

    pub const zero: PromptRequest = .{};
    pub const table: *const shape.Type = &prompt_request_type;
};

/// Response from processing a user prompt.
pub const PromptResponse = struct {
    /// Indicates why the agent stopped processing the turn.
    stop_reason: StopReason = .end_turn,
    meta: ?std.json.Value = null,

    pub const zero: PromptResponse = .{};
    pub const table: *const shape.Type = &prompt_response_type;
};

/// Request to read content from a text file.
pub const ReadTextFileRequest = struct {
    /// The session ID for this request.
    session_id: SessionId = "",
    /// Absolute path to the file to read.
    path: []const u8 = "",
    /// Line number to start reading from (1-based).
    line: ?u32 = null,
    /// Maximum number of lines to read.
    limit: ?u32 = null,
    meta: ?std.json.Value = null,

    pub const zero: ReadTextFileRequest = .{};
    pub const table: *const shape.Type = &read_text_file_request_type;
};

/// Response containing the contents of a text file.
pub const ReadTextFileResponse = struct {
    /// Content payload returned by this response.
    content: []const u8 = "",
    meta: ?std.json.Value = null,

    pub const zero: ReadTextFileResponse = .{};
    pub const table: *const shape.Type = &read_text_file_response_type;
};

/// Request to release a terminal and free its resources.
pub const ReleaseTerminalRequest = struct {
    /// The session ID for this request.
    session_id: SessionId = "",
    /// The ID of the terminal to release.
    terminal_id: TerminalId = "",
    meta: ?std.json.Value = null,

    pub const zero: ReleaseTerminalRequest = .{};
    pub const table: *const shape.Type = &release_terminal_request_type;
};

/// Response to terminal/release method
pub const ReleaseTerminalResponse = struct {
    meta: ?std.json.Value = null,

    pub const zero: ReleaseTerminalResponse = .{};
    pub const table: *const shape.Type = &release_terminal_response_type;
};

/// The outcome of a permission request.
pub const RequestPermissionOutcome = struct {
    kind: Kind = .cancelled,
    value: Value = .{ .cancelled = &shape.Empty.zero },

    pub const Kind = enum(u8) { cancelled, selected };
    pub const Value = extern union {
        cancelled: *const shape.Empty,
        selected: *const SelectedPermissionOutcome,
    };
    pub const zero: RequestPermissionOutcome = .{};
    pub const table: *const shape.Type = &request_permission_outcome_type;
};

/// Request for user permission to execute a tool call.
pub const RequestPermissionRequest = struct {
    /// The session ID for this request.
    session_id: SessionId = "",
    /// Details about the tool call requiring permission.
    tool_call: ToolCallUpdate = .{},
    /// Available permission options for the user to choose from.
    options: []const PermissionOption = &.{},
    meta: ?std.json.Value = null,

    pub const zero: RequestPermissionRequest = .{};
    pub const table: *const shape.Type = &request_permission_request_type;
};

/// Response to a permission request.
pub const RequestPermissionResponse = struct {
    /// The user's decision on the permission request.
    outcome: RequestPermissionOutcome = .{},
    meta: ?std.json.Value = null,

    pub const zero: RequestPermissionResponse = .{};
    pub const table: *const shape.Type = &request_permission_response_type;
};

/// A resource that the server is capable of reading, included in a prompt or tool call result.
pub const ResourceLink = struct {
    /// Optional annotations that help clients decide how to display or route this content.
    annotations: ?*const Annotations = null,
    /// Optional human-readable details shown with this protocol object.
    description: ?[]const u8 = null,
    /// MIME type describing the encoded media payload.
    mime_type: ?[]const u8 = null,
    /// Human-readable name shown for this protocol object.
    name: []const u8 = "",
    /// Optional size of the linked resource in bytes, if known.
    size: ?i64 = null,
    /// Optional display title for end-user UI.
    title: ?[]const u8 = null,
    /// URI associated with this resource or media payload.
    uri: []const u8 = "",
    meta: ?std.json.Value = null,

    pub const zero: ResourceLink = .{};
    pub const table: *const shape.Type = &resource_link_type;
};

/// Request parameters for resuming an existing session.
pub const ResumeSessionRequest = struct {
    /// The ID of the session to resume.
    session_id: SessionId = "",
    /// The working directory for this session.
    cwd: []const u8 = "",
    /// Additional workspace roots to activate for this session.
    additional_directories: ?[]const []const u8 = null,
    /// List of MCP servers to connect to for this session.
    mcp_servers: ?[]const McpServer = null,
    /// System-level instructions for the resumed session.
    system_prompt: ?*const SystemPrompt = null,
    meta: ?std.json.Value = null,

    pub const zero: ResumeSessionRequest = .{};
    pub const table: *const shape.Type = &resume_session_request_type;
};

/// Response from resuming an existing session.
pub const ResumeSessionResponse = struct {
    /// Initial mode state if supported by the Agent
    modes: ?*const SessionModeState = null,
    /// Initial session configuration options if supported by the Agent.
    config_options: ?[]const SessionConfigOption = null,
    meta: ?std.json.Value = null,

    pub const zero: ResumeSessionResponse = .{};
    pub const table: *const shape.Type = &resume_session_response_type;
};

/// The sender or recipient of messages and data in a conversation.
pub const Role = enum(u8) {
    assistant,
    user,

    pub const zero: Role = .assistant;
};

/// The user selected one of the provided options.
pub const SelectedPermissionOutcome = struct {
    /// The ID of the option the user selected.
    option_id: PermissionOptionId = "",
    meta: ?std.json.Value = null,

    pub const zero: SelectedPermissionOutcome = .{};
    pub const table: *const shape.Type = &selected_permission_outcome_type;
};

/// Capabilities for additional session directories support.
pub const SessionAdditionalDirectoriesCapabilities = struct {
    meta: ?std.json.Value = null,

    pub const zero: SessionAdditionalDirectoriesCapabilities = .{};
    pub const table: *const shape.Type = &session_additional_directories_capabilities_type;
};

/// Session capabilities supported by the agent.
pub const SessionCapabilities = struct {
    /// Whether the agent supports `session/list`.
    list: ?*const SessionListCapabilities = null,
    /// Whether the agent supports `session/delete`.
    delete: ?*const SessionDeleteCapabilities = null,
    /// Whether the agent supports `additionalDirectories` on supported session lifecycle requests.
    additional_directories: ?*const SessionAdditionalDirectoriesCapabilities = null,
    /// Whether the agent supports `systemPrompt` on session lifecycle requests.
    system_prompt: ?*const SessionSystemPromptCapabilities = null,
    /// Whether the agent supports `session/resume`.
    @"resume": ?*const SessionResumeCapabilities = null,
    /// Whether the agent supports `session/close`.
    close: ?*const SessionCloseCapabilities = null,
    meta: ?std.json.Value = null,

    pub const zero: SessionCapabilities = .{};
    pub const table: *const shape.Type = &session_capabilities_type;
};

/// Capabilities for the `session/close` method.
pub const SessionCloseCapabilities = struct {
    meta: ?std.json.Value = null,

    pub const zero: SessionCloseCapabilities = .{};
    pub const table: *const shape.Type = &session_close_capabilities_type;
};

/// A boolean on/off toggle session configuration option payload.
pub const SessionConfigBoolean = struct {
    /// The current value of the boolean option.
    current_value: bool = false,

    pub const zero: SessionConfigBoolean = .{};
    pub const table: *const shape.Type = &session_config_boolean_type;
};

/// A session configuration option selector and its current state.
pub const SessionConfigOption = struct {
    /// Unique identifier for the configuration option.
    id: SessionConfigId = "",
    /// Human-readable label for the option.
    name: []const u8 = "",
    /// Optional description for the Client to display to the user.
    description: ?[]const u8 = null,
    /// Optional semantic category for this option (UX only).
    category: ?SessionConfigOptionCategory = null,
    meta: ?std.json.Value = null,
    variant: SessionConfigOption.Variant = .{},

    pub const zero: SessionConfigOption = .{};
    pub const table: *const shape.Type = &session_config_option_type;

    pub const Variant = struct {
        kind: Kind = .select,
        value: Value = .{ .select = &SessionConfigSelect.zero },

        pub const Kind = enum(u8) { select, boolean };
        pub const Value = extern union {
            select: *const SessionConfigSelect,
            boolean: *const SessionConfigBoolean,
        };
        pub const zero: SessionConfigOption.Variant = .{};
        pub const table: *const shape.Type = &session_config_option_variant_type;
    };
};

/// Session configuration option capabilities supported by the client.
pub const SessionConfigOptionsCapabilities = struct {
    /// Whether the client supports boolean session configuration options.
    boolean: ?*const BooleanConfigOptionCapabilities = null,
    meta: ?std.json.Value = null,

    pub const zero: SessionConfigOptionsCapabilities = .{};
    pub const table: *const shape.Type = &session_config_options_capabilities_type;
};

/// A single-value selector (dropdown) session configuration option payload.
pub const SessionConfigSelect = struct {
    /// The currently selected value.
    current_value: SessionConfigValueId = "",
    /// The set of selectable options.
    options: SessionConfigSelectOptions = .{},

    pub const zero: SessionConfigSelect = .{};
    pub const table: *const shape.Type = &session_config_select_type;
};

/// A group of possible values for a session configuration option.
pub const SessionConfigSelectGroup = struct {
    /// Unique identifier for this group.
    group: SessionConfigGroupId = "",
    /// Human-readable label for this group.
    name: []const u8 = "",
    /// The set of option values in this group.
    options: []const SessionConfigSelectOption = &.{},
    meta: ?std.json.Value = null,

    pub const zero: SessionConfigSelectGroup = .{};
    pub const table: *const shape.Type = &session_config_select_group_type;
};

/// A possible value for a session configuration option.
pub const SessionConfigSelectOption = struct {
    /// Unique identifier for this option value.
    value: SessionConfigValueId = "",
    /// Human-readable label for this option value.
    name: []const u8 = "",
    /// Optional description for this option value.
    description: ?[]const u8 = null,
    meta: ?std.json.Value = null,

    pub const zero: SessionConfigSelectOption = .{};
    pub const table: *const shape.Type = &session_config_select_option_type;
};

/// Possible values for a session configuration option.
pub const SessionConfigSelectOptions = struct {
    kind: Kind = .ungrouped,
    value: Value = .{ .ungrouped = &session_config_select_option_list_zero },

    pub const Kind = enum(u8) { ungrouped, grouped };
    pub const Value = extern union {
        ungrouped: *const []const SessionConfigSelectOption,
        grouped: *const []const SessionConfigSelectGroup,
    };
    pub const zero: SessionConfigSelectOptions = .{};
    pub const table: *const shape.Type = &session_config_select_options_type;
};

/// Capabilities for the `session/delete` method.
pub const SessionDeleteCapabilities = struct {
    meta: ?std.json.Value = null,

    pub const zero: SessionDeleteCapabilities = .{};
    pub const table: *const shape.Type = &session_delete_capabilities_type;
};

/// Information about a session returned by session/list
pub const SessionInfo = struct {
    /// Unique identifier for the session
    session_id: SessionId = "",
    /// The working directory for this session.
    cwd: []const u8 = "",
    /// Additional workspace roots reported for this session.
    additional_directories: ?[]const []const u8 = null,
    /// Human-readable title for the session
    title: ?[]const u8 = null,
    /// ISO 8601 timestamp of last activity
    updated_at: ?[]const u8 = null,
    meta: ?std.json.Value = null,

    pub const zero: SessionInfo = .{};
    pub const table: *const shape.Type = &session_info_type;
};

/// Update to session metadata.
pub const SessionInfoUpdate = struct {
    /// Human-readable title for the session.
    title: ?[]const u8 = null,
    /// ISO 8601 timestamp of last activity.
    updated_at: ?[]const u8 = null,
    meta: ?std.json.Value = null,

    pub const zero: SessionInfoUpdate = .{};
    pub const table: *const shape.Type = &session_info_update_type;
};

/// Capabilities for the `session/list` method.
pub const SessionListCapabilities = struct {
    meta: ?std.json.Value = null,

    pub const zero: SessionListCapabilities = .{};
    pub const table: *const shape.Type = &session_list_capabilities_type;
};

/// A mode the agent can operate in.
pub const SessionMode = struct {
    /// Stable identifier used to refer to this protocol object in later messages.
    id: SessionModeId = "",
    /// Human-readable name shown for this protocol object.
    name: []const u8 = "",
    /// Optional human-readable details shown with this protocol object.
    description: ?[]const u8 = null,
    meta: ?std.json.Value = null,

    pub const zero: SessionMode = .{};
    pub const table: *const shape.Type = &session_mode_type;
};

/// The set of modes and the one currently active.
pub const SessionModeState = struct {
    /// The current mode the Agent is in.
    current_mode_id: SessionModeId = "",
    /// The set of modes that the Agent can operate in
    available_modes: []const SessionMode = &.{},
    meta: ?std.json.Value = null,

    pub const zero: SessionModeState = .{};
    pub const table: *const shape.Type = &session_mode_state_type;
};

/// Notification containing a session update from the agent.
pub const SessionNotification = struct {
    /// The ID of the session this update pertains to.
    session_id: SessionId = "",
    /// The actual update content.
    update: SessionUpdate = .{},
    meta: ?std.json.Value = null,

    pub const zero: SessionNotification = .{};
    pub const table: *const shape.Type = &session_notification_type;
};

/// Capabilities for the `session/resume` method.
pub const SessionResumeCapabilities = struct {
    meta: ?std.json.Value = null,

    pub const zero: SessionResumeCapabilities = .{};
    pub const table: *const shape.Type = &session_resume_capabilities_type;
};

/// Capabilities for client-provided system prompts.
pub const SessionSystemPromptCapabilities = struct {
    /// Delivery modes the agent supports in addition to `append`.
    mode: ?*const SessionSystemPromptModeCapabilities = null,
    meta: ?std.json.Value = null,

    pub const zero: SessionSystemPromptCapabilities = .{};
    pub const table: *const shape.Type = &session_system_prompt_capabilities_type;
};

/// System prompt delivery modes the agent supports in addition to `append`.
pub const SessionSystemPromptModeCapabilities = struct {
    /// Whether the agent supports `override` mode.
    override: ?*const SessionSystemPromptOverrideCapabilities = null,
    meta: ?std.json.Value = null,

    pub const zero: SessionSystemPromptModeCapabilities = .{};
    pub const table: *const shape.Type = &session_system_prompt_mode_capabilities_type;
};

/// Capabilities for the `override` system prompt mode.
pub const SessionSystemPromptOverrideCapabilities = struct {
    meta: ?std.json.Value = null,

    pub const zero: SessionSystemPromptOverrideCapabilities = .{};
    pub const table: *const shape.Type = &session_system_prompt_override_capabilities_type;
};

/// Different types of updates that can be sent during session processing.
pub const SessionUpdate = struct {
    kind: Kind = .user_message_chunk,
    value: Value = .{ .user_message_chunk = &ContentChunk.zero },

    pub const Kind = enum(u8) { user_message_chunk, agent_message_chunk, agent_thought_chunk, tool_call, tool_call_update, plan, available_commands_update, current_mode_update, config_option_update, session_info_update, usage_update, notice, compaction_update, compaction_summary_chunk };
    pub const Value = extern union {
        user_message_chunk: *const ContentChunk,
        agent_message_chunk: *const ContentChunk,
        agent_thought_chunk: *const ContentChunk,
        tool_call: *const ToolCall,
        tool_call_update: *const ToolCallUpdate,
        plan: *const Plan,
        available_commands_update: *const AvailableCommandsUpdate,
        current_mode_update: *const CurrentModeUpdate,
        config_option_update: *const ConfigOptionUpdate,
        session_info_update: *const SessionInfoUpdate,
        usage_update: *const UsageUpdate,
        notice: *const Notice,
        compaction_update: *const CompactionUpdate,
        compaction_summary_chunk: *const CompactionSummaryChunk,
    };
    pub const zero: SessionUpdate = .{};
    pub const table: *const shape.Type = &session_update_type;
};

/// Request parameters for setting a session configuration option.
pub const SetSessionConfigOptionRequest = struct {
    /// The ID of the session to set the configuration option for.
    session_id: SessionId = "",
    /// The ID of the configuration option to set.
    config_id: SessionConfigId = "",
    meta: ?std.json.Value = null,
    variant: SetSessionConfigOptionRequest.Variant = .{},

    pub const zero: SetSessionConfigOptionRequest = .{};
    pub const table: *const shape.Type = &set_session_config_option_request_type;

    pub const Variant = struct {
        kind: Kind = .boolean,
        value: Value = .{ .boolean = &SetSessionConfigOptionRequest.Boolean.zero },

        pub const Kind = enum(u8) { boolean, value_id };
        pub const Value = extern union {
            boolean: *const SetSessionConfigOptionRequest.Boolean,
            value_id: *const SetSessionConfigOptionRequest.ValueId,
        };
        pub const zero: SetSessionConfigOptionRequest.Variant = .{};
        pub const table: *const shape.Type = &set_session_config_option_request_variant_type;
    };

    /// The members of the `boolean` variant.
    pub const Boolean = struct {
        /// The boolean value.
        value: bool = false,

        pub const zero: SetSessionConfigOptionRequest.Boolean = .{};
        pub const table: *const shape.Type = &set_session_config_option_request_boolean_type;
    };

    /// The members of the `value_id` variant.
    pub const ValueId = struct {
        /// The value ID.
        value: SessionConfigValueId = "",

        pub const zero: SetSessionConfigOptionRequest.ValueId = .{};
        pub const table: *const shape.Type = &set_session_config_option_request_value_id_type;
    };
};

/// Response to `session/set_config_option` method.
pub const SetSessionConfigOptionResponse = struct {
    /// The full set of configuration options and their current values.
    config_options: []const SessionConfigOption = &.{},
    meta: ?std.json.Value = null,

    pub const zero: SetSessionConfigOptionResponse = .{};
    pub const table: *const shape.Type = &set_session_config_option_response_type;
};

/// Request parameters for setting a session mode.
pub const SetSessionModeRequest = struct {
    /// The ID of the session to set the mode for.
    session_id: SessionId = "",
    /// The ID of the mode to set.
    mode_id: SessionModeId = "",
    meta: ?std.json.Value = null,

    pub const zero: SetSessionModeRequest = .{};
    pub const table: *const shape.Type = &set_session_mode_request_type;
};

/// Response to `session/set_mode` method.
pub const SetSessionModeResponse = struct {
    meta: ?std.json.Value = null,

    pub const zero: SetSessionModeResponse = .{};
    pub const table: *const shape.Type = &set_session_mode_response_type;
};

/// Reasons why an agent stops processing a prompt turn.
pub const StopReason = enum(u8) {
    end_turn,
    max_tokens,
    max_turn_requests,
    refusal,
    cancelled,

    pub const zero: StopReason = .end_turn;
};

/// String format types for string properties in elicitation schemas.
pub const StringFormat = enum(u8) {
    email,
    uri,
    date,
    date_time,

    pub const zero: StringFormat = .email;
};

/// String item schema for multi-select enum properties.
pub const StringMultiSelectItems = struct {
    /// Allowed enum values.
    @"enum": []const []const u8 = &.{},
    meta: ?std.json.Value = null,

    pub const zero: StringMultiSelectItems = .{};
    pub const table: *const shape.Type = &string_multi_select_items_type;
};

/// Schema for string properties in an elicitation form.
pub const StringPropertySchema = struct {
    /// Optional title for the property.
    title: ?[]const u8 = null,
    /// Human-readable description.
    description: ?[]const u8 = null,
    /// Minimum string length.
    min_length: ?u32 = null,
    /// Maximum string length.
    max_length: ?u32 = null,
    /// Pattern the string must match.
    pattern: ?[]const u8 = null,
    /// String format.
    format: ?StringFormat = null,
    /// Default value.
    default: ?[]const u8 = null,
    /// Enum values for untitled single-select enums.
    @"enum": ?[]const []const u8 = null,
    /// Titled enum options for titled single-select enums.
    one_of: ?[]const EnumOption = null,
    meta: ?std.json.Value = null,

    pub const zero: StringPropertySchema = .{};
    pub const table: *const shape.Type = &string_property_schema_type;
};

/// Client-provided system-level instructions for a session.
pub const SystemPrompt = struct {
    /// How the Agent combines `content` with its own instructions.
    mode: SystemPromptMode = "",
    /// The system prompt content.
    content: []const ContentBlock = &.{},
    meta: ?std.json.Value = null,

    pub const zero: SystemPrompt = .{};
    pub const table: *const shape.Type = &system_prompt_type;
};

/// Embed a terminal created with `terminal/create` by its id.
pub const Terminal = struct {
    /// Identifier of the terminal instance to embed in the content stream.
    terminal_id: TerminalId = "",
    meta: ?std.json.Value = null,

    pub const zero: Terminal = .{};
    pub const table: *const shape.Type = &terminal_type;
};

/// Exit status of a terminal command.
pub const TerminalExitStatus = struct {
    /// The process exit code (may be null if terminated by signal).
    exit_code: ?u32 = null,
    /// The signal that terminated the process (may be null if exited normally).
    signal: ?[]const u8 = null,
    meta: ?std.json.Value = null,

    pub const zero: TerminalExitStatus = .{};
    pub const table: *const shape.Type = &terminal_exit_status_type;
};

/// Request to get the current output and status of a terminal.
pub const TerminalOutputRequest = struct {
    /// The session ID for this request.
    session_id: SessionId = "",
    /// The ID of the terminal to get output from.
    terminal_id: TerminalId = "",
    meta: ?std.json.Value = null,

    pub const zero: TerminalOutputRequest = .{};
    pub const table: *const shape.Type = &terminal_output_request_type;
};

/// Response containing the terminal output and exit status.
pub const TerminalOutputResponse = struct {
    /// The terminal output captured so far.
    output: []const u8 = "",
    /// Whether the output was truncated due to byte limits.
    truncated: bool = false,
    /// Exit status if the command has completed.
    exit_status: ?*const TerminalExitStatus = null,
    meta: ?std.json.Value = null,

    pub const zero: TerminalOutputResponse = .{};
    pub const table: *const shape.Type = &terminal_output_response_type;
};

/// Text provided to or from an LLM.
pub const TextContent = struct {
    /// Optional annotations that help clients decide how to display or route this content.
    annotations: ?*const Annotations = null,
    /// Text payload carried by this content block.
    text: []const u8 = "",
    meta: ?std.json.Value = null,

    pub const zero: TextContent = .{};
    pub const table: *const shape.Type = &text_content_type;
};

/// Text-based resource contents.
pub const TextResourceContents = struct {
    /// MIME type describing the encoded media payload.
    mime_type: ?[]const u8 = null,
    /// Text payload carried by this content block.
    text: []const u8 = "",
    /// URI associated with this resource or media payload.
    uri: []const u8 = "",
    meta: ?std.json.Value = null,

    pub const zero: TextResourceContents = .{};
    pub const table: *const shape.Type = &text_resource_contents_type;
};

/// Items definition for titled multi-select enum properties.
pub const TitledMultiSelectItems = struct {
    /// Titled enum options.
    any_of: []const EnumOption = &.{},
    meta: ?std.json.Value = null,

    pub const zero: TitledMultiSelectItems = .{};
    pub const table: *const shape.Type = &titled_multi_select_items_type;
};

/// Represents a tool call that the language model has requested.
pub const ToolCall = struct {
    /// Unique identifier for this tool call within the session.
    tool_call_id: ToolCallId = "",
    /// Human-readable title describing what the tool is doing.
    title: []const u8 = "",
    /// Programmatic name of the tool being invoked.
    name: ?[]const u8 = null,
    /// The category of tool being invoked.
    kind: ?ToolKind = null,
    /// Current execution status of the tool call.
    status: ?ToolCallStatus = null,
    /// Content produced by the tool call.
    content: ?[]const ToolCallContent = null,
    /// File locations affected by this tool call.
    locations: ?[]const ToolCallLocation = null,
    /// Raw input parameters sent to the tool.
    raw_input: ?std.json.Value = null,
    /// Raw output returned by the tool.
    raw_output: ?std.json.Value = null,
    meta: ?std.json.Value = null,

    pub const zero: ToolCall = .{};
    pub const table: *const shape.Type = &tool_call_type;
};

/// Content produced by a tool call.
pub const ToolCallContent = struct {
    kind: Kind = .content,
    value: Value = .{ .content = &Content.zero },

    pub const Kind = enum(u8) { content, diff, terminal };
    pub const Value = extern union {
        content: *const Content,
        diff: *const Diff,
        terminal: *const Terminal,
    };
    pub const zero: ToolCallContent = .{};
    pub const table: *const shape.Type = &tool_call_content_type;
};

/// A file location being accessed or modified by a tool.
pub const ToolCallLocation = struct {
    /// The absolute file path being accessed or modified.
    path: []const u8 = "",
    /// Optional 1-based line number within the file.
    line: ?u32 = null,
    meta: ?std.json.Value = null,

    pub const zero: ToolCallLocation = .{};
    pub const table: *const shape.Type = &tool_call_location_type;
};

/// Execution status of a tool call.
pub const ToolCallStatus = enum(u8) {
    pending,
    in_progress,
    completed,
    failed,

    pub const zero: ToolCallStatus = .pending;
};

/// An update to an existing tool call.
pub const ToolCallUpdate = struct {
    /// The ID of the tool call being updated.
    tool_call_id: ToolCallId = "",
    /// Update the tool kind.
    kind: ?ToolKind = null,
    /// Update the execution status.
    status: ?ToolCallStatus = null,
    /// Update the human-readable title.
    title: ?[]const u8 = null,
    /// Update the programmatic name of the tool being invoked.
    name: ?[]const u8 = null,
    /// Replace the content collection.
    content: ?[]const ToolCallContent = null,
    /// Replace the locations collection.
    locations: ?[]const ToolCallLocation = null,
    /// Update the raw input.
    raw_input: ?std.json.Value = null,
    /// Update the raw output.
    raw_output: ?std.json.Value = null,
    meta: ?std.json.Value = null,

    pub const zero: ToolCallUpdate = .{};
    pub const table: *const shape.Type = &tool_call_update_type;
};

/// Categories of tools that can be invoked.
pub const ToolKind = enum(u8) {
    read,
    edit,
    delete,
    move,
    search,
    execute,
    think,
    fetch,
    switch_mode,
    other,

    pub const zero: ToolKind = .read;
};

/// All text that was typed after the command name is provided as input.
pub const UnstructuredCommandInput = struct {
    /// A hint to display when the input hasn't been provided yet
    hint: []const u8 = "",
    meta: ?std.json.Value = null,

    pub const zero: UnstructuredCommandInput = .{};
    pub const table: *const shape.Type = &unstructured_command_input_type;
};

/// Context window and cost update for a session.
pub const UsageUpdate = struct {
    /// Tokens currently in context.
    used: u64 = 0,
    /// Total context window size in tokens.
    size: u64 = 0,
    /// Cumulative session cost (optional).
    cost: ?*const Cost = null,
    meta: ?std.json.Value = null,

    pub const zero: UsageUpdate = .{};
    pub const table: *const shape.Type = &usage_update_type;
};

/// Request to wait for a terminal command to exit.
pub const WaitForTerminalExitRequest = struct {
    /// The session ID for this request.
    session_id: SessionId = "",
    /// The ID of the terminal to wait for.
    terminal_id: TerminalId = "",
    meta: ?std.json.Value = null,

    pub const zero: WaitForTerminalExitRequest = .{};
    pub const table: *const shape.Type = &wait_for_terminal_exit_request_type;
};

/// Response containing the exit status of a terminal command.
pub const WaitForTerminalExitResponse = struct {
    /// The process exit code (may be null if terminated by signal).
    exit_code: ?u32 = null,
    /// The signal that terminated the process (may be null if exited normally).
    signal: ?[]const u8 = null,
    meta: ?std.json.Value = null,

    pub const zero: WaitForTerminalExitResponse = .{};
    pub const table: *const shape.Type = &wait_for_terminal_exit_response_type;
};

/// Request to write content to a text file.
pub const WriteTextFileRequest = struct {
    /// The session ID for this request.
    session_id: SessionId = "",
    /// Absolute path to the file to write.
    path: []const u8 = "",
    /// The text content to write to the file.
    content: []const u8 = "",
    meta: ?std.json.Value = null,

    pub const zero: WriteTextFileRequest = .{};
    pub const table: *const shape.Type = &write_text_file_request_type;
};

/// Response to `fs/write_text_file`
pub const WriteTextFileResponse = struct {
    meta: ?std.json.Value = null,

    pub const zero: WriteTextFileResponse = .{};
    pub const table: *const shape.Type = &write_text_file_response_type;
};

/// Every message in the schema: a type with `x-method`, in schema order.
pub const messages = [_]shape.Message{
    .{ .name = "WriteTextFileRequest", .method = "fs/write_text_file", .side = .client, .direction = .request, .type = &write_text_file_request_type },
    .{ .name = "ReadTextFileRequest", .method = "fs/read_text_file", .side = .client, .direction = .request, .type = &read_text_file_request_type },
    .{ .name = "RequestPermissionRequest", .method = "session/request_permission", .side = .client, .direction = .request, .type = &request_permission_request_type },
    .{ .name = "CreateTerminalRequest", .method = "terminal/create", .side = .client, .direction = .request, .type = &create_terminal_request_type },
    .{ .name = "TerminalOutputRequest", .method = "terminal/output", .side = .client, .direction = .request, .type = &terminal_output_request_type },
    .{ .name = "ReleaseTerminalRequest", .method = "terminal/release", .side = .client, .direction = .request, .type = &release_terminal_request_type },
    .{ .name = "WaitForTerminalExitRequest", .method = "terminal/wait_for_exit", .side = .client, .direction = .request, .type = &wait_for_terminal_exit_request_type },
    .{ .name = "KillTerminalRequest", .method = "terminal/kill", .side = .client, .direction = .request, .type = &kill_terminal_request_type },
    .{ .name = "CreateElicitationRequest", .method = "elicitation/create", .side = .client, .direction = .request, .type = &create_elicitation_request_type },
    .{ .name = "InitializeResponse", .method = "initialize", .side = .agent, .direction = .response, .type = &initialize_response_type },
    .{ .name = "AuthenticateResponse", .method = "authenticate", .side = .agent, .direction = .response, .type = &authenticate_response_type },
    .{ .name = "LogoutResponse", .method = "logout", .side = .agent, .direction = .response, .type = &logout_response_type },
    .{ .name = "NewSessionResponse", .method = "session/new", .side = .agent, .direction = .response, .type = &new_session_response_type },
    .{ .name = "LoadSessionResponse", .method = "session/load", .side = .agent, .direction = .response, .type = &load_session_response_type },
    .{ .name = "ListSessionsResponse", .method = "session/list", .side = .agent, .direction = .response, .type = &list_sessions_response_type },
    .{ .name = "DeleteSessionResponse", .method = "session/delete", .side = .agent, .direction = .response, .type = &delete_session_response_type },
    .{ .name = "ResumeSessionResponse", .method = "session/resume", .side = .agent, .direction = .response, .type = &resume_session_response_type },
    .{ .name = "CloseSessionResponse", .method = "session/close", .side = .agent, .direction = .response, .type = &close_session_response_type },
    .{ .name = "SetSessionModeResponse", .method = "session/set_mode", .side = .agent, .direction = .response, .type = &set_session_mode_response_type },
    .{ .name = "SetSessionConfigOptionResponse", .method = "session/set_config_option", .side = .agent, .direction = .response, .type = &set_session_config_option_response_type },
    .{ .name = "PromptResponse", .method = "session/prompt", .side = .agent, .direction = .response, .type = &prompt_response_type },
    .{ .name = "SessionNotification", .method = "session/update", .side = .client, .direction = .notification, .type = &session_notification_type },
    .{ .name = "CompleteElicitationNotification", .method = "elicitation/complete", .side = .client, .direction = .notification, .type = &complete_elicitation_notification_type },
    .{ .name = "InitializeRequest", .method = "initialize", .side = .agent, .direction = .request, .type = &initialize_request_type },
    .{ .name = "AuthenticateRequest", .method = "authenticate", .side = .agent, .direction = .request, .type = &authenticate_request_type },
    .{ .name = "LogoutRequest", .method = "logout", .side = .agent, .direction = .request, .type = &logout_request_type },
    .{ .name = "NewSessionRequest", .method = "session/new", .side = .agent, .direction = .request, .type = &new_session_request_type },
    .{ .name = "LoadSessionRequest", .method = "session/load", .side = .agent, .direction = .request, .type = &load_session_request_type },
    .{ .name = "ListSessionsRequest", .method = "session/list", .side = .agent, .direction = .request, .type = &list_sessions_request_type },
    .{ .name = "DeleteSessionRequest", .method = "session/delete", .side = .agent, .direction = .request, .type = &delete_session_request_type },
    .{ .name = "ResumeSessionRequest", .method = "session/resume", .side = .agent, .direction = .request, .type = &resume_session_request_type },
    .{ .name = "CloseSessionRequest", .method = "session/close", .side = .agent, .direction = .request, .type = &close_session_request_type },
    .{ .name = "SetSessionModeRequest", .method = "session/set_mode", .side = .agent, .direction = .request, .type = &set_session_mode_request_type },
    .{ .name = "SetSessionConfigOptionRequest", .method = "session/set_config_option", .side = .agent, .direction = .request, .type = &set_session_config_option_request_type },
    .{ .name = "PromptRequest", .method = "session/prompt", .side = .agent, .direction = .request, .type = &prompt_request_type },
    .{ .name = "WriteTextFileResponse", .method = "fs/write_text_file", .side = .client, .direction = .response, .type = &write_text_file_response_type },
    .{ .name = "ReadTextFileResponse", .method = "fs/read_text_file", .side = .client, .direction = .response, .type = &read_text_file_response_type },
    .{ .name = "RequestPermissionResponse", .method = "session/request_permission", .side = .client, .direction = .response, .type = &request_permission_response_type },
    .{ .name = "CreateTerminalResponse", .method = "terminal/create", .side = .client, .direction = .response, .type = &create_terminal_response_type },
    .{ .name = "TerminalOutputResponse", .method = "terminal/output", .side = .client, .direction = .response, .type = &terminal_output_response_type },
    .{ .name = "ReleaseTerminalResponse", .method = "terminal/release", .side = .client, .direction = .response, .type = &release_terminal_response_type },
    .{ .name = "WaitForTerminalExitResponse", .method = "terminal/wait_for_exit", .side = .client, .direction = .response, .type = &wait_for_terminal_exit_response_type },
    .{ .name = "KillTerminalResponse", .method = "terminal/kill", .side = .client, .direction = .response, .type = &kill_terminal_response_type },
    .{ .name = "CreateElicitationResponse", .method = "elicitation/create", .side = .client, .direction = .response, .type = &create_elicitation_response_type },
    .{ .name = "CancelNotification", .method = "session/cancel", .side = .agent, .direction = .notification, .type = &cancel_notification_type },
    .{ .name = "CancelRequestNotification", .method = "$/cancel_request", .side = .protocol, .direction = .notification, .type = &cancel_request_notification_type },
};

const session_config_select_option_list_zero: []const SessionConfigSelectOption = &.{};
const logout_capabilities_optional_type: shape.Type = .{ .kind = .optional, .size = @sizeOf(?*const LogoutCapabilities), .alignment = @alignOf(?*const LogoutCapabilities), .zero = shape.zero_optional, .item = &logout_capabilities_type };
const agent_auth_capabilities_object: shape.Object = .{
    .fields = &.{
        .{ .name = "logout", .offset = @offsetOf(AgentAuthCapabilities, "logout"), .type = &logout_capabilities_optional_type, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(AgentAuthCapabilities, "meta"), .type = &shape.json, .lenient = true },
    },
};
const agent_auth_capabilities_type: shape.Type = .{ .kind = .object, .size = @sizeOf(AgentAuthCapabilities), .alignment = @alignOf(AgentAuthCapabilities), .zero = &AgentAuthCapabilities.zero, .object = &agent_auth_capabilities_object };
const agent_capabilities_object: shape.Object = .{
    .fields = &.{
        .{ .name = "loadSession", .offset = @offsetOf(AgentCapabilities, "load_session"), .type = &shape.boolean, .lenient = true },
        .{ .name = "promptCapabilities", .offset = @offsetOf(AgentCapabilities, "prompt_capabilities"), .type = &prompt_capabilities_type, .lenient = true },
        .{ .name = "mcpCapabilities", .offset = @offsetOf(AgentCapabilities, "mcp_capabilities"), .type = &mcp_capabilities_type, .lenient = true },
        .{ .name = "sessionCapabilities", .offset = @offsetOf(AgentCapabilities, "session_capabilities"), .type = &session_capabilities_type, .lenient = true },
        .{ .name = "auth", .offset = @offsetOf(AgentCapabilities, "auth"), .type = &agent_auth_capabilities_type, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(AgentCapabilities, "meta"), .type = &shape.json, .lenient = true },
    },
};
const agent_capabilities_type: shape.Type = .{ .kind = .object, .size = @sizeOf(AgentCapabilities), .alignment = @alignOf(AgentCapabilities), .zero = &AgentCapabilities.zero, .object = &agent_capabilities_object };
const role_opt_list_type: shape.Type = .{ .kind = .opt_list, .size = @sizeOf(?[]const Role), .alignment = @alignOf(?[]const Role), .zero = shape.zero_opt_slice, .item = &role_type };
const annotations_object: shape.Object = .{
    .fields = &.{
        .{ .name = "audience", .offset = @offsetOf(Annotations, "audience"), .type = &role_opt_list_type, .lenient = true, .skip_bad_items = true },
        .{ .name = "lastModified", .offset = @offsetOf(Annotations, "last_modified"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "priority", .offset = @offsetOf(Annotations, "priority"), .type = &shape.opt_float64, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(Annotations, "meta"), .type = &shape.json, .lenient = true },
    },
};
const annotations_type: shape.Type = .{ .kind = .object, .size = @sizeOf(Annotations), .alignment = @alignOf(Annotations), .zero = &Annotations.zero, .object = &annotations_object };
const annotations_optional_type: shape.Type = .{ .kind = .optional, .size = @sizeOf(?*const Annotations), .alignment = @alignOf(?*const Annotations), .zero = shape.zero_optional, .item = &annotations_type };
const audio_content_object: shape.Object = .{
    .fields = &.{
        .{ .name = "annotations", .offset = @offsetOf(AudioContent, "annotations"), .type = &annotations_optional_type, .lenient = true },
        .{ .name = "data", .offset = @offsetOf(AudioContent, "data"), .type = &shape.string, .required = true },
        .{ .name = "mimeType", .offset = @offsetOf(AudioContent, "mime_type"), .type = &shape.string, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(AudioContent, "meta"), .type = &shape.json, .lenient = true },
    },
};
const audio_content_type: shape.Type = .{ .kind = .object, .size = @sizeOf(AudioContent), .alignment = @alignOf(AudioContent), .zero = &AudioContent.zero, .object = &audio_content_object };
const auth_capabilities_object: shape.Object = .{
    .fields = &.{
        .{ .name = "terminal", .offset = @offsetOf(AuthCapabilities, "terminal"), .type = &shape.boolean, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(AuthCapabilities, "meta"), .type = &shape.json, .lenient = true },
    },
};
const auth_capabilities_type: shape.Type = .{ .kind = .object, .size = @sizeOf(AuthCapabilities), .alignment = @alignOf(AuthCapabilities), .zero = &AuthCapabilities.zero, .object = &auth_capabilities_object };
const auth_method_choice: shape.Choice = .{ .discriminator = "type", .variants = &.{
    .{ .tag = "terminal", .type = &auth_method_terminal_type },
    .{ .type = &auth_method_agent_type },
}, .kind_offset = @offsetOf(AuthMethod, "kind"), .value_offset = @offsetOf(AuthMethod, "value") };
const auth_method_type: shape.Type = .{ .kind = .choice, .size = @sizeOf(AuthMethod), .alignment = @alignOf(AuthMethod), .zero = &AuthMethod.zero, .choice = &auth_method_choice };
const auth_method_agent_object: shape.Object = .{
    .fields = &.{
        .{ .name = "id", .offset = @offsetOf(AuthMethodAgent, "id"), .type = &shape.string, .required = true },
        .{ .name = "name", .offset = @offsetOf(AuthMethodAgent, "name"), .type = &shape.string, .required = true },
        .{ .name = "description", .offset = @offsetOf(AuthMethodAgent, "description"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(AuthMethodAgent, "meta"), .type = &shape.json, .lenient = true },
    },
};
const auth_method_agent_type: shape.Type = .{ .kind = .object, .size = @sizeOf(AuthMethodAgent), .alignment = @alignOf(AuthMethodAgent), .zero = &AuthMethodAgent.zero, .object = &auth_method_agent_object };
const string_opt_list_type: shape.Type = .{ .kind = .opt_list, .size = @sizeOf(?[]const []const u8), .alignment = @alignOf(?[]const []const u8), .zero = shape.zero_opt_slice, .item = &shape.string };
const auth_method_terminal_env_entry_opt_map_type: shape.Type = .{ .kind = .opt_map, .size = @sizeOf(?[]const AuthMethodTerminal.EnvEntry), .alignment = @alignOf(?[]const AuthMethodTerminal.EnvEntry), .zero = shape.zero_opt_slice, .item = &auth_method_terminal_env_entry_type };
const auth_method_terminal_object: shape.Object = .{
    .fields = &.{
        .{ .name = "id", .offset = @offsetOf(AuthMethodTerminal, "id"), .type = &shape.string, .required = true },
        .{ .name = "name", .offset = @offsetOf(AuthMethodTerminal, "name"), .type = &shape.string, .required = true },
        .{ .name = "description", .offset = @offsetOf(AuthMethodTerminal, "description"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "args", .offset = @offsetOf(AuthMethodTerminal, "args"), .type = &string_opt_list_type, .null_is_zero = true },
        .{ .name = "env", .offset = @offsetOf(AuthMethodTerminal, "env"), .type = &auth_method_terminal_env_entry_opt_map_type, .null_is_zero = true },
        .{ .name = "_meta", .offset = @offsetOf(AuthMethodTerminal, "meta"), .type = &shape.json, .lenient = true },
    },
};
const auth_method_terminal_type: shape.Type = .{ .kind = .object, .size = @sizeOf(AuthMethodTerminal), .alignment = @alignOf(AuthMethodTerminal), .zero = &AuthMethodTerminal.zero, .object = &auth_method_terminal_object };
const auth_method_terminal_env_entry_object: shape.Object = .{
    .fields = &.{
        .{ .name = "key", .offset = @offsetOf(AuthMethodTerminal.EnvEntry, "key"), .type = &shape.string, .required = true },
        .{ .name = "value", .offset = @offsetOf(AuthMethodTerminal.EnvEntry, "value"), .type = &shape.string, .required = true },
    },
};
const auth_method_terminal_env_entry_type: shape.Type = .{ .kind = .object, .size = @sizeOf(AuthMethodTerminal.EnvEntry), .alignment = @alignOf(AuthMethodTerminal.EnvEntry), .zero = &AuthMethodTerminal.EnvEntry.zero, .object = &auth_method_terminal_env_entry_object };
const authenticate_request_object: shape.Object = .{
    .fields = &.{
        .{ .name = "methodId", .offset = @offsetOf(AuthenticateRequest, "method_id"), .type = &shape.string, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(AuthenticateRequest, "meta"), .type = &shape.json, .lenient = true },
    },
};
const authenticate_request_type: shape.Type = .{ .kind = .object, .size = @sizeOf(AuthenticateRequest), .alignment = @alignOf(AuthenticateRequest), .zero = &AuthenticateRequest.zero, .object = &authenticate_request_object };
const authenticate_response_object: shape.Object = .{
    .fields = &.{
        .{ .name = "_meta", .offset = @offsetOf(AuthenticateResponse, "meta"), .type = &shape.json, .lenient = true },
    },
};
const authenticate_response_type: shape.Type = .{ .kind = .object, .size = @sizeOf(AuthenticateResponse), .alignment = @alignOf(AuthenticateResponse), .zero = &AuthenticateResponse.zero, .object = &authenticate_response_object };
const available_command_input_optional_type: shape.Type = .{ .kind = .optional, .size = @sizeOf(?*const AvailableCommandInput), .alignment = @alignOf(?*const AvailableCommandInput), .zero = shape.zero_optional, .item = &available_command_input_type };
const available_command_object: shape.Object = .{
    .fields = &.{
        .{ .name = "name", .offset = @offsetOf(AvailableCommand, "name"), .type = &shape.string, .required = true },
        .{ .name = "description", .offset = @offsetOf(AvailableCommand, "description"), .type = &shape.string, .required = true },
        .{ .name = "input", .offset = @offsetOf(AvailableCommand, "input"), .type = &available_command_input_optional_type, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(AvailableCommand, "meta"), .type = &shape.json, .lenient = true },
    },
};
const available_command_type: shape.Type = .{ .kind = .object, .size = @sizeOf(AvailableCommand), .alignment = @alignOf(AvailableCommand), .zero = &AvailableCommand.zero, .object = &available_command_object };
const available_command_input_choice: shape.Choice = .{ .variants = &.{
    .{ .type = &unstructured_command_input_type },
}, .kind_offset = @offsetOf(AvailableCommandInput, "kind"), .value_offset = @offsetOf(AvailableCommandInput, "value") };
const available_command_input_type: shape.Type = .{ .kind = .choice, .size = @sizeOf(AvailableCommandInput), .alignment = @alignOf(AvailableCommandInput), .zero = &AvailableCommandInput.zero, .choice = &available_command_input_choice };
const available_command_list_type: shape.Type = .{ .kind = .list, .size = @sizeOf([]const AvailableCommand), .alignment = @alignOf([]const AvailableCommand), .zero = shape.zero_slice, .item = &available_command_type };
const available_commands_update_object: shape.Object = .{
    .fields = &.{
        .{ .name = "availableCommands", .offset = @offsetOf(AvailableCommandsUpdate, "available_commands"), .type = &available_command_list_type, .required = true, .lenient = true, .skip_bad_items = true },
        .{ .name = "_meta", .offset = @offsetOf(AvailableCommandsUpdate, "meta"), .type = &shape.json, .lenient = true },
    },
};
const available_commands_update_type: shape.Type = .{ .kind = .object, .size = @sizeOf(AvailableCommandsUpdate), .alignment = @alignOf(AvailableCommandsUpdate), .zero = &AvailableCommandsUpdate.zero, .object = &available_commands_update_object };
const blob_resource_contents_object: shape.Object = .{
    .fields = &.{
        .{ .name = "blob", .offset = @offsetOf(BlobResourceContents, "blob"), .type = &shape.string, .required = true },
        .{ .name = "mimeType", .offset = @offsetOf(BlobResourceContents, "mime_type"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "uri", .offset = @offsetOf(BlobResourceContents, "uri"), .type = &shape.string, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(BlobResourceContents, "meta"), .type = &shape.json, .lenient = true },
    },
};
const blob_resource_contents_type: shape.Type = .{ .kind = .object, .size = @sizeOf(BlobResourceContents), .alignment = @alignOf(BlobResourceContents), .zero = &BlobResourceContents.zero, .object = &blob_resource_contents_object };
const boolean_config_option_capabilities_object: shape.Object = .{
    .fields = &.{
        .{ .name = "_meta", .offset = @offsetOf(BooleanConfigOptionCapabilities, "meta"), .type = &shape.json, .lenient = true },
    },
};
const boolean_config_option_capabilities_type: shape.Type = .{ .kind = .object, .size = @sizeOf(BooleanConfigOptionCapabilities), .alignment = @alignOf(BooleanConfigOptionCapabilities), .zero = &BooleanConfigOptionCapabilities.zero, .object = &boolean_config_option_capabilities_object };
const boolean_property_schema_object: shape.Object = .{
    .fields = &.{
        .{ .name = "title", .offset = @offsetOf(BooleanPropertySchema, "title"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "description", .offset = @offsetOf(BooleanPropertySchema, "description"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "default", .offset = @offsetOf(BooleanPropertySchema, "default"), .type = &shape.opt_boolean, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(BooleanPropertySchema, "meta"), .type = &shape.json, .lenient = true },
    },
};
const boolean_property_schema_type: shape.Type = .{ .kind = .object, .size = @sizeOf(BooleanPropertySchema), .alignment = @alignOf(BooleanPropertySchema), .zero = &BooleanPropertySchema.zero, .object = &boolean_property_schema_object };
const cancel_notification_object: shape.Object = .{
    .fields = &.{
        .{ .name = "sessionId", .offset = @offsetOf(CancelNotification, "session_id"), .type = &shape.string, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(CancelNotification, "meta"), .type = &shape.json, .lenient = true },
    },
};
const cancel_notification_type: shape.Type = .{ .kind = .object, .size = @sizeOf(CancelNotification), .alignment = @alignOf(CancelNotification), .zero = &CancelNotification.zero, .object = &cancel_notification_object };
const cancel_request_notification_object: shape.Object = .{
    .fields = &.{
        .{ .name = "requestId", .offset = @offsetOf(CancelRequestNotification, "request_id"), .type = &shape.request_id, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(CancelRequestNotification, "meta"), .type = &shape.json, .lenient = true },
    },
};
const cancel_request_notification_type: shape.Type = .{ .kind = .object, .size = @sizeOf(CancelRequestNotification), .alignment = @alignOf(CancelRequestNotification), .zero = &CancelRequestNotification.zero, .object = &cancel_request_notification_object };
const client_session_capabilities_optional_type: shape.Type = .{ .kind = .optional, .size = @sizeOf(?*const ClientSessionCapabilities), .alignment = @alignOf(?*const ClientSessionCapabilities), .zero = shape.zero_optional, .item = &client_session_capabilities_type };
const elicitation_capabilities_optional_type: shape.Type = .{ .kind = .optional, .size = @sizeOf(?*const ElicitationCapabilities), .alignment = @alignOf(?*const ElicitationCapabilities), .zero = shape.zero_optional, .item = &elicitation_capabilities_type };
const client_capabilities_object: shape.Object = .{
    .fields = &.{
        .{ .name = "fs", .offset = @offsetOf(ClientCapabilities, "fs"), .type = &file_system_capabilities_type, .lenient = true },
        .{ .name = "terminal", .offset = @offsetOf(ClientCapabilities, "terminal"), .type = &shape.boolean, .lenient = true },
        .{ .name = "session", .offset = @offsetOf(ClientCapabilities, "session"), .type = &client_session_capabilities_optional_type, .lenient = true },
        .{ .name = "auth", .offset = @offsetOf(ClientCapabilities, "auth"), .type = &auth_capabilities_type, .lenient = true },
        .{ .name = "elicitation", .offset = @offsetOf(ClientCapabilities, "elicitation"), .type = &elicitation_capabilities_optional_type, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(ClientCapabilities, "meta"), .type = &shape.json, .lenient = true },
    },
};
const client_capabilities_type: shape.Type = .{ .kind = .object, .size = @sizeOf(ClientCapabilities), .alignment = @alignOf(ClientCapabilities), .zero = &ClientCapabilities.zero, .object = &client_capabilities_object };
const compaction_capabilities_optional_type: shape.Type = .{ .kind = .optional, .size = @sizeOf(?*const CompactionCapabilities), .alignment = @alignOf(?*const CompactionCapabilities), .zero = shape.zero_optional, .item = &compaction_capabilities_type };
const session_config_options_capabilities_optional_type: shape.Type = .{ .kind = .optional, .size = @sizeOf(?*const SessionConfigOptionsCapabilities), .alignment = @alignOf(?*const SessionConfigOptionsCapabilities), .zero = shape.zero_optional, .item = &session_config_options_capabilities_type };
const notice_capabilities_optional_type: shape.Type = .{ .kind = .optional, .size = @sizeOf(?*const NoticeCapabilities), .alignment = @alignOf(?*const NoticeCapabilities), .zero = shape.zero_optional, .item = &notice_capabilities_type };
const client_session_capabilities_object: shape.Object = .{
    .fields = &.{
        .{ .name = "compaction", .offset = @offsetOf(ClientSessionCapabilities, "compaction"), .type = &compaction_capabilities_optional_type, .lenient = true },
        .{ .name = "configOptions", .offset = @offsetOf(ClientSessionCapabilities, "config_options"), .type = &session_config_options_capabilities_optional_type, .lenient = true },
        .{ .name = "notices", .offset = @offsetOf(ClientSessionCapabilities, "notices"), .type = &notice_capabilities_optional_type, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(ClientSessionCapabilities, "meta"), .type = &shape.json, .lenient = true },
    },
};
const client_session_capabilities_type: shape.Type = .{ .kind = .object, .size = @sizeOf(ClientSessionCapabilities), .alignment = @alignOf(ClientSessionCapabilities), .zero = &ClientSessionCapabilities.zero, .object = &client_session_capabilities_object };
const close_session_request_object: shape.Object = .{
    .fields = &.{
        .{ .name = "sessionId", .offset = @offsetOf(CloseSessionRequest, "session_id"), .type = &shape.string, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(CloseSessionRequest, "meta"), .type = &shape.json, .lenient = true },
    },
};
const close_session_request_type: shape.Type = .{ .kind = .object, .size = @sizeOf(CloseSessionRequest), .alignment = @alignOf(CloseSessionRequest), .zero = &CloseSessionRequest.zero, .object = &close_session_request_object };
const close_session_response_object: shape.Object = .{
    .fields = &.{
        .{ .name = "_meta", .offset = @offsetOf(CloseSessionResponse, "meta"), .type = &shape.json, .lenient = true },
    },
};
const close_session_response_type: shape.Type = .{ .kind = .object, .size = @sizeOf(CloseSessionResponse), .alignment = @alignOf(CloseSessionResponse), .zero = &CloseSessionResponse.zero, .object = &close_session_response_object };
const compaction_capabilities_object: shape.Object = .{
    .fields = &.{},
};
const compaction_capabilities_type: shape.Type = .{ .kind = .object, .size = @sizeOf(CompactionCapabilities), .alignment = @alignOf(CompactionCapabilities), .zero = &CompactionCapabilities.zero, .object = &compaction_capabilities_object };
const compaction_summary_chunk_object: shape.Object = .{
    .fields = &.{
        .{ .name = "compactionId", .offset = @offsetOf(CompactionSummaryChunk, "compaction_id"), .type = &shape.string, .required = true },
        .{ .name = "content", .offset = @offsetOf(CompactionSummaryChunk, "content"), .type = &content_block_type, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(CompactionSummaryChunk, "meta"), .type = &shape.json, .lenient = true },
    },
};
const compaction_summary_chunk_type: shape.Type = .{ .kind = .object, .size = @sizeOf(CompactionSummaryChunk), .alignment = @alignOf(CompactionSummaryChunk), .zero = &CompactionSummaryChunk.zero, .object = &compaction_summary_chunk_object };
const content_block_opt_list_type: shape.Type = .{ .kind = .opt_list, .size = @sizeOf(?[]const ContentBlock), .alignment = @alignOf(?[]const ContentBlock), .zero = shape.zero_opt_slice, .item = &content_block_type };
const compaction_update_object: shape.Object = .{
    .fields = &.{
        .{ .name = "compactionId", .offset = @offsetOf(CompactionUpdate, "compaction_id"), .type = &shape.string, .required = true },
        .{ .name = "status", .offset = @offsetOf(CompactionUpdate, "status"), .type = &shape.string, .required = true },
        .{ .name = "summary", .offset = @offsetOf(CompactionUpdate, "summary"), .type = &content_block_opt_list_type, .lenient = true, .skip_bad_items = true },
        .{ .name = "error", .offset = @offsetOf(CompactionUpdate, "error"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(CompactionUpdate, "meta"), .type = &shape.json, .lenient = true },
    },
};
const compaction_update_type: shape.Type = .{ .kind = .object, .size = @sizeOf(CompactionUpdate), .alignment = @alignOf(CompactionUpdate), .zero = &CompactionUpdate.zero, .object = &compaction_update_object };
const complete_elicitation_notification_object: shape.Object = .{
    .fields = &.{
        .{ .name = "elicitationId", .offset = @offsetOf(CompleteElicitationNotification, "elicitation_id"), .type = &shape.string, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(CompleteElicitationNotification, "meta"), .type = &shape.json, .lenient = true },
    },
};
const complete_elicitation_notification_type: shape.Type = .{ .kind = .object, .size = @sizeOf(CompleteElicitationNotification), .alignment = @alignOf(CompleteElicitationNotification), .zero = &CompleteElicitationNotification.zero, .object = &complete_elicitation_notification_object };
const session_config_option_list_type: shape.Type = .{ .kind = .list, .size = @sizeOf([]const SessionConfigOption), .alignment = @alignOf([]const SessionConfigOption), .zero = shape.zero_slice, .item = &session_config_option_type };
const config_option_update_object: shape.Object = .{
    .fields = &.{
        .{ .name = "configOptions", .offset = @offsetOf(ConfigOptionUpdate, "config_options"), .type = &session_config_option_list_type, .required = true, .lenient = true, .skip_bad_items = true },
        .{ .name = "_meta", .offset = @offsetOf(ConfigOptionUpdate, "meta"), .type = &shape.json, .lenient = true },
    },
};
const config_option_update_type: shape.Type = .{ .kind = .object, .size = @sizeOf(ConfigOptionUpdate), .alignment = @alignOf(ConfigOptionUpdate), .zero = &ConfigOptionUpdate.zero, .object = &config_option_update_object };
const content_object: shape.Object = .{
    .fields = &.{
        .{ .name = "content", .offset = @offsetOf(Content, "content"), .type = &content_block_type, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(Content, "meta"), .type = &shape.json, .lenient = true },
    },
};
const content_type: shape.Type = .{ .kind = .object, .size = @sizeOf(Content), .alignment = @alignOf(Content), .zero = &Content.zero, .object = &content_object };
const content_block_choice: shape.Choice = .{ .discriminator = "type", .variants = &.{
    .{ .tag = "text", .type = &text_content_type },
    .{ .tag = "image", .type = &image_content_type },
    .{ .tag = "audio", .type = &audio_content_type },
    .{ .tag = "resource_link", .type = &resource_link_type },
    .{ .tag = "resource", .type = &embedded_resource_type },
}, .kind_offset = @offsetOf(ContentBlock, "kind"), .value_offset = @offsetOf(ContentBlock, "value") };
const content_block_type: shape.Type = .{ .kind = .choice, .size = @sizeOf(ContentBlock), .alignment = @alignOf(ContentBlock), .zero = &ContentBlock.zero, .choice = &content_block_choice };
const content_chunk_object: shape.Object = .{
    .fields = &.{
        .{ .name = "content", .offset = @offsetOf(ContentChunk, "content"), .type = &content_block_type, .required = true },
        .{ .name = "messageId", .offset = @offsetOf(ContentChunk, "message_id"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(ContentChunk, "meta"), .type = &shape.json, .lenient = true },
    },
};
const content_chunk_type: shape.Type = .{ .kind = .object, .size = @sizeOf(ContentChunk), .alignment = @alignOf(ContentChunk), .zero = &ContentChunk.zero, .object = &content_chunk_object };
const cost_object: shape.Object = .{
    .fields = &.{
        .{ .name = "amount", .offset = @offsetOf(Cost, "amount"), .type = &shape.float64, .required = true },
        .{ .name = "currency", .offset = @offsetOf(Cost, "currency"), .type = &shape.string, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(Cost, "meta"), .type = &shape.json, .lenient = true },
    },
};
const cost_type: shape.Type = .{ .kind = .object, .size = @sizeOf(Cost), .alignment = @alignOf(Cost), .zero = &Cost.zero, .object = &cost_object };
const create_elicitation_request_object: shape.Object = .{
    .fields = &.{
        .{ .name = "message", .offset = @offsetOf(CreateElicitationRequest, "message"), .type = &shape.string, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(CreateElicitationRequest, "meta"), .type = &shape.json, .lenient = true },
    },
    .flatten = .{ .offset = @offsetOf(CreateElicitationRequest, "variant"), .choice = &create_elicitation_request_variant_choice },
};
const create_elicitation_request_type: shape.Type = .{ .kind = .object, .size = @sizeOf(CreateElicitationRequest), .alignment = @alignOf(CreateElicitationRequest), .zero = &CreateElicitationRequest.zero, .object = &create_elicitation_request_object };
const create_elicitation_request_variant_choice: shape.Choice = .{ .discriminator = "mode", .has_other = true, .variants = &.{
    .{ .tag = "form", .type = &elicitation_form_mode_type },
    .{ .tag = "url", .type = &elicitation_url_mode_type },
}, .kind_offset = @offsetOf(CreateElicitationRequest.Variant, "kind"), .value_offset = @offsetOf(CreateElicitationRequest.Variant, "value") };
const create_elicitation_request_variant_type: shape.Type = .{ .kind = .choice, .size = @sizeOf(CreateElicitationRequest.Variant), .alignment = @alignOf(CreateElicitationRequest.Variant), .zero = &CreateElicitationRequest.Variant.zero, .choice = &create_elicitation_request_variant_choice };
const create_elicitation_response_object: shape.Object = .{
    .fields = &.{
        .{ .name = "_meta", .offset = @offsetOf(CreateElicitationResponse, "meta"), .type = &shape.json, .lenient = true },
    },
    .flatten = .{ .offset = @offsetOf(CreateElicitationResponse, "variant"), .choice = &create_elicitation_response_variant_choice },
};
const create_elicitation_response_type: shape.Type = .{ .kind = .object, .size = @sizeOf(CreateElicitationResponse), .alignment = @alignOf(CreateElicitationResponse), .zero = &CreateElicitationResponse.zero, .object = &create_elicitation_response_object };
const create_elicitation_response_variant_choice: shape.Choice = .{ .discriminator = "action", .has_other = true, .variants = &.{
    .{ .tag = "accept", .type = &elicitation_accept_action_type },
    .{ .tag = "decline", .type = &shape.empty },
    .{ .tag = "cancel", .type = &shape.empty },
}, .kind_offset = @offsetOf(CreateElicitationResponse.Variant, "kind"), .value_offset = @offsetOf(CreateElicitationResponse.Variant, "value") };
const create_elicitation_response_variant_type: shape.Type = .{ .kind = .choice, .size = @sizeOf(CreateElicitationResponse.Variant), .alignment = @alignOf(CreateElicitationResponse.Variant), .zero = &CreateElicitationResponse.Variant.zero, .choice = &create_elicitation_response_variant_choice };
const env_variable_opt_list_type: shape.Type = .{ .kind = .opt_list, .size = @sizeOf(?[]const EnvVariable), .alignment = @alignOf(?[]const EnvVariable), .zero = shape.zero_opt_slice, .item = &env_variable_type };
const create_terminal_request_object: shape.Object = .{
    .fields = &.{
        .{ .name = "sessionId", .offset = @offsetOf(CreateTerminalRequest, "session_id"), .type = &shape.string, .required = true },
        .{ .name = "command", .offset = @offsetOf(CreateTerminalRequest, "command"), .type = &shape.string, .required = true },
        .{ .name = "args", .offset = @offsetOf(CreateTerminalRequest, "args"), .type = &string_opt_list_type, .null_is_zero = true },
        .{ .name = "env", .offset = @offsetOf(CreateTerminalRequest, "env"), .type = &env_variable_opt_list_type, .null_is_zero = true },
        .{ .name = "cwd", .offset = @offsetOf(CreateTerminalRequest, "cwd"), .type = &shape.opt_string },
        .{ .name = "outputByteLimit", .offset = @offsetOf(CreateTerminalRequest, "output_byte_limit"), .type = &shape.opt_uint64 },
        .{ .name = "_meta", .offset = @offsetOf(CreateTerminalRequest, "meta"), .type = &shape.json, .lenient = true },
    },
};
const create_terminal_request_type: shape.Type = .{ .kind = .object, .size = @sizeOf(CreateTerminalRequest), .alignment = @alignOf(CreateTerminalRequest), .zero = &CreateTerminalRequest.zero, .object = &create_terminal_request_object };
const create_terminal_response_object: shape.Object = .{
    .fields = &.{
        .{ .name = "terminalId", .offset = @offsetOf(CreateTerminalResponse, "terminal_id"), .type = &shape.string, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(CreateTerminalResponse, "meta"), .type = &shape.json, .lenient = true },
    },
};
const create_terminal_response_type: shape.Type = .{ .kind = .object, .size = @sizeOf(CreateTerminalResponse), .alignment = @alignOf(CreateTerminalResponse), .zero = &CreateTerminalResponse.zero, .object = &create_terminal_response_object };
const current_mode_update_object: shape.Object = .{
    .fields = &.{
        .{ .name = "currentModeId", .offset = @offsetOf(CurrentModeUpdate, "current_mode_id"), .type = &shape.string, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(CurrentModeUpdate, "meta"), .type = &shape.json, .lenient = true },
    },
};
const current_mode_update_type: shape.Type = .{ .kind = .object, .size = @sizeOf(CurrentModeUpdate), .alignment = @alignOf(CurrentModeUpdate), .zero = &CurrentModeUpdate.zero, .object = &current_mode_update_object };
const delete_session_request_object: shape.Object = .{
    .fields = &.{
        .{ .name = "sessionId", .offset = @offsetOf(DeleteSessionRequest, "session_id"), .type = &shape.string, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(DeleteSessionRequest, "meta"), .type = &shape.json, .lenient = true },
    },
};
const delete_session_request_type: shape.Type = .{ .kind = .object, .size = @sizeOf(DeleteSessionRequest), .alignment = @alignOf(DeleteSessionRequest), .zero = &DeleteSessionRequest.zero, .object = &delete_session_request_object };
const delete_session_response_object: shape.Object = .{
    .fields = &.{
        .{ .name = "_meta", .offset = @offsetOf(DeleteSessionResponse, "meta"), .type = &shape.json, .lenient = true },
    },
};
const delete_session_response_type: shape.Type = .{ .kind = .object, .size = @sizeOf(DeleteSessionResponse), .alignment = @alignOf(DeleteSessionResponse), .zero = &DeleteSessionResponse.zero, .object = &delete_session_response_object };
const diff_object: shape.Object = .{
    .fields = &.{
        .{ .name = "path", .offset = @offsetOf(Diff, "path"), .type = &shape.string, .required = true },
        .{ .name = "oldText", .offset = @offsetOf(Diff, "old_text"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "newText", .offset = @offsetOf(Diff, "new_text"), .type = &shape.string, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(Diff, "meta"), .type = &shape.json, .lenient = true },
    },
};
const diff_type: shape.Type = .{ .kind = .object, .size = @sizeOf(Diff), .alignment = @alignOf(Diff), .zero = &Diff.zero, .object = &diff_object };
const elicitation_accept_action_content_entry_opt_map_type: shape.Type = .{ .kind = .opt_map, .size = @sizeOf(?[]const ElicitationAcceptAction.ContentEntry), .alignment = @alignOf(?[]const ElicitationAcceptAction.ContentEntry), .zero = shape.zero_opt_slice, .item = &elicitation_accept_action_content_entry_type };
const elicitation_accept_action_object: shape.Object = .{
    .fields = &.{
        .{ .name = "content", .offset = @offsetOf(ElicitationAcceptAction, "content"), .type = &elicitation_accept_action_content_entry_opt_map_type },
    },
};
const elicitation_accept_action_type: shape.Type = .{ .kind = .object, .size = @sizeOf(ElicitationAcceptAction), .alignment = @alignOf(ElicitationAcceptAction), .zero = &ElicitationAcceptAction.zero, .object = &elicitation_accept_action_object };
const elicitation_accept_action_content_entry_object: shape.Object = .{
    .fields = &.{
        .{ .name = "key", .offset = @offsetOf(ElicitationAcceptAction.ContentEntry, "key"), .type = &shape.string, .required = true },
        .{ .name = "value", .offset = @offsetOf(ElicitationAcceptAction.ContentEntry, "value"), .type = &shape.json, .required = true },
    },
};
const elicitation_accept_action_content_entry_type: shape.Type = .{ .kind = .object, .size = @sizeOf(ElicitationAcceptAction.ContentEntry), .alignment = @alignOf(ElicitationAcceptAction.ContentEntry), .zero = &ElicitationAcceptAction.ContentEntry.zero, .object = &elicitation_accept_action_content_entry_object };
const elicitation_form_capabilities_optional_type: shape.Type = .{ .kind = .optional, .size = @sizeOf(?*const ElicitationFormCapabilities), .alignment = @alignOf(?*const ElicitationFormCapabilities), .zero = shape.zero_optional, .item = &elicitation_form_capabilities_type };
const elicitation_url_capabilities_optional_type: shape.Type = .{ .kind = .optional, .size = @sizeOf(?*const ElicitationUrlCapabilities), .alignment = @alignOf(?*const ElicitationUrlCapabilities), .zero = shape.zero_optional, .item = &elicitation_url_capabilities_type };
const elicitation_capabilities_object: shape.Object = .{
    .fields = &.{
        .{ .name = "form", .offset = @offsetOf(ElicitationCapabilities, "form"), .type = &elicitation_form_capabilities_optional_type, .lenient = true },
        .{ .name = "url", .offset = @offsetOf(ElicitationCapabilities, "url"), .type = &elicitation_url_capabilities_optional_type, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(ElicitationCapabilities, "meta"), .type = &shape.json, .lenient = true },
    },
};
const elicitation_capabilities_type: shape.Type = .{ .kind = .object, .size = @sizeOf(ElicitationCapabilities), .alignment = @alignOf(ElicitationCapabilities), .zero = &ElicitationCapabilities.zero, .object = &elicitation_capabilities_object };
const elicitation_form_capabilities_object: shape.Object = .{
    .fields = &.{
        .{ .name = "_meta", .offset = @offsetOf(ElicitationFormCapabilities, "meta"), .type = &shape.json, .lenient = true },
    },
};
const elicitation_form_capabilities_type: shape.Type = .{ .kind = .object, .size = @sizeOf(ElicitationFormCapabilities), .alignment = @alignOf(ElicitationFormCapabilities), .zero = &ElicitationFormCapabilities.zero, .object = &elicitation_form_capabilities_object };
const elicitation_form_mode_object: shape.Object = .{
    .fields = &.{
        .{ .name = "requestedSchema", .offset = @offsetOf(ElicitationFormMode, "requested_schema"), .type = &elicitation_schema_type, .required = true },
    },
    .flatten = .{ .offset = @offsetOf(ElicitationFormMode, "variant"), .choice = &elicitation_form_mode_variant_choice },
};
const elicitation_form_mode_type: shape.Type = .{ .kind = .object, .size = @sizeOf(ElicitationFormMode), .alignment = @alignOf(ElicitationFormMode), .zero = &ElicitationFormMode.zero, .object = &elicitation_form_mode_object };
const elicitation_form_mode_variant_choice: shape.Choice = .{ .variants = &.{
    .{ .type = &elicitation_session_scope_type },
    .{ .type = &elicitation_request_scope_type },
}, .kind_offset = @offsetOf(ElicitationFormMode.Variant, "kind"), .value_offset = @offsetOf(ElicitationFormMode.Variant, "value") };
const elicitation_form_mode_variant_type: shape.Type = .{ .kind = .choice, .size = @sizeOf(ElicitationFormMode.Variant), .alignment = @alignOf(ElicitationFormMode.Variant), .zero = &ElicitationFormMode.Variant.zero, .choice = &elicitation_form_mode_variant_choice };
const elicitation_property_schema_choice: shape.Choice = .{ .discriminator = "type", .has_other = true, .variants = &.{
    .{ .tag = "string", .type = &string_property_schema_type },
    .{ .tag = "number", .type = &number_property_schema_type },
    .{ .tag = "integer", .type = &integer_property_schema_type },
    .{ .tag = "boolean", .type = &boolean_property_schema_type },
    .{ .tag = "array", .type = &multi_select_property_schema_type },
}, .kind_offset = @offsetOf(ElicitationPropertySchema, "kind"), .value_offset = @offsetOf(ElicitationPropertySchema, "value") };
const elicitation_property_schema_type: shape.Type = .{ .kind = .choice, .size = @sizeOf(ElicitationPropertySchema), .alignment = @alignOf(ElicitationPropertySchema), .zero = &ElicitationPropertySchema.zero, .choice = &elicitation_property_schema_choice };
const elicitation_request_scope_object: shape.Object = .{
    .fields = &.{
        .{ .name = "requestId", .offset = @offsetOf(ElicitationRequestScope, "request_id"), .type = &shape.request_id, .required = true },
    },
};
const elicitation_request_scope_type: shape.Type = .{ .kind = .object, .size = @sizeOf(ElicitationRequestScope), .alignment = @alignOf(ElicitationRequestScope), .zero = &ElicitationRequestScope.zero, .object = &elicitation_request_scope_object };
const elicitation_schema_properties_entry_map_type: shape.Type = .{ .kind = .map, .size = @sizeOf([]const ElicitationSchema.PropertiesEntry), .alignment = @alignOf([]const ElicitationSchema.PropertiesEntry), .zero = shape.zero_slice, .item = &elicitation_schema_properties_entry_type };
const elicitation_schema_object: shape.Object = .{
    .fields = &.{
        .{ .name = "type", .offset = @offsetOf(ElicitationSchema, "type"), .type = &elicitation_schema_type_type, .lenient = true },
        .{ .name = "title", .offset = @offsetOf(ElicitationSchema, "title"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "properties", .offset = @offsetOf(ElicitationSchema, "properties"), .type = &elicitation_schema_properties_entry_map_type },
        .{ .name = "required", .offset = @offsetOf(ElicitationSchema, "required"), .type = &string_opt_list_type },
        .{ .name = "description", .offset = @offsetOf(ElicitationSchema, "description"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(ElicitationSchema, "meta"), .type = &shape.json, .lenient = true },
    },
};
const elicitation_schema_type: shape.Type = .{ .kind = .object, .size = @sizeOf(ElicitationSchema), .alignment = @alignOf(ElicitationSchema), .zero = &ElicitationSchema.zero, .object = &elicitation_schema_object };
const elicitation_schema_properties_entry_object: shape.Object = .{
    .fields = &.{
        .{ .name = "key", .offset = @offsetOf(ElicitationSchema.PropertiesEntry, "key"), .type = &shape.string, .required = true },
        .{ .name = "value", .offset = @offsetOf(ElicitationSchema.PropertiesEntry, "value"), .type = &elicitation_property_schema_type, .required = true },
    },
};
const elicitation_schema_properties_entry_type: shape.Type = .{ .kind = .object, .size = @sizeOf(ElicitationSchema.PropertiesEntry), .alignment = @alignOf(ElicitationSchema.PropertiesEntry), .zero = &ElicitationSchema.PropertiesEntry.zero, .object = &elicitation_schema_properties_entry_object };
const elicitation_schema_type_names = [_][]const u8{"object"};
const elicitation_schema_type_type: shape.Type = .{ .kind = .enumeration, .size = @sizeOf(ElicitationSchemaType), .alignment = @alignOf(ElicitationSchemaType), .zero = &ElicitationSchemaType.zero, .names = &elicitation_schema_type_names };
const elicitation_session_scope_object: shape.Object = .{
    .fields = &.{
        .{ .name = "sessionId", .offset = @offsetOf(ElicitationSessionScope, "session_id"), .type = &shape.string, .required = true },
        .{ .name = "toolCallId", .offset = @offsetOf(ElicitationSessionScope, "tool_call_id"), .type = &shape.opt_string, .lenient = true },
    },
};
const elicitation_session_scope_type: shape.Type = .{ .kind = .object, .size = @sizeOf(ElicitationSessionScope), .alignment = @alignOf(ElicitationSessionScope), .zero = &ElicitationSessionScope.zero, .object = &elicitation_session_scope_object };
const elicitation_url_capabilities_object: shape.Object = .{
    .fields = &.{
        .{ .name = "_meta", .offset = @offsetOf(ElicitationUrlCapabilities, "meta"), .type = &shape.json, .lenient = true },
    },
};
const elicitation_url_capabilities_type: shape.Type = .{ .kind = .object, .size = @sizeOf(ElicitationUrlCapabilities), .alignment = @alignOf(ElicitationUrlCapabilities), .zero = &ElicitationUrlCapabilities.zero, .object = &elicitation_url_capabilities_object };
const elicitation_url_mode_object: shape.Object = .{
    .fields = &.{
        .{ .name = "elicitationId", .offset = @offsetOf(ElicitationUrlMode, "elicitation_id"), .type = &shape.string, .required = true },
        .{ .name = "url", .offset = @offsetOf(ElicitationUrlMode, "url"), .type = &shape.string, .required = true },
    },
    .flatten = .{ .offset = @offsetOf(ElicitationUrlMode, "variant"), .choice = &elicitation_url_mode_variant_choice },
};
const elicitation_url_mode_type: shape.Type = .{ .kind = .object, .size = @sizeOf(ElicitationUrlMode), .alignment = @alignOf(ElicitationUrlMode), .zero = &ElicitationUrlMode.zero, .object = &elicitation_url_mode_object };
const elicitation_url_mode_variant_choice: shape.Choice = .{ .variants = &.{
    .{ .type = &elicitation_session_scope_type },
    .{ .type = &elicitation_request_scope_type },
}, .kind_offset = @offsetOf(ElicitationUrlMode.Variant, "kind"), .value_offset = @offsetOf(ElicitationUrlMode.Variant, "value") };
const elicitation_url_mode_variant_type: shape.Type = .{ .kind = .choice, .size = @sizeOf(ElicitationUrlMode.Variant), .alignment = @alignOf(ElicitationUrlMode.Variant), .zero = &ElicitationUrlMode.Variant.zero, .choice = &elicitation_url_mode_variant_choice };
const embedded_resource_object: shape.Object = .{
    .fields = &.{
        .{ .name = "annotations", .offset = @offsetOf(EmbeddedResource, "annotations"), .type = &annotations_optional_type, .lenient = true },
        .{ .name = "resource", .offset = @offsetOf(EmbeddedResource, "resource"), .type = &embedded_resource_resource_type, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(EmbeddedResource, "meta"), .type = &shape.json, .lenient = true },
    },
};
const embedded_resource_type: shape.Type = .{ .kind = .object, .size = @sizeOf(EmbeddedResource), .alignment = @alignOf(EmbeddedResource), .zero = &EmbeddedResource.zero, .object = &embedded_resource_object };
const embedded_resource_resource_choice: shape.Choice = .{ .variants = &.{
    .{ .type = &text_resource_contents_type },
    .{ .type = &blob_resource_contents_type },
}, .kind_offset = @offsetOf(EmbeddedResourceResource, "kind"), .value_offset = @offsetOf(EmbeddedResourceResource, "value") };
const embedded_resource_resource_type: shape.Type = .{ .kind = .choice, .size = @sizeOf(EmbeddedResourceResource), .alignment = @alignOf(EmbeddedResourceResource), .zero = &EmbeddedResourceResource.zero, .choice = &embedded_resource_resource_choice };
const enum_option_object: shape.Object = .{
    .fields = &.{
        .{ .name = "const", .offset = @offsetOf(EnumOption, "const"), .type = &shape.string, .required = true },
        .{ .name = "title", .offset = @offsetOf(EnumOption, "title"), .type = &shape.string, .required = true },
        .{ .name = "description", .offset = @offsetOf(EnumOption, "description"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(EnumOption, "meta"), .type = &shape.json, .lenient = true },
    },
};
const enum_option_type: shape.Type = .{ .kind = .object, .size = @sizeOf(EnumOption), .alignment = @alignOf(EnumOption), .zero = &EnumOption.zero, .object = &enum_option_object };
const env_variable_object: shape.Object = .{
    .fields = &.{
        .{ .name = "name", .offset = @offsetOf(EnvVariable, "name"), .type = &shape.string, .required = true },
        .{ .name = "value", .offset = @offsetOf(EnvVariable, "value"), .type = &shape.string, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(EnvVariable, "meta"), .type = &shape.json, .lenient = true },
    },
};
const env_variable_type: shape.Type = .{ .kind = .object, .size = @sizeOf(EnvVariable), .alignment = @alignOf(EnvVariable), .zero = &EnvVariable.zero, .object = &env_variable_object };
const file_system_capabilities_object: shape.Object = .{
    .fields = &.{
        .{ .name = "readTextFile", .offset = @offsetOf(FileSystemCapabilities, "read_text_file"), .type = &shape.boolean, .lenient = true },
        .{ .name = "writeTextFile", .offset = @offsetOf(FileSystemCapabilities, "write_text_file"), .type = &shape.boolean, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(FileSystemCapabilities, "meta"), .type = &shape.json, .lenient = true },
    },
};
const file_system_capabilities_type: shape.Type = .{ .kind = .object, .size = @sizeOf(FileSystemCapabilities), .alignment = @alignOf(FileSystemCapabilities), .zero = &FileSystemCapabilities.zero, .object = &file_system_capabilities_object };
const http_header_object: shape.Object = .{
    .fields = &.{
        .{ .name = "name", .offset = @offsetOf(HttpHeader, "name"), .type = &shape.string, .required = true },
        .{ .name = "value", .offset = @offsetOf(HttpHeader, "value"), .type = &shape.string, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(HttpHeader, "meta"), .type = &shape.json, .lenient = true },
    },
};
const http_header_type: shape.Type = .{ .kind = .object, .size = @sizeOf(HttpHeader), .alignment = @alignOf(HttpHeader), .zero = &HttpHeader.zero, .object = &http_header_object };
const image_content_object: shape.Object = .{
    .fields = &.{
        .{ .name = "annotations", .offset = @offsetOf(ImageContent, "annotations"), .type = &annotations_optional_type, .lenient = true },
        .{ .name = "data", .offset = @offsetOf(ImageContent, "data"), .type = &shape.string, .required = true },
        .{ .name = "mimeType", .offset = @offsetOf(ImageContent, "mime_type"), .type = &shape.string, .required = true },
        .{ .name = "uri", .offset = @offsetOf(ImageContent, "uri"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(ImageContent, "meta"), .type = &shape.json, .lenient = true },
    },
};
const image_content_type: shape.Type = .{ .kind = .object, .size = @sizeOf(ImageContent), .alignment = @alignOf(ImageContent), .zero = &ImageContent.zero, .object = &image_content_object };
const implementation_object: shape.Object = .{
    .fields = &.{
        .{ .name = "name", .offset = @offsetOf(Implementation, "name"), .type = &shape.string, .required = true },
        .{ .name = "title", .offset = @offsetOf(Implementation, "title"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "version", .offset = @offsetOf(Implementation, "version"), .type = &shape.string, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(Implementation, "meta"), .type = &shape.json, .lenient = true },
    },
};
const implementation_type: shape.Type = .{ .kind = .object, .size = @sizeOf(Implementation), .alignment = @alignOf(Implementation), .zero = &Implementation.zero, .object = &implementation_object };
const implementation_optional_type: shape.Type = .{ .kind = .optional, .size = @sizeOf(?*const Implementation), .alignment = @alignOf(?*const Implementation), .zero = shape.zero_optional, .item = &implementation_type };
const initialize_request_object: shape.Object = .{
    .fields = &.{
        .{ .name = "protocolVersion", .offset = @offsetOf(InitializeRequest, "protocol_version"), .type = &shape.uint16, .required = true },
        .{ .name = "clientCapabilities", .offset = @offsetOf(InitializeRequest, "client_capabilities"), .type = &client_capabilities_type, .lenient = true },
        .{ .name = "clientInfo", .offset = @offsetOf(InitializeRequest, "client_info"), .type = &implementation_optional_type, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(InitializeRequest, "meta"), .type = &shape.json, .lenient = true },
    },
};
const initialize_request_type: shape.Type = .{ .kind = .object, .size = @sizeOf(InitializeRequest), .alignment = @alignOf(InitializeRequest), .zero = &InitializeRequest.zero, .object = &initialize_request_object };
const auth_method_list_type: shape.Type = .{ .kind = .list, .size = @sizeOf([]const AuthMethod), .alignment = @alignOf([]const AuthMethod), .zero = shape.zero_slice, .item = &auth_method_type };
const initialize_response_object: shape.Object = .{
    .fields = &.{
        .{ .name = "protocolVersion", .offset = @offsetOf(InitializeResponse, "protocol_version"), .type = &shape.uint16, .required = true },
        .{ .name = "agentCapabilities", .offset = @offsetOf(InitializeResponse, "agent_capabilities"), .type = &agent_capabilities_type, .lenient = true },
        .{ .name = "authMethods", .offset = @offsetOf(InitializeResponse, "auth_methods"), .type = &auth_method_list_type, .lenient = true, .skip_bad_items = true },
        .{ .name = "agentInfo", .offset = @offsetOf(InitializeResponse, "agent_info"), .type = &implementation_optional_type, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(InitializeResponse, "meta"), .type = &shape.json, .lenient = true },
    },
};
const initialize_response_type: shape.Type = .{ .kind = .object, .size = @sizeOf(InitializeResponse), .alignment = @alignOf(InitializeResponse), .zero = &InitializeResponse.zero, .object = &initialize_response_object };
const integer_property_schema_object: shape.Object = .{
    .fields = &.{
        .{ .name = "title", .offset = @offsetOf(IntegerPropertySchema, "title"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "description", .offset = @offsetOf(IntegerPropertySchema, "description"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "minimum", .offset = @offsetOf(IntegerPropertySchema, "minimum"), .type = &shape.opt_int64 },
        .{ .name = "maximum", .offset = @offsetOf(IntegerPropertySchema, "maximum"), .type = &shape.opt_int64 },
        .{ .name = "default", .offset = @offsetOf(IntegerPropertySchema, "default"), .type = &shape.opt_int64, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(IntegerPropertySchema, "meta"), .type = &shape.json, .lenient = true },
    },
};
const integer_property_schema_type: shape.Type = .{ .kind = .object, .size = @sizeOf(IntegerPropertySchema), .alignment = @alignOf(IntegerPropertySchema), .zero = &IntegerPropertySchema.zero, .object = &integer_property_schema_object };
const kill_terminal_request_object: shape.Object = .{
    .fields = &.{
        .{ .name = "sessionId", .offset = @offsetOf(KillTerminalRequest, "session_id"), .type = &shape.string, .required = true },
        .{ .name = "terminalId", .offset = @offsetOf(KillTerminalRequest, "terminal_id"), .type = &shape.string, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(KillTerminalRequest, "meta"), .type = &shape.json, .lenient = true },
    },
};
const kill_terminal_request_type: shape.Type = .{ .kind = .object, .size = @sizeOf(KillTerminalRequest), .alignment = @alignOf(KillTerminalRequest), .zero = &KillTerminalRequest.zero, .object = &kill_terminal_request_object };
const kill_terminal_response_object: shape.Object = .{
    .fields = &.{
        .{ .name = "_meta", .offset = @offsetOf(KillTerminalResponse, "meta"), .type = &shape.json, .lenient = true },
    },
};
const kill_terminal_response_type: shape.Type = .{ .kind = .object, .size = @sizeOf(KillTerminalResponse), .alignment = @alignOf(KillTerminalResponse), .zero = &KillTerminalResponse.zero, .object = &kill_terminal_response_object };
const list_sessions_request_object: shape.Object = .{
    .fields = &.{
        .{ .name = "cwd", .offset = @offsetOf(ListSessionsRequest, "cwd"), .type = &shape.opt_string },
        .{ .name = "cursor", .offset = @offsetOf(ListSessionsRequest, "cursor"), .type = &shape.opt_string },
        .{ .name = "_meta", .offset = @offsetOf(ListSessionsRequest, "meta"), .type = &shape.json, .lenient = true },
    },
};
const list_sessions_request_type: shape.Type = .{ .kind = .object, .size = @sizeOf(ListSessionsRequest), .alignment = @alignOf(ListSessionsRequest), .zero = &ListSessionsRequest.zero, .object = &list_sessions_request_object };
const session_info_list_type: shape.Type = .{ .kind = .list, .size = @sizeOf([]const SessionInfo), .alignment = @alignOf([]const SessionInfo), .zero = shape.zero_slice, .item = &session_info_type };
const list_sessions_response_object: shape.Object = .{
    .fields = &.{
        .{ .name = "sessions", .offset = @offsetOf(ListSessionsResponse, "sessions"), .type = &session_info_list_type, .required = true, .lenient = true, .skip_bad_items = true },
        .{ .name = "nextCursor", .offset = @offsetOf(ListSessionsResponse, "next_cursor"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(ListSessionsResponse, "meta"), .type = &shape.json, .lenient = true },
    },
};
const list_sessions_response_type: shape.Type = .{ .kind = .object, .size = @sizeOf(ListSessionsResponse), .alignment = @alignOf(ListSessionsResponse), .zero = &ListSessionsResponse.zero, .object = &list_sessions_response_object };
const mcp_server_list_type: shape.Type = .{ .kind = .list, .size = @sizeOf([]const McpServer), .alignment = @alignOf([]const McpServer), .zero = shape.zero_slice, .item = &mcp_server_type };
const system_prompt_optional_type: shape.Type = .{ .kind = .optional, .size = @sizeOf(?*const SystemPrompt), .alignment = @alignOf(?*const SystemPrompt), .zero = shape.zero_optional, .item = &system_prompt_type };
const load_session_request_object: shape.Object = .{
    .fields = &.{
        .{ .name = "mcpServers", .offset = @offsetOf(LoadSessionRequest, "mcp_servers"), .type = &mcp_server_list_type, .required = true, .null_is_zero = true },
        .{ .name = "cwd", .offset = @offsetOf(LoadSessionRequest, "cwd"), .type = &shape.string, .required = true },
        .{ .name = "additionalDirectories", .offset = @offsetOf(LoadSessionRequest, "additional_directories"), .type = &string_opt_list_type, .null_is_zero = true },
        .{ .name = "sessionId", .offset = @offsetOf(LoadSessionRequest, "session_id"), .type = &shape.string, .required = true },
        .{ .name = "systemPrompt", .offset = @offsetOf(LoadSessionRequest, "system_prompt"), .type = &system_prompt_optional_type },
        .{ .name = "_meta", .offset = @offsetOf(LoadSessionRequest, "meta"), .type = &shape.json, .lenient = true },
    },
};
const load_session_request_type: shape.Type = .{ .kind = .object, .size = @sizeOf(LoadSessionRequest), .alignment = @alignOf(LoadSessionRequest), .zero = &LoadSessionRequest.zero, .object = &load_session_request_object };
const session_mode_state_optional_type: shape.Type = .{ .kind = .optional, .size = @sizeOf(?*const SessionModeState), .alignment = @alignOf(?*const SessionModeState), .zero = shape.zero_optional, .item = &session_mode_state_type };
const session_config_option_opt_list_type: shape.Type = .{ .kind = .opt_list, .size = @sizeOf(?[]const SessionConfigOption), .alignment = @alignOf(?[]const SessionConfigOption), .zero = shape.zero_opt_slice, .item = &session_config_option_type };
const load_session_response_object: shape.Object = .{
    .fields = &.{
        .{ .name = "modes", .offset = @offsetOf(LoadSessionResponse, "modes"), .type = &session_mode_state_optional_type, .lenient = true },
        .{ .name = "configOptions", .offset = @offsetOf(LoadSessionResponse, "config_options"), .type = &session_config_option_opt_list_type, .lenient = true, .skip_bad_items = true },
        .{ .name = "_meta", .offset = @offsetOf(LoadSessionResponse, "meta"), .type = &shape.json, .lenient = true },
    },
};
const load_session_response_type: shape.Type = .{ .kind = .object, .size = @sizeOf(LoadSessionResponse), .alignment = @alignOf(LoadSessionResponse), .zero = &LoadSessionResponse.zero, .object = &load_session_response_object };
const logout_capabilities_object: shape.Object = .{
    .fields = &.{
        .{ .name = "_meta", .offset = @offsetOf(LogoutCapabilities, "meta"), .type = &shape.json, .lenient = true },
    },
};
const logout_capabilities_type: shape.Type = .{ .kind = .object, .size = @sizeOf(LogoutCapabilities), .alignment = @alignOf(LogoutCapabilities), .zero = &LogoutCapabilities.zero, .object = &logout_capabilities_object };
const logout_request_object: shape.Object = .{
    .fields = &.{
        .{ .name = "_meta", .offset = @offsetOf(LogoutRequest, "meta"), .type = &shape.json, .lenient = true },
    },
};
const logout_request_type: shape.Type = .{ .kind = .object, .size = @sizeOf(LogoutRequest), .alignment = @alignOf(LogoutRequest), .zero = &LogoutRequest.zero, .object = &logout_request_object };
const logout_response_object: shape.Object = .{
    .fields = &.{
        .{ .name = "_meta", .offset = @offsetOf(LogoutResponse, "meta"), .type = &shape.json, .lenient = true },
    },
};
const logout_response_type: shape.Type = .{ .kind = .object, .size = @sizeOf(LogoutResponse), .alignment = @alignOf(LogoutResponse), .zero = &LogoutResponse.zero, .object = &logout_response_object };
const mcp_capabilities_object: shape.Object = .{
    .fields = &.{
        .{ .name = "http", .offset = @offsetOf(McpCapabilities, "http"), .type = &shape.boolean, .lenient = true },
        .{ .name = "sse", .offset = @offsetOf(McpCapabilities, "sse"), .type = &shape.boolean, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(McpCapabilities, "meta"), .type = &shape.json, .lenient = true },
    },
};
const mcp_capabilities_type: shape.Type = .{ .kind = .object, .size = @sizeOf(McpCapabilities), .alignment = @alignOf(McpCapabilities), .zero = &McpCapabilities.zero, .object = &mcp_capabilities_object };
const mcp_server_choice: shape.Choice = .{ .discriminator = "type", .variants = &.{
    .{ .tag = "http", .type = &mcp_server_http_type },
    .{ .tag = "sse", .type = &mcp_server_sse_type },
    .{ .type = &mcp_server_stdio_type },
}, .kind_offset = @offsetOf(McpServer, "kind"), .value_offset = @offsetOf(McpServer, "value") };
const mcp_server_type: shape.Type = .{ .kind = .choice, .size = @sizeOf(McpServer), .alignment = @alignOf(McpServer), .zero = &McpServer.zero, .choice = &mcp_server_choice };
const http_header_list_type: shape.Type = .{ .kind = .list, .size = @sizeOf([]const HttpHeader), .alignment = @alignOf([]const HttpHeader), .zero = shape.zero_slice, .item = &http_header_type };
const mcp_server_http_object: shape.Object = .{
    .fields = &.{
        .{ .name = "name", .offset = @offsetOf(McpServerHttp, "name"), .type = &shape.string, .required = true },
        .{ .name = "url", .offset = @offsetOf(McpServerHttp, "url"), .type = &shape.string, .required = true },
        .{ .name = "headers", .offset = @offsetOf(McpServerHttp, "headers"), .type = &http_header_list_type, .required = true, .null_is_zero = true },
        .{ .name = "_meta", .offset = @offsetOf(McpServerHttp, "meta"), .type = &shape.json, .lenient = true },
    },
};
const mcp_server_http_type: shape.Type = .{ .kind = .object, .size = @sizeOf(McpServerHttp), .alignment = @alignOf(McpServerHttp), .zero = &McpServerHttp.zero, .object = &mcp_server_http_object };
const mcp_server_sse_object: shape.Object = .{
    .fields = &.{
        .{ .name = "name", .offset = @offsetOf(McpServerSse, "name"), .type = &shape.string, .required = true },
        .{ .name = "url", .offset = @offsetOf(McpServerSse, "url"), .type = &shape.string, .required = true },
        .{ .name = "headers", .offset = @offsetOf(McpServerSse, "headers"), .type = &http_header_list_type, .required = true, .null_is_zero = true },
        .{ .name = "_meta", .offset = @offsetOf(McpServerSse, "meta"), .type = &shape.json, .lenient = true },
    },
};
const mcp_server_sse_type: shape.Type = .{ .kind = .object, .size = @sizeOf(McpServerSse), .alignment = @alignOf(McpServerSse), .zero = &McpServerSse.zero, .object = &mcp_server_sse_object };
const string_list_type: shape.Type = .{ .kind = .list, .size = @sizeOf([]const []const u8), .alignment = @alignOf([]const []const u8), .zero = shape.zero_slice, .item = &shape.string };
const env_variable_list_type: shape.Type = .{ .kind = .list, .size = @sizeOf([]const EnvVariable), .alignment = @alignOf([]const EnvVariable), .zero = shape.zero_slice, .item = &env_variable_type };
const mcp_server_stdio_object: shape.Object = .{
    .fields = &.{
        .{ .name = "name", .offset = @offsetOf(McpServerStdio, "name"), .type = &shape.string, .required = true },
        .{ .name = "command", .offset = @offsetOf(McpServerStdio, "command"), .type = &shape.string, .required = true },
        .{ .name = "args", .offset = @offsetOf(McpServerStdio, "args"), .type = &string_list_type, .required = true, .null_is_zero = true },
        .{ .name = "env", .offset = @offsetOf(McpServerStdio, "env"), .type = &env_variable_list_type, .required = true, .null_is_zero = true },
        .{ .name = "_meta", .offset = @offsetOf(McpServerStdio, "meta"), .type = &shape.json, .lenient = true },
    },
};
const mcp_server_stdio_type: shape.Type = .{ .kind = .object, .size = @sizeOf(McpServerStdio), .alignment = @alignOf(McpServerStdio), .zero = &McpServerStdio.zero, .object = &mcp_server_stdio_object };
const multi_select_items_choice: shape.Choice = .{ .discriminator = "type", .has_other = true, .variants = &.{
    .{ .tag = "string", .type = &string_multi_select_items_type },
    .{ .type = &titled_multi_select_items_type },
}, .kind_offset = @offsetOf(MultiSelectItems, "kind"), .value_offset = @offsetOf(MultiSelectItems, "value") };
const multi_select_items_type: shape.Type = .{ .kind = .choice, .size = @sizeOf(MultiSelectItems), .alignment = @alignOf(MultiSelectItems), .zero = &MultiSelectItems.zero, .choice = &multi_select_items_choice };
const multi_select_property_schema_object: shape.Object = .{
    .fields = &.{
        .{ .name = "title", .offset = @offsetOf(MultiSelectPropertySchema, "title"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "description", .offset = @offsetOf(MultiSelectPropertySchema, "description"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "minItems", .offset = @offsetOf(MultiSelectPropertySchema, "min_items"), .type = &shape.opt_uint64 },
        .{ .name = "maxItems", .offset = @offsetOf(MultiSelectPropertySchema, "max_items"), .type = &shape.opt_uint64 },
        .{ .name = "items", .offset = @offsetOf(MultiSelectPropertySchema, "items"), .type = &multi_select_items_type, .required = true },
        .{ .name = "default", .offset = @offsetOf(MultiSelectPropertySchema, "default"), .type = &string_opt_list_type, .lenient = true, .skip_bad_items = true },
        .{ .name = "_meta", .offset = @offsetOf(MultiSelectPropertySchema, "meta"), .type = &shape.json, .lenient = true },
    },
};
const multi_select_property_schema_type: shape.Type = .{ .kind = .object, .size = @sizeOf(MultiSelectPropertySchema), .alignment = @alignOf(MultiSelectPropertySchema), .zero = &MultiSelectPropertySchema.zero, .object = &multi_select_property_schema_object };
const new_session_request_object: shape.Object = .{
    .fields = &.{
        .{ .name = "cwd", .offset = @offsetOf(NewSessionRequest, "cwd"), .type = &shape.string, .required = true },
        .{ .name = "additionalDirectories", .offset = @offsetOf(NewSessionRequest, "additional_directories"), .type = &string_opt_list_type, .null_is_zero = true },
        .{ .name = "mcpServers", .offset = @offsetOf(NewSessionRequest, "mcp_servers"), .type = &mcp_server_list_type, .required = true, .null_is_zero = true },
        .{ .name = "systemPrompt", .offset = @offsetOf(NewSessionRequest, "system_prompt"), .type = &system_prompt_optional_type },
        .{ .name = "_meta", .offset = @offsetOf(NewSessionRequest, "meta"), .type = &shape.json, .lenient = true },
    },
};
const new_session_request_type: shape.Type = .{ .kind = .object, .size = @sizeOf(NewSessionRequest), .alignment = @alignOf(NewSessionRequest), .zero = &NewSessionRequest.zero, .object = &new_session_request_object };
const new_session_response_object: shape.Object = .{
    .fields = &.{
        .{ .name = "sessionId", .offset = @offsetOf(NewSessionResponse, "session_id"), .type = &shape.string, .required = true },
        .{ .name = "modes", .offset = @offsetOf(NewSessionResponse, "modes"), .type = &session_mode_state_optional_type, .lenient = true },
        .{ .name = "configOptions", .offset = @offsetOf(NewSessionResponse, "config_options"), .type = &session_config_option_opt_list_type, .lenient = true, .skip_bad_items = true },
        .{ .name = "_meta", .offset = @offsetOf(NewSessionResponse, "meta"), .type = &shape.json, .lenient = true },
    },
};
const new_session_response_type: shape.Type = .{ .kind = .object, .size = @sizeOf(NewSessionResponse), .alignment = @alignOf(NewSessionResponse), .zero = &NewSessionResponse.zero, .object = &new_session_response_object };
const notice_object: shape.Object = .{
    .fields = &.{
        .{ .name = "severity", .offset = @offsetOf(Notice, "severity"), .type = &shape.string, .required = true },
        .{ .name = "title", .offset = @offsetOf(Notice, "title"), .type = &shape.string, .required = true },
        .{ .name = "description", .offset = @offsetOf(Notice, "description"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(Notice, "meta"), .type = &shape.json, .lenient = true },
    },
};
const notice_type: shape.Type = .{ .kind = .object, .size = @sizeOf(Notice), .alignment = @alignOf(Notice), .zero = &Notice.zero, .object = &notice_object };
const notice_capabilities_object: shape.Object = .{
    .fields = &.{},
};
const notice_capabilities_type: shape.Type = .{ .kind = .object, .size = @sizeOf(NoticeCapabilities), .alignment = @alignOf(NoticeCapabilities), .zero = &NoticeCapabilities.zero, .object = &notice_capabilities_object };
const number_property_schema_object: shape.Object = .{
    .fields = &.{
        .{ .name = "title", .offset = @offsetOf(NumberPropertySchema, "title"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "description", .offset = @offsetOf(NumberPropertySchema, "description"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "minimum", .offset = @offsetOf(NumberPropertySchema, "minimum"), .type = &shape.opt_float64 },
        .{ .name = "maximum", .offset = @offsetOf(NumberPropertySchema, "maximum"), .type = &shape.opt_float64 },
        .{ .name = "default", .offset = @offsetOf(NumberPropertySchema, "default"), .type = &shape.opt_float64, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(NumberPropertySchema, "meta"), .type = &shape.json, .lenient = true },
    },
};
const number_property_schema_type: shape.Type = .{ .kind = .object, .size = @sizeOf(NumberPropertySchema), .alignment = @alignOf(NumberPropertySchema), .zero = &NumberPropertySchema.zero, .object = &number_property_schema_object };
const permission_option_object: shape.Object = .{
    .fields = &.{
        .{ .name = "optionId", .offset = @offsetOf(PermissionOption, "option_id"), .type = &shape.string, .required = true },
        .{ .name = "name", .offset = @offsetOf(PermissionOption, "name"), .type = &shape.string, .required = true },
        .{ .name = "kind", .offset = @offsetOf(PermissionOption, "kind"), .type = &permission_option_kind_type, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(PermissionOption, "meta"), .type = &shape.json, .lenient = true },
    },
};
const permission_option_type: shape.Type = .{ .kind = .object, .size = @sizeOf(PermissionOption), .alignment = @alignOf(PermissionOption), .zero = &PermissionOption.zero, .object = &permission_option_object };
const permission_option_kind_names = [_][]const u8{ "allow_once", "allow_always", "reject_once", "reject_always" };
const permission_option_kind_type: shape.Type = .{ .kind = .enumeration, .size = @sizeOf(PermissionOptionKind), .alignment = @alignOf(PermissionOptionKind), .zero = &PermissionOptionKind.zero, .names = &permission_option_kind_names };
const plan_entry_list_type: shape.Type = .{ .kind = .list, .size = @sizeOf([]const PlanEntry), .alignment = @alignOf([]const PlanEntry), .zero = shape.zero_slice, .item = &plan_entry_type };
const plan_object: shape.Object = .{
    .fields = &.{
        .{ .name = "entries", .offset = @offsetOf(Plan, "entries"), .type = &plan_entry_list_type, .required = true, .lenient = true, .skip_bad_items = true },
        .{ .name = "_meta", .offset = @offsetOf(Plan, "meta"), .type = &shape.json, .lenient = true },
    },
};
const plan_type: shape.Type = .{ .kind = .object, .size = @sizeOf(Plan), .alignment = @alignOf(Plan), .zero = &Plan.zero, .object = &plan_object };
const plan_entry_object: shape.Object = .{
    .fields = &.{
        .{ .name = "content", .offset = @offsetOf(PlanEntry, "content"), .type = &shape.string, .required = true },
        .{ .name = "priority", .offset = @offsetOf(PlanEntry, "priority"), .type = &plan_entry_priority_type, .required = true },
        .{ .name = "status", .offset = @offsetOf(PlanEntry, "status"), .type = &plan_entry_status_type, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(PlanEntry, "meta"), .type = &shape.json, .lenient = true },
    },
};
const plan_entry_type: shape.Type = .{ .kind = .object, .size = @sizeOf(PlanEntry), .alignment = @alignOf(PlanEntry), .zero = &PlanEntry.zero, .object = &plan_entry_object };
const plan_entry_priority_names = [_][]const u8{ "high", "medium", "low" };
const plan_entry_priority_type: shape.Type = .{ .kind = .enumeration, .size = @sizeOf(PlanEntryPriority), .alignment = @alignOf(PlanEntryPriority), .zero = &PlanEntryPriority.zero, .names = &plan_entry_priority_names };
const plan_entry_status_names = [_][]const u8{ "pending", "in_progress", "completed" };
const plan_entry_status_type: shape.Type = .{ .kind = .enumeration, .size = @sizeOf(PlanEntryStatus), .alignment = @alignOf(PlanEntryStatus), .zero = &PlanEntryStatus.zero, .names = &plan_entry_status_names };
const prompt_capabilities_object: shape.Object = .{
    .fields = &.{
        .{ .name = "image", .offset = @offsetOf(PromptCapabilities, "image"), .type = &shape.boolean, .lenient = true },
        .{ .name = "audio", .offset = @offsetOf(PromptCapabilities, "audio"), .type = &shape.boolean, .lenient = true },
        .{ .name = "embeddedContext", .offset = @offsetOf(PromptCapabilities, "embedded_context"), .type = &shape.boolean, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(PromptCapabilities, "meta"), .type = &shape.json, .lenient = true },
    },
};
const prompt_capabilities_type: shape.Type = .{ .kind = .object, .size = @sizeOf(PromptCapabilities), .alignment = @alignOf(PromptCapabilities), .zero = &PromptCapabilities.zero, .object = &prompt_capabilities_object };
const content_block_list_type: shape.Type = .{ .kind = .list, .size = @sizeOf([]const ContentBlock), .alignment = @alignOf([]const ContentBlock), .zero = shape.zero_slice, .item = &content_block_type };
const prompt_request_object: shape.Object = .{
    .fields = &.{
        .{ .name = "sessionId", .offset = @offsetOf(PromptRequest, "session_id"), .type = &shape.string, .required = true },
        .{ .name = "prompt", .offset = @offsetOf(PromptRequest, "prompt"), .type = &content_block_list_type, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(PromptRequest, "meta"), .type = &shape.json, .lenient = true },
    },
};
const prompt_request_type: shape.Type = .{ .kind = .object, .size = @sizeOf(PromptRequest), .alignment = @alignOf(PromptRequest), .zero = &PromptRequest.zero, .object = &prompt_request_object };
const prompt_response_object: shape.Object = .{
    .fields = &.{
        .{ .name = "stopReason", .offset = @offsetOf(PromptResponse, "stop_reason"), .type = &stop_reason_type, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(PromptResponse, "meta"), .type = &shape.json, .lenient = true },
    },
};
const prompt_response_type: shape.Type = .{ .kind = .object, .size = @sizeOf(PromptResponse), .alignment = @alignOf(PromptResponse), .zero = &PromptResponse.zero, .object = &prompt_response_object };
const read_text_file_request_object: shape.Object = .{
    .fields = &.{
        .{ .name = "sessionId", .offset = @offsetOf(ReadTextFileRequest, "session_id"), .type = &shape.string, .required = true },
        .{ .name = "path", .offset = @offsetOf(ReadTextFileRequest, "path"), .type = &shape.string, .required = true },
        .{ .name = "line", .offset = @offsetOf(ReadTextFileRequest, "line"), .type = &shape.opt_uint32 },
        .{ .name = "limit", .offset = @offsetOf(ReadTextFileRequest, "limit"), .type = &shape.opt_uint32 },
        .{ .name = "_meta", .offset = @offsetOf(ReadTextFileRequest, "meta"), .type = &shape.json, .lenient = true },
    },
};
const read_text_file_request_type: shape.Type = .{ .kind = .object, .size = @sizeOf(ReadTextFileRequest), .alignment = @alignOf(ReadTextFileRequest), .zero = &ReadTextFileRequest.zero, .object = &read_text_file_request_object };
const read_text_file_response_object: shape.Object = .{
    .fields = &.{
        .{ .name = "content", .offset = @offsetOf(ReadTextFileResponse, "content"), .type = &shape.string, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(ReadTextFileResponse, "meta"), .type = &shape.json, .lenient = true },
    },
};
const read_text_file_response_type: shape.Type = .{ .kind = .object, .size = @sizeOf(ReadTextFileResponse), .alignment = @alignOf(ReadTextFileResponse), .zero = &ReadTextFileResponse.zero, .object = &read_text_file_response_object };
const release_terminal_request_object: shape.Object = .{
    .fields = &.{
        .{ .name = "sessionId", .offset = @offsetOf(ReleaseTerminalRequest, "session_id"), .type = &shape.string, .required = true },
        .{ .name = "terminalId", .offset = @offsetOf(ReleaseTerminalRequest, "terminal_id"), .type = &shape.string, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(ReleaseTerminalRequest, "meta"), .type = &shape.json, .lenient = true },
    },
};
const release_terminal_request_type: shape.Type = .{ .kind = .object, .size = @sizeOf(ReleaseTerminalRequest), .alignment = @alignOf(ReleaseTerminalRequest), .zero = &ReleaseTerminalRequest.zero, .object = &release_terminal_request_object };
const release_terminal_response_object: shape.Object = .{
    .fields = &.{
        .{ .name = "_meta", .offset = @offsetOf(ReleaseTerminalResponse, "meta"), .type = &shape.json, .lenient = true },
    },
};
const release_terminal_response_type: shape.Type = .{ .kind = .object, .size = @sizeOf(ReleaseTerminalResponse), .alignment = @alignOf(ReleaseTerminalResponse), .zero = &ReleaseTerminalResponse.zero, .object = &release_terminal_response_object };
const request_permission_outcome_choice: shape.Choice = .{ .discriminator = "outcome", .variants = &.{
    .{ .tag = "cancelled", .type = &shape.empty },
    .{ .tag = "selected", .type = &selected_permission_outcome_type },
}, .kind_offset = @offsetOf(RequestPermissionOutcome, "kind"), .value_offset = @offsetOf(RequestPermissionOutcome, "value") };
const request_permission_outcome_type: shape.Type = .{ .kind = .choice, .size = @sizeOf(RequestPermissionOutcome), .alignment = @alignOf(RequestPermissionOutcome), .zero = &RequestPermissionOutcome.zero, .choice = &request_permission_outcome_choice };
const permission_option_list_type: shape.Type = .{ .kind = .list, .size = @sizeOf([]const PermissionOption), .alignment = @alignOf([]const PermissionOption), .zero = shape.zero_slice, .item = &permission_option_type };
const request_permission_request_object: shape.Object = .{
    .fields = &.{
        .{ .name = "sessionId", .offset = @offsetOf(RequestPermissionRequest, "session_id"), .type = &shape.string, .required = true },
        .{ .name = "toolCall", .offset = @offsetOf(RequestPermissionRequest, "tool_call"), .type = &tool_call_update_type, .required = true },
        .{ .name = "options", .offset = @offsetOf(RequestPermissionRequest, "options"), .type = &permission_option_list_type, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(RequestPermissionRequest, "meta"), .type = &shape.json, .lenient = true },
    },
};
const request_permission_request_type: shape.Type = .{ .kind = .object, .size = @sizeOf(RequestPermissionRequest), .alignment = @alignOf(RequestPermissionRequest), .zero = &RequestPermissionRequest.zero, .object = &request_permission_request_object };
const request_permission_response_object: shape.Object = .{
    .fields = &.{
        .{ .name = "outcome", .offset = @offsetOf(RequestPermissionResponse, "outcome"), .type = &request_permission_outcome_type, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(RequestPermissionResponse, "meta"), .type = &shape.json, .lenient = true },
    },
};
const request_permission_response_type: shape.Type = .{ .kind = .object, .size = @sizeOf(RequestPermissionResponse), .alignment = @alignOf(RequestPermissionResponse), .zero = &RequestPermissionResponse.zero, .object = &request_permission_response_object };
const resource_link_object: shape.Object = .{
    .fields = &.{
        .{ .name = "annotations", .offset = @offsetOf(ResourceLink, "annotations"), .type = &annotations_optional_type, .lenient = true },
        .{ .name = "description", .offset = @offsetOf(ResourceLink, "description"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "mimeType", .offset = @offsetOf(ResourceLink, "mime_type"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "name", .offset = @offsetOf(ResourceLink, "name"), .type = &shape.string, .required = true },
        .{ .name = "size", .offset = @offsetOf(ResourceLink, "size"), .type = &shape.opt_int64, .lenient = true },
        .{ .name = "title", .offset = @offsetOf(ResourceLink, "title"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "uri", .offset = @offsetOf(ResourceLink, "uri"), .type = &shape.string, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(ResourceLink, "meta"), .type = &shape.json, .lenient = true },
    },
};
const resource_link_type: shape.Type = .{ .kind = .object, .size = @sizeOf(ResourceLink), .alignment = @alignOf(ResourceLink), .zero = &ResourceLink.zero, .object = &resource_link_object };
const mcp_server_opt_list_type: shape.Type = .{ .kind = .opt_list, .size = @sizeOf(?[]const McpServer), .alignment = @alignOf(?[]const McpServer), .zero = shape.zero_opt_slice, .item = &mcp_server_type };
const resume_session_request_object: shape.Object = .{
    .fields = &.{
        .{ .name = "sessionId", .offset = @offsetOf(ResumeSessionRequest, "session_id"), .type = &shape.string, .required = true },
        .{ .name = "cwd", .offset = @offsetOf(ResumeSessionRequest, "cwd"), .type = &shape.string, .required = true },
        .{ .name = "additionalDirectories", .offset = @offsetOf(ResumeSessionRequest, "additional_directories"), .type = &string_opt_list_type, .null_is_zero = true },
        .{ .name = "mcpServers", .offset = @offsetOf(ResumeSessionRequest, "mcp_servers"), .type = &mcp_server_opt_list_type, .null_is_zero = true },
        .{ .name = "systemPrompt", .offset = @offsetOf(ResumeSessionRequest, "system_prompt"), .type = &system_prompt_optional_type },
        .{ .name = "_meta", .offset = @offsetOf(ResumeSessionRequest, "meta"), .type = &shape.json, .lenient = true },
    },
};
const resume_session_request_type: shape.Type = .{ .kind = .object, .size = @sizeOf(ResumeSessionRequest), .alignment = @alignOf(ResumeSessionRequest), .zero = &ResumeSessionRequest.zero, .object = &resume_session_request_object };
const resume_session_response_object: shape.Object = .{
    .fields = &.{
        .{ .name = "modes", .offset = @offsetOf(ResumeSessionResponse, "modes"), .type = &session_mode_state_optional_type, .lenient = true },
        .{ .name = "configOptions", .offset = @offsetOf(ResumeSessionResponse, "config_options"), .type = &session_config_option_opt_list_type, .lenient = true, .skip_bad_items = true },
        .{ .name = "_meta", .offset = @offsetOf(ResumeSessionResponse, "meta"), .type = &shape.json, .lenient = true },
    },
};
const resume_session_response_type: shape.Type = .{ .kind = .object, .size = @sizeOf(ResumeSessionResponse), .alignment = @alignOf(ResumeSessionResponse), .zero = &ResumeSessionResponse.zero, .object = &resume_session_response_object };
const role_names = [_][]const u8{ "assistant", "user" };
const role_type: shape.Type = .{ .kind = .enumeration, .size = @sizeOf(Role), .alignment = @alignOf(Role), .zero = &Role.zero, .names = &role_names };
const selected_permission_outcome_object: shape.Object = .{
    .fields = &.{
        .{ .name = "optionId", .offset = @offsetOf(SelectedPermissionOutcome, "option_id"), .type = &shape.string, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(SelectedPermissionOutcome, "meta"), .type = &shape.json, .lenient = true },
    },
};
const selected_permission_outcome_type: shape.Type = .{ .kind = .object, .size = @sizeOf(SelectedPermissionOutcome), .alignment = @alignOf(SelectedPermissionOutcome), .zero = &SelectedPermissionOutcome.zero, .object = &selected_permission_outcome_object };
const session_additional_directories_capabilities_object: shape.Object = .{
    .fields = &.{
        .{ .name = "_meta", .offset = @offsetOf(SessionAdditionalDirectoriesCapabilities, "meta"), .type = &shape.json, .lenient = true },
    },
};
const session_additional_directories_capabilities_type: shape.Type = .{ .kind = .object, .size = @sizeOf(SessionAdditionalDirectoriesCapabilities), .alignment = @alignOf(SessionAdditionalDirectoriesCapabilities), .zero = &SessionAdditionalDirectoriesCapabilities.zero, .object = &session_additional_directories_capabilities_object };
const session_list_capabilities_optional_type: shape.Type = .{ .kind = .optional, .size = @sizeOf(?*const SessionListCapabilities), .alignment = @alignOf(?*const SessionListCapabilities), .zero = shape.zero_optional, .item = &session_list_capabilities_type };
const session_delete_capabilities_optional_type: shape.Type = .{ .kind = .optional, .size = @sizeOf(?*const SessionDeleteCapabilities), .alignment = @alignOf(?*const SessionDeleteCapabilities), .zero = shape.zero_optional, .item = &session_delete_capabilities_type };
const session_additional_directories_capabilities_optional_type: shape.Type = .{ .kind = .optional, .size = @sizeOf(?*const SessionAdditionalDirectoriesCapabilities), .alignment = @alignOf(?*const SessionAdditionalDirectoriesCapabilities), .zero = shape.zero_optional, .item = &session_additional_directories_capabilities_type };
const session_system_prompt_capabilities_optional_type: shape.Type = .{ .kind = .optional, .size = @sizeOf(?*const SessionSystemPromptCapabilities), .alignment = @alignOf(?*const SessionSystemPromptCapabilities), .zero = shape.zero_optional, .item = &session_system_prompt_capabilities_type };
const session_resume_capabilities_optional_type: shape.Type = .{ .kind = .optional, .size = @sizeOf(?*const SessionResumeCapabilities), .alignment = @alignOf(?*const SessionResumeCapabilities), .zero = shape.zero_optional, .item = &session_resume_capabilities_type };
const session_close_capabilities_optional_type: shape.Type = .{ .kind = .optional, .size = @sizeOf(?*const SessionCloseCapabilities), .alignment = @alignOf(?*const SessionCloseCapabilities), .zero = shape.zero_optional, .item = &session_close_capabilities_type };
const session_capabilities_object: shape.Object = .{
    .fields = &.{
        .{ .name = "list", .offset = @offsetOf(SessionCapabilities, "list"), .type = &session_list_capabilities_optional_type, .lenient = true },
        .{ .name = "delete", .offset = @offsetOf(SessionCapabilities, "delete"), .type = &session_delete_capabilities_optional_type, .lenient = true },
        .{ .name = "additionalDirectories", .offset = @offsetOf(SessionCapabilities, "additional_directories"), .type = &session_additional_directories_capabilities_optional_type, .lenient = true },
        .{ .name = "systemPrompt", .offset = @offsetOf(SessionCapabilities, "system_prompt"), .type = &session_system_prompt_capabilities_optional_type, .lenient = true },
        .{ .name = "resume", .offset = @offsetOf(SessionCapabilities, "resume"), .type = &session_resume_capabilities_optional_type, .lenient = true },
        .{ .name = "close", .offset = @offsetOf(SessionCapabilities, "close"), .type = &session_close_capabilities_optional_type, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(SessionCapabilities, "meta"), .type = &shape.json, .lenient = true },
    },
};
const session_capabilities_type: shape.Type = .{ .kind = .object, .size = @sizeOf(SessionCapabilities), .alignment = @alignOf(SessionCapabilities), .zero = &SessionCapabilities.zero, .object = &session_capabilities_object };
const session_close_capabilities_object: shape.Object = .{
    .fields = &.{
        .{ .name = "_meta", .offset = @offsetOf(SessionCloseCapabilities, "meta"), .type = &shape.json, .lenient = true },
    },
};
const session_close_capabilities_type: shape.Type = .{ .kind = .object, .size = @sizeOf(SessionCloseCapabilities), .alignment = @alignOf(SessionCloseCapabilities), .zero = &SessionCloseCapabilities.zero, .object = &session_close_capabilities_object };
const session_config_boolean_object: shape.Object = .{
    .fields = &.{
        .{ .name = "currentValue", .offset = @offsetOf(SessionConfigBoolean, "current_value"), .type = &shape.boolean, .required = true },
    },
};
const session_config_boolean_type: shape.Type = .{ .kind = .object, .size = @sizeOf(SessionConfigBoolean), .alignment = @alignOf(SessionConfigBoolean), .zero = &SessionConfigBoolean.zero, .object = &session_config_boolean_object };
const session_config_option_object: shape.Object = .{
    .fields = &.{
        .{ .name = "id", .offset = @offsetOf(SessionConfigOption, "id"), .type = &shape.string, .required = true },
        .{ .name = "name", .offset = @offsetOf(SessionConfigOption, "name"), .type = &shape.string, .required = true },
        .{ .name = "description", .offset = @offsetOf(SessionConfigOption, "description"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "category", .offset = @offsetOf(SessionConfigOption, "category"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(SessionConfigOption, "meta"), .type = &shape.json, .lenient = true },
    },
    .flatten = .{ .offset = @offsetOf(SessionConfigOption, "variant"), .choice = &session_config_option_variant_choice },
};
const session_config_option_type: shape.Type = .{ .kind = .object, .size = @sizeOf(SessionConfigOption), .alignment = @alignOf(SessionConfigOption), .zero = &SessionConfigOption.zero, .object = &session_config_option_object };
const session_config_option_variant_choice: shape.Choice = .{ .discriminator = "type", .variants = &.{
    .{ .tag = "select", .type = &session_config_select_type },
    .{ .tag = "boolean", .type = &session_config_boolean_type },
}, .kind_offset = @offsetOf(SessionConfigOption.Variant, "kind"), .value_offset = @offsetOf(SessionConfigOption.Variant, "value") };
const session_config_option_variant_type: shape.Type = .{ .kind = .choice, .size = @sizeOf(SessionConfigOption.Variant), .alignment = @alignOf(SessionConfigOption.Variant), .zero = &SessionConfigOption.Variant.zero, .choice = &session_config_option_variant_choice };
const boolean_config_option_capabilities_optional_type: shape.Type = .{ .kind = .optional, .size = @sizeOf(?*const BooleanConfigOptionCapabilities), .alignment = @alignOf(?*const BooleanConfigOptionCapabilities), .zero = shape.zero_optional, .item = &boolean_config_option_capabilities_type };
const session_config_options_capabilities_object: shape.Object = .{
    .fields = &.{
        .{ .name = "boolean", .offset = @offsetOf(SessionConfigOptionsCapabilities, "boolean"), .type = &boolean_config_option_capabilities_optional_type, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(SessionConfigOptionsCapabilities, "meta"), .type = &shape.json, .lenient = true },
    },
};
const session_config_options_capabilities_type: shape.Type = .{ .kind = .object, .size = @sizeOf(SessionConfigOptionsCapabilities), .alignment = @alignOf(SessionConfigOptionsCapabilities), .zero = &SessionConfigOptionsCapabilities.zero, .object = &session_config_options_capabilities_object };
const session_config_select_object: shape.Object = .{
    .fields = &.{
        .{ .name = "currentValue", .offset = @offsetOf(SessionConfigSelect, "current_value"), .type = &shape.string, .required = true },
        .{ .name = "options", .offset = @offsetOf(SessionConfigSelect, "options"), .type = &session_config_select_options_type, .required = true },
    },
};
const session_config_select_type: shape.Type = .{ .kind = .object, .size = @sizeOf(SessionConfigSelect), .alignment = @alignOf(SessionConfigSelect), .zero = &SessionConfigSelect.zero, .object = &session_config_select_object };
const session_config_select_option_list_type: shape.Type = .{ .kind = .list, .size = @sizeOf([]const SessionConfigSelectOption), .alignment = @alignOf([]const SessionConfigSelectOption), .zero = shape.zero_slice, .item = &session_config_select_option_type };
const session_config_select_group_object: shape.Object = .{
    .fields = &.{
        .{ .name = "group", .offset = @offsetOf(SessionConfigSelectGroup, "group"), .type = &shape.string, .required = true },
        .{ .name = "name", .offset = @offsetOf(SessionConfigSelectGroup, "name"), .type = &shape.string, .required = true },
        .{ .name = "options", .offset = @offsetOf(SessionConfigSelectGroup, "options"), .type = &session_config_select_option_list_type, .required = true, .lenient = true, .skip_bad_items = true },
        .{ .name = "_meta", .offset = @offsetOf(SessionConfigSelectGroup, "meta"), .type = &shape.json, .lenient = true },
    },
};
const session_config_select_group_type: shape.Type = .{ .kind = .object, .size = @sizeOf(SessionConfigSelectGroup), .alignment = @alignOf(SessionConfigSelectGroup), .zero = &SessionConfigSelectGroup.zero, .object = &session_config_select_group_object };
const session_config_select_option_object: shape.Object = .{
    .fields = &.{
        .{ .name = "value", .offset = @offsetOf(SessionConfigSelectOption, "value"), .type = &shape.string, .required = true },
        .{ .name = "name", .offset = @offsetOf(SessionConfigSelectOption, "name"), .type = &shape.string, .required = true },
        .{ .name = "description", .offset = @offsetOf(SessionConfigSelectOption, "description"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(SessionConfigSelectOption, "meta"), .type = &shape.json, .lenient = true },
    },
};
const session_config_select_option_type: shape.Type = .{ .kind = .object, .size = @sizeOf(SessionConfigSelectOption), .alignment = @alignOf(SessionConfigSelectOption), .zero = &SessionConfigSelectOption.zero, .object = &session_config_select_option_object };
const session_config_select_group_list_type: shape.Type = .{ .kind = .list, .size = @sizeOf([]const SessionConfigSelectGroup), .alignment = @alignOf([]const SessionConfigSelectGroup), .zero = shape.zero_slice, .item = &session_config_select_group_type };
const session_config_select_options_choice: shape.Choice = .{ .variants = &.{
    .{ .type = &session_config_select_option_list_type },
    .{ .type = &session_config_select_group_list_type },
}, .kind_offset = @offsetOf(SessionConfigSelectOptions, "kind"), .value_offset = @offsetOf(SessionConfigSelectOptions, "value") };
const session_config_select_options_type: shape.Type = .{ .kind = .choice, .size = @sizeOf(SessionConfigSelectOptions), .alignment = @alignOf(SessionConfigSelectOptions), .zero = &SessionConfigSelectOptions.zero, .choice = &session_config_select_options_choice };
const session_delete_capabilities_object: shape.Object = .{
    .fields = &.{
        .{ .name = "_meta", .offset = @offsetOf(SessionDeleteCapabilities, "meta"), .type = &shape.json, .lenient = true },
    },
};
const session_delete_capabilities_type: shape.Type = .{ .kind = .object, .size = @sizeOf(SessionDeleteCapabilities), .alignment = @alignOf(SessionDeleteCapabilities), .zero = &SessionDeleteCapabilities.zero, .object = &session_delete_capabilities_object };
const session_info_object: shape.Object = .{
    .fields = &.{
        .{ .name = "sessionId", .offset = @offsetOf(SessionInfo, "session_id"), .type = &shape.string, .required = true },
        .{ .name = "cwd", .offset = @offsetOf(SessionInfo, "cwd"), .type = &shape.string, .required = true },
        .{ .name = "additionalDirectories", .offset = @offsetOf(SessionInfo, "additional_directories"), .type = &string_opt_list_type, .lenient = true, .skip_bad_items = true },
        .{ .name = "title", .offset = @offsetOf(SessionInfo, "title"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "updatedAt", .offset = @offsetOf(SessionInfo, "updated_at"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(SessionInfo, "meta"), .type = &shape.json, .lenient = true },
    },
};
const session_info_type: shape.Type = .{ .kind = .object, .size = @sizeOf(SessionInfo), .alignment = @alignOf(SessionInfo), .zero = &SessionInfo.zero, .object = &session_info_object };
const session_info_update_object: shape.Object = .{
    .fields = &.{
        .{ .name = "title", .offset = @offsetOf(SessionInfoUpdate, "title"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "updatedAt", .offset = @offsetOf(SessionInfoUpdate, "updated_at"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(SessionInfoUpdate, "meta"), .type = &shape.json, .lenient = true },
    },
};
const session_info_update_type: shape.Type = .{ .kind = .object, .size = @sizeOf(SessionInfoUpdate), .alignment = @alignOf(SessionInfoUpdate), .zero = &SessionInfoUpdate.zero, .object = &session_info_update_object };
const session_list_capabilities_object: shape.Object = .{
    .fields = &.{
        .{ .name = "_meta", .offset = @offsetOf(SessionListCapabilities, "meta"), .type = &shape.json, .lenient = true },
    },
};
const session_list_capabilities_type: shape.Type = .{ .kind = .object, .size = @sizeOf(SessionListCapabilities), .alignment = @alignOf(SessionListCapabilities), .zero = &SessionListCapabilities.zero, .object = &session_list_capabilities_object };
const session_mode_object: shape.Object = .{
    .fields = &.{
        .{ .name = "id", .offset = @offsetOf(SessionMode, "id"), .type = &shape.string, .required = true },
        .{ .name = "name", .offset = @offsetOf(SessionMode, "name"), .type = &shape.string, .required = true },
        .{ .name = "description", .offset = @offsetOf(SessionMode, "description"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(SessionMode, "meta"), .type = &shape.json, .lenient = true },
    },
};
const session_mode_type: shape.Type = .{ .kind = .object, .size = @sizeOf(SessionMode), .alignment = @alignOf(SessionMode), .zero = &SessionMode.zero, .object = &session_mode_object };
const session_mode_list_type: shape.Type = .{ .kind = .list, .size = @sizeOf([]const SessionMode), .alignment = @alignOf([]const SessionMode), .zero = shape.zero_slice, .item = &session_mode_type };
const session_mode_state_object: shape.Object = .{
    .fields = &.{
        .{ .name = "currentModeId", .offset = @offsetOf(SessionModeState, "current_mode_id"), .type = &shape.string, .required = true },
        .{ .name = "availableModes", .offset = @offsetOf(SessionModeState, "available_modes"), .type = &session_mode_list_type, .required = true, .lenient = true, .skip_bad_items = true },
        .{ .name = "_meta", .offset = @offsetOf(SessionModeState, "meta"), .type = &shape.json, .lenient = true },
    },
};
const session_mode_state_type: shape.Type = .{ .kind = .object, .size = @sizeOf(SessionModeState), .alignment = @alignOf(SessionModeState), .zero = &SessionModeState.zero, .object = &session_mode_state_object };
const session_notification_object: shape.Object = .{
    .fields = &.{
        .{ .name = "sessionId", .offset = @offsetOf(SessionNotification, "session_id"), .type = &shape.string, .required = true },
        .{ .name = "update", .offset = @offsetOf(SessionNotification, "update"), .type = &session_update_type, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(SessionNotification, "meta"), .type = &shape.json, .lenient = true },
    },
};
const session_notification_type: shape.Type = .{ .kind = .object, .size = @sizeOf(SessionNotification), .alignment = @alignOf(SessionNotification), .zero = &SessionNotification.zero, .object = &session_notification_object };
const session_resume_capabilities_object: shape.Object = .{
    .fields = &.{
        .{ .name = "_meta", .offset = @offsetOf(SessionResumeCapabilities, "meta"), .type = &shape.json, .lenient = true },
    },
};
const session_resume_capabilities_type: shape.Type = .{ .kind = .object, .size = @sizeOf(SessionResumeCapabilities), .alignment = @alignOf(SessionResumeCapabilities), .zero = &SessionResumeCapabilities.zero, .object = &session_resume_capabilities_object };
const session_system_prompt_mode_capabilities_optional_type: shape.Type = .{ .kind = .optional, .size = @sizeOf(?*const SessionSystemPromptModeCapabilities), .alignment = @alignOf(?*const SessionSystemPromptModeCapabilities), .zero = shape.zero_optional, .item = &session_system_prompt_mode_capabilities_type };
const session_system_prompt_capabilities_object: shape.Object = .{
    .fields = &.{
        .{ .name = "mode", .offset = @offsetOf(SessionSystemPromptCapabilities, "mode"), .type = &session_system_prompt_mode_capabilities_optional_type, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(SessionSystemPromptCapabilities, "meta"), .type = &shape.json, .lenient = true },
    },
};
const session_system_prompt_capabilities_type: shape.Type = .{ .kind = .object, .size = @sizeOf(SessionSystemPromptCapabilities), .alignment = @alignOf(SessionSystemPromptCapabilities), .zero = &SessionSystemPromptCapabilities.zero, .object = &session_system_prompt_capabilities_object };
const session_system_prompt_override_capabilities_optional_type: shape.Type = .{ .kind = .optional, .size = @sizeOf(?*const SessionSystemPromptOverrideCapabilities), .alignment = @alignOf(?*const SessionSystemPromptOverrideCapabilities), .zero = shape.zero_optional, .item = &session_system_prompt_override_capabilities_type };
const session_system_prompt_mode_capabilities_object: shape.Object = .{
    .fields = &.{
        .{ .name = "override", .offset = @offsetOf(SessionSystemPromptModeCapabilities, "override"), .type = &session_system_prompt_override_capabilities_optional_type, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(SessionSystemPromptModeCapabilities, "meta"), .type = &shape.json, .lenient = true },
    },
};
const session_system_prompt_mode_capabilities_type: shape.Type = .{ .kind = .object, .size = @sizeOf(SessionSystemPromptModeCapabilities), .alignment = @alignOf(SessionSystemPromptModeCapabilities), .zero = &SessionSystemPromptModeCapabilities.zero, .object = &session_system_prompt_mode_capabilities_object };
const session_system_prompt_override_capabilities_object: shape.Object = .{
    .fields = &.{
        .{ .name = "_meta", .offset = @offsetOf(SessionSystemPromptOverrideCapabilities, "meta"), .type = &shape.json, .lenient = true },
    },
};
const session_system_prompt_override_capabilities_type: shape.Type = .{ .kind = .object, .size = @sizeOf(SessionSystemPromptOverrideCapabilities), .alignment = @alignOf(SessionSystemPromptOverrideCapabilities), .zero = &SessionSystemPromptOverrideCapabilities.zero, .object = &session_system_prompt_override_capabilities_object };
const session_update_choice: shape.Choice = .{ .discriminator = "sessionUpdate", .variants = &.{
    .{ .tag = "user_message_chunk", .type = &content_chunk_type },
    .{ .tag = "agent_message_chunk", .type = &content_chunk_type },
    .{ .tag = "agent_thought_chunk", .type = &content_chunk_type },
    .{ .tag = "tool_call", .type = &tool_call_type },
    .{ .tag = "tool_call_update", .type = &tool_call_update_type },
    .{ .tag = "plan", .type = &plan_type },
    .{ .tag = "available_commands_update", .type = &available_commands_update_type },
    .{ .tag = "current_mode_update", .type = &current_mode_update_type },
    .{ .tag = "config_option_update", .type = &config_option_update_type },
    .{ .tag = "session_info_update", .type = &session_info_update_type },
    .{ .tag = "usage_update", .type = &usage_update_type },
    .{ .tag = "notice", .type = &notice_type },
    .{ .tag = "compaction_update", .type = &compaction_update_type },
    .{ .tag = "compaction_summary_chunk", .type = &compaction_summary_chunk_type },
}, .kind_offset = @offsetOf(SessionUpdate, "kind"), .value_offset = @offsetOf(SessionUpdate, "value") };
const session_update_type: shape.Type = .{ .kind = .choice, .size = @sizeOf(SessionUpdate), .alignment = @alignOf(SessionUpdate), .zero = &SessionUpdate.zero, .choice = &session_update_choice };
const set_session_config_option_request_object: shape.Object = .{
    .fields = &.{
        .{ .name = "sessionId", .offset = @offsetOf(SetSessionConfigOptionRequest, "session_id"), .type = &shape.string, .required = true },
        .{ .name = "configId", .offset = @offsetOf(SetSessionConfigOptionRequest, "config_id"), .type = &shape.string, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(SetSessionConfigOptionRequest, "meta"), .type = &shape.json, .lenient = true },
    },
    .flatten = .{ .offset = @offsetOf(SetSessionConfigOptionRequest, "variant"), .choice = &set_session_config_option_request_variant_choice },
};
const set_session_config_option_request_type: shape.Type = .{ .kind = .object, .size = @sizeOf(SetSessionConfigOptionRequest), .alignment = @alignOf(SetSessionConfigOptionRequest), .zero = &SetSessionConfigOptionRequest.zero, .object = &set_session_config_option_request_object };
const set_session_config_option_request_variant_choice: shape.Choice = .{ .discriminator = "type", .variants = &.{
    .{ .tag = "boolean", .type = &set_session_config_option_request_boolean_type },
    .{ .type = &set_session_config_option_request_value_id_type },
}, .kind_offset = @offsetOf(SetSessionConfigOptionRequest.Variant, "kind"), .value_offset = @offsetOf(SetSessionConfigOptionRequest.Variant, "value") };
const set_session_config_option_request_variant_type: shape.Type = .{ .kind = .choice, .size = @sizeOf(SetSessionConfigOptionRequest.Variant), .alignment = @alignOf(SetSessionConfigOptionRequest.Variant), .zero = &SetSessionConfigOptionRequest.Variant.zero, .choice = &set_session_config_option_request_variant_choice };
const set_session_config_option_request_boolean_object: shape.Object = .{
    .fields = &.{
        .{ .name = "value", .offset = @offsetOf(SetSessionConfigOptionRequest.Boolean, "value"), .type = &shape.boolean, .required = true },
    },
};
const set_session_config_option_request_boolean_type: shape.Type = .{ .kind = .object, .size = @sizeOf(SetSessionConfigOptionRequest.Boolean), .alignment = @alignOf(SetSessionConfigOptionRequest.Boolean), .zero = &SetSessionConfigOptionRequest.Boolean.zero, .object = &set_session_config_option_request_boolean_object };
const set_session_config_option_request_value_id_object: shape.Object = .{
    .fields = &.{
        .{ .name = "value", .offset = @offsetOf(SetSessionConfigOptionRequest.ValueId, "value"), .type = &shape.string, .required = true },
    },
};
const set_session_config_option_request_value_id_type: shape.Type = .{ .kind = .object, .size = @sizeOf(SetSessionConfigOptionRequest.ValueId), .alignment = @alignOf(SetSessionConfigOptionRequest.ValueId), .zero = &SetSessionConfigOptionRequest.ValueId.zero, .object = &set_session_config_option_request_value_id_object };
const set_session_config_option_response_object: shape.Object = .{
    .fields = &.{
        .{ .name = "configOptions", .offset = @offsetOf(SetSessionConfigOptionResponse, "config_options"), .type = &session_config_option_list_type, .required = true, .lenient = true, .skip_bad_items = true },
        .{ .name = "_meta", .offset = @offsetOf(SetSessionConfigOptionResponse, "meta"), .type = &shape.json, .lenient = true },
    },
};
const set_session_config_option_response_type: shape.Type = .{ .kind = .object, .size = @sizeOf(SetSessionConfigOptionResponse), .alignment = @alignOf(SetSessionConfigOptionResponse), .zero = &SetSessionConfigOptionResponse.zero, .object = &set_session_config_option_response_object };
const set_session_mode_request_object: shape.Object = .{
    .fields = &.{
        .{ .name = "sessionId", .offset = @offsetOf(SetSessionModeRequest, "session_id"), .type = &shape.string, .required = true },
        .{ .name = "modeId", .offset = @offsetOf(SetSessionModeRequest, "mode_id"), .type = &shape.string, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(SetSessionModeRequest, "meta"), .type = &shape.json, .lenient = true },
    },
};
const set_session_mode_request_type: shape.Type = .{ .kind = .object, .size = @sizeOf(SetSessionModeRequest), .alignment = @alignOf(SetSessionModeRequest), .zero = &SetSessionModeRequest.zero, .object = &set_session_mode_request_object };
const set_session_mode_response_object: shape.Object = .{
    .fields = &.{
        .{ .name = "_meta", .offset = @offsetOf(SetSessionModeResponse, "meta"), .type = &shape.json, .lenient = true },
    },
};
const set_session_mode_response_type: shape.Type = .{ .kind = .object, .size = @sizeOf(SetSessionModeResponse), .alignment = @alignOf(SetSessionModeResponse), .zero = &SetSessionModeResponse.zero, .object = &set_session_mode_response_object };
const stop_reason_names = [_][]const u8{ "end_turn", "max_tokens", "max_turn_requests", "refusal", "cancelled" };
const stop_reason_type: shape.Type = .{ .kind = .enumeration, .size = @sizeOf(StopReason), .alignment = @alignOf(StopReason), .zero = &StopReason.zero, .names = &stop_reason_names };
const string_format_names = [_][]const u8{ "email", "uri", "date", "date-time" };
const string_format_type: shape.Type = .{ .kind = .enumeration, .size = @sizeOf(StringFormat), .alignment = @alignOf(StringFormat), .zero = &StringFormat.zero, .names = &string_format_names };
const string_multi_select_items_object: shape.Object = .{
    .fields = &.{
        .{ .name = "enum", .offset = @offsetOf(StringMultiSelectItems, "enum"), .type = &string_list_type, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(StringMultiSelectItems, "meta"), .type = &shape.json, .lenient = true },
    },
};
const string_multi_select_items_type: shape.Type = .{ .kind = .object, .size = @sizeOf(StringMultiSelectItems), .alignment = @alignOf(StringMultiSelectItems), .zero = &StringMultiSelectItems.zero, .object = &string_multi_select_items_object };
const string_format_opt_type: shape.Type = .{ .kind = .opt_enumeration, .size = @sizeOf(?StringFormat), .alignment = @alignOf(?StringFormat), .zero = shape.zero_opt_enumeration, .names = &string_format_names };
const enum_option_opt_list_type: shape.Type = .{ .kind = .opt_list, .size = @sizeOf(?[]const EnumOption), .alignment = @alignOf(?[]const EnumOption), .zero = shape.zero_opt_slice, .item = &enum_option_type };
const string_property_schema_object: shape.Object = .{
    .fields = &.{
        .{ .name = "title", .offset = @offsetOf(StringPropertySchema, "title"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "description", .offset = @offsetOf(StringPropertySchema, "description"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "minLength", .offset = @offsetOf(StringPropertySchema, "min_length"), .type = &shape.opt_uint32 },
        .{ .name = "maxLength", .offset = @offsetOf(StringPropertySchema, "max_length"), .type = &shape.opt_uint32 },
        .{ .name = "pattern", .offset = @offsetOf(StringPropertySchema, "pattern"), .type = &shape.opt_string },
        .{ .name = "format", .offset = @offsetOf(StringPropertySchema, "format"), .type = &string_format_opt_type },
        .{ .name = "default", .offset = @offsetOf(StringPropertySchema, "default"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "enum", .offset = @offsetOf(StringPropertySchema, "enum"), .type = &string_opt_list_type },
        .{ .name = "oneOf", .offset = @offsetOf(StringPropertySchema, "one_of"), .type = &enum_option_opt_list_type },
        .{ .name = "_meta", .offset = @offsetOf(StringPropertySchema, "meta"), .type = &shape.json, .lenient = true },
    },
};
const string_property_schema_type: shape.Type = .{ .kind = .object, .size = @sizeOf(StringPropertySchema), .alignment = @alignOf(StringPropertySchema), .zero = &StringPropertySchema.zero, .object = &string_property_schema_object };
const system_prompt_object: shape.Object = .{
    .fields = &.{
        .{ .name = "mode", .offset = @offsetOf(SystemPrompt, "mode"), .type = &shape.string, .required = true },
        .{ .name = "content", .offset = @offsetOf(SystemPrompt, "content"), .type = &content_block_list_type, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(SystemPrompt, "meta"), .type = &shape.json, .lenient = true },
    },
};
const system_prompt_type: shape.Type = .{ .kind = .object, .size = @sizeOf(SystemPrompt), .alignment = @alignOf(SystemPrompt), .zero = &SystemPrompt.zero, .object = &system_prompt_object };
const terminal_object: shape.Object = .{
    .fields = &.{
        .{ .name = "terminalId", .offset = @offsetOf(Terminal, "terminal_id"), .type = &shape.string, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(Terminal, "meta"), .type = &shape.json, .lenient = true },
    },
};
const terminal_type: shape.Type = .{ .kind = .object, .size = @sizeOf(Terminal), .alignment = @alignOf(Terminal), .zero = &Terminal.zero, .object = &terminal_object };
const terminal_exit_status_object: shape.Object = .{
    .fields = &.{
        .{ .name = "exitCode", .offset = @offsetOf(TerminalExitStatus, "exit_code"), .type = &shape.opt_uint32, .lenient = true },
        .{ .name = "signal", .offset = @offsetOf(TerminalExitStatus, "signal"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(TerminalExitStatus, "meta"), .type = &shape.json, .lenient = true },
    },
};
const terminal_exit_status_type: shape.Type = .{ .kind = .object, .size = @sizeOf(TerminalExitStatus), .alignment = @alignOf(TerminalExitStatus), .zero = &TerminalExitStatus.zero, .object = &terminal_exit_status_object };
const terminal_output_request_object: shape.Object = .{
    .fields = &.{
        .{ .name = "sessionId", .offset = @offsetOf(TerminalOutputRequest, "session_id"), .type = &shape.string, .required = true },
        .{ .name = "terminalId", .offset = @offsetOf(TerminalOutputRequest, "terminal_id"), .type = &shape.string, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(TerminalOutputRequest, "meta"), .type = &shape.json, .lenient = true },
    },
};
const terminal_output_request_type: shape.Type = .{ .kind = .object, .size = @sizeOf(TerminalOutputRequest), .alignment = @alignOf(TerminalOutputRequest), .zero = &TerminalOutputRequest.zero, .object = &terminal_output_request_object };
const terminal_exit_status_optional_type: shape.Type = .{ .kind = .optional, .size = @sizeOf(?*const TerminalExitStatus), .alignment = @alignOf(?*const TerminalExitStatus), .zero = shape.zero_optional, .item = &terminal_exit_status_type };
const terminal_output_response_object: shape.Object = .{
    .fields = &.{
        .{ .name = "output", .offset = @offsetOf(TerminalOutputResponse, "output"), .type = &shape.string, .required = true },
        .{ .name = "truncated", .offset = @offsetOf(TerminalOutputResponse, "truncated"), .type = &shape.boolean, .required = true },
        .{ .name = "exitStatus", .offset = @offsetOf(TerminalOutputResponse, "exit_status"), .type = &terminal_exit_status_optional_type, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(TerminalOutputResponse, "meta"), .type = &shape.json, .lenient = true },
    },
};
const terminal_output_response_type: shape.Type = .{ .kind = .object, .size = @sizeOf(TerminalOutputResponse), .alignment = @alignOf(TerminalOutputResponse), .zero = &TerminalOutputResponse.zero, .object = &terminal_output_response_object };
const text_content_object: shape.Object = .{
    .fields = &.{
        .{ .name = "annotations", .offset = @offsetOf(TextContent, "annotations"), .type = &annotations_optional_type, .lenient = true },
        .{ .name = "text", .offset = @offsetOf(TextContent, "text"), .type = &shape.string, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(TextContent, "meta"), .type = &shape.json, .lenient = true },
    },
};
const text_content_type: shape.Type = .{ .kind = .object, .size = @sizeOf(TextContent), .alignment = @alignOf(TextContent), .zero = &TextContent.zero, .object = &text_content_object };
const text_resource_contents_object: shape.Object = .{
    .fields = &.{
        .{ .name = "mimeType", .offset = @offsetOf(TextResourceContents, "mime_type"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "text", .offset = @offsetOf(TextResourceContents, "text"), .type = &shape.string, .required = true },
        .{ .name = "uri", .offset = @offsetOf(TextResourceContents, "uri"), .type = &shape.string, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(TextResourceContents, "meta"), .type = &shape.json, .lenient = true },
    },
};
const text_resource_contents_type: shape.Type = .{ .kind = .object, .size = @sizeOf(TextResourceContents), .alignment = @alignOf(TextResourceContents), .zero = &TextResourceContents.zero, .object = &text_resource_contents_object };
const enum_option_list_type: shape.Type = .{ .kind = .list, .size = @sizeOf([]const EnumOption), .alignment = @alignOf([]const EnumOption), .zero = shape.zero_slice, .item = &enum_option_type };
const titled_multi_select_items_object: shape.Object = .{
    .fields = &.{
        .{ .name = "anyOf", .offset = @offsetOf(TitledMultiSelectItems, "any_of"), .type = &enum_option_list_type, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(TitledMultiSelectItems, "meta"), .type = &shape.json, .lenient = true },
    },
};
const titled_multi_select_items_type: shape.Type = .{ .kind = .object, .size = @sizeOf(TitledMultiSelectItems), .alignment = @alignOf(TitledMultiSelectItems), .zero = &TitledMultiSelectItems.zero, .object = &titled_multi_select_items_object };
const tool_kind_opt_type: shape.Type = .{ .kind = .opt_enumeration, .size = @sizeOf(?ToolKind), .alignment = @alignOf(?ToolKind), .zero = shape.zero_opt_enumeration, .names = &tool_kind_names };
const tool_call_status_opt_type: shape.Type = .{ .kind = .opt_enumeration, .size = @sizeOf(?ToolCallStatus), .alignment = @alignOf(?ToolCallStatus), .zero = shape.zero_opt_enumeration, .names = &tool_call_status_names };
const tool_call_content_opt_list_type: shape.Type = .{ .kind = .opt_list, .size = @sizeOf(?[]const ToolCallContent), .alignment = @alignOf(?[]const ToolCallContent), .zero = shape.zero_opt_slice, .item = &tool_call_content_type };
const tool_call_location_opt_list_type: shape.Type = .{ .kind = .opt_list, .size = @sizeOf(?[]const ToolCallLocation), .alignment = @alignOf(?[]const ToolCallLocation), .zero = shape.zero_opt_slice, .item = &tool_call_location_type };
const tool_call_object: shape.Object = .{
    .fields = &.{
        .{ .name = "toolCallId", .offset = @offsetOf(ToolCall, "tool_call_id"), .type = &shape.string, .required = true },
        .{ .name = "title", .offset = @offsetOf(ToolCall, "title"), .type = &shape.string, .required = true },
        .{ .name = "name", .offset = @offsetOf(ToolCall, "name"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "kind", .offset = @offsetOf(ToolCall, "kind"), .type = &tool_kind_opt_type, .lenient = true },
        .{ .name = "status", .offset = @offsetOf(ToolCall, "status"), .type = &tool_call_status_opt_type, .lenient = true },
        .{ .name = "content", .offset = @offsetOf(ToolCall, "content"), .type = &tool_call_content_opt_list_type, .lenient = true, .skip_bad_items = true },
        .{ .name = "locations", .offset = @offsetOf(ToolCall, "locations"), .type = &tool_call_location_opt_list_type, .lenient = true, .skip_bad_items = true },
        .{ .name = "rawInput", .offset = @offsetOf(ToolCall, "raw_input"), .type = &shape.json, .lenient = true },
        .{ .name = "rawOutput", .offset = @offsetOf(ToolCall, "raw_output"), .type = &shape.json, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(ToolCall, "meta"), .type = &shape.json, .lenient = true },
    },
};
const tool_call_type: shape.Type = .{ .kind = .object, .size = @sizeOf(ToolCall), .alignment = @alignOf(ToolCall), .zero = &ToolCall.zero, .object = &tool_call_object };
const tool_call_content_choice: shape.Choice = .{ .discriminator = "type", .variants = &.{
    .{ .tag = "content", .type = &content_type },
    .{ .tag = "diff", .type = &diff_type },
    .{ .tag = "terminal", .type = &terminal_type },
}, .kind_offset = @offsetOf(ToolCallContent, "kind"), .value_offset = @offsetOf(ToolCallContent, "value") };
const tool_call_content_type: shape.Type = .{ .kind = .choice, .size = @sizeOf(ToolCallContent), .alignment = @alignOf(ToolCallContent), .zero = &ToolCallContent.zero, .choice = &tool_call_content_choice };
const tool_call_location_object: shape.Object = .{
    .fields = &.{
        .{ .name = "path", .offset = @offsetOf(ToolCallLocation, "path"), .type = &shape.string, .required = true },
        .{ .name = "line", .offset = @offsetOf(ToolCallLocation, "line"), .type = &shape.opt_uint32, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(ToolCallLocation, "meta"), .type = &shape.json, .lenient = true },
    },
};
const tool_call_location_type: shape.Type = .{ .kind = .object, .size = @sizeOf(ToolCallLocation), .alignment = @alignOf(ToolCallLocation), .zero = &ToolCallLocation.zero, .object = &tool_call_location_object };
const tool_call_status_names = [_][]const u8{ "pending", "in_progress", "completed", "failed" };
const tool_call_status_type: shape.Type = .{ .kind = .enumeration, .size = @sizeOf(ToolCallStatus), .alignment = @alignOf(ToolCallStatus), .zero = &ToolCallStatus.zero, .names = &tool_call_status_names };
const tool_call_update_object: shape.Object = .{
    .fields = &.{
        .{ .name = "toolCallId", .offset = @offsetOf(ToolCallUpdate, "tool_call_id"), .type = &shape.string, .required = true },
        .{ .name = "kind", .offset = @offsetOf(ToolCallUpdate, "kind"), .type = &tool_kind_opt_type, .lenient = true },
        .{ .name = "status", .offset = @offsetOf(ToolCallUpdate, "status"), .type = &tool_call_status_opt_type, .lenient = true },
        .{ .name = "title", .offset = @offsetOf(ToolCallUpdate, "title"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "name", .offset = @offsetOf(ToolCallUpdate, "name"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "content", .offset = @offsetOf(ToolCallUpdate, "content"), .type = &tool_call_content_opt_list_type, .lenient = true, .skip_bad_items = true },
        .{ .name = "locations", .offset = @offsetOf(ToolCallUpdate, "locations"), .type = &tool_call_location_opt_list_type, .lenient = true, .skip_bad_items = true },
        .{ .name = "rawInput", .offset = @offsetOf(ToolCallUpdate, "raw_input"), .type = &shape.json, .lenient = true },
        .{ .name = "rawOutput", .offset = @offsetOf(ToolCallUpdate, "raw_output"), .type = &shape.json, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(ToolCallUpdate, "meta"), .type = &shape.json, .lenient = true },
    },
};
const tool_call_update_type: shape.Type = .{ .kind = .object, .size = @sizeOf(ToolCallUpdate), .alignment = @alignOf(ToolCallUpdate), .zero = &ToolCallUpdate.zero, .object = &tool_call_update_object };
const tool_kind_names = [_][]const u8{ "read", "edit", "delete", "move", "search", "execute", "think", "fetch", "switch_mode", "other" };
const tool_kind_type: shape.Type = .{ .kind = .enumeration, .size = @sizeOf(ToolKind), .alignment = @alignOf(ToolKind), .zero = &ToolKind.zero, .names = &tool_kind_names };
const unstructured_command_input_object: shape.Object = .{
    .fields = &.{
        .{ .name = "hint", .offset = @offsetOf(UnstructuredCommandInput, "hint"), .type = &shape.string, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(UnstructuredCommandInput, "meta"), .type = &shape.json, .lenient = true },
    },
};
const unstructured_command_input_type: shape.Type = .{ .kind = .object, .size = @sizeOf(UnstructuredCommandInput), .alignment = @alignOf(UnstructuredCommandInput), .zero = &UnstructuredCommandInput.zero, .object = &unstructured_command_input_object };
const cost_optional_type: shape.Type = .{ .kind = .optional, .size = @sizeOf(?*const Cost), .alignment = @alignOf(?*const Cost), .zero = shape.zero_optional, .item = &cost_type };
const usage_update_object: shape.Object = .{
    .fields = &.{
        .{ .name = "used", .offset = @offsetOf(UsageUpdate, "used"), .type = &shape.uint64, .required = true },
        .{ .name = "size", .offset = @offsetOf(UsageUpdate, "size"), .type = &shape.uint64, .required = true },
        .{ .name = "cost", .offset = @offsetOf(UsageUpdate, "cost"), .type = &cost_optional_type, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(UsageUpdate, "meta"), .type = &shape.json, .lenient = true },
    },
};
const usage_update_type: shape.Type = .{ .kind = .object, .size = @sizeOf(UsageUpdate), .alignment = @alignOf(UsageUpdate), .zero = &UsageUpdate.zero, .object = &usage_update_object };
const wait_for_terminal_exit_request_object: shape.Object = .{
    .fields = &.{
        .{ .name = "sessionId", .offset = @offsetOf(WaitForTerminalExitRequest, "session_id"), .type = &shape.string, .required = true },
        .{ .name = "terminalId", .offset = @offsetOf(WaitForTerminalExitRequest, "terminal_id"), .type = &shape.string, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(WaitForTerminalExitRequest, "meta"), .type = &shape.json, .lenient = true },
    },
};
const wait_for_terminal_exit_request_type: shape.Type = .{ .kind = .object, .size = @sizeOf(WaitForTerminalExitRequest), .alignment = @alignOf(WaitForTerminalExitRequest), .zero = &WaitForTerminalExitRequest.zero, .object = &wait_for_terminal_exit_request_object };
const wait_for_terminal_exit_response_object: shape.Object = .{
    .fields = &.{
        .{ .name = "exitCode", .offset = @offsetOf(WaitForTerminalExitResponse, "exit_code"), .type = &shape.opt_uint32, .lenient = true },
        .{ .name = "signal", .offset = @offsetOf(WaitForTerminalExitResponse, "signal"), .type = &shape.opt_string, .lenient = true },
        .{ .name = "_meta", .offset = @offsetOf(WaitForTerminalExitResponse, "meta"), .type = &shape.json, .lenient = true },
    },
};
const wait_for_terminal_exit_response_type: shape.Type = .{ .kind = .object, .size = @sizeOf(WaitForTerminalExitResponse), .alignment = @alignOf(WaitForTerminalExitResponse), .zero = &WaitForTerminalExitResponse.zero, .object = &wait_for_terminal_exit_response_object };
const write_text_file_request_object: shape.Object = .{
    .fields = &.{
        .{ .name = "sessionId", .offset = @offsetOf(WriteTextFileRequest, "session_id"), .type = &shape.string, .required = true },
        .{ .name = "path", .offset = @offsetOf(WriteTextFileRequest, "path"), .type = &shape.string, .required = true },
        .{ .name = "content", .offset = @offsetOf(WriteTextFileRequest, "content"), .type = &shape.string, .required = true },
        .{ .name = "_meta", .offset = @offsetOf(WriteTextFileRequest, "meta"), .type = &shape.json, .lenient = true },
    },
};
const write_text_file_request_type: shape.Type = .{ .kind = .object, .size = @sizeOf(WriteTextFileRequest), .alignment = @alignOf(WriteTextFileRequest), .zero = &WriteTextFileRequest.zero, .object = &write_text_file_request_object };
const write_text_file_response_object: shape.Object = .{
    .fields = &.{
        .{ .name = "_meta", .offset = @offsetOf(WriteTextFileResponse, "meta"), .type = &shape.json, .lenient = true },
    },
};
const write_text_file_response_type: shape.Type = .{ .kind = .object, .size = @sizeOf(WriteTextFileResponse), .alignment = @alignOf(WriteTextFileResponse), .zero = &WriteTextFileResponse.zero, .object = &write_text_file_response_object };
