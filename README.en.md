# Psi

> A zero-dependency coding agent harness for Windows PowerShell.  
> Pronounced "sai" or "p-sai" (Ψ) — short for PowerShell, shaped like the Greek letter for psychology, because all an agent really does is try to understand intent.

---

## What is this?

An experimental project. I was curious how AI coding agents work under the hood, so I built one from scratch in PowerShell. It's not feature-packed, it's not fast, and it's definitely not production-grade. But it runs on nothing but Windows + PowerShell — no Node, no Python, no Docker.

One thing to be clear about: **Psi is just a harness, not an agent**. It has no name, no intelligence of its own. The thing in the chat that writes code, searches the web, and reads files — its soul comes from the LLM behind it. We shouldn't steal the model's credit.

## Why a browser UI?

Because rendering Markdown in a terminal is painful and I wanted readable code blocks. Yes, I know that makes it less hardcore. No, I'm not sorry.

## What makes it different?

It's **PowerShell-native**. The entire thing — HTTP server, streaming API client, file dialog, session storage — is one `.ps1` file with zero external dependencies (okay, one CDN call for `marked.js` to render Markdown). It's about 900 lines. You can read the whole thing in an afternoon.

Yes, PowerShell is infamous for its quoting hell, escape-sequence nightmares, pipeline voodoo, and variable-scope black holes. In this project, those minefields have been walked through and defused — no longer bugs.

Lightweight is both its weakness and its strength. If you need to spin up a small agent on a Windows machine — no Node install, no Docker pull, no Python venv — Psi is a solid choice.

## Features

- **Chat with any OpenAI-compatible API** (DeepSeek, OpenAI, Groq, etc.)
- **8 built-in tools**: read, write, edit, bash, glob, grep, web (fetch), web_search (Brave)
- **Streaming responses** with tool call visualization
- **Session management** with rename, delete, and search
- **File browser** — native Windows file dialog for path insertion
- **Smart scroll** — doesn't yank you back to the bottom mid-read
- **First-run config modal** — auto-detects missing API key and prompts for setup

## Quick start

1. Double-click `agent.cmd` (or run `powershell -File agent.ps1` from the directory)
2. If you haven't configured an API key, the modal will pop up
3. Fill in your endpoint, API key, and model — config is saved to `config.json`
4. Start chatting

Or single-shot from the terminal:

```powershell
.\agent "explain this code"
```

## Configuration

Edit `config.json` or use the in-app modal:

```json
{
    "api_key": "sk-...",
    "endpoint": "https://api.deepseek.com/v1/chat/completions",
    "model": "deepseek-v4-pro"
}
```

## Limitations

- **English-only** — the author's native language is Chinese, but an English-only environment helps maintain focus
- **No auth** — only accessible from localhost
- **No dark mode** — this is intentional, light theme only
- **Web search** uses Brave Search; it may rate-limit you (see below)
- **Performance** — it's PowerShell. Manage your expectations.

## Search: Why Brave?

Initially used DuckDuckGo's HTML Lite endpoint (`html.duckduckgo.com`), but it now CAPTCHAs all non-browser requests. Google's main site is JS-rendered — bare HTTP gets nothing.

| Option | Works? | Issue |
|--------|:--:|-------|
| DDG HTML Lite | ❌ | CAPTCHA |
| DDG main site | ❌ | JS-rendered, no results |
| Google | ❌ | JS-rendered + anti-bot |
| SearXNG public instances | ❌ | 429 / timeout |
| **Brave Search** | ✅ | Server-rendered, results in raw HTML |

Brave Search is the only engine that returns actual search results from a bare `Invoke-RestMethod` call. It has an independent index (not Google/Bing), doesn't track users, and is currently relatively lenient on bot detection.

## Why?
