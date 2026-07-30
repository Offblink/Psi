# ============================================================================
#  Psi — a zero-dependency coding agent harness for Windows PowerShell
#  Usage: .\agent                   (console interactive)
#         .\agent "query"           (console single-shot)
#         .\agent --web             (browser UI)
# ============================================================================

# ---- config (config.json > env vars) ---------------------------------------
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$ConfigPath = Join-Path $ScriptDir "config.json"

$DEFAULTS = @{
    api_key  = "sk-your-key-here"
    endpoint = "https://api.openai.com/v1/chat/completions"
    model    = "deepseek-v4-pro"
}

if (Test-Path $ConfigPath) {
    try {
        $cfg = Get-Content $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($cfg.api_key)  { $DEFAULTS.api_key  = $cfg.api_key }
        if ($cfg.endpoint) { $DEFAULTS.endpoint = $cfg.endpoint }
        if ($cfg.model)    { $DEFAULTS.model    = $cfg.model }
        if ($cfg.system_prompt) { $DEFAULTS.system_prompt = $cfg.system_prompt }
    } catch {
        Write-Host "WARNING: config.json parse error: $_" -ForegroundColor Yellow
    }
}

$API_KEY  = if ($env:OPENAI_API_KEY)  { $env:OPENAI_API_KEY  } else { $DEFAULTS.api_key }
$ENDPOINT = if ($env:OPENAI_ENDPOINT) { $env:OPENAI_ENDPOINT } else { $DEFAULTS.endpoint }
$MODEL    = if ($env:OPENAI_MODEL)    { $env:OPENAI_MODEL    } else { $DEFAULTS.model }

# Force TLS 1.2 for Invoke-RestMethod calls
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
$MAX_TOOL_ROUNDS = 25
$BASH_TIMEOUT    = 120
$WEB_PORT        = (Get-Random -Minimum 8765 -Maximum 8965)

# ---- system prompt ---------------------------------------------------------
$SYSTEM_PROMPT = @'
You are a coding assistant. You have tools to read, write, edit files, run
shell commands, search code, and access the web. Core rules:

- Be concise. Lead with the answer, then evidence.
- NEVER ask for permission — just do the work.
- BEFORE any task: use `glob` to see directory structure. NEVER `bash dir` or `bash ls`.
- To find files or code: use `grep`. NEVER `bash find` or `bash findstr`.
- To read a file: use `read`. NEVER `bash type` or `bash cat`.
- To edit: use `edit`. NEVER `bash echo >` to overwrite files.
- `bash` is ONLY for: running programs, builds, tests, git, pip, npm, python, etc.
- When editing, match the existing code style. Use the edit tool (old_string /
  new_string) for surgical changes, not rewrite the whole file.
- When you need up-to-date information, use `web_search` to find sources,
  then `web` to read the full pages you need.

- Tool output is truncated at ~8000 chars. Plan reads accordingly.
- After completing a task, summarize what you did.
- NEVER fabricate file contents or command output.
- If a tool returns no results or an error, try a different approach —
  don't just give up. Use `glob` with different patterns, or `bash dir`,
  or try `web_search` if the answer might be online.

- When answering in the browser, use full markdown: code blocks, lists, bold, etc.
'@

if ($DEFAULTS.ContainsKey("system_prompt") -and $DEFAULTS.system_prompt) {
    $SYSTEM_PROMPT = $DEFAULTS.system_prompt
}

# ---- tool definitions (OpenAI function-calling format) ---------------------
$TOOL_DEFS = @(
    @{ type="function"; function=@{ name="read";  description="Read a file (.txt, .md, .json, .docx, etc). Append `:N` for single line, `:N-M` for range. docx files auto-extract text."; parameters=@{ type="object"; properties=@{ path=@{ type="string"; description="File path, optionally with :N or :N-M line selector" } }; required=@("path") } } }
    @{ type="function"; function=@{ name="write"; description="Create or overwrite a file."; parameters=@{ type="object"; properties=@{ path=@{ type="string" }; content=@{ type="string" } }; required=@("path","content") } } }
    @{ type="function"; function=@{ name="edit";  description="Replace old_string with new_string in a file. old_string must match exactly and be unique."; parameters=@{ type="object"; properties=@{ path=@{ type="string" }; old_string=@{ type="string" }; new_string=@{ type="string" } }; required=@("path","old_string","new_string") } } }
    @{ type="function"; function=@{ name="bash";  description="Run a command in cmd.exe. Timeout: $BASH_TIMEOUT seconds. Output truncated."; parameters=@{ type="object"; properties=@{ command=@{ type="string" }; cwd=@{ type="string"; description="Working directory (optional)" } }; required=@("command") } } }
    @{ type="function"; function=@{ name="glob";  description="Find files by pattern (e.g. *.ps1). Returns paths newest-first."; parameters=@{ type="object"; properties=@{ pattern=@{ type="string" }; path=@{ type="string"; description="Base directory (default: current)" } }; required=@("pattern") } } }
    @{ type="function"; function=@{ name="grep";  description="Search files with a regex pattern. Returns file:line:match."; parameters=@{ type="object"; properties=@{ pattern=@{ type="string" }; path=@{ type="string"; description="File or directory (default: current)" } }; required=@("pattern") } } }
    @{ type="function"; function=@{ name="web";       description="Fetch a web page and return its text content. Use this to read documentation, articles, or any URL."; parameters=@{ type="object"; properties=@{ url=@{ type="string"; description="Full URL to fetch" } }; required=@("url") } } }
    @{ type="function"; function=@{ name="web_search";description="Search the web via Brave Search. Returns titles, URLs, and snippets."; parameters=@{ type="object"; properties=@{ query=@{ type="string"; description="Search query" } }; required=@("query") } } }
)

# ---- helpers ---------------------------------------------------------------
function Truncate-Output { param([string]$t, [int]$m=8000); if($t.Length -le $m){return $t}; $h=[math]::Floor($m/2); return $t.Substring(0,$h)+"`n... [truncated "+($t.Length-$m)+" chars] ...`n"+$t.Substring($t.Length-$h) }
function Format-Error { param([string]$m); return "ERROR: $m" }

# ---- session storage -------------------------------------------------------
$SESSIONS_DIR = Join-Path $ScriptDir "sessions"

function Ensure-SessionsDir { if (-not (Test-Path $SESSIONS_DIR)) { New-Item -ItemType Directory $SESSIONS_DIR -Force | Out-Null } }

function Get-SessionTitle { param([array]$Msgs)
    foreach ($m in $Msgs) { if ($m.role -eq "user") { $t = ($m.content -replace '\s+', ' ').Trim(); if ($t.Length -gt 50) { $t = $t.Substring(0, 47) + "..." }; return $t } }
    return "(empty)"
}

function New-SessionId { (Get-Date -Format "yyyyMMdd-HHmmss") }

function List-Sessions {
    Ensure-SessionsDir
    $files = Get-ChildItem $SESSIONS_DIR -Filter "*.json" | Sort-Object LastWriteTime -Descending
    $result = @()
    foreach ($f in $files) {
        try {
            $s = Get-Content $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
            $result += @{ id=$s.id; title=$s.title; created=$s.created; updated=$s.updated; msgCount=$s.messages.Count; path=$f.FullName }
        } catch {}
    }
    return $result
}

function Save-Session {
    param([string]$Id, [string]$Title, [array]$Messages)
    Ensure-SessionsDir
    $obj = @{ id=$Id; title=$Title; created=(Get-Date -Format "yyyy-MM-ddTHH:mm:ss"); updated=(Get-Date -Format "yyyy-MM-ddTHH:mm:ss"); messages=@($Messages) }
    # preserve created date if updating
    $fpath = Join-Path $SESSIONS_DIR "$Id.json"
    if (Test-Path $fpath) {
        try { $old = Get-Content $fpath -Raw -Encoding UTF8 | ConvertFrom-Json; $obj.created = $old.created } catch {}
    }
    $obj | ConvertTo-Json -Depth 10 | Set-Content $fpath -Encoding UTF8
}

function Load-Session {
    param([string]$Id)
    $fpath = Join-Path $SESSIONS_DIR "$Id.json"
    if (-not (Test-Path $fpath)) { return $null }
    try { return Get-Content $fpath -Raw -Encoding UTF8 | ConvertFrom-Json }
    catch { return $null }
}

function Delete-Session {
    param([string]$Id)
    $fpath = Join-Path $SESSIONS_DIR "$Id.json"
    if (Test-Path $fpath) { Remove-Item $fpath -Force }
}


# ---- script-scoped output dispatcher ---------------------------------------
# Console default: writes to host. Web mode replaces this.
$script:Out = {
    param($Type, $Data)
    switch ($Type) {
        "text"           { Write-Host -NoNewline $Data }
        "newline"        { Write-Host "" }
        "reasoning_start"{ Write-Host "" }
        "reasoning"      { Write-Host -NoNewline $Data -ForegroundColor DarkGray }
        "reasoning_end"  { Write-Host "" }
        "tool_start"     { Write-Host "  [$($Data['name'])]" -NoNewline -ForegroundColor Yellow; if($Data['args']){Write-Host " $($Data['args'])" -NoNewline -ForegroundColor DarkYellow} }
        "tool_result"    { Write-Host "`n$($Data['content'])" -ForegroundColor DarkGray }
        "error"          { Write-Host "`n[ERROR: $Data]" -ForegroundColor Red }
    }
}
function Out-Text      { & $script:Out "text"    $args[0] }
function Out-Newline   { & $script:Out "newline" "" }
function Out-ReasoningStart { & $script:Out "reasoning_start" "" }
function Out-Reasoning      { & $script:Out "reasoning" $args[0] }
function Out-ReasoningEnd   { & $script:Out "reasoning_end" "" }
function Out-Tool      { & $script:Out "tool_start" @{name=$args[0]; args=$args[1]; id=$args[2]} }
function Out-Result    { & $script:Out "tool_result" @{content=$args[0]; id=$args[1]} }
function Out-Error     { & $script:Out "error" $args[0] }

# ---- tool implementations --------------------------------------------------
function Invoke-Read  { param([string]$Path)
    try {
        $lr=$null; if($Path -match '^(.+):(\d+)(?:-(\d+))?$'){ $Path=$Matches[1]; $s=[int]$Matches[2]; $e=if($Matches[3]){[int]$Matches[3]}else{$s}; $lr=@($s,$e) }
        if(-not (Test-Path $Path -PathType Leaf)){ return Format-Error "File not found: $Path" }
        # docx: extract text from ZIP
        if ($Path -match '\.docx$') {
            Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
            $zip = [System.IO.Compression.ZipFile]::OpenRead($Path)
            $entry = $zip.GetEntry("word/document.xml")
            if (-not $entry) { $zip.Dispose(); return Format-Error "Not a valid docx: missing word/document.xml" }
            $stream = $entry.Open(); $sr = [System.IO.StreamReader]::new($stream, [System.Text.Encoding]::UTF8)
            $xml = $sr.ReadToEnd(); $sr.Dispose(); $zip.Dispose()
            # Split paragraphs, then extract <w:t> text from each
            $paras = $xml -split '</w:p>'
            $sb = [System.Text.StringBuilder]::new(); $ln = 1
            foreach ($p in $paras) {
                $texts = [regex]::Matches($p, '<w:t[^>]*>([^<]*)</w:t>')
                $line = ""; foreach ($t in $texts) { $line += $t.Groups[1].Value }
                $line = $line.Trim()
                if ($line) { [void]$sb.AppendLine("$($ln):$line"); $ln++ }
            }
            return Truncate-Output $sb.ToString().TrimEnd() 20000
        }
        $c=Get-Content $Path -Raw -ErrorAction Stop
        if($lr){ $lns=$c -split "`r?`n"; $s=[math]::Max(0,$lr[0]-1); $e=[math]::Min($lns.Count-1,$lr[1]-1)
            if($s -ge $lns.Count){ return Format-Error "Line $($lr[0]) past end ($($lns.Count) lines)" }
            $sb=[System.Text.StringBuilder]::new(); for($i=$s;$i -le $e;$i++){[void]$sb.AppendLine("$($i+1):$($lns[$i])")}; return $sb.ToString().TrimEnd() }
        $lns=$c -split "`r?`n"; $sb=[System.Text.StringBuilder]::new()
        for($i=0;$i -lt $lns.Count;$i++){[void]$sb.AppendLine("$($i+1):$($lns[$i])")}
        return Truncate-Output $sb.ToString().TrimEnd() 20000
    } catch { return Format-Error $_.Exception.Message }
}

function Invoke-Write { param([string]$Path,[string]$Content)
    try {
        $d=Split-Path $Path -Parent; if($d -and -not (Test-Path $d)){ New-Item -ItemType Directory $d -Force|Out-Null }
        Set-Content $Path $Content -Encoding UTF8 -ErrorAction Stop
        return "Wrote $Path ($((Get-Item $Path).Length) bytes)"
    } catch { return Format-Error $_.Exception.Message }
}

function Invoke-Edit  { param([string]$Path,[string]$OldString,[string]$NewString)
    try {
        if(-not (Test-Path $Path -PathType Leaf)){ return Format-Error "File not found: $Path" }
        $c=Get-Content $Path -Raw -Encoding UTF8 -ErrorAction Stop
        $cnt=([regex]::Matches($c,[regex]::Escape($OldString))).Count
        if($cnt -eq 0){ return Format-Error "old_string not found in $Path" }
        if($cnt -gt 1){ return Format-Error "old_string matches $cnt times 鈥?must be unique. Include more context." }
        Set-Content $Path ($c.Replace($OldString,$NewString)) -Encoding UTF8 -NoNewline -ErrorAction Stop
        return "Edited $Path (1 replacement)"
    } catch { return Format-Error $_.Exception.Message }
}

function Invoke-Bash  { param([string]$Command,[string]$Cwd)
    try {
        $tmpBat = [System.IO.Path]::GetTempFileName() + ".bat"
        "chcp 65001 >nul`r`n$Command" | Set-Content $tmpBat -Encoding ASCII
        $psi=New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName="cmd.exe"; $psi.Arguments="/c `"$tmpBat`""; $psi.RedirectStandardOutput=$true; $psi.RedirectStandardError=$true
        $psi.UseShellExecute=$false; $psi.CreateNoWindow=$true
        $psi.StandardOutputEncoding=[System.Text.Encoding]::UTF8; $psi.StandardErrorEncoding=[System.Text.Encoding]::UTF8
        if($Cwd){ $psi.WorkingDirectory=$Cwd }
        $proc=[System.Diagnostics.Process]::Start($psi)
        $out=$proc.StandardOutput.ReadToEnd(); $err=$proc.StandardError.ReadToEnd()
        if(-not $proc.WaitForExit($BASH_TIMEOUT*1000)){ $proc.Kill(); Remove-Item $tmpBat -Force -ErrorAction SilentlyContinue; return Format-Error "Timed out after ${BASH_TIMEOUT}s" }
        Remove-Item $tmpBat -Force -ErrorAction SilentlyContinue
        $r=""; if($out){$r+=$out}; if($err){if($r){$r+="`n[stderr]`n"};$r+=$err}
        if(-not $r){$r="(no output)"}; if($proc.ExitCode -ne 0){$r+="`n[exit: $($proc.ExitCode)]"}
        return Truncate-Output $r
    } catch { return Format-Error $_.Exception.Message }
}

function Invoke-Glob  { param([string]$Pattern,[string]$Path)
    try {
        if(-not $Path){$Path="."}; if(-not (Test-Path $Path)){ return Format-Error "Directory not found: $Path" }
        # Normalize: **/*.ext -> *.ext, **/* -> *.*, **/foo -> *foo*
        $filter = $Pattern -replace '^\*\*/?\*?', '*' -replace '^\*\*/', '*'
        if ($filter -eq '*') { $filter = '*.*' }
        $f=Get-ChildItem $Path -Recurse -File -Filter $filter -ErrorAction SilentlyContinue|Sort LastWriteTime -Desc|Select -First 50|%{
            $rel=Resolve-Path -Relative $_.FullName; $sz=if($_.Length -gt 1MB){"$([math]::Round($_.Length/1MB,1))MB"}elseif($_.Length -gt 1KB){"$([math]::Round($_.Length/1KB,1))KB"}else{"$($_.Length)B"}; "$rel  ($sz)" }
        if(-not $f){return "(no files matched $Pattern)"}; return ($f -join "`n")
    } catch { return Format-Error $_.Exception.Message }
}

function Invoke-Grep  { param([string]$Pattern,[string]$Path)
    try {
        if(-not $Path){$Path="."}
        if(Test-Path $Path -PathType Leaf){ $r=Select-String $Path -Pattern $Pattern -ErrorAction SilentlyContinue|Select -First 40|%{"$($_.Filename):$($_.LineNumber):$($_.Line.Trim())"} }
        elseif(Test-Path $Path -PathType Container){ $r=Get-ChildItem $Path -Recurse -File -ErrorAction SilentlyContinue|?{$_.Extension -match '\.(ps1|cmd|bat|txt|md|json|xml|yml|yaml|ini|cfg|log|css|html|js|ts|py|rb|go|rs|java|c|cpp|h|hpp|cs|sql|sh)$'}|Select -First 200|Select-String -Pattern $Pattern -ErrorAction SilentlyContinue|Select -First 40|%{"$($_.Filename):$($_.LineNumber):$($_.Line.Trim())"} }
        else{ return Format-Error "Path not found: $Path" }
        if(-not $r){return "(no matches for '$Pattern')"}; return ($r -join "`n")
    } catch { return Format-Error $_.Exception.Message }
}

function Invoke-Web { param([string]$Url)
    try {
        if ($Url -notmatch '^https?://') { $Url = "https://$Url" }
        $resp = Invoke-RestMethod -Uri $Url -Method Get -TimeoutSec 15 -UserAgent "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36" -ErrorAction Stop
        $text = if ($resp -is [string]) { $resp } else { $resp | ConvertTo-Json -Depth 5 }
        # basic HTML strip
        $text = $text -replace '<script[\s\S]*?</script>', ''
        $text = $text -replace '<style[\s\S]*?</style>', ''
        $text = $text -replace '<[^>]+>', ''
        $text = $text -replace '&amp;', '&' -replace '&lt;', '<' -replace '&gt;', '>' -replace '&quot;', '"' -replace '&#x27;', "'" -replace '&#39;', "'" -replace '&nbsp;', ' '
        $text = $text -replace '\n\s*\n\s*\n', "`n`n"
        $text = $text -replace '(?m)^[ \t]+', ''
        if ($text.Length -gt 12000) { $text = $text.Substring(0, 6000) + "`n`n... [truncated " + ($text.Length - 12000) + " chars] ...`n`n" + $text.Substring($text.Length - 6000) }
        return $text.Trim()
    } catch { return Format-Error "Web fetch failed: $($_.Exception.Message)" }
}

function Invoke-WebSearch { param([string]$Query)
    try {
        $encoded = [uri]::EscapeDataString($Query)
        $url = "https://search.brave.com/search?q=$encoded"
        $html = Invoke-RestMethod $url -Method Get -TimeoutSec 10 -UserAgent "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36" -ErrorAction Stop
        $text = $html -replace '<script[\s\S]*?</script>', ''
        $text = $text -replace '<style[\s\S]*?</style>', ''
        $text = $text -replace '<[^>]+>', ''
        $text = $text -replace '&amp;', '&' -replace '&lt;', '<' -replace '&gt;', '>' -replace '&quot;', '"' -replace '&#x27;', "'" -replace '&#39;', "'" -replace '&nbsp;', ' '
        $text = $text -replace '\n\s*\n\s*\n', "`n`n"
        $text = $text -replace '(?m)^[ \t]+', ''
        if ($text.Length -gt 12000) { $text = $text.Substring(0, 6000) + "`n`n... [truncated " + ($text.Length - 12000) + " chars] ...`n`n" + $text.Substring($text.Length - 6000) }
        $result = $text.Trim()
        if ($result.Length -lt 50) { return "(no results for '$Query')" }
        return $result
    } catch { return Format-Error "Search failed: $($_.Exception.Message)" }
}

function Invoke-Tool { param([string]$Name,[string]$Arguments)
    try { $a=$Arguments|ConvertFrom-Json } catch { return Format-Error "Invalid JSON args: $_" }
    switch($Name){
        "read"       { if (-not $a.path) { return Format-Error "Missing required argument: path" }; Invoke-Read      -Path $a.path }
        "write"      { if (-not $a.path) { return Format-Error "Missing required argument: path" }; Invoke-Write     -Path $a.path -Content $a.content }
        "edit"       { if (-not $a.path) { return Format-Error "Missing required argument: path" }; Invoke-Edit      -Path $a.path -OldString $a.old_string -NewString $a.new_string }
        "bash"       { if (-not $a.command) { return Format-Error "Missing required argument: command" }; Invoke-Bash -Command $a.command -Cwd $a.cwd }
        "glob"       { if (-not $a.pattern) { return Format-Error "Missing required argument: pattern" }; Invoke-Glob -Pattern $a.pattern -Path $a.path }
        "grep"       { if (-not $a.pattern) { return Format-Error "Missing required argument: pattern" }; Invoke-Grep -Pattern $a.pattern -Path $a.path }
        "web"        { if (-not $a.url) { return Format-Error "Missing required argument: url" }; Invoke-Web          -Url $a.url }
        "web_search" { if (-not $a.query) { return Format-Error "Missing required argument: query" }; Invoke-WebSearch -Query $a.query }
        default      { Format-Error "Unknown tool: $Name" }
    }
}

# ---- streaming API call ----------------------------------------------------
Add-Type -AssemblyName System.Net.Http | Out-Null

function Invoke-LLM {
    param([array]$Messages)
    $bodyObj = @{ model=$MODEL; messages=$Messages; tools=$TOOL_DEFS; stream=$true }
    $bodyJson = $bodyObj | ConvertTo-Json -Depth 10 -Compress

    $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, $ENDPOINT)
    $req.Content = [System.Net.Http.StringContent]::new($bodyJson, [System.Text.Encoding]::UTF8, "application/json")
    $req.Headers.Add("Authorization", "Bearer $API_KEY")

    $client = [System.Net.Http.HttpClient]::new()
    $client.Timeout = [TimeSpan]::FromMinutes(10)

    try {
        $resp = $client.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).Result
    } catch {
        Out-Error $_.Exception.InnerException.Message
        $client.Dispose(); return $null
    }

    if (-not $resp.IsSuccessStatusCode) {
        $errBody = $resp.Content.ReadAsStringAsync().Result
        Out-Error "$($resp.StatusCode): $errBody"
        $client.Dispose(); return $null
    }

    $stream = $resp.Content.ReadAsStreamAsync().Result
    $reader = [System.IO.StreamReader]::new($stream)
    $content = ""; $reasoning = ""; $toolCalls = @{}

    $aborted = $false
    while (-not $reader.EndOfStream -and -not $aborted) {
        $line = $reader.ReadLine()
        try { if ([Console]::KeyAvailable) { $k = [Console]::ReadKey($true); if ($k.Key -eq 'Escape') { $aborted = $true; break } } } catch {}
        if ($null -eq $line) { continue }
        if (-not $line.StartsWith("data: ")) { continue }
        $json = $line.Substring(6)
        if ($json -eq "[DONE]") { break }

        try {
            $chunk = $json | ConvertFrom-Json
            if (-not $chunk.choices) { continue }
            $delta = $chunk.choices[0].delta
            if (-not $delta) { continue }
            # reasoning (DeepSeek style)
            if ($delta.reasoning_content) {
                if ($reasoning -eq "") { Out-ReasoningStart }
                $reasoning += $delta.reasoning_content
                Out-Reasoning $delta.reasoning_content
            }

            if ($delta.content) {
                $content += $delta.content
                Out-Text $delta.content
            }

            if ($delta.tool_calls) {
                foreach ($tc in $delta.tool_calls) {
                    $idx = [int]$tc.index
                    if (-not $toolCalls.ContainsKey($idx)) {
                        $toolCalls[$idx] = @{ id=""; type="function"; function=@{ name=""; arguments="" } }
                    }
                    if ($tc.id)                 { $toolCalls[$idx].id = $tc.id }
                    if ($tc.type)               { $toolCalls[$idx].type = $tc.type }
                    if ($tc.function.name)      { $toolCalls[$idx].function.name += $tc.function.name }
                    if ($tc.function.arguments) { $toolCalls[$idx].function.arguments += $tc.function.arguments }
                }
            }
        } catch { }
    }

    $reader.Dispose(); $client.Dispose()
    if ($reasoning) { Out-ReasoningEnd }
    if ($content)   { Out-Newline }

    $tcList = $null
    if ($toolCalls.Count -gt 0) {
        $tcList = @(); foreach ($k in ($toolCalls.Keys | Sort-Object)) { $tcList += $toolCalls[$k] }
    }
    return @{ content=$content; tool_calls=$tcList; aborted=$aborted; reasoning=$reasoning }
}

# ---- main loop -------------------------------------------------------------
function Process-Turn {
    param($Messages)
    # Ensure ArrayList so .Add() modifies caller's list in-place
    $isAL = $Messages -is [System.Collections.ArrayList]

    $round = 0; $msgCount = $Messages.Count

    while ($round -lt $MAX_TOOL_ROUNDS -and ($null -eq $script:ClientConnected -or $script:ClientConnected)) {
        $round++
        $response = Invoke-LLM $Messages
        if ($null -eq $response) { return }
        if ($response.aborted) {
            Out-Newline; Write-Host "[aborted]" -ForegroundColor Yellow
            # rollback any partial messages from this turn
            while ($Messages.Count -gt $msgCount) { $Messages.RemoveAt($Messages.Count - 1) }
            return
        }

        if (-not $response.tool_calls -or $response.tool_calls.Count -eq 0) {
            if ($isAL) { [void]$Messages.Add(@{ role="assistant"; content=$response.content; reasoning=$response.reasoning }) } else { $Messages += @{ role="assistant"; content=$response.content; reasoning=$response.reasoning } }
            return
        }

        if ($isAL) { [void]$Messages.Add(@{ role="assistant"; content=$(if($response.content){$response.content}else{$null}); tool_calls=$response.tool_calls; reasoning=$response.reasoning }) } else { $Messages += @{ role="assistant"; content=$(if($response.content){$response.content}else{$null}); tool_calls=$response.tool_calls; reasoning=$response.reasoning } }

        foreach ($tc in $response.tool_calls) {
            $name = $tc.function.name; $args = $tc.function.arguments
            Out-Tool $name $args $tc.id
            $result = Invoke-Tool $name $args
            Out-Result $result $tc.id
            if ($isAL) { [void]$Messages.Add(@{ role="tool"; tool_call_id=$tc.id; content=$result }) } else { $Messages += @{ role="tool"; tool_call_id=$tc.id; content=$result } }
        }
    }

    Out-Error "Max tool rounds ($MAX_TOOL_ROUNDS) reached"
    if ($isAL) { [void]$Messages.Add(@{ role="assistant"; content="(Hit max tool rounds.)" }) } else { $Messages += @{ role="assistant"; content="(Hit max tool rounds.)" } }
}


# ---- web mode --------------------------------------------------------------

$HTML_PAGE = @'
<!DOCTYPE html><html lang="en"><head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Psi</title>
<script src="https://cdn.jsdelivr.net/npm/marked/marked.min.js"></script>
<style>
:root{--bg:#f0f2f8;--surface:#fff;--surface2:#f5f6fc;--text:#1a1d2e;--text2:#5a5f78;--accent:#ec4899;--accent-hover:#db2777;--accent2:#be185d;--accent-glow:rgba(236,72,153,0.25);--dim:#9499b0;--code-bg:#eef0f8;--border:#dde0ee;--border-light:#e8ebf5;--tool-bg:#eef4ff;--tool-border:#d0ddf5;--tool-accent:#3b82f6;--error-bg:#fef0f0;--error-border:#f5d0d0;--error-text:#dc2626;--radius:14px;--radius-sm:10px;--radius-xs:6px;--shadow-card:0 1px 3px rgba(0,0,0,0.06),0 4px 12px rgba(0,0,0,0.04);--shadow-sidebar:2px 0 16px rgba(0,0,0,0.04);--font:'Segoe UI Variable','Segoe UI',-apple-system,system-ui,sans-serif;--mono:'Cascadia Code','Cascadia Mono',Consolas,'SF Mono',monospace}
*{margin:0;padding:0;box-sizing:border-box}
html,body{font-family:var(--font);font-size:14.5px;line-height:1.6;color:var(--text);background:var(--bg);-webkit-font-smoothing:antialiased}
/* ---- app shell ---- */
#app-shell{display:flex;height:100vh;overflow:hidden}
/* ---- sidebar ---- */
#sidebar{width:272px;min-width:272px;height:100vh;background:var(--surface);border-right:1px solid var(--border);display:flex;flex-direction:column;transition:margin-left 0.4s cubic-bezier(0.16,1,0.3,1);z-index:20;overflow:hidden;box-shadow:var(--shadow-sidebar)}
#sidebar.collapsed{margin-left:-272px;box-shadow:none}
.sidebar-header{padding:16px 12px 10px;border-bottom:1px solid var(--border);display:flex;flex-direction:column;gap:10px;flex-shrink:0}
.sidebar-header-row{display:flex;align-items:center;gap:10px}
#sidebar-toggle{background:none;border:none;color:var(--dim);cursor:pointer;padding:5px 6px;border-radius:var(--radius-xs);font-size:16px;transition:all 0.25s;line-height:1}
#sidebar-toggle:hover{color:var(--text);background:rgba(0,0,0,0.03)}
#session-filter{flex:1;background:var(--bg);border:1px solid var(--border);border-radius:var(--radius-xs);color:var(--text);font-family:var(--mono);font-size:11px;padding:6px 8px;outline:none;transition:border-color 0.25s,box-shadow 0.25s;min-width:0}
#session-filter:focus{border-color:var(--accent);box-shadow:0 0 0 3px var(--accent-glow)}
#session-filter::placeholder{color:var(--dim)}
#btn-new-session{background:var(--accent);color:#fff;border:none;border-radius:var(--radius-xs);padding:8px 14px;font-family:var(--font);font-size:12px;font-weight:600;cursor:pointer;transition:all 0.25s;letter-spacing:0.02em}
#btn-new-session:hover{background:var(--accent-hover);box-shadow:0 0 20px var(--accent-glow);transform:translateY(-1px)}
#btn-new-session:active{transform:scale(0.95) translateY(0)}
#session-list{flex:1;overflow-y:auto;overflow-x:hidden;padding:8px 0}
.session-row{display:flex;align-items:center;height:44px;padding:0 16px;cursor:pointer;border-left:3px solid transparent;transition:all 0.2s;user-select:none;gap:10px;font-family:var(--font);font-size:13px;color:var(--text2);font-weight:400}
.session-row:hover{background:rgba(236,72,153,0.04);color:var(--text)}
.session-row.active{background:rgba(236,72,153,0.08);border-left-color:var(--accent);color:var(--accent2);font-weight:500}
.session-row-title{flex:1;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;min-width:0}
.session-row-meta{flex-shrink:0;color:var(--dim);font-size:10.5px;font-variant-numeric:tabular-nums}
.session-row-actions{display:none;gap:2px;flex-shrink:0}
.session-row:hover .session-row-meta{display:none}.session-row:hover .session-row-actions{display:flex}
.session-row-act{background:none;border:none;color:var(--dim);cursor:pointer;padding:4px 7px;border-radius:var(--radius-xs);font-size:13px;line-height:1;transition:all 0.2s}
.session-row-act:hover{color:var(--text);background:rgba(0,0,0,0.04)}
.session-row-act.del:hover{color:#ef4444;background:rgba(239,68,68,0.08)}
.session-row input.rename-input{flex:1;background:var(--bg);border:1px solid var(--accent);border-radius:var(--radius-xs);color:var(--text);font-family:var(--font);font-size:12px;padding:4px 10px;outline:none;min-width:0}
#session-list-empty{padding:44px 16px;text-align:center;color:var(--dim);font-size:12.5px;line-height:1.9}
/* ---- main ---- */
#main-area{flex:1;min-width:0;display:flex;flex-direction:column;height:100vh;overflow:hidden;background:var(--bg);position:relative}
#header{height:52px;padding:0 1.5rem;border-bottom:1px solid var(--border);display:flex;align-items:center;gap:0.85rem;font-size:0.82rem;color:var(--dim);flex-shrink:0;background:var(--surface);box-shadow:0 1px 0 rgba(0,0,0,0.03)}.dot{width:8px;height:8px;border-radius:50%;background:var(--accent);flex-shrink:0}
#header strong{color:var(--text);font-weight:600;letter-spacing:-0.02em;font-size:0.88rem}
#hamburger-sidebar{background:none;border:none;color:var(--dim);cursor:pointer;padding:5px 7px;border-radius:var(--radius-xs);font-size:16px;transition:all 0.25s}
#hamburger-sidebar:hover{color:var(--text)}
#messages{flex:1;overflow-y:auto;padding:2rem 1.5rem;display:flex;flex-direction:column;gap:1rem}
.msg{max-width:82%;padding:1rem 1.3rem;border-radius:var(--radius);line-height:1.65;animation:msgIn 0.35s cubic-bezier(0.16,1,0.3,1);word-break:break-word}
.msg.user{align-self:flex-end;background:var(--accent);color:#fff;border-bottom-right-radius:var(--radius-xs);box-shadow:0 2px 8px rgba(236,72,153,0.25)}
.msg.assistant{align-self:flex-start;background:var(--surface);border:1px solid var(--border-light);border-bottom-left-radius:var(--radius-xs);color:var(--text);box-shadow:var(--shadow-card)}
.msg.tool{align-self:flex-start;background:var(--tool-bg);border:1px solid var(--tool-border);font-size:0.8rem;max-width:96%;box-shadow:0 2px 8px rgba(0,0,0,0.04);border-radius:var(--radius-sm)}
.msg.tool .tool-label{color:var(--tool-accent);font-weight:600;font-size:0.78rem;letter-spacing:0.03em;margin-bottom:0.5rem;font-family:var(--mono);text-transform:uppercase}
.msg.tool .tool-label code{font-size:0.72rem;background:rgba(0,0,0,0.03);padding:2px 8px;border-radius:4px;font-weight:400;color:var(--text2);text-transform:none}
.msg.tool .tool-result pre,.msg.tool pre{background:var(--code-bg);padding:0.75rem 1rem;border-radius:var(--radius-sm);overflow-x:auto;font-size:0.76rem;max-height:360px;overflow-y:auto;color:var(--text2);font-family:var(--mono);line-height:1.55;border:1px solid var(--border);margin-top:0.25rem}
.msg.error{align-self:flex-start;background:var(--error-bg);border:1px solid var(--error-border);color:var(--error-text);font-size:0.84rem;box-shadow:0 2px 8px rgba(0,0,0,0.04)}
.msg.reasoning{align-self:flex-start;background:var(--surface);border:1px solid var(--border);font-size:0.8rem;max-width:96%;padding:0.65rem 1rem;border-radius:var(--radius-sm);color:var(--text2);box-shadow:0 1px 4px rgba(0,0,0,0.03)}
.msg.reasoning summary{cursor:pointer;font-weight:600;color:var(--accent2);padding:0.3rem 0;font-size:0.78rem;letter-spacing:0.03em;text-transform:uppercase}
.msg.reasoning #reasoning-content,#reasoning-content{white-space:pre-wrap;margin-top:0.4rem;max-height:240px;overflow-y:auto;font-family:var(--mono);font-size:0.76rem;line-height:1.5}
/* ---- message content ---- */
.msg p{margin:0.3rem 0}.msg p:first-child{margin-top:0}.msg p:last-child{margin-bottom:0}
.msg pre{background:var(--code-bg);padding:0.85rem 1rem;border-radius:var(--radius-sm);overflow-x:auto;margin:0.6rem 0;border:1px solid var(--border)}
.msg code{font-family:var(--mono);font-size:0.85rem}
.msg :not(pre)>code{background:rgba(0,0,0,0.04);padding:0.15rem 0.5rem;border-radius:4px;font-size:0.84em;color:var(--accent2)}
.msg ul,.msg ol{padding-left:1.6rem;margin:0.35rem 0}
.msg h1,.msg h2,.msg h3{margin:0.7rem 0 0.35rem;font-weight:600;letter-spacing:-0.01em}
.msg h1{font-size:1.3rem}.msg h2{font-size:1.15rem}.msg h3{font-size:1rem}
.msg blockquote{border-left:3px solid var(--accent);padding-left:1rem;color:var(--text2);margin:0.6rem 0}
.msg table{border-collapse:collapse;margin:0.6rem 0;font-size:0.88rem;width:100%}
.msg th,.msg td{border:1px solid var(--border);padding:0.55rem 0.85rem;text-align:left}.msg th{background:var(--code-bg);font-weight:600}
.msg hr{border:none;border-top:1px solid var(--border);margin:0.7rem 0}
/* ---- input ---- */
#input-area{display:flex;padding:1rem 1.5rem 1.25rem;gap:0.75rem;border-top:1px solid var(--border);background:var(--surface);align-items:flex-end;box-shadow:0 -2px 12px rgba(0,0,0,0.03)}
#input{flex:1;background:var(--bg);color:var(--text);border:1px solid var(--border);border-radius:var(--radius);padding:0.85rem 1.15rem;resize:none;font-family:var(--font);font-size:0.92rem;outline:none;max-height:170px;line-height:1.6;transition:border-color 0.25s,box-shadow 0.25s}
#input:focus{border-color:var(--accent);box-shadow:0 0 0 4px var(--accent-glow)}
#input::placeholder{color:var(--dim)}
#send{background:var(--accent);color:#fff;border:none;border-radius:var(--radius);padding:0.85rem 1.6rem;cursor:pointer;font-weight:600;font-size:0.9rem;transition:all 0.25s;letter-spacing:0.03em;flex-shrink:0}
#send:hover{background:var(--accent-hover);box-shadow:0 0 24px var(--accent-glow);transform:translateY(-1px)}
#send:active{transform:scale(0.94) translateY(0)}
#send:disabled{opacity:0.35;cursor:not-allowed;transform:none;box-shadow:none}
#btn-browse{background:var(--surface2);color:var(--text2);border:1px solid var(--border);border-radius:var(--radius);padding:0.85rem 0.9rem;cursor:pointer;font-size:1.05rem;transition:all 0.25s;flex-shrink:0;line-height:1}
#btn-browse:hover{background:var(--bg);color:var(--text);border-color:var(--accent)}
#btn-browse:active{transform:scale(0.9)}
/* ---- misc ---- */
::-webkit-scrollbar{width:5px;height:5px}::-webkit-scrollbar-track{background:transparent}::-webkit-scrollbar-thumb{background:var(--border);border-radius:3px}::-webkit-scrollbar-thumb:hover{background:var(--accent)}::-webkit-scrollbar-corner{background:transparent}
*{scrollbar-width:thin;scrollbar-color:var(--border) transparent}
@keyframes msgIn{from{opacity:0;transform:translateY(12px) scale(0.95)}to{opacity:1;transform:translateY(0) scale(1)}}
#status{font-size:0.74rem;color:var(--dim);padding:0.25rem 1rem 0.7rem;text-align:center;font-family:var(--mono)}
#scroll-bottom{position:absolute;bottom:22px;right:28px;z-index:20;background:var(--accent);color:#fff;border:none;border-radius:50%;width:44px;height:44px;font-size:20px;cursor:pointer;display:none;align-items:center;justify-content:center;box-shadow:0 4px 16px rgba(236,72,153,0.3);transition:all 0.3s;opacity:0.95}
#scroll-bottom:hover{transform:scale(1.18);opacity:1;box-shadow:0 0 24px var(--accent-glow)}
#scroll-bottom:active{transform:scale(0.88)}
#scroll-bottom.visible{display:flex}
/* ---- config modal ---- */
#config-overlay{display:none;position:fixed;inset:0;z-index:100;background:rgba(0,0,0,0.5);align-items:center;justify-content:center}#config-overlay.show{display:flex}
#config-modal{background:var(--surface);border-radius:var(--radius);padding:2rem 2rem 1.5rem;width:420px;max-width:90vw;box-shadow:0 8px 40px rgba(0,0,0,0.2);border:1px solid var(--border-light)}#config-modal h2{font-size:1.2rem;font-weight:600;margin-bottom:0.25rem;color:var(--text)}#config-modal p{font-size:0.82rem;color:var(--text2);margin-bottom:1.25rem;line-height:1.5}
#config-modal label{display:block;font-size:0.76rem;font-weight:600;color:var(--text2);margin-bottom:0.3rem;margin-top:0.85rem;text-transform:uppercase;letter-spacing:0.04em}
#config-modal input{width:100%;background:var(--bg);border:1px solid var(--border);border-radius:var(--radius-xs);color:var(--text);padding:0.6rem 0.75rem;font-family:var(--mono);font-size:0.82rem;outline:none;transition:border-color 0.2s}#config-modal input:focus{border-color:var(--accent)}
#config-modal .cfg-actions{display:flex;gap:0.6rem;margin-top:1.5rem;justify-content:flex-end}
#config-modal .cfg-actions button{padding:0.6rem 1.2rem;border-radius:var(--radius-xs);font-weight:600;font-size:0.82rem;cursor:pointer;transition:all 0.2s;border:none}
#config-modal .cfg-save{background:var(--accent);color:#fff}#config-modal .cfg-save:hover{background:var(--accent-hover)}
#config-modal .cfg-skip{background:transparent;color:var(--dim)}#config-modal .cfg-skip:hover{color:var(--text)}
#config-modal .cfg-err{color:var(--error-text);font-size:0.76rem;margin-top:0.5rem;display:none}
</style></head><body>
<div id="config-overlay"><div id="config-modal"><h2>Configure Psi</h2><p>Set your API endpoint and key to get started.</p><label>Endpoint</label><input id="cfg-endpoint" placeholder="https://api.openai.com/v1/chat/completions"><label>API Key</label><input id="cfg-apikey" type="password" placeholder="sk-..."><label>Model</label><input id="cfg-model" placeholder="gpt-4o"><div class="cfg-err" id="cfg-err"></div><div class="cfg-actions"><button class="cfg-skip" id="cfg-skip">Skip</button><button class="cfg-save" id="cfg-save">Save</button></div></div></div>
<div id="app-shell">
<aside id="sidebar">
  <div class="sidebar-header">
    <div class="sidebar-header-row">
      <button id="sidebar-toggle" title="Toggle (Ctrl+B)">&#x2630;</button>
      <input type="text" id="session-filter" placeholder="Filter..." autocomplete="off" spellcheck="false">
    </div>
    <button id="btn-new-session">+ New Session</button>
  </div>
  <div id="session-list"><div id="session-list-empty">No sessions yet.<br>Click + New Session to start.</div></div>
</aside>
<div id="main-area">
  <div id="header">
    <button id="hamburger-sidebar" title="Toggle sidebar">&#x2630;</button>
    <span class="dot"></span><strong>Psi</strong><span id="model-name"></span>
  </div>
  <div id="messages"><button id="scroll-bottom" title="Scroll to bottom">&#x2193;</button></div>
  <div id="status"></div>
  <div id="input-area">
    <textarea id="input" rows="1" placeholder="Ask anything... (Enter to send, Shift+Enter for newline)"></textarea>
    <button id="btn-browse" title="Browse for file">&#x1F4C2;</button>
    <button id="send">Send</button>
  </div>
</div>
</div>
<script>
marked.setOptions({breaks:true,gfm:true});
const msgs=document.getElementById('messages'),input=document.getElementById('input'),btn=document.getElementById('send'),status=document.getElementById('status');
let processing=false,currentSessionId=null,allSessions=[],sessionDirty=false;

function addDiv(cls,html,id){const d=document.createElement('div');d.className='msg '+cls;if(id)d.id=id;if(html)d.innerHTML=html;msgs.appendChild(d);if(isNearBottom(msgs))msgs.scrollTop=msgs.scrollHeight;updateScrollBtn();return d;}

var rawMessages=[];
function collectMsgData(){return rawMessages;}

function getSessionTitle(msgs){const u=msgs.find(m=>m.role==='user');if(!u)return'Empty';const t=u.content.replace(/\s+/g,' ').trim();return t.length>55?t.slice(0,52)+'...':t;}

async function closeCurrentSession(){
  if(!currentSessionId)return;
  if(!sessionDirty){currentSessionId=null;return}
  const msgs=collectMsgData();
  if(!msgs||msgs.length<=1){
    try{await fetch('/session?id='+encodeURIComponent(currentSessionId),{method:'DELETE'})}catch(e){}
    currentSessionId=null;
  }else{
    const title=getSessionTitle(msgs);
    try{await fetch('/save',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({id:currentSessionId,title,messages:msgs})})}catch(e){}
  }
  loadSessions();
}
async function loadSessions(){
  try{const r=await fetch('/sessions');if(!r.ok)throw new Error(r.status);allSessions=await r.json();renderSessionList()}catch(e){console.error('loadSessions:',e)}
}
async function reloadSessionFromServer(){
  if(!currentSessionId)return;
  try{const r=await fetch('/session?id='+encodeURIComponent(currentSessionId));if(!r.ok)return;const s=await r.json();rawMessages=s.messages||[];loadSessions()}catch(e){}
}
async function switchSession(id){
  if(id===currentSessionId)return;
  await closeCurrentSession();sessionDirty=false;
  try{const r=await fetch('/session?id='+encodeURIComponent(id));if(!r.ok)throw new Error(r.status);const s=await r.json();currentSessionId=s.id;
    rawMessages=s.messages||[];msgs.innerHTML='';let toolBlocks={};
    for(const m of rawMessages){
      if(m.role==='user'){addDiv('user',marked.parse(m.content||''))}
      else if(m.role==='assistant'){
        if(m.reasoning){let det=document.createElement('details');det.className='msg reasoning';det.innerHTML='<summary>Thinking\u2026</summary><div style="white-space:pre-wrap;max-height:200px;overflow-y:auto">'+escapeHtml(m.reasoning)+'</div>';msgs.appendChild(det)}
        if(m.content){addDiv('assistant',marked.parse(m.content))}
        if(m.tool_calls){m.tool_calls.forEach(tc=>{let d=document.createElement('div');d.className='msg tool';d.id='tool-'+tc.id;let args=tc.function?.arguments||'';let argsHtml=args?' <code style="font-size:0.82rem;opacity:0.7">'+escapeHtml(args.length>80?args.slice(0,80)+'...':args)+'</code>':'';d.innerHTML='<div class="tool-label">&#x1F527; '+escapeHtml(tc.function?.name||'tool')+argsHtml+'</div><div class="tool-result"></div>';msgs.appendChild(d);toolBlocks[tc.id]=d})}
      }else if(m.role==='tool'){let block=toolBlocks[m.tool_call_id];if(block){let rd=block.querySelector('.tool-result');rd.innerHTML='<pre>'+escapeHtml(m.content||'')+'</pre>'}else{addDiv('tool','<pre>'+escapeHtml(m.content||'')+'</pre>')}}
    }
    renderSessionList();loadSessions();
  }catch(e){console.error('switchSession:',e)}
}

async function newSession(){
  await closeCurrentSession();
  try{const r=await fetch('/new',{method:'POST'});if(!r.ok)throw new Error(r.status);const{id}=await r.json();currentSessionId=id;rawMessages=[];msgs.innerHTML='';sessionDirty=false;await loadSessions()}catch(e){console.error('newSession:',e)}
}

async function deleteSession(id){
  try{await fetch('/session?id='+encodeURIComponent(id),{method:'DELETE'});if(id===currentSessionId){currentSessionId=null;msgs.innerHTML='';}document.getElementById('session-filter').value='';await loadSessions()}catch(e){}
}

function renderSessionList(){
  const list=document.getElementById('session-list');const empty=document.getElementById('session-list-empty');
  const filter=(document.getElementById('session-filter')?.value||'').trim().toLowerCase();
  const filtered=filter?allSessions.filter(s=>s.title.toLowerCase().includes(filter)):allSessions;
  list.querySelectorAll('.session-row').forEach(r=>r.remove());
  if(filtered.length===0){empty.style.display='';empty.textContent=filter?'No matches.':'No sessions yet.';return}
  empty.style.display='none';
  filtered.forEach(s=>{
    const row=document.createElement('div');row.className='session-row'+(s.id===currentSessionId?' active':'');
    row.innerHTML='<span class="session-row-title">'+escapeHtml(s.title||'Untitled')+'</span><span class="session-row-meta">'+fmtDate(s.created)+'</span><span class="session-row-actions"><button class="session-row-act" title="Rename">&#9998;</button><button class="session-row-act del" title="Delete">&#10005;</button></span>';
    row.querySelector('.session-row-act.del').addEventListener('click',e=>{e.stopPropagation();if(confirm('Delete "'+(s.title||'Untitled')+'"?'))deleteSession(s.id)});
    row.querySelector('.session-row-act:not(.del)').addEventListener('click',e=>{e.stopPropagation();startRename(row,s)});
    row.addEventListener('click',()=>switchSession(s.id));list.appendChild(row);
  });
}
function fmtDate(d){if(!d)return'';const diff=Date.now()-new Date(d).getTime();const m=Math.floor(diff/60000);if(m<1)return'now';if(m<60)return m+'m';const h=Math.floor(m/60);if(h<24)return h+'h';const days=Math.floor(h/24);if(days<7)return days+'d';return new Date(d).toLocaleDateString('en-US',{month:'short',day:'numeric'});}

function startRename(row,s){
  const titleEl=row.querySelector('.session-row-title');const old=titleEl.textContent;
  const input=document.createElement('input');input.className='rename-input';input.value=old;
  input.addEventListener('blur',()=>finishRename(row,s,input));
  input.addEventListener('keydown',e=>{if(e.key==='Enter')finishRename(row,s,input);if(e.key==='Escape'){row.replaceChild(titleEl,input);titleEl.textContent=old}});
  row.replaceChild(input,titleEl);input.focus();input.select();
}

async function finishRename(row,s,input){
  const newTitle=input.value.trim()||'Untitled';
  try{await fetch('/save',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({id:s.id,title:newTitle,messages:[]})})}catch(e){}
  const titleEl=document.createElement('span');titleEl.className='session-row-title';titleEl.textContent=newTitle;
  row.replaceChild(titleEl,input);s.title=newTitle;renderSessionList();
}


function toggleSidebar(){const sb=document.getElementById('sidebar');sb.classList.toggle('collapsed')}
document.getElementById('sidebar-toggle').addEventListener('click',toggleSidebar);
document.getElementById('hamburger-sidebar').addEventListener('click',toggleSidebar);
document.addEventListener('keydown',e=>{if((e.ctrlKey||e.metaKey)&&e.key==='b'){e.preventDefault();toggleSidebar()}});
document.getElementById('session-filter').addEventListener('input',function(){renderSessionList()});
document.getElementById('btn-new-session').addEventListener('click',()=>newSession());

let abortCtrl=null;
async function send(){
  const text=input.value.trim();if(!text||processing)return;processing=true;
  abortCtrl=new AbortController();
  if(!currentSessionId){try{const r=await fetch('/new',{method:'POST',signal:abortCtrl.signal});const{id}=await r.json();currentSessionId=id;loadSessions()}catch(e){}}
  rawMessages.push({role:'user',content:text});sessionDirty=true;
  addDiv('user',marked.parse(text));input.value='';btn.disabled=true;status.textContent='';
  const ad=addDiv('assistant','','assistant-msg');let buffer='';
  try{
    const resp=await fetch('/chat',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({message:text,sessionId:currentSessionId}),signal:abortCtrl.signal});
    if(!resp.ok){status.textContent='Error: '+resp.status;processing=false;btn.disabled=false;return}
    const reader=resp.body.getReader();const dec=new TextDecoder();let leftover='';
    while(true){
      const{value,done}=await reader.read();if(done)break;
      const text=dec.decode(value,{stream:true});leftover+=text;
      const lines=leftover.split('\n');leftover=lines.pop()||'';
      for(const line of lines){
        if(!line)continue;
        try{const obj=JSON.parse(line);
          switch(obj.type){
            case'text':buffer+=obj.content;ad.innerHTML=marked.parse(buffer);status.textContent='Writing...';break;
            case'reasoning_start':{let old=document.getElementById('reasoning-details');if(old)old.remove();let det=document.createElement('details');det.id='reasoning-details';det.className='msg reasoning';det.innerHTML='<summary>Thinking\u2026</summary><div id="reasoning-content"></div>';msgs.insertBefore(det,ad);}break;
            case'reasoning':{let rc=document.getElementById('reasoning-content');if(rc){rc.textContent+=obj.content;rc.scrollTop=rc.scrollHeight;let d2=document.getElementById('reasoning-details');if(d2)d2.open=true;}}break;
            case'tool':{let d=document.createElement('div');d.className='msg tool';d.id='tool-'+obj.content.id;let args=obj.content.args;let argsHtml=args?' <code style="font-size:0.82rem;opacity:0.7">'+escapeHtml(args.length>80?args.slice(0,80)+'...':args)+'</code>':'';d.innerHTML='<div class="tool-label">&#x1F527; '+escapeHtml(obj.content.name)+argsHtml+'</div><div class="tool-result"></div>';msgs.insertBefore(d,ad);}break;
            case'tool_result':{let tid=obj.content.id;let block=document.getElementById('tool-'+tid);if(!block){let tools=msgs.querySelectorAll('.msg.tool');for(let i=tools.length-1;i>=0;i--){let rd=tools[i].querySelector('.tool-result');if(rd&&!rd.innerHTML){block=tools[i];break}}}if(block){let rd=block.querySelector('.tool-result');rd.innerHTML='<pre>'+escapeHtml(obj.content.content)+'</pre>'}else{let d=document.createElement('div');d.className='msg tool';d.innerHTML='<pre>'+escapeHtml(obj.content.content)+'</pre>';msgs.insertBefore(d,ad)}}break;
            case'error':addDiv('error','&#x26A0; '+escapeHtml(obj.content));break;
            case'sessionId':currentSessionId=obj.content;break;
            case'done':ad.innerHTML=marked.parse(buffer);status.textContent='';reloadSessionFromServer();break;
          }
        }catch(e){}
        if(isNearBottom(msgs))msgs.scrollTop=msgs.scrollHeight;updateScrollBtn();
      }
    }
  }catch(e){if(e.name==='AbortError'){status.textContent='Aborted.'}else{status.textContent='Error: '+e.message}}
  processing=false;btn.disabled=false;input.focus();
}

function escapeHtml(s){return s.replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;')}

/* ---- config modal ----------------------------------------------- */
(async()=>{try{const r=await fetch('/config-status');const d=await r.json();if(!d.configured){document.getElementById('config-overlay').classList.add('show');document.getElementById('cfg-save').addEventListener('click',async()=>{const api_key=document.getElementById('cfg-apikey').value.trim();const endpoint=document.getElementById('cfg-endpoint').value.trim();const model=document.getElementById('cfg-model').value.trim();if(!api_key){document.getElementById('cfg-err').textContent='API key is required.';document.getElementById('cfg-err').style.display='block';return}try{const r2=await fetch('/configure',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({api_key,endpoint,model})});const d2=await r2.json();if(d2.ok){document.getElementById('config-overlay').classList.remove('show');location.reload()}else{document.getElementById('cfg-err').textContent=d2.error||'Failed';document.getElementById('cfg-err').style.display='block'}}catch(e){document.getElementById('cfg-err').textContent='Network error';document.getElementById('cfg-err').style.display='block'}});document.getElementById('cfg-skip').addEventListener('click',()=>{document.getElementById('config-overlay').classList.remove('show')})}}catch(e){}})();
input.addEventListener('keydown',e=>{if(e.key==='Enter'&&!e.shiftKey){e.preventDefault();send()}if(e.key==='Escape'&&abortCtrl){abortCtrl.abort();abortCtrl=null}});
document.getElementById('btn-browse').addEventListener('click',async()=>{try{const r=await fetch('/pickfile',{method:'POST'});const d=await r.json();if(d.path){input.value=(input.value?input.value+' ':'')+d.path;input.focus()}}catch(e){}});
fetch('/model').then(r=>r.json()).then(d=>{document.getElementById('model-name').textContent=' \u2014 '+d.model});
loadSessions();

/* ---- smart scroll ---------------------------------------------- */
function isNearBottom(el){return el.scrollHeight-el.scrollTop-el.clientHeight<60}
function updateScrollBtn(){const b=document.getElementById('scroll-bottom');if(!b)return;if(isNearBottom(msgs)){b.classList.remove('visible')}else{b.classList.add('visible')}}
document.getElementById('scroll-bottom').addEventListener('click',()=>{msgs.scrollTop=msgs.scrollHeight;updateScrollBtn()});
msgs.addEventListener('scroll',updateScrollBtn);

</script></body></html>
'@

function Invoke-PickFile {
    $pickerPath = Join-Path $ScriptDir "picker.ps1"
    if (-not (Test-Path $pickerPath)) {
        @'
Add-Type -AssemblyName System.Windows.Forms
$fd = New-Object System.Windows.Forms.OpenFileDialog
$fd.Title = "Select a file"
$fd.Filter = "All Files (*.*)|*.*"
$fd.CheckFileExists = $true
if ($fd.ShowDialog() -eq "OK") { Write-Output $fd.FileName }
'@ | Set-Content $pickerPath -Encoding UTF8
    }
    try {
        $result = & powershell -NoProfile -STA -File $pickerPath 2>$null
        if ($result) { return $result.Trim() }
    } catch {}
    return $null
}

function Start-WebServer {
    $tried = @(); $started = $false
    for ($attempt = 0; $attempt -lt 20; $attempt++) {
        $port = if ($attempt -eq 0) { $WEB_PORT } else { Get-Random -Minimum 8765 -Maximum 8965 }
        if ($tried -contains $port) { continue }; $tried += $port
        $prefix = "http://localhost:$port/"
        $listener = New-Object System.Net.HttpListener
        try { $listener.Prefixes.Add($prefix); $listener.Start(); $started = $true; break }
        catch { $listener.Close() }
    }
    if (-not $started) { Write-Host "ERROR: Could not find an available port." -ForegroundColor Red; return }

    $url = "http://localhost:$port"
    $WEB_PORT = $port

    Write-Host "  Web UI: $url" -ForegroundColor Cyan
    Write-Host "  Press Ctrl+C to stop" -ForegroundColor DarkGray

    # Open browser
    Start-Process $url

    $script:WebSessionId = $null

    $running = $true
    while ($running) {
        try {
            $ctx = $listener.GetContext()
        } catch {
            if (-not $running) { break }

            continue
        }

        $req = $ctx.Request; $resp = $ctx.Response

        if ($req.HttpMethod -eq "GET" -and $req.Url.AbsolutePath -eq "/") {
            $buf = [System.Text.Encoding]::UTF8.GetBytes($HTML_PAGE)
            $resp.ContentType = "text/html; charset=utf-8"
            $resp.ContentLength64 = $buf.Length
            $resp.OutputStream.Write($buf, 0, $buf.Length)
            $resp.OutputStream.Close()
        }
        elseif ($req.HttpMethod -eq "GET" -and $req.Url.AbsolutePath -eq "/model") {
            $json = "{`"model`":`"$MODEL`"}"
            $buf = [System.Text.Encoding]::UTF8.GetBytes($json)
            $resp.ContentType = "application/json"
            $resp.ContentLength64 = $buf.Length
            $resp.OutputStream.Write($buf, 0, $buf.Length)
            $resp.OutputStream.Close()
        }
        elseif ($req.HttpMethod -eq "GET" -and $req.Url.AbsolutePath -eq "/config-status") {
            $configured = ($API_KEY -ne "sk-your-key-here" -and $API_KEY -ne "")
            $json = "{`"configured`":$($configured.ToString().ToLower())}"
            $buf = [System.Text.Encoding]::UTF8.GetBytes($json)
            $resp.ContentType = "application/json"
            $resp.ContentLength64 = $buf.Length
            $resp.OutputStream.Write($buf, 0, $buf.Length)
            $resp.OutputStream.Close()
        }
        elseif ($req.HttpMethod -eq "POST" -and $req.Url.AbsolutePath -eq "/configure") {
            $reader = [System.IO.StreamReader]::new($req.InputStream)
            $body = $reader.ReadToEnd()
            try {
                $data = $body | ConvertFrom-Json
                $cfg = @{}
                if ($data.api_key)  { $cfg.api_key = $data.api_key }
                if ($data.endpoint) { $cfg.endpoint = $data.endpoint }
                if ($data.model)    { $cfg.model = $data.model }
                $cfg | ConvertTo-Json | Set-Content $ConfigPath -Encoding UTF8
                $script:API_KEY  = if ($cfg.api_key)  { $cfg.api_key }  else { $script:API_KEY }
                $script:ENDPOINT = if ($cfg.endpoint) { $cfg.endpoint } else { $script:ENDPOINT }
                $script:MODEL    = if ($cfg.model)    { $cfg.model }    else { $script:MODEL }
                $json = "{`"ok`":true}"
            } catch {
                $json = "{`"ok`":false,`"error`":`"$($_.Exception.Message -replace '\"','\\\"')`"}"
            }
            $buf = [System.Text.Encoding]::UTF8.GetBytes($json)
            $resp.ContentType = "application/json"
            $resp.ContentLength64 = $buf.Length
            $resp.OutputStream.Write($buf, 0, $buf.Length)
            $resp.OutputStream.Close()
        }
        elseif ($req.HttpMethod -eq "POST" -and $req.Url.AbsolutePath -eq "/chat") {
            $reader = [System.IO.StreamReader]::new($req.InputStream)
            $body = $reader.ReadToEnd()
            try { $data = $body | ConvertFrom-Json } catch { $data = $null }
            $userMsg = if ($data.message) { $data.message } else { $body }
            $sessionId = if ($data.sessionId) { $data.sessionId } else { $null }

            # Load session from disk (shared with CLI)
            if ($sessionId) {
                $session = Load-Session $sessionId
                if ($session) { $messages = [System.Collections.ArrayList]@($session.messages) }
                else { $messages = [System.Collections.ArrayList]@(@{role="system";content=$SYSTEM_PROMPT}) }
            } else {
                $sessionId = New-SessionId
                $messages = [System.Collections.ArrayList]@(@{role="system";content=$SYSTEM_PROMPT})
            }

            $resp.ContentType = "application/x-ndjson; charset=utf-8"
            $resp.StatusCode = 200
            $outStream = $resp.OutputStream
            $script:ClientConnected = $true

            function Write-NDJSON($type, $content) {
                if (-not $script:ClientConnected) { return }
                try {
                    $obj = if ($content) { @{type=$type; content=$content} } else { @{type=$type} }
                    $json = ($obj | ConvertTo-Json -Compress) + "`n"
                    $b = [System.Text.Encoding]::UTF8.GetBytes($json)
                    $outStream.Write($b, 0, $b.Length)
                    $outStream.Flush()
                } catch { $script:ClientConnected = $false }
            }

            # Override output for web mode
            $origOut = $script:Out
            $script:Out = {
                param($t, $d)
                switch ($t) {
                    "text"            { Write-NDJSON "text" $d }
                    "newline"         { }
                    "reasoning_start" { Write-NDJSON "reasoning_start" $null }
                    "reasoning"       { Write-NDJSON "reasoning" $d }
                    "reasoning_end"   { Write-NDJSON "reasoning_end" $null }
                    "tool_start"      { Write-NDJSON "tool" @{name=$d['name']; args=$d['args']; id=$d['id']} }
                    "tool_result"     { Write-NDJSON "tool_result" @{content=$d['content']; id=$d['id']} }
                    "error"           { Write-NDJSON "error" $d }
                }
            }

            try {
                [void]$messages.Add(@{ role="user"; content=$userMsg })
                Process-Turn $messages
                $title = Get-SessionTitle $messages
                Save-Session $sessionId $title @($messages)
                Write-NDJSON "sessionId" $sessionId
                Write-NDJSON "done" $null
            } catch {
                Write-NDJSON "error" $_.Exception.Message
                Write-NDJSON "done" $null
            } finally {
                $script:Out = $origOut
                $outStream.Close()
            }
        }
        elseif ($req.HttpMethod -eq "GET" -and $req.Url.AbsolutePath -eq "/sessions") {
            $sessions = @(List-Sessions)
            $list = @(); foreach ($s in $sessions) { $list += @{ id=$s.id; title=$s.title; created=$s.created; updated=$s.updated; msgCount=$s.msgCount } }
            $json = if ($list.Count -gt 0) { $list | ConvertTo-Json -Compress } else { "[]" }
            $buf = [System.Text.Encoding]::UTF8.GetBytes($json)
            $resp.ContentType = "application/json"; $resp.ContentLength64 = $buf.Length
            $resp.OutputStream.Write($buf, 0, $buf.Length); $resp.OutputStream.Close()
        }
        elseif ($req.HttpMethod -eq "GET" -and $req.Url.AbsolutePath -eq "/session") {
            $id = $req.QueryString["id"]
            if ($id) { $data = Load-Session $id }
            if ($data) {
                $buf = [System.Text.Encoding]::UTF8.GetBytes(($data | ConvertTo-Json -Depth 10 -Compress))
                $resp.ContentType = "application/json"; $resp.ContentLength64 = $buf.Length
                $resp.OutputStream.Write($buf, 0, $buf.Length); $resp.OutputStream.Close()
            } else {
                $resp.StatusCode = 404; $resp.Close()
            }
        }
        elseif ($req.HttpMethod -eq "POST" -and $req.Url.AbsolutePath -eq "/save") {
            # Rename only — server handles message persistence via /chat
            $reader = [System.IO.StreamReader]::new($req.InputStream)
            $body = $reader.ReadToEnd()
            try { $data = $body | ConvertFrom-Json; $existing = Load-Session $data.id; if ($existing) { Save-Session $data.id $data.title @($existing.messages) }; $resp.StatusCode = 200; $resp.Close() }
            catch { $resp.StatusCode = 400; $resp.Close() }
        }
        elseif ($req.HttpMethod -eq "POST" -and $req.Url.AbsolutePath -eq "/new") {
            $id = New-SessionId
            $title = "(new session)"
            Save-Session $id $title @(@{role="system";content=$SYSTEM_PROMPT})
            $buf = [System.Text.Encoding]::UTF8.GetBytes("{`"id`":`"$id`",`"title`":`"$title`"}")
            $resp.ContentType = "application/json"; $resp.ContentLength64 = $buf.Length
            $resp.OutputStream.Write($buf, 0, $buf.Length); $resp.OutputStream.Close()
        }
        elseif ($req.HttpMethod -eq "DELETE" -and $req.Url.AbsolutePath -eq "/session") {
            $id = $req.QueryString["id"]
            if ($id) { Delete-Session $id }
            $resp.StatusCode = 200; $resp.Close()
        }
        elseif ($req.HttpMethod -eq "POST" -and $req.Url.AbsolutePath -eq "/pickfile") {
            try {
                $path = Invoke-PickFile
                $json = if ($path) { @{path=$path} | ConvertTo-Json -Compress } else { '{"path":null}' }
            } catch {
                $json = '{"path":null,"error":"'+($_.Exception.Message -replace '"','\"')+'"}'
            }
            $buf = [System.Text.Encoding]::UTF8.GetBytes($json)
            $resp.ContentType = "application/json"; $resp.ContentLength64 = $buf.Length
            $resp.OutputStream.Write($buf, 0, $buf.Length); $resp.OutputStream.Close()
        }
        else {
            $resp.StatusCode = 404
            $resp.Close()
        }
    }
    $listener.Stop()
}

# ---- entry -----------------------------------------------------------------
if ($MyInvocation.InvocationName -ne ".") {
    try {
        if ($args.Count -gt 0) { $WEB_PORT = [int]$args[0] }
        Start-WebServer
    } catch {
        Write-Host "FATAL: $($_.Exception.Message)" -ForegroundColor Red
        exit 1
    }
}
