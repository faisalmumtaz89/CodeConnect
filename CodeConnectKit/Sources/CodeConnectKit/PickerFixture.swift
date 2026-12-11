#if DEBUG
    import Foundation

    /// **The model picker's fixture: every agent a computer can run, each with its whole model list, and a fleet that
    /// runs on them.**
    ///
    /// `-CC_START_AGENTS_WIRE picker` answers `list_projects` with `agentsJSON`; `-CC_FIXTURE picker` replays `frames`.
    enum PickerFixture {
        /// The nine agents of one computer, each available, seven signed in and two (Grok Build and Qwen Code) signed
        /// out, so a picker offers seven and omits those two, with the models its active account offered its newest
        /// recorded session (CodeConnect 0.19.62, 2026-12-09), in the agent's own order and words: 172 in all.
        /// Each model also carries the efforts that session offered (`efforts`, and Codex's `default_effort`), as a
        /// daemon of minor 86 lists them for a start.
        private static let modelLists = #"""
            [
            {"agent":"claude","available":true,"signed_in":true,"models":[
                {"value":"default","label":"Default (recommended)","detail":"Opus 5.5 · Best for everyday, complex tasks","efforts":["low","medium","high","xhigh","max"]},
                {"value":"opus","label":"Opus 5.5","detail":"For complex work and everyday tasks","efforts":["low","medium","high","xhigh","max"]},
                {"value":"fable","label":"Fable 5.2","detail":"For your toughest challenges","efforts":["low","medium","high","xhigh","max"]},
                {"value":"sonnet","label":"Sonnet 5.5","detail":"Most efficient for simpler tasks","efforts":["low","medium","high","xhigh","max"]},
                {"value":"haiku","label":"Haiku 5.5","detail":"Fastest for quick answers","efforts":["low","medium","high","xhigh","max"]},
                {"value":"claude-fable-5-1","label":"Fable 5.1","detail":"Most capable for your hardest and longest-running tasks","efforts":["low","medium","high","xhigh","max"]},
                {"value":"claude-haiku-4-5-20251001","label":"Haiku 4.5","detail":"Fastest for quick answers","efforts":[]},
                {"value":"claude-sonnet-5","label":"Sonnet 5","detail":"Efficient for routine tasks","efforts":["low","medium","high","xhigh","max"]},
                {"value":"claude-opus-5","label":"Opus 5","detail":"Best for everyday, complex tasks","efforts":["low","medium","high","xhigh","max"]},
                {"value":"claude-fable-5","label":"Fable 5","detail":"Most capable for your hardest and longest-running tasks","efforts":["low","medium","high","xhigh","max"]},
                {"value":"claude-opus-4-8","label":"Opus 4.8","detail":"Best for everyday, complex tasks","efforts":["low","medium","high","xhigh","max"]},
                {"value":"claude-opus-4-7","label":"Opus 4.7","detail":"Best for everyday, complex tasks","efforts":["low","medium","high","xhigh","max"]},
                {"value":"claude-opus-4-6","label":"Opus 4.6","detail":"Best for everyday, complex tasks","efforts":["low","medium","high","max"]},
                {"value":"claude-sonnet-4-6","label":"Sonnet 4.6","detail":"Efficient for routine tasks","efforts":["low","medium","high","max"]}
            ]},
            {"agent":"codex","available":true,"signed_in":true,"models":[
                {"value":"gpt-6-luna","label":"GPT-6-Luna","detail":"Fast and affordable model for easier tasks.","efforts":["low","medium","high","xhigh","max"],"default_effort":"medium"},
                {"value":"gpt-5.6-luna","label":"GPT-5.6-Luna","detail":"Legacy fast model for simpler tasks.","efforts":["low","medium","high","xhigh","max"],"default_effort":"medium"}
            ]},
            {"agent":"antigravity","available":true,"signed_in":true,"models":[
                {"value":"gemini-4-neon","label":"Gemini 4 Neon","efforts":["low","medium","high","xhigh"]},
                {"value":"gemini-4-carbon","label":"Gemini 4 Carbon","efforts":["low","medium","high"]},
                {"value":"gemini-4-hydrogen","label":"Gemini 4 Hydrogen","efforts":["low","medium","high","xhigh"]},
                {"value":"gemini-pro-orchestrator-neon","label":"Orchestrator (Neon)","efforts":[]},
                {"value":"gemini-pro-orchestrator","label":"Orchestrator (Carbon)","efforts":[]},
                {"value":"gemini-pro-orchestrator-argon","label":"Orchestrator (Argon)","efforts":[]},
                {"value":"claude-opus-5-5","label":"Claude Opus 5.5","efforts":["low","medium","high"]},
                {"value":"claude-sonnet-5-5","label":"Claude Sonnet 5.5","efforts":["low","medium","high"]}
            ]},
            {"agent":"opencode","available":true,"signed_in":true,"models":[
                {"value":"openai/gpt-5.4","label":"OpenAI/GPT-5.4","efforts":[]},
                {"value":"openai/gpt-5.4-fast","label":"OpenAI/GPT-5.4 Fast","efforts":[]},
                {"value":"openai/gpt-5.4-flex","label":"OpenAI/GPT-5.4 Flex","efforts":[]},
                {"value":"openai/gpt-5.4-mini","label":"OpenAI/GPT-5.4 mini","efforts":[]},
                {"value":"openai/gpt-5.4-mini-fast","label":"OpenAI/GPT-5.4 mini Fast","efforts":[]},
                {"value":"openai/gpt-5.4-mini-flex","label":"OpenAI/GPT-5.4 mini Flex","efforts":[]},
                {"value":"openai/gpt-5.5","label":"OpenAI/GPT-5.5","efforts":[]},
                {"value":"openai/gpt-5.5-fast","label":"OpenAI/GPT-5.5 Fast","efforts":[]},
                {"value":"openai/gpt-5.5-flex","label":"OpenAI/GPT-5.5 Flex","efforts":[]},
                {"value":"openai/gpt-5.6-luna","label":"OpenAI/GPT-5.6 Luna","efforts":[]},
                {"value":"openai/gpt-5.6-luna-fast","label":"OpenAI/GPT-5.6 Luna Fast","efforts":[]},
                {"value":"openai/gpt-5.6-luna-flex","label":"OpenAI/GPT-5.6 Luna Flex","efforts":[]},
                {"value":"openai/gpt-5.6-sol","label":"OpenAI/GPT-5.6 Sol","efforts":[]},
                {"value":"openai/gpt-5.6-sol-fast","label":"OpenAI/GPT-5.6 Sol Fast","efforts":[]},
                {"value":"openai/gpt-5.6-sol-flex","label":"OpenAI/GPT-5.6 Sol Flex","efforts":[]},
                {"value":"openai/gpt-5.6-terra","label":"OpenAI/GPT-5.6 Terra","efforts":[]},
                {"value":"openai/gpt-5.6-terra-fast","label":"OpenAI/GPT-5.6 Terra Fast","efforts":[]},
                {"value":"openai/gpt-5.6-terra-flex","label":"OpenAI/GPT-5.6 Terra Flex","efforts":[]},
                {"value":"openai/gpt-6-astra","label":"OpenAI/GPT-6 Astra","efforts":[]},
                {"value":"openai/gpt-6-astra-fast","label":"OpenAI/GPT-6 Astra Fast","efforts":[]},
                {"value":"openai/gpt-6-astra-flex","label":"OpenAI/GPT-6 Astra Flex","efforts":[]},
                {"value":"openai/gpt-6-astra-healthcare","label":"OpenAI/GPT-6 Astra Healthcare","efforts":[]},
                {"value":"openai/gpt-6-astra-healthcare-fast","label":"OpenAI/GPT-6 Astra Healthcare Fast","efforts":[]},
                {"value":"openai/gpt-6-astra-ultrafast","label":"OpenAI/GPT-6 Astra Ultrafast","efforts":[]},
                {"value":"openai/gpt-6-luna","label":"OpenAI/GPT-6 Luna","efforts":[]},
                {"value":"openai/gpt-6-luna-fast","label":"OpenAI/GPT-6 Luna Fast","efforts":[]},
                {"value":"openai/gpt-6-luna-flex","label":"OpenAI/GPT-6 Luna Flex","efforts":[]},
                {"value":"openai/gpt-6-sol","label":"OpenAI/GPT-6 Sol","efforts":[]},
                {"value":"openai/gpt-6-sol-fast","label":"OpenAI/GPT-6 Sol Fast","efforts":[]},
                {"value":"openai/gpt-6-sol-flex","label":"OpenAI/GPT-6 Sol Flex","efforts":[]},
                {"value":"openai/gpt-6.1-sol","label":"OpenAI/GPT-6.1 Sol","efforts":[]},
                {"value":"openai/gpt-6.1-sol-fast","label":"OpenAI/GPT-6.1 Sol Fast","efforts":[]},
                {"value":"openai/gpt-6.1-sol-flex","label":"OpenAI/GPT-6.1 Sol Flex","efforts":[]},
                {"value":"openai/gpt-6.1-sol-healthcare","label":"OpenAI/GPT-6.1 Sol Healthcare","efforts":[]},
                {"value":"openai/gpt-6.1-sol-healthcare-fast","label":"OpenAI/GPT-6.1 Sol Healthcare Fast","efforts":[]},
                {"value":"openai/gpt-6.1-sol-ultrafast","label":"OpenAI/GPT-6.1 Sol Ultrafast","efforts":[]},
                {"value":"openai/gpt-6.1-terra","label":"OpenAI/GPT-6.1 Terra","efforts":[]},
                {"value":"openai/gpt-6.1-terra-fast","label":"OpenAI/GPT-6.1 Terra Fast","efforts":[]},
                {"value":"openai/gpt-6.1-terra-flex","label":"OpenAI/GPT-6.1 Terra Flex","efforts":[]},
                {"value":"openai/gpt-6.2-astra","label":"OpenAI/GPT-6.2 Astra","efforts":[]},
                {"value":"openai/gpt-6.2-astra-fast","label":"OpenAI/GPT-6.2 Astra Fast","efforts":[]},
                {"value":"openai/gpt-6.2-astra-healthcare","label":"OpenAI/GPT-6.2 Astra Healthcare","efforts":[]},
                {"value":"openai/gpt-6.2-astra-healthcare-fast","label":"OpenAI/GPT-6.2 Astra Healthcare Fast","efforts":[]},
                {"value":"openai/gpt-6.2-astra-ultrafast","label":"OpenAI/GPT-6.2 Astra Ultrafast","efforts":[]},
                {"value":"openai/gpt-6.2-sol","label":"OpenAI/GPT-6.2 Sol","efforts":[]},
                {"value":"openai/gpt-6.2-sol-fast","label":"OpenAI/GPT-6.2 Sol Fast","efforts":[]},
                {"value":"openai/gpt-6.2-sol-healthcare","label":"OpenAI/GPT-6.2 Sol Healthcare","efforts":[]},
                {"value":"openai/gpt-6.2-sol-healthcare-fast","label":"OpenAI/GPT-6.2 Sol Healthcare Fast","efforts":[]},
                {"value":"openai/gpt-6.2-sol-ultrafast","label":"OpenAI/GPT-6.2 Sol Ultrafast","efforts":[]}
            ]},
            {"agent":"hermes","available":true,"signed_in":true,"models":[
                {"value":"nous:anthropic/claude-fable-5.2","label":"Nous Portal · anthropic/claude-fable-5.2","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:anthropic/claude-opus-5.5","label":"Nous Portal · anthropic/claude-opus-5.5","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:anthropic/claude-sonnet-5.5","label":"Nous Portal · anthropic/claude-sonnet-5.5","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:anthropic/claude-haiku-5.5","label":"Nous Portal · anthropic/claude-haiku-5.5","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:openai/gpt-6.2-astra","label":"Nous Portal · openai/gpt-6.2-astra","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:openai/gpt-6.2-astra-pro","label":"Nous Portal · openai/gpt-6.2-astra-pro","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:openai/gpt-6.2-sol","label":"Nous Portal · openai/gpt-6.2-sol","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:openai/gpt-6.2-sol-pro","label":"Nous Portal · openai/gpt-6.2-sol-pro","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:openai/gpt-6.1-terra","label":"Nous Portal · openai/gpt-6.1-terra","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:openai/gpt-6-luna","label":"Nous Portal · openai/gpt-6-luna","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:openai/gpt-6-luna-pro","label":"Nous Portal · openai/gpt-6-luna-pro","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:openai/gpt-5.5","label":"Nous Portal · openai/gpt-5.5","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:openai/gpt-5.5-pro","label":"Nous Portal · openai/gpt-5.5-pro","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:openai/gpt-5.4-mini","label":"Nous Portal · openai/gpt-5.4-mini","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:google/gemini-4-neon","label":"Nous Portal · google/gemini-4-neon","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:google/gemini-4-hydrogen","label":"Nous Portal · google/gemini-4-hydrogen","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:google/gemini-4-carbon","label":"Nous Portal · google/gemini-4-carbon","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:google/gemini-4-argon","label":"Nous Portal · google/gemini-4-argon","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:google/gemini-3.1-pro-preview","label":"Nous Portal · google/gemini-3.1-pro-preview","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:google/gemini-3.8-flash","label":"Nous Portal · google/gemini-3.8-flash","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:x-ai/grok-4.7","label":"Nous Portal · x-ai/grok-4.7","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:deepseek/deepseek-v4-pro","label":"Nous Portal · deepseek/deepseek-v4-pro","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:deepseek/deepseek-v4-pro-0813","label":"Nous Portal · deepseek/deepseek-v4-pro-0813","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:deepseek/deepseek-v4.1-flash","label":"Nous Portal · deepseek/deepseek-v4.1-flash","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:deepseek/deepseek-v4.1-flash-1017","label":"Nous Portal · deepseek/deepseek-v4.1-flash-1017","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:qwen/qwen3.8-max-0902","label":"Nous Portal · qwen/qwen3.8-max-0902","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:qwen/qwen3.8-flash","label":"Nous Portal · qwen/qwen3.8-flash","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:moonshotai/kimi-k3","label":"Nous Portal · moonshotai/kimi-k3","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:minimax/minimax-m3","label":"Nous Portal · minimax/minimax-m3","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:z-ai/glm-5.3","label":"Nous Portal · z-ai/glm-5.3","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:z-ai/glm-5.3-flash","label":"Nous Portal · z-ai/glm-5.3-flash","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:z-ai/glm-5.3-flashx","label":"Nous Portal · z-ai/glm-5.3-flashx","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:xiaomi/mimo-v2.6-pro","label":"Nous Portal · xiaomi/mimo-v2.6-pro","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:xiaomi/mimo-v2.6-flash","label":"Nous Portal · xiaomi/mimo-v2.6-flash","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:xiaomi/mimo-v2.6-pro-ultraspeed","label":"Nous Portal · xiaomi/mimo-v2.6-pro-ultraspeed","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:tencent/hy4-preview","label":"Nous Portal · tencent/hy4-preview","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:stepfun/step-3.7-flash","label":"Nous Portal · stepfun/step-3.7-flash","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:nvidia/nemotron-3-super-120b-a12b","label":"Nous Portal · nvidia/nemotron-3-super-120b-a12b","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:meta/muse-spark-1.3","label":"Nous Portal · meta/muse-spark-1.3","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:sakana/fugu-ultra","label":"Nous Portal · sakana/fugu-ultra","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:upstage/solar-pro4","label":"Nous Portal · upstage/solar-pro4","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:amazon/ergo-1.0","label":"Nous Portal · amazon/ergo-1.0","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:upstage/solar-mini-4-5:free","label":"Nous Portal · upstage/solar-mini-4-5:free","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]},
                {"value":"nous:stealth/tinsel-alpha","label":"Nous Portal · stealth/tinsel-alpha","efforts":["minimal","low","medium","high","xhigh","max","default","none","ultra"]}
            ]},
            {"agent":"omp","available":true,"signed_in":true,"models":[
                {"value":"anthropic/claude-fable-5","label":"Claude Fable 5","efforts":["low","medium","high","xhigh","max","auto","off"]},
                {"value":"anthropic/claude-fable-5-1","label":"Claude Fable 5.1","efforts":["low","medium","high","xhigh","max","auto","off"]},
                {"value":"anthropic/claude-fable-5-2","label":"Claude Fable 5.2","efforts":["low","medium","high","xhigh","max","auto","off"]},
                {"value":"anthropic/claude-haiku-4-5","label":"Claude Haiku 4.5","efforts":["low","medium","high","xhigh","max","auto","off"]},
                {"value":"anthropic/claude-haiku-4-5-20251001","label":"Claude Haiku 4.5","efforts":["low","medium","high","xhigh","max","auto","off"]},
                {"value":"anthropic/claude-haiku-5-5","label":"Claude Haiku 5.5","efforts":["low","medium","high","xhigh","max","auto","off"]},
                {"value":"anthropic/claude-mythos-5","label":"Claude Mythos 5","efforts":["low","medium","high","xhigh","max","auto","off"]},
                {"value":"anthropic/claude-mythos-5-1","label":"Claude Mythos 5.1","efforts":["low","medium","high","xhigh","max","auto","off"]},
                {"value":"anthropic/claude-mythos-5-2","label":"Claude Mythos 5.2","efforts":["low","medium","high","xhigh","max","auto","off"]},
                {"value":"anthropic/claude-opus-4-5","label":"Claude Opus 4.5","efforts":["low","medium","high","xhigh","max","auto","off"]},
                {"value":"anthropic/claude-opus-4-5-20251101","label":"Claude Opus 4.5","efforts":["low","medium","high","xhigh","max","auto","off"]},
                {"value":"anthropic/claude-opus-4-6","label":"Claude Opus 4.6","efforts":["low","medium","high","xhigh","max","auto","off"]},
                {"value":"anthropic/claude-opus-4-7","label":"Claude Opus 4.7","efforts":["low","medium","high","xhigh","max","auto","off"]},
                {"value":"anthropic/claude-opus-4-8","label":"Claude Opus 4.8","efforts":["low","medium","high","xhigh","max","auto","off"]},
                {"value":"anthropic/claude-opus-5","label":"Claude Opus 5","efforts":["low","medium","high","xhigh","max","auto","off"]},
                {"value":"anthropic/claude-opus-5-5","label":"Claude Opus 5.5","efforts":["low","medium","high","xhigh","max","auto","off"]},
                {"value":"anthropic/claude-sonnet-4-5","label":"Claude Sonnet 4.5","efforts":["low","medium","high","xhigh","max","auto","off"]},
                {"value":"anthropic/claude-sonnet-4-5-20250929","label":"Claude Sonnet 4.5","efforts":["low","medium","high","xhigh","max","auto","off"]},
                {"value":"anthropic/claude-sonnet-4-6","label":"Claude Sonnet 4.6","efforts":["low","medium","high","xhigh","max","auto","off"]},
                {"value":"anthropic/claude-sonnet-5","label":"Claude Sonnet 5","efforts":["low","medium","high","xhigh","max","auto","off"]},
                {"value":"anthropic/claude-sonnet-5-5","label":"Claude Sonnet 5.5","efforts":["low","medium","high","xhigh","max","auto","off"]}
            ]},
            {"agent":"grok","available":true,"signed_in":false,"models":[
                {"value":"grok-4.7","label":"Grok 4.7","detail":"SpaceXAI's latest frontier model","efforts":["xhigh","high","medium","low"]},
                {"value":"grok-4.7-build-fast","label":"Grok 4.7 Fast","detail":"Fast variant. 2x the price.","efforts":["xhigh","high","medium","low"]},
                {"value":"grok-4.6","label":"Grok 4.6","efforts":["xhigh","high","medium","low"]},
                {"value":"grok-4.5","label":"Grok 4.5","efforts":["high","medium","low"]}
            ]},
            {"agent":"copilot","available":true,"signed_in":true,"models":[
                {"value":"auto","label":"Auto","efforts":["low","medium","high","xhigh","max"]},
                {"value":"claude-sonnet-5.5","label":"Claude Sonnet 5.5","efforts":["low","medium","high","xhigh","max"]},
                {"value":"claude-sonnet-5","label":"Claude Sonnet 5","efforts":["low","medium","high","xhigh","max"]},
                {"value":"claude-fable-5","label":"Claude Fable 5","efforts":["low","medium","high","xhigh","max"]},
                {"value":"claude-opus-5.5","label":"Claude Opus 5.5","efforts":["low","medium","high","xhigh","max"]},
                {"value":"claude-haiku-5.5","label":"Claude Haiku 5.5","efforts":["low","medium","high","xhigh","max"]},
                {"value":"claude-haiku-4.5","label":"Claude Haiku 4.5","efforts":["low","medium","high","xhigh","max"]},
                {"value":"gpt-6.2-sol","label":"GPT-6.2 Sol","efforts":["low","medium","high","xhigh","max"]},
                {"value":"gpt-6.2-astra","label":"GPT-6.2 Astra","efforts":["low","medium","high","xhigh","max"]},
                {"value":"gpt-6.1-sol","label":"GPT-6.1 Sol","efforts":["low","medium","high","xhigh","max"]},
                {"value":"gpt-6.1-terra","label":"GPT-6.1 Terra","efforts":["low","medium","high","xhigh","max"]},
                {"value":"gpt-6-sol","label":"GPT-6 Sol","efforts":["low","medium","high","xhigh","max"]},
                {"value":"gpt-6-luna","label":"GPT-6 Luna","efforts":["low","medium","high","xhigh","max"]},
                {"value":"gpt-6-astra","label":"GPT-6 Astra","efforts":["low","medium","high","xhigh","max"]},
                {"value":"gpt-5.6-sol","label":"GPT-5.6 Sol","efforts":["low","medium","high","xhigh","max"]},
                {"value":"gpt-5.6-luna","label":"GPT-5.6 Luna","efforts":["low","medium","high","xhigh","max"]},
                {"value":"gpt-5.3-codex","label":"GPT-5.3-Codex","efforts":["low","medium","high","xhigh","max"]},
                {"value":"mai-code-2","label":"MAI Code 2","efforts":["low","medium","high","xhigh","max"]},
                {"value":"mai-code-2-flash","label":"MAI Code 2 Flash","efforts":["low","medium","high","xhigh","max"]},
                {"value":"mai-code-1.1-flash","label":"MAI-Code-1.1-Flash","efforts":["low","medium","high","xhigh","max"]},
                {"value":"gemini-4-neon","label":"Gemini 4 Neon","efforts":["low","medium","high","xhigh","max"]},
                {"value":"gemini-4-hydrogen","label":"Gemini 4 Hydrogen","efforts":["low","medium","high","xhigh","max"]},
                {"value":"gemini-4-carbon","label":"Gemini 4 Carbon","efforts":["low","medium","high","xhigh","max"]},
                {"value":"gemini-4-argon","label":"Gemini 4 Argon","efforts":["low","medium","high","xhigh","max"]},
                {"value":"gemini-3.8-flash","label":"Gemini 3.8 Flash","efforts":["low","medium","high","xhigh","max"]},
                {"value":"grok-4.7","label":"Grok 4.7","efforts":["low","medium","high","xhigh","max"]},
                {"value":"grok-4.6","label":"Grok 4.6","efforts":["low","medium","high","xhigh","max"]}
            ]},
            {"agent":"qwen-code","available":true,"signed_in":false,"models":[
                {"value":"qwen4-max(qwen-subscription)","label":"Qwen4-Max","efforts":["low","medium","high","none"]},
                {"value":"qwen3.8-max(qwen-subscription)","label":"Qwen3.8-Max","efforts":["low","medium","high","none"]},
                {"value":"qwen3.8-flash(qwen-subscription)","label":"Qwen3.8-Flash","efforts":["low","medium","high","none"]}
            ]}
            ]
            """#

        /// `modelLists` with each agent's modes as a daemon of minor 88 lists them for a start (`modesJSON`): an agent
        /// that lists none, Oh My Pi, has none to choose.
        static let agentsJSON: String = {
            let lists = (try? JSONDecoder().decode(JSONValue.self, from: Data(modelLists.utf8)))?.arrayValue ?? []
            let withModes = lists.map { entry -> JSONValue in
                guard case .object(var fields) = entry,
                    let agent = fields["agent"]?.stringValue.flatMap(StartAgent.init),
                    let modes = (try? JSONDecoder().decode(JSONValue.self, from: Data((modesJSON[agent] ?? "[]").utf8))),
                    modes != .array([])
                else { return entry }
                fields["modes"] = modes
                return .object(fields)
            }
            return JSONValue.array(withModes).canonicalJSONString
        }()

        static var agents: [StartAgentStatus] {
            ((try? JSONDecoder().decode([StartAgentStatus.Wire].self, from: Data(agentsJSON.utf8))) ?? [])
                .compactMap(\.status)
        }

        /// One run of the fleet: its agent, folder and title, and the model, effort and mode it is on.
        struct Entry {
            let id: String
            let agent: StartAgent
            let project: String
            let title: String
            let branch: String?
            let model: String
            let effort: String?
            let mode: String
        }

        /// Nine runs, one per agent; `fx-1`, the Claude Code run, is the one with a whole turn to read.
        /// `-CC_PICKER_RUNGS YES`: the Codex run is in Full Access and has been put in Plan, and the OpenCode, Grok Build
        /// and Oh My Pi runs are in their no-asking modes.
        private static var rungs: Bool { UserDefaults.standard.bool(forKey: "CC_PICKER_RUNGS") }

        static var fleet: [Entry] {
            let entries = baseFleet
            guard rungs else { return entries }
            return entries.map { entry in
                switch entry.agent {
                case .codex: Entry(id: entry.id, agent: entry.agent, project: entry.project, title: entry.title,
                    branch: entry.branch, model: entry.model, effort: entry.effort, mode: "full-access")
                case .opencode, .grok, .omp:
                    Entry(id: entry.id, agent: entry.agent, project: entry.project, title: entry.title,
                        branch: entry.branch, model: entry.model, effort: entry.effort, mode: noAskingMode[entry.agent] ?? "")
                default: entry
                }
            }
        }

        private static let baseFleet: [Entry] = [
            Entry(id: "fx-1", agent: .claude, project: "ios-app", title: "Untitled drafts crash the feature card",
                branch: "fix/optional-feature-title", model: "opus", effort: "high", mode: "acceptEdits"),
            Entry(id: "fx-2", agent: .codex, project: "storefront-api", title: "Retry checkout on gateway 502s",
                branch: "feature/checkout-retry", model: "gpt-6-luna", effort: "medium", mode: "auto"),
            Entry(id: "fx-3", agent: .antigravity, project: "web-dashboard", title: "Dark mode for the usage charts",
                branch: "feature/dark-charts", model: "gemini-4-neon", effort: "high", mode: "default"),
            Entry(id: "fx-4", agent: .opencode, project: "data-pipeline", title: "Speed up the nightly import",
                branch: "main", model: "openai/gpt-6-sol", effort: nil, mode: "build"),
            Entry(id: "fx-5", agent: .hermes, project: "docs-site", title: "Fix broken links in the guides",
                branch: "main", model: "nous:anthropic/claude-sonnet-5.5", effort: "medium", mode: "ask"),
            Entry(id: "fx-6", agent: .copilot, project: "auth-service", title: "Rotate the token signing keys",
                branch: "chore/key-rotation", model: "gpt-6.2-sol", effort: "high", mode: "ask"),
            Entry(id: "fx-7", agent: .grok, project: "search-indexer", title: "Typo-tolerant product search",
                branch: "feature/fuzzy-search", model: "grok-4.7", effort: "high", mode: "default"),
            Entry(id: "fx-8", agent: .qwenCode, project: "query-parser", title: "Parse ISO dates with offsets",
                branch: "main", model: "qwen4-max(qwen-subscription)", effort: "medium", mode: "default"),
            Entry(id: "fx-9", agent: .omp, project: "release-tools", title: "Draft the 2.4 release notes",
                branch: nil, model: "anthropic/claude-opus-5-5", effort: "medium", mode: ""),
        ]

        /// Each agent's permission modes as ccd sends them for a start: Claude's and Codex's from the fixtures' recorded
        /// menus, Antigravity's from its recorded run, the other ACP agents' from `fixtures/acp`; OpenCode, Oh My Pi
        /// and Grok Build end with their no-asking mode, and Oh My Pi, which lists none of its own, begins with its
        /// asking one.
        static let modesJSON: [StartAgent: String] = [
            .claude: #"[{"value":"default","label":"Ask before edits"},{"value":"acceptEdits","label":"Accept edits"},{"value":"plan","label":"Plan"},{"value":"bypassPermissions","label":"Bypass permissions","confirm":true}]"#,
            .codex: #"[{"value":"auto","label":"Default"},{"value":"read-only","label":"Read Only"},{"value":"plan","label":"Plan"},{"value":"full-access","label":"Full Access","confirm":true}]"#,
            .antigravity: #"[{"value":"default","label":"Default"},{"value":"accept-edits","label":"Accept edits"},{"value":"auto","label":"Auto"},{"value":"plan","label":"Plan"}]"#,
            .opencode: #"[{"value":"build","label":"build"},{"value":"plan","label":"plan"},{"value":"full-access","label":"Full Access","confirm":true,"launch":true}]"#,
            .hermes: #"[{"value":"ask","label":"Ask"},{"value":"workspace_session","label":"Workspace"},{"value":"session","label":"Session"}]"#,
            .omp: #"[{"value":"always-ask","label":"Always Ask"},{"value":"yolo","label":"Yolo","confirm":true,"launch":true}]"#,
            .grok: #"[{"value":"default","label":"Default"},{"value":"plan","label":"Plan"},{"value":"always-approve","label":"Always Approve","confirm":true,"launch":true}]"#,
            .copilot: #"[{"value":"ask","label":"Ask"},{"value":"plan","label":"Plan"}]"#,
            .qwenCode: #"[{"value":"default","label":"Default"},{"value":"auto-edit","label":"Auto Edit"},{"value":"auto","label":"Auto"},{"value":"yolo","label":"Yolo"}]"#,
        ]

        /// The no-asking mode of each agent that has one: a launch, so a live run is in it or out of it for as long as
        /// it runs.
        private static let noAskingMode: [StartAgent: String] = [.opencode: "full-access", .omp: "yolo", .grok: "always-approve"]

        /// The modes a live run's menu lists, as ccd sends them: a run in its agent's no-asking mode lists it alone, any
        /// other run lists the rest.
        private static func liveModesJSON(_ entry: Entry) -> String {
            let all = modesJSON[entry.agent] ?? "[]"
            guard let rung = noAskingMode[entry.agent],
                let modes = (try? JSONDecoder().decode(JSONValue.self, from: Data(all.utf8)))?.arrayValue
            else { return all }
            let inIt = entry.mode == rung
            return JSONValue.array(modes.filter { ($0["value"]?.stringValue == rung) == inIt }).canonicalJSONString
        }

        /// A started session's summary facts when its start named a mode: it runs in it, as the computer applies it, and
        /// offers its agent's modes. Empty for a start that names none.
        static func startedModeFacts(_ start: SessionStart) -> String {
            guard let mode = start.mode, let modes = modesJSON[start.agent] else { return "" }
            return "\"permission_mode\":{\"value\":\(Fixtures.quoted(mode.value)),\"seq\":1},"
                + "\"menus\":{\"models\":[],\"modes\":\(modes)},"
        }

        /// The ack of a computer that hosts all nine agents, the sessions, then each run's events.
        static func frames(now: Date) -> [ServerMessage] {
            var ack = Fixtures.helloAckJSON.replacingOccurrences(
                of: #""browse_folders":true}"#,
                with: #""browse_folders":true,"claude_interrupt":true,"codex_compose":true,"codex_interrupt":true,"#
                    + #""stop_run":true,"provider_handoff":true,"supported_agents":[\#(StartAgent.allCases.map { "\"\($0.rawValue)\"" }.joined(separator: ","))]}"#)
            // The computer is a current one: it lists each model's efforts and each agent's modes, starts at the ones a start names and resets a run's effort.
            ack = ack.replacingOccurrences(of: #""protocol_minor":14"#, with: #""protocol_minor":\#(Wire.startModeMinor)"#)
            if Fixtures.site { ack = ack.replacingOccurrences(of: "Jordan’s Mac Studio", with: "Mac Studio") }
            let eventLists = fleet.map { events(of: $0, now: now) }
            let sessions = zip(fleet, eventLists).map { entry, events in sessionJSON(entry, events: events, now: now) }
            return [ack, "{\"type\":\"sessions\",\"sessions\":[\(sessions.joined(separator: ","))]}"].compactMap(Fixtures.decode)
                + eventLists.joined().compactMap { Fixtures.decode("{\"type\":\"event\",\"event\":\($0.json)}") }
        }

        /// `-CC_FIXTURE_APPROVALS YES`: after its two turns `fx-1` has asked to run its tests, which a Mac allowed, and asks
        /// to push its branch, which waits.
        static func approvalFrames(now: Date) -> [ServerMessage] {
            guard UserDefaults.standard.bool(forKey: "CC_FIXTURE_APPROVALS") else { return [] }
            let last = UInt64(events(of: fleet[0], now: now).count)
            func card(_ id: String, _ command: String, risk: String, age: TimeInterval) -> Fixtures.Card {
                Fixtures.Card(
                    sessionID: "fx-1", requestID: id, tool: "Bash", input: .object(["command": .string(command)]),
                    riskClass: risk, matchedPattern: nil, ageSeconds: age)
            }
            let allowed = card("req-tests", "swift test --filter FeatureCardTests", risk: "low", age: 130)
            let waiting = card("req-push", "git push origin fix-untitled-drafts", risk: "medium", age: 20)
            let answeredAt = Fixtures.rfc3339(now.addingTimeInterval(-120))
            let resolved = """
                {"type":"event","event":{"seq":\(last + 2),"session_id":"fx-1","ts":"\(answeredAt)",\
                "kind":"approval_resolved","source":"daemon","payload":{"request_id":"req-tests","session_id":"fx-1",\
                "decision":{"type":"allow"},"resolved_by":"phone","answered_on":"mac","applied_via":"hook_return",\
                "resolved_at":"\(answeredAt)"}}}
                """
            return [
                Fixtures.approvalEventJSON(allowed, seq: last + 1, now: now), resolved,
                Fixtures.approvalEventJSON(waiting, seq: last + 3, now: now),
            ].compactMap(Fixtures.decode)
        }

        /// A run's summary, as ccd sends a live hosted run's: its facts at its first event, and its agent's menus.
        private static func sessionJSON(_ entry: Entry, events: [Filed], now: Date) -> String {
            let models = agentModels[entry.agent] ?? .array([])
            let menus = "{\"models\":\(models.canonicalJSONString),\"modes\":\(liveModesJSON(entry)),"
                + "\"selected_model\":\(Fixtures.quoted(entry.model))}"
            let first = events.first?.ago ?? 0
            let last = events.last?.ago ?? 0
            var facts = "\"model\":{\"value\":\(Fixtures.quoted(entry.agent == .claude ? "claude-opus-5-5" : entry.model)),\"seq\":1},"
            // `-CC_PICKER_NO_EFFORT YES`: the runs state no effort, as a run started at its agent's default does.
            if let effort = entry.effort, !UserDefaults.standard.bool(forKey: "CC_PICKER_NO_EFFORT") {
                facts += "\"effort\":{\"value\":\"\(effort)\",\"seq\":1},"
            }
            if !entry.mode.isEmpty { facts += "\"permission_mode\":{\"value\":\"\(entry.mode)\",\"seq\":1}," }
            if entry.agent == .codex { facts += "\"codex_link\":\"subscribed\",\"codex_thread_id\":\"thr-picker-2\"," }
            if let branch = entry.branch { facts += "\"git_branch\":\(Fixtures.quoted(branch)),\(diffStat(entry.id))" }
            return "{\"session_uid\":\"\(entry.id)\",\"session_id\":\"\(entry.id)\",\"agent\":\"\(entry.agent.rawValue)\",\"title\":\(Fixtures.quoted(entry.title)),"
                + facts + "\"menus\":\(menus),"
                + "\"cwd\":\"/Users/jordan/code/\(entry.project)\",\"project_label\":\"\(entry.project)\","
                + "\"lifecycle\":\"live\",\"link\":\"attached\",\"last_seq\":\(events.count),"
                + "\"created_at\":\"\(Fixtures.rfc3339(now.addingTimeInterval(-first)))\","
                + "\"updated_at\":\"\(Fixtures.rfc3339(now.addingTimeInterval(-last)))\",\"blocked_on\":[]}"
        }

        /// `fx-1`'s uncommitted change is `diffText`'s; the others' are their own.
        private static func diffStat(_ id: String) -> String {
            switch id {
            case "fx-1": return #""diff_stat":{"added":8,"removed":2},"#
            case "fx-2": return #""diff_stat":{"added":46,"removed":7},"#
            case "fx-3": return #""diff_stat":{"added":23,"removed":11},"#
            case "fx-6": return #""diff_stat":{"added":12,"removed":4},"#
            case "fx-7": return #""diff_stat":{"added":31,"removed":2},"#
            default: return ""
            }
        }

        /// Each agent's models as its run's menu lists them.
        private static let agentModels: [StartAgent: JSONValue] = {
            let wire = (try? JSONDecoder().decode(JSONValue.self, from: Data(modelLists.utf8)))?.arrayValue ?? []
            return Dictionary(uniqueKeysWithValues: wire.compactMap { entry in
                guard let agent = entry["agent"]?.stringValue.flatMap(StartAgent.init), let models = entry["models"]
                else { return nil }
                return (agent, models)
            })
        }()

        /// One event of a run, numbered from 1 in order, `ago` seconds before now.
        struct Filed {
            let ago: Double
            let json: String
        }

        static func events(of entry: Entry, now: Date) -> [Filed] {
            let lines = entry.agent == .claude ? claudeTurn(entry) : entry.agent == .codex ? codexTurn(entry) : acpTurn(entry)
            return lines.enumerated().map { index, line in
                let (ago, kind, source, payload, turn) = line
                let turnID = turn.map { ",\"turn_id\":\"\($0)\"" } ?? ""
                // A Codex call and its result are one item: the run's one command.
                let item = source == "codex" && kind.hasPrefix("tool_") ? ",\"item_id\":\"exec-\(entry.id)\"" : ""
                return Filed(ago: ago, json: "{\"seq\":\(index + 1),\"session_id\":\"\(entry.id)\","
                    + "\"ts\":\"\(Fixtures.rfc3339(now.addingTimeInterval(-ago)))\",\"kind\":\"\(kind)\","
                    + "\"source\":\"\(source)\",\"payload\":\(payload)\(turnID)\(item)}")
            }
        }

        private typealias Line = (ago: Double, kind: String, source: String, payload: String, turn: String?)

        /// `fx-1`: two whole Claude Code turns, in the shapes ccd logs for them. The first looks before changing: a
        /// search, a read, a build with a warning, and a one-line fix it commits. The second is the prompt, a failing
        /// test run, a read, two edits whose change is `diffText`, the tests passing, the stat of the change, the reply,
        /// and its Stop.
        private static func claudeTurn(_ entry: Entry) -> [Line] {
            let folder = "/Users/jordan/code/\(entry.project)"
            func said(_ text: String) -> String { "{\"message\":{\"content\":\(Fixtures.quoted(text))}}" }
            func reply(_ text: String) -> String {
                "{\"message\":{\"content\":[{\"type\":\"text\",\"text\":\(Fixtures.quoted(text))}]}}"
            }
            func call(_ id: String, _ tool: String, _ input: JSONValue) -> String {
                "{\"tool_use_id\":\"\(id)\",\"tool_name\":\"\(tool)\",\"tool_input\":\(input.canonicalJSONString)}"
            }
            func result(_ id: String, _ output: String, failed: Bool = false) -> String {
                "{\"message\":{\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"\(id)\","
                    + "\"is_error\":\(failed),\"content\":\(Fixtures.quoted(output))}]}}"
            }
            let test = JSONValue.object([
                "command": .string("swift test --filter FeatureCardTests"), "description": .string("Check the feature card tests"),
            ])
            let failing = """
                Building for debugging...
                Build complete! (4.12s)
                Test Suite 'FeatureCardTests' started.
                Test Case 'FeatureCardTests.testDraftWithoutTitle' started.
                FeatureCardTests.swift:41: error: -[FeatureCardTests testDraftWithoutTitle] : failed: caught error: \
                "valueNotFound(Swift.String, DecodingError.Context(codingPath: [CodingKeys(stringValue: "title")], \
                debugDescription: "Expected String value but found null instead."))"
                Test Case 'FeatureCardTests.testDraftWithoutTitle' failed (0.003 seconds).
                Executed 6 tests, with 1 failure (0 unexpected) in 0.021 seconds
                """
            let feature = """
                import Foundation

                struct Feature: Identifiable, Codable {
                    let id: String
                    let title: String
                    let createdAt: Date
                    var isPinned = false
                }
                """
            let uses = """
                Sources/Models/Feature.swift:3:struct Feature: Identifiable, Codable {
                Sources/Networking/FeedClient.swift:18:    func features() async throws -> [Feature] {
                Sources/Networking/FeedClient.swift:21:        return try decoder.decode([Feature].self, from: data)
                Sources/Views/FeatureCard.swift:4:    let feature: Feature
                Sources/Views/FeatureList.swift:9:    @State private var features: [Feature] = []
                Tests/FeatureCardTests.swift:12:        let feature = try decode(Feature.self, from: "draft.json")
                """
            let client = """
                import Foundation

                struct FeedClient {
                    let session: URLSession
                    let baseURL: URL

                    func features() async throws -> [Feature] {
                        let (data, _) = try await session.data(from: baseURL.appending(path: "features"))
                        var decoder = JSONDecoder()
                        decoder.dateDecodingStrategy = .iso8601
                        return try decoder.decode([Feature].self, from: data)
                    }
                }
                """
            let build = """
                Building for debugging...
                [1/6] Compiling FeatureKit Feature.swift
                [2/6] Compiling FeatureKit FeedClient.swift
                FeedClient.swift:19:13: warning: variable 'decoder' was never mutated; consider changing to 'let' constant
                [5/6] Emitting module FeatureKit
                Build complete! (6.48s)
                """
            let stat = """
                 Sources/Models/Feature.swift    | 3 ++-
                 Sources/Views/FeatureCard.swift | 7 ++++++-
                 2 files changed, 8 insertions(+), 2 deletions(-)
                """
            return [
                (420, "user_message", "transcript", said(
                    "Before we change the feature card: find everything that decodes `Feature`, and check the package "
                        + "still builds cleanly."), nil),
                (418, "agent_message", "transcript", reply("I'll find every use of `Feature` first, then build."), nil),
                (417, "tool_call", "hook", call("toolu_pk_a1", "Bash", .object([
                    "command": .string("rg -n \"Feature\\b\" Sources Tests --type swift"),
                    "description": .string("Find every use of Feature"),
                ])), nil),
                (416, "tool_result", "transcript", result("toolu_pk_a1", uses), nil),
                (414, "tool_call", "hook", call("toolu_pk_a2", "Read",
                    .object(["file_path": .string("\(folder)/Sources/Networking/FeedClient.swift")])), nil),
                (413, "tool_result", "transcript", result("toolu_pk_a2", client), nil),
                (411, "tool_call", "hook", call("toolu_pk_a3", "Bash", .object([
                    "command": .string("swift build"), "description": .string("Build the package"),
                ])), nil),
                (404, "tool_result", "transcript", result("toolu_pk_a3", build), nil),
                (402, "agent_message", "transcript", reply(
                    "Only `FeedClient` decodes it, with one `JSONDecoder`, and the tests decode a draft from "
                        + "`draft.json`. The build passes with one warning: `decoder` is never mutated. I'll make it a "
                        + "constant and commit that on its own."), nil),
                (400, "tool_call", "hook", call("toolu_pk_a4", "Edit", .object([
                    "file_path": .string("\(folder)/Sources/Networking/FeedClient.swift"),
                    "old_string": .string("        var decoder = JSONDecoder()\n"),
                    "new_string": .string("        let decoder = JSONDecoder()\n"),
                ])), nil),
                (399, "tool_result", "transcript", result(
                    "toolu_pk_a4", "The file \(folder)/Sources/Networking/FeedClient.swift has been updated successfully."), nil),
                (398, "tool_call", "hook", call("toolu_pk_a5", "Bash", .object([
                    "command": .string("swift build && git commit -qam \"Make the feed decoder a constant\" && git log --oneline -1"),
                    "description": .string("Build, then commit the fix"),
                ])), nil),
                (391, "tool_result", "transcript", result("toolu_pk_a5",
                    "Building for debugging...\nBuild complete! (2.31s)\n4c1e9a2 Make the feed decoder a constant"), nil),
                (390, "agent_message", "transcript", reply(
                    "The package builds with no warnings, and the fix is committed as `4c1e9a2`. `Feature` is decoded "
                        + "in one place, so making a field optional only touches the model and the views that read it."), nil),
                (390, "turn_complete", "hook", "{\"hook_event_name\":\"Stop\"}", nil),
                (95, "user_message", "transcript", said(
                    "The feature card crashes on drafts that have no title yet. Make the title optional, show "
                        + "\"Untitled\" for those, and add an optional subtitle under it."), nil),
                (93, "agent_message", "transcript", reply("I'll reproduce it with the card's tests first."), nil),
                (92, "tool_call", "hook", call("toolu_pk_1", "Bash", test), nil),
                (84, "tool_result", "transcript", result("toolu_pk_1", failing, failed: true), nil),
                (82, "agent_message", "transcript", reply(
                    "Drafts come back from the API with `\"title\": null`, and `Feature.title` is a non-optional "
                        + "`String`, so decoding throws before the card is drawn. I'll make it optional and give the "
                        + "card a fallback."), nil),
                (81, "tool_call", "hook", call("toolu_pk_2", "Read",
                    .object(["file_path": .string("\(folder)/Sources/Models/Feature.swift")])), nil),
                (80, "tool_result", "transcript", result("toolu_pk_2", feature), nil),
                (74, "tool_call", "hook", call("toolu_pk_3", "Edit", .object([
                    "file_path": .string("\(folder)/Sources/Models/Feature.swift"),
                    "old_string": .string("    let title: String\n"),
                    "new_string": .string("    let title: String?\n    let subtitle: String?\n"),
                ])), nil),
                (73, "tool_result", "transcript",
                 result("toolu_pk_3", "The file \(folder)/Sources/Models/Feature.swift has been updated successfully."), nil),
                (66, "tool_call", "hook", call("toolu_pk_4", "Edit", .object([
                    "file_path": .string("\(folder)/Sources/Views/FeatureCard.swift"),
                    "old_string": .string("            Text(feature.title)\n                .font(.headline)\n"),
                    "new_string": .string(
                        "            Text(feature.title ?? \"Untitled\")\n                .font(.headline)\n"
                            + "            if let subtitle = feature.subtitle {\n                Text(subtitle)\n"
                            + "                    .font(.subheadline)\n                    .foregroundStyle(.secondary)\n"
                            + "            }\n"),
                ])), nil),
                (65, "tool_result", "transcript",
                 result("toolu_pk_4", "The file \(folder)/Sources/Views/FeatureCard.swift has been updated successfully."), nil),
                (64, "tool_call", "hook", call("toolu_pk_5", "Bash", test), nil),
                (55, "tool_result", "transcript", result("toolu_pk_5",
                    "Building for debugging...\nBuild complete! (3.87s)\nTest Suite 'FeatureCardTests' passed.\n"
                        + "Executed 6 tests, with 0 failures (0 unexpected) in 0.018 seconds"), nil),
                (54, "tool_call", "hook", call("toolu_pk_6", "Bash", .object(["command": .string("git diff --stat")])), nil),
                (53, "tool_result", "transcript", result("toolu_pk_6", stat), nil),
                (50, "agent_message", "transcript", reply(
                    "Fixed. `Feature.title` is now `String?` and there is a new optional `subtitle`; the card shows "
                        + "\"Untitled\" when a draft has no title and draws the subtitle in secondary text under it "
                        + "when there is one. All 6 `FeatureCardTests` pass, including `testDraftWithoutTitle`."), nil),
                (50, "turn_complete", "hook", "{\"hook_event_name\":\"Stop\"}", nil),
            ]
        }

        /// `fx-2`: a finished Codex turn, as ccd files Codex's items: the prompt, a test command with its output, the
        /// reply.
        private static func codexTurn(_ entry: Entry) -> [Line] {
            let turn = "01a2picker0000codex0000000002"
            let command = "/bin/zsh -lc 'npm test -- checkout'"
            let call = JSONValue.object([
                "command": .string(command),
                "command_actions": .array([.object(["command": .string("npm test -- checkout"), "type": .string("unknown")])]),
                "cwd": .string("/Users/jordan/code/\(entry.project)"), "tool": .string("command_execution"),
            ])
            let output = """
                PASS src/checkout/retry.test.ts
                  ✓ retries a 502 up to three times (412 ms)
                  ✓ gives up after the third attempt (6 ms)
                  ✓ never retries a 4xx (2 ms)

                Tests: 3 passed, 3 total
                """
            let result = JSONValue.object([
                "aggregated_output": .string(output), "command": .string(command), "duration_ms": .int(2140),
                "exit_code": .int(0), "interrupted": .bool(false), "status": .string("completed"),
                "tool": .string("command_execution"),
            ])
            func text(_ value: String) -> String { "{\"interrupted\":false,\"text\":\(Fixtures.quoted(value))}" }
            return [
                (420, "user_message", "codex", text(
                    "Checkout fails outright when the payment gateway answers 502. Retry it up to three times with "
                        + "backoff, and never retry a 4xx."), turn),
                (360, "tool_call", "codex", call.canonicalJSONString, turn),
                (357, "tool_result", "codex", result.canonicalJSONString, turn),
                (350, "agent_message", "codex", text(
                    "The gateway call in `chargeCard` is now wrapped in `withRetry`: three attempts, 200 ms backoff "
                        + "doubling each time, on 502 and 503 only. The three new tests pass."), turn),
                (350, "turn_complete", "codex",
                 #"{"completed_at":1796000000,"duration_ms":70120,"error":null,"started_at":1795999930,"status":"completed"}"#,
                 turn),
            ] + (rungs ? [(340, "codex_settings", "codex", planReport, nil)] : [])
        }

        /// Codex's report that the run, in Full Access, has been put in Plan: it keeps the sandbox it was entered with.
        private static let planReport =
            #"{"approval_policy":"never","collaboration_mode":"plan","effort":null,"model":"gpt-6-luna","sandbox":"dangerFullAccess"}"#

        /// The ACP runs: one finished turn each, as ccd files an ACP agent's: the prompt, the reply, the turn's end.
        private static func acpTurn(_ entry: Entry) -> [Line] {
            let (ago, prompt, answer): (Double, String, String) =
                switch entry.agent {
                case .antigravity: (720,
                    "The usage charts are unreadable in dark mode. Make them follow the system appearance.",
                    "The charts now take their colors from the theme tokens instead of fixed hex values, so they follow "
                        + "the system appearance. I checked both modes on the Usage and Billing pages.")
                case .opencode: (1500,
                    "The nightly import takes 40 minutes. Find out where the time goes.",
                    "Most of it is one INSERT per row. Batching them 500 at a time inside a transaction brings the "
                        + "import of last night's file down from 38 minutes to 4.")
                case .hermes: (2400,
                    "Find and fix the broken links in the guides.",
                    "Fixed 14 links across 6 guides: 11 pointed at pages moved under /reference, 3 at a removed "
                        + "anchor. The link checker now reports none.")
                case .copilot: (3600,
                    "Rotate the token signing keys and keep the old one valid for a day.",
                    "Added a second key to the JWKS with a 24-hour overlap. New tokens are signed with the new key; "
                        + "the old one is dropped by the cleanup job tomorrow.")
                case .grok: (7200,
                    "Product search finds nothing for small typos like \"hedphones\". Make it tolerant.",
                    "Search now allows one edit for terms of 4 to 7 letters and two for longer ones. \"hedphones\" "
                        + "finds Headphones, and exact matches still rank first.")
                case .qwenCode: (10800,
                    "Dates with a timezone offset lose the offset when parsed. Fix it.",
                    "The parser now keeps the offset when it reads an ISO 8601 date. Added tests for +05:30, -08:00 "
                        + "and Z; all 42 tests pass.")
                default: (18000,
                    "Draft the release notes for 2.4 from the merged pull requests.",
                    "Drafted RELEASE_NOTES.md for 2.4: 9 features, 14 fixes and 2 deprecations, grouped by area, "
                        + "each linking its pull request.")
                }
            let turn = "picker-\(entry.id)-turn-1"
            func text(_ value: String) -> String { "{\"text\":\(Fixtures.quoted(value))}" }
            return [
                (ago, "user_message", "daemon", text(prompt), nil),
                (ago - 40, "agent_message", "acp", text(answer), turn),
                (ago - 40, "turn_complete", "acp", #"{"stop_reason":"end_turn"}"#, turn),
            ]
        }

        /// `fx-1`'s uncommitted change, as `git diff` prints it: the two edits its turn made.
        static let diffText = """
            diff --git a/Sources/Models/Feature.swift b/Sources/Models/Feature.swift
            index 3c1d2e4..8a9f0b1 100644
            --- a/Sources/Models/Feature.swift
            +++ b/Sources/Models/Feature.swift
            @@ -3,6 +3,7 @@ import Foundation
             struct Feature: Identifiable, Codable {
                 let id: String
            -    let title: String
            +    let title: String?
            +    let subtitle: String?
                 let createdAt: Date
                 var isPinned = false
             }
            diff --git a/Sources/Views/FeatureCard.swift b/Sources/Views/FeatureCard.swift
            index 7b2e5f0..c41d9a3 100644
            --- a/Sources/Views/FeatureCard.swift
            +++ b/Sources/Views/FeatureCard.swift
            @@ -12,7 +12,11 @@ struct FeatureCard: View {
                 var body: some View {
                     VStack(alignment: .leading, spacing: 4) {
            -            Text(feature.title)
            +            Text(feature.title ?? "Untitled")
                             .font(.headline)
            +            if let subtitle = feature.subtitle {
            +                Text(subtitle)
            +                    .font(.subheadline)
            +                    .foregroundStyle(.secondary)
            +            }
                     }
                 }
             }

            """

        static var diffJSON: String {
            "{\"type\":\"diff\",\"session_id\":\"fx-1\",\"truncated\":false,"
                + "\"captured_at\":\"2026-12-09T09:14:02.104Z\",\"unified\":\(Fixtures.quoted(diffText))}"
        }
    }
#endif
