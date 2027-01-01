----------------------------- MODULE MCAcpSpeed -----------------------------
(* Model-checking constants: the same three catalog shapes the runtime    *)
(* driver serves from its fake Gateway.                                   *)
EXTENDS AcpSpeed

MCModels == {"openai/gpt-6-astra", "openai/test-fast-only-model", "anthropic/test-plain-model"}
MCSupFast == {"openai/gpt-6-astra", "openai/test-fast-only-model"}
MCSupUltra == {"openai/gpt-6-astra"}
=============================================================================
