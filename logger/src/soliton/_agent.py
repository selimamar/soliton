"""Which coding agent (Claude Code, Codex, Gemini CLI, ...) started a run,
and the project it works in, for the badge on the run in the app.

Set it explicitly (the soliton skills do, in job scripts):

    export SOLITON_AGENT=claude            # the provider: claude, openai, gemini, ...
    export SOLITON_AGENT_PROJECT=fno-experiments   # default: the git repository's name
    export SOLITON_AGENT_NAME="Claude Code"        # optional

Otherwise it is recognised from what agents set in the commands they run
(CLAUDECODE=1 for Claude Code, CODEX_SANDBOX... for Codex, GEMINI_CLI=1).
A job submitted from an agent's shell inherits them; one started over SSH
doesn't, hence the variables. SOLITON_AGENT=none turns it off.
"""

from __future__ import annotations

import os
import subprocess
from pathlib import Path
from typing import Dict, Mapping, Optional

# Providers by what agents and people call them (as the server's agents.py).
_PROVIDERS = {
    "anthropic": ("anthropic", "claude", "claude-code", "claude code", "claudecode"),
    "openai": ("openai", "open ai", "codex", "chatgpt", "gpt"),
    "google": ("google", "gemini", "gemini-cli", "jules"),
    "cursor": ("cursor",),
    "github": ("github", "copilot", "github-copilot"),
    "mistral": ("mistral", "le chat"),
}
_ALIASES = {alias: key for key, aliases in _PROVIDERS.items() for alias in aliases}
PROVIDER_NAMES = {"anthropic": "Claude", "openai": "OpenAI", "google": "Gemini",
                  "cursor": "Cursor", "github": "Copilot", "mistral": "Mistral"}
_OFF = {"0", "none", "off", "no", "false"}

# (variable, value or None for "any"), provider, agent name.
_DETECT = (
    (("CLAUDECODE", "1"), "anthropic", "Claude Code"),
    (("CODEX_SANDBOX", None), "openai", "Codex"),
    (("CODEX_SANDBOX_NETWORK_DISABLED", None), "openai", "Codex"),
    (("CODEX_THREAD_ID", None), "openai", "Codex"),
    (("GEMINI_CLI", "1"), "google", "Gemini CLI"),
    (("CURSOR_AGENT", "1"), "cursor", "Cursor"),
)


def normalize_provider(text: Optional[str]) -> str:
    """"Claude Code" -> "anthropic", "codex" -> "openai"; others as given,
    lower case."""
    clean = (text or "").strip().lower()
    return _ALIASES.get(clean, clean[:40])


def provider_name(provider: str) -> str:
    return PROVIDER_NAMES.get(provider, provider.title() if provider else "Agent")


def agent_info(env: Mapping[str, str] = os.environ, cwd: Optional[str] = None,
               project_of=None) -> Optional[Dict[str, str]]:
    """{"provider", "name", "project"} of the agent running this, or None
    when no agent is (or SOLITON_AGENT=none)."""
    explicit = env.get("SOLITON_AGENT", "").strip()
    if explicit.lower() in _OFF:
        return None
    provider, name = "", ""
    if explicit:
        provider = normalize_provider(explicit)
    else:
        for (variable, value), detected, label in _DETECT:
            found = env.get(variable)
            if found and (value is None or found == value):
                provider, name = detected, label
                break
    if not provider:
        return None
    name = env.get("SOLITON_AGENT_NAME", "").strip()[:100] or name or provider_name(provider)
    project = env.get("SOLITON_AGENT_PROJECT", "").strip()[:200]
    if not project:
        project = (project_of or repository_name)(cwd or os.getcwd())
    return {"provider": provider, "name": name, "project": project}


def repository_name(directory: str, timeout: float = 3) -> str:
    """The name of the git repository [directory] is in, else the
    directory's own name."""
    try:
        result = subprocess.run(["git", "-C", directory, "rev-parse", "--show-toplevel"],
                                capture_output=True, text=True, timeout=timeout)
        if result.returncode == 0 and result.stdout.strip():
            return Path(result.stdout.strip()).name[:200]
    except (OSError, subprocess.SubprocessError):
        pass
    return Path(directory).name[:200]


def agent_headers(info: Optional[Dict[str, str]]) -> Dict[str, str]:
    """Headers saying who the agent is, for requests made with the main
    token (an agent token already says it)."""
    if not info:
        return {}
    return {"X-Soliton-Agent": info["provider"], "X-Soliton-Agent-Name": info["name"],
            "X-Soliton-Agent-Project": info["project"]}
