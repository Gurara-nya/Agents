"""Static provider presets for AgentsHost's inline composer; live availability is queried separately."""

from copy import deepcopy

STYLES = ("concise", "balanced", "prompt_enhance")
EFFORTS = ("auto", "none", "minimal", "low", "medium")
MODES = ("group", "direct", "fanout", "discuss", "relay")
BOUNDS = {
    "debounceMs": (100, 1200),
    "minChars": (1, 10),
    "maxTokens": (24, 240),
    "temperature": (0.0, 1.2),
    "topP": (0.1, 1.0),
    "timeoutSec": (3.0, 20.0),
    "contextTurns": (0, 16),
}
DEFAULTS = {
    "enabled": True,
    "provider": "openai",
    "style": "balanced",
    "debounceMs": 260,
    "minChars": 2,
    "maxTokens": 96,
    "temperature": 0.25,
    "topP": 1.0,
    "reasoningEffort": "auto",
    "timeoutSec": 8.5,
    "contextTurns": 6,
    "includeWorkspaceFiles": True,
    "autoTriggerAfterAccept": True,
    "customPromptHint": "",
    "proxyUrl": "",
}


def models(*entries):
    return [{"id": mid, "tag": tag, "desc": desc} for mid, tag, desc in entries]


PRESETS = {
    "deepseek": (
        "DeepSeek",
        "https://api.deepseek.com/v1",
        "https://api-docs.deepseek.com/",
        models(("deepseek-chat", "对话", "DeepSeek 对话模型")),
    ),
    "siliconflow": (
        "硅基流动",
        "https://api.siliconflow.cn/v1",
        "https://cloud.siliconflow.cn/models",
        models(
            ("Qwen/Qwen2.5-7B-Instruct", "轻量", "Qwen 指令模型"),
            ("Qwen/Qwen3-8B", "均衡", "Qwen3 指令模型"),
        ),
    ),
    "aliyun": (
        "阿里云百炼",
        "https://dashscope.aliyuncs.com/compatible-mode/v1",
        "https://help.aliyun.com/zh/model-studio/models",
        models(("qwen-turbo", "快速", "通义千问 Turbo"), ("qwen-plus", "均衡", "通义千问 Plus")),
    ),
    "openrouter": (
        "OpenRouter",
        "https://openrouter.ai/api/v1",
        "https://openrouter.ai/models",
        models(
            ("openai/gpt-4o-mini", "轻量", "GPT-4o mini"),
            ("google/gemini-2.5-flash-lite", "快速", "Gemini Flash-Lite"),
        ),
    ),
    "groq": (
        "Groq",
        "https://api.groq.com/openai/v1",
        "https://console.groq.com/docs/models",
        models(
            ("llama-3.1-8b-instant", "快速", "Llama Instant"),
            ("llama-3.3-70b-versatile", "通用", "Llama Versatile"),
        ),
    ),
    "custom": (
        "自定义",
        "",
        "https://platform.openai.com/docs/api-reference/chat",
        models(("gpt-4o-mini", "示例", "填写网关实际提供的模型 ID")),
    ),
}
PROVIDERS = {
    "openai": {
        "label": "OpenAI (GPT)",
        "docsUrl": "https://platform.openai.com/docs/models",
        "defaultBaseUrl": "https://api.openai.com/v1",
        "defaultModel": "gpt-5.4-mini",
        "models": models(
            ("gpt-5.4-mini", "极速强推", "轻量行内续写"),
            ("gpt-5.4-nano", "轻量", "短词组和低延迟续写"),
            ("gpt-5-mini", "均衡", "支持 minimal 推理"),
            ("gpt-4.1-mini", "通用", "非推理模型"),
            ("gpt-4o-mini", "兼容", "非推理对话模型"),
            ("gpt-5.4", "旗舰", "复杂上下文"),
        ),
    },
    "gemini": {
        "label": "Google Gemini",
        "docsUrl": "https://ai.google.dev/gemini-api/docs/models",
        "defaultBaseUrl": "https://generativelanguage.googleapis.com/v1beta",
        "defaultModel": "gemini-2.5-flash-lite",
        "models": models(
            ("gemini-2.5-flash-lite", "轻量", "Flash-Lite 续写"),
            ("gemini-2.5-flash", "均衡", "Flash 续写"),
            ("gemini-2.0-flash-lite", "兼容", "2.0 Flash-Lite"),
            ("gemini-2.0-flash", "兼容", "2.0 Flash"),
        ),
    },
    "openai_compat": {
        "label": "OpenAI 兼容 API",
        "docsUrl": "https://platform.openai.com/docs/api-reference/chat",
        "defaultBaseUrl": PRESETS["deepseek"][1],
        "defaultModel": "deepseek-chat",
        "presets": {
            pid: {"label": label, "baseUrl": url, "docsUrl": docs, "models": entries}
            for pid, (label, url, docs, entries) in PRESETS.items()
        },
    },
    "ollama": {
        "label": "本地 Ollama",
        "docsUrl": "https://ollama.com/library",
        "defaultBaseUrl": "http://127.0.0.1:11434",
        "defaultModel": "qwen2.5:1.5b",
        "models": models(
            ("qwen2.5:1.5b", "本地轻量", "Qwen 1.5B"),
            ("qwen2.5-coder:1.5b", "代码", "代码标识符续写"),
            ("qwen3:1.7b", "轻量", "Qwen3"),
            ("gemma3:1b", "轻量", "Gemma 1B"),
        ),
    },
}


def catalog():
    return {"providers": deepcopy(PROVIDERS), "styles": list(STYLES), "reasoningEfforts": list(EFFORTS)}


def defaults():
    profiles = {
        name: {"baseUrl": p["defaultBaseUrl"], "model": p["defaultModel"]} for name, p in PROVIDERS.items()
    }
    profiles["openai_compat"]["preset"] = "deepseek"
    return {**DEFAULTS, "providers": profiles}
