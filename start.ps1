<#
.SYNOPSIS
    Starts the factory from scratch: checks the prerequisites, starts the database and Ollama,
    prepares the project and opens the board in the browser.

.DESCRIPTION
    Safe to run as many times as you like: it only redoes what is missing. The server runs as
    the Erlang node `factory@<machine>` (cookie `factory`), so other tools can attach to it,
    and already uses the real provider (the logged-in Claude Code CLI).

    PostgreSQL is looked for in $env:FACTORY_PG_BIN (default C:\pgsql\18\bin) with its data
    directory in $env:FACTORY_PG_DATA (default C:\pgsql\data).

.PARAMETER Port
    HTTP port of the server. Default 4000.

.PARAMETER FakeProvider
    Starts with the fake provider: nothing is sent to Claude, good for trying out the UI.

.PARAMETER NoBrowser
    Does not open the browser when the server answers.

.EXAMPLE
    .\start.ps1
    Starts on http://localhost:4000 with the real provider.

.EXAMPLE
    .\start.ps1 -FakeProvider
    Starts with the fake provider.
#>
[CmdletBinding()]
param(
    [int]$Port = 4000,
    [switch]$FakeProvider,
    [switch]$NoBrowser
)

# Native executables write to stderr without it being an error (mix, ollama); the verdict is
# always the exit code.
$ErrorActionPreference = "Continue"

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    $OutputEncoding = [System.Text.Encoding]::UTF8
} catch { }

# ------------------------------------------------------------------ output
function Title($text) {
    Write-Host ""
    Write-Host "  $text" -ForegroundColor Cyan
    Write-Host "  $('-' * $text.Length)" -ForegroundColor DarkCyan
}
function Ok($text)      { Write-Host "  [ok]    $text" -ForegroundColor Green }
function Warn($text)    { Write-Host "  [warn]  $text" -ForegroundColor Yellow }
function Fail($text)    { Write-Host "  [ERROR] $text" -ForegroundColor Red }
function Step($text)    { Write-Host "  [..]    $text" -ForegroundColor Gray }

function Responds($url) {
    try {
        $r = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 2
        return ($r.StatusCode -eq 200)
    } catch { return $false }
}

$root = Split-Path -Parent $MyInvocation.MyCommand.Definition
$pgBin = if ($env:FACTORY_PG_BIN) { $env:FACTORY_PG_BIN } else { "C:\pgsql\18\bin" }
$pgData = if ($env:FACTORY_PG_DATA) { $env:FACTORY_PG_DATA } else { "C:\pgsql\data" }
$pgLog = Join-Path $pgData "server.log"
$ollamaUrl = "http://127.0.0.1:11434"
$embeddingModel = "embeddinggemma"

function Database-Up {
    $null = & (Join-Path $pgBin "pg_isready.exe") -h 127.0.0.1 -p 5432 2>&1
    return ($LASTEXITCODE -eq 0)
}

Write-Host ""
Write-Host "  ==========================================" -ForegroundColor Cyan
Write-Host "   Factory - Elixir / Phoenix" -ForegroundColor Cyan
Write-Host "  ==========================================" -ForegroundColor Cyan

# ------------------------------------------------------- 1. prerequisites
Title "1/5  Prerequisites"

foreach ($cmd in @("erl", "elixir", "mix")) {
    if (-not (Get-Command $cmd -ErrorAction SilentlyContinue)) {
        Fail "$cmd not found in PATH."
        Write-Host "         Install Elixir 1.19 + OTP 28: https://elixir-lang.org/install.html" -ForegroundColor Gray
        exit 1
    }
}
Ok "Elixir $((& elixir --short-version 2>$null) -join '')"

if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    Fail "git not found in PATH (every generated project is a repository)."
    exit 1
}
Ok "$(& git --version)"

if (-not (Test-Path (Join-Path $pgBin "pg_ctl.exe"))) {
    Fail "PostgreSQL not found in $pgBin (with pgvector)."
    Write-Host "         Set FACTORY_PG_BIN to the folder that holds pg_ctl.exe." -ForegroundColor Gray
    exit 1
}
Ok "PostgreSQL ($pgBin)"

$ollama = Get-Command ollama -ErrorAction SilentlyContinue
if (-not $ollama) {
    Fail "Ollama not found in PATH (project memory uses the local embedding)."
    Write-Host "         Install it from https://ollama.com/download" -ForegroundColor Gray
    exit 1
}
Ok "Ollama ($($ollama.Source))"

if ($FakeProvider) {
    Warn "-FakeProvider: nothing will be sent to Claude."
} elseif (-not (Get-Command claude -ErrorAction SilentlyContinue)) {
    Fail "claude not found in PATH (the real provider uses the CLI logged in by subscription)."
    Write-Host "         Install Claude Code and log in, or run with -FakeProvider." -ForegroundColor Gray
    exit 1
} else {
    Ok "Claude Code CLI (real provider)"
}

# ------------------------------------------------------- 2. database
Title "2/5  Database (PostgreSQL + pgvector)"

if (Database-Up) {
    Ok "Database was already up"
} else {
    if (-not (Test-Path $pgData)) {
        Fail "PostgreSQL data directory not found: $pgData"
        Write-Host "         Set FACTORY_PG_DATA to your data directory." -ForegroundColor Gray
        exit 1
    }
    Step "Starting PostgreSQL..."
    # Start-Process instead of a direct call: pg_ctl holds the inherited console and never
    # returns, even once the server accepts connections.
    Start-Process -FilePath (Join-Path $pgBin "pg_ctl.exe") `
        -ArgumentList @("-D", "`"$pgData`"", "-l", "`"$pgLog`"", "start") `
        -WindowStyle Hidden
    for ($i = 0; $i -lt 30 -and -not (Database-Up); $i++) { Start-Sleep -Milliseconds 500 }
    if (-not (Database-Up)) {
        Fail "The database did not start. Last lines of the log:"
        Get-Content $pgLog -Tail 15 -ErrorAction SilentlyContinue
        exit 1
    }
    Ok "Database up on 127.0.0.1:5432"
}

# ------------------------------------------------------- 3. ollama
Title "3/5  Ollama (memory embedding)"

if (Responds "$ollamaUrl/api/tags") {
    Ok "Ollama was already up"
} else {
    Step "Starting 'ollama serve' in the background..."
    Start-Process -FilePath $ollama.Source -ArgumentList "serve" -WindowStyle Hidden
    for ($i = 0; $i -lt 40 -and -not (Responds "$ollamaUrl/api/tags"); $i++) {
        Start-Sleep -Milliseconds 500
    }
    if (-not (Responds "$ollamaUrl/api/tags")) { Fail "Ollama did not answer on $ollamaUrl."; exit 1 }
    Ok "Ollama up"
}

$models = (Invoke-WebRequest -Uri "$ollamaUrl/api/tags" -UseBasicParsing).Content
if ($models -match [regex]::Escape($embeddingModel)) {
    Ok "Model $embeddingModel present"
} else {
    Step "Downloading model $embeddingModel (first time)..."
    & $ollama.Source pull $embeddingModel
    if ($LASTEXITCODE -ne 0) { Fail "ollama pull $embeddingModel failed."; exit 1 }
    Ok "Model $embeddingModel downloaded"
}

# ------------------------------------------------------- 4. project
Title "4/5  Dependencies, compilation and migrations"

Push-Location $root
try {
    $env:MIX_ENV = "dev"
    if (-not (Test-Path "deps") -or -not (Test-Path "_build")) {
        Step "mix setup (first time; may take a few minutes)..."
        & mix setup
        if ($LASTEXITCODE -ne 0) { Fail "mix setup failed."; exit 1 }
        Ok "Project prepared (deps, database, assets)"
    } else {
        Ok "deps and _build already exist (skipped mix setup)"
        # New database or new migration since last time: both steps are idempotent.
        & mix do ecto.create --quiet + ecto.migrate --quiet
        if ($LASTEXITCODE -ne 0) { Fail "Creating/migrating the database failed."; exit 1 }
        Ok "Database migrated"
        # Without the built CSS the first page renders unstyled while tailwind downloads.
        if (-not (Test-Path "priv/static/assets/css/app.css")) {
            Step "Building the assets (first time)..."
            & mix do assets.setup + assets.build
            if ($LASTEXITCODE -ne 0) { Fail "Building the assets failed."; exit 1 }
            Ok "Assets built"
        }
    }

    # ------------------------------------------------------- 5. serve
    Title "5/5  Starting the server"

    $inUse = $null
    try { $inUse = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue } catch { }
    if ($inUse) {
        $pidInUse = ($inUse | Select-Object -First 1).OwningProcess
        Warn "Port $Port is already in use (PID $pidInUse) - probably an older instance."
        $answer = Read-Host "        Stop that process and continue? (Y/n)"
        if ($answer -eq "" -or $answer -match '^[Yy]') {
            Stop-Process -Id $pidInUse -Force
            Start-Sleep -Seconds 1
            Ok "Previous process stopped"
        } else {
            Fail "Port in use. Use -Port <other> or stop the process manually."
            exit 1
        }
    }

    $url = "http://localhost:$Port"
    if (-not $NoBrowser) {
        # Opens only once the server answers (before that the browser would show an error).
        Start-Job -ScriptBlock {
            param($target)
            for ($i = 0; $i -lt 240; $i++) {
                Start-Sleep -Milliseconds 500
                try {
                    $r = Invoke-WebRequest -Uri $target -UseBasicParsing -TimeoutSec 2
                    if ($r.StatusCode -eq 200) { Start-Process $target; return }
                } catch { }
            }
        } -ArgumentList $url | Out-Null
    }

    $env:PORT = "$Port"
    if ($FakeProvider) { Remove-Item Env:FACTORY_PROVIDER -ErrorAction SilentlyContinue }
    else { $env:FACTORY_PROVIDER = "claude_cli" }

    Write-Host ""
    Write-Host "  Factory at: $url   (node factory@$env:COMPUTERNAME, cookie factory)" -ForegroundColor Green
    Write-Host "  Stop with Ctrl+C (twice)." -ForegroundColor Gray
    Write-Host ""

    & elixir --sname factory --cookie factory -S mix phx.server
}
finally {
    Pop-Location
    Get-Job -ErrorAction SilentlyContinue | Remove-Job -Force -ErrorAction SilentlyContinue
}
