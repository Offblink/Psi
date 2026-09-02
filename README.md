# Psi

> 一个零依赖的 Windows PowerShell 原生 AI 编程助手。  
> 读作 sai 或 p-sai（Ψ）—— 既是 PowerShell 的缩写，又形似心理学的希腊字母，因为 AI agent 说到底就是在揣摩意图。

---

## 这是什么？

一个实验项目。我只是好奇 AI coding agent 底层怎么实现的，于是用 PowerShell 从零搓了一个。功能不多，性能不高，更谈不上生产级。但它不需要 Node、不需要 Python、不需要 Docker——只要 Windows + PowerShell 就能跑。

有一点需要明确：**Psi 只是一个 harness（躯壳），不是一个 agent**。它没有自己的名字，没有自己的智能。对话里那个能写代码、能搜网页、能读文件的"它"，灵魂来自背后的大模型。我们不应该抢大模型的功劳。

## 为什么用浏览器？

因为终端里渲染 Markdown 太痛苦了，我想看带语法高亮的代码块。虽然我知道这一点也不极客😭

## 有什么特别的？

**PowerShell 原生**。整个东西——HTTP 服务器、流式 API 客户端、文件对话框、会话存储——全在一个 `.ps1` 文件里，零外部依赖（除了从 CDN 加载 `marked.js` 渲染 Markdown）。大约 900 行，一个下午就能读完。

尽管 PowerShell 是出了名的引号地狱、转义噩梦、管道玄学、变量作用域黑洞——但在这个项目里，这些坑都已踩过填平，不再是 bug。

轻是它的缺点，也是它的优点。如果你想在一台 Windows 主机上快速配置一个小 agent——不用装 Node、不用拉 Docker、不用配 Python 环境——那么 Psi 无疑是一个很不错的选择。

## 功能

- **对接任何 OpenAI 兼容 API**（DeepSeek、OpenAI、Groq 等）
- **8 个内置工具**：read、write、edit、bash、glob、grep、web（抓取网页）、web_search（Brave 搜索）
- **流式输出**：工具调用可视化
- **会话管理**：重命名、删除、搜索
- **文件浏览**：原生 Windows 文件对话框插入路径
- **智能滚动**：翻看历史时不跟着新 token 跳回底部
- **首次配置**：自动检测未设置 API key，弹窗引导配置

## 快速开始

1. 双击 `agent.cmd`（或在目录下执行 `powershell -File agent.ps1`）
2. 如果还没配置 API key，会自动弹出配置窗口
3. 填写 endpoint、API key、model，保存到 `config.json`
4. 开始对话

终端单次问答：

```powershell
.\agent "解释一下这段代码"
```

## 配置

编辑 `config.json` 或用应用内的配置弹窗：

```json
{
    "api_key": "sk-...",
    "endpoint": "https://api.deepseek.com/v1/chat/completions",
    "model": "deepseek-v4-pro"
}
```

## 局限

- **性能**——它是 PowerShell，请控制预期
- **无暗色模式**——刻意为之，只有浅色主题
- **搜索** 走 Brave Search，可能被限流（原因见下）
- **渲染顺序**——消息渲染可能会乱，但是我不想维护了😑
- **纯英文环境**——虽然作者母语是中文，但纯英文环境反而更有助于专注

## 搜索方案对比

最初用的是 DuckDuckGo 的 HTML Lite 版（`html.duckduckgo.com`），但它对所有非浏览器请求弹验证码。Google 也一样——主站纯 JS 渲染，裸 HTTP 拿不到结果。

| 方案 | 能否直接用 | 问题 |
|------|:--:|------|
| DDG HTML Lite | ❌ | CAPTCHA 拦截 |
| DDG 主站 | ❌ | JS 渲染，无结果 |
| Google | ❌ | JS 渲染 + 反爬 |
| SearXNG 公共实例 | ❌ | 429 / 超时 |
| **Brave Search** | ✅ | 服务端渲染，HTML 里直接有结果 |

Brave Search 是唯一一个能在 `Invoke-RestMethod` 裸请求下正常返回搜索结果的引擎。它的索引独立于 Google/Bing，不追踪用户，而且目前对 bot 检测相对宽松。

## 为什么做这个？

因为我能。也因为有时候理解一个东西最好的方式，就是亲手做一个更烂的版本。
