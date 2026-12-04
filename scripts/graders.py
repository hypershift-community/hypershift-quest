"""Grader backends for the game-master orchestrator.

A backend turns one grading prompt into one CLI invocation and turns that
CLI's stdout back into the model's final text. Everything else -- the
prompt, the per-answer isolation, the evidence check and the score
arithmetic -- lives in scripts/game-master.py and is the same for every
backend.

Built-in backends:

    claude   Claude Code (`claude -p`). The default. Tools are denied
             except Read, which is confined to the HyperShift checkout
             when one is configured.
    pi       pi (`pi -p`), with any model pi can reach. Runs with no
             tools, extensions, skills, MCP, context files or session.
             pi cannot confine its read tool to one directory, so pi
             graders never get source access.
    command  Any other CLI, configured as an argv. The prompt is written
             to stdin, or replaces an argument that is exactly "{prompt}".
             The model and effort are exported as QUEST_GRADER_MODEL and
             QUEST_GRADER_EFFORT. stdout must contain the grader's JSON
             verdict. Tool sandboxing is the command's responsibility.

Settings resolve, highest first: environment (GM_GRADER, GM_MODEL,
GM_EFFORT, GM_GRADER_COMMAND -- the launchers' --grader, --model and
--effort flags set these), then the [grader] table of the config file
(GM_CONFIG, default quest.toml), then the defaults.
"""

import json
import os
import shlex
import shutil
import tomllib
from dataclasses import dataclass, field

DEFAULT_BACKEND = "claude"

# Claude Code tools a grader must never use. Read is added to the list
# when no HyperShift checkout is configured.
CLAUDE_DENY = ("Bash,Edit,Write,NotebookEdit,WebFetch,WebSearch,Agent,"
               "Task,Glob,Grep")

PROMPT_PLACEHOLDER = "{prompt}"


class ConfigError(ValueError):
    """Invalid grader settings; reported before any round is graded."""


@dataclass(frozen=True)
class Settings:
    backend: str = DEFAULT_BACKEND
    model: str = ""
    effort: str = ""
    command: tuple = ()


@dataclass(frozen=True)
class Invocation:
    argv: list
    stdin: str = ""
    env: dict = field(default_factory=dict)


class Backend:
    """One grader CLI. Subclasses define how to call it and read it."""

    name = ""
    # Effort levels the CLI accepts; None passes any value through.
    efforts = None
    # Whether a grader can be limited to reading the HyperShift checkout.
    # Backends without it never get tools, and the prompt says so.
    source_access = False

    def executable(self, settings):
        raise NotImplementedError

    def invocation(self, prompt, settings, hs_root):
        raise NotImplementedError

    def result_text(self, stdout):
        """The model's final text, from which the verdict is parsed."""
        return stdout

    def validate(self, settings):
        if settings.command:
            raise ConfigError(
                f"grader command is only used by the 'command' backend, "
                f"not '{self.name}'")
        if settings.effort and self.efforts is not None and \
                settings.effort not in self.efforts:
            raise ConfigError(
                f"effort '{settings.effort}' is not valid for the "
                f"'{self.name}' backend; use one of: "
                + ", ".join(self.efforts))
        exe = self.executable(settings)
        if not shutil.which(exe):
            raise ConfigError(
                f"grader CLI '{exe}' for the '{self.name}' backend was not "
                "found in PATH")


class ClaudeBackend(Backend):
    name = "claude"
    efforts = ("low", "medium", "high", "xhigh", "max")
    source_access = True

    def executable(self, settings):
        return "claude"

    def invocation(self, prompt, settings, hs_root):
        argv = ["claude", "-p", prompt, "--strict-mcp-config",
                "--output-format", "json"]
        if settings.model:
            argv += ["--model", settings.model]
        if settings.effort:
            argv += ["--effort", settings.effort]
        if hs_root:
            # The grader may read the cited source, nothing else.
            pattern = "Read(//" + hs_root.lstrip("/") + "/**)"
            argv += ["--add-dir", hs_root,
                     "--allowedTools", pattern,
                     "--disallowedTools", CLAUDE_DENY]
        else:
            argv += ["--disallowedTools", CLAUDE_DENY + ",Read"]
        return Invocation(argv)

    def result_text(self, stdout):
        text = stdout.strip()
        try:
            envelope = json.loads(text)
        except json.JSONDecodeError:
            # Tolerate stray output around the JSON envelope.
            start, end = text.find("{"), text.rfind("}")
            if start < 0 or end <= start:
                raise ValueError("claude output contains no JSON envelope")
            envelope = json.loads(text[start:end + 1])
        if not isinstance(envelope, dict):
            raise ValueError("claude output is not a JSON object")
        if envelope.get("is_error"):
            raise RuntimeError(
                "claude reported an error: "
                + str(envelope.get("result") or envelope.get("subtype")))
        return str(envelope.get("result") or "")


class PiBackend(Backend):
    name = "pi"
    efforts = ("off", "minimal", "low", "medium", "high", "xhigh", "max")
    source_access = False

    def executable(self, settings):
        return "pi"

    def invocation(self, prompt, settings, hs_root):
        # An ephemeral run with nothing loaded but the model: no tools,
        # no extensions, skills, prompt templates, MCP servers, context
        # files, project-local resources or saved session. The prompt is
        # read from stdin.
        argv = ["pi", "-p", "--no-session", "--no-tools",
                "--no-extensions", "--no-skills", "--no-prompt-templates",
                "--no-themes", "--no-context-files", "--no-mcp",
                "--no-approve", "--offline"]
        if settings.model:
            argv += ["--model", settings.model]
        if settings.effort:
            argv += ["--thinking", settings.effort]
        return Invocation(argv, stdin=prompt)


class CommandBackend(Backend):
    name = "command"
    efforts = None
    source_access = False

    def executable(self, settings):
        return settings.command[0] if settings.command else ""

    def validate(self, settings):
        if not settings.command:
            raise ConfigError(
                "the 'command' backend needs a command: set "
                "[grader].command in the config or GM_GRADER_COMMAND")
        exe = self.executable(settings)
        if not shutil.which(exe):
            raise ConfigError(f"grader command '{exe}' was not found")

    def invocation(self, prompt, settings, hs_root):
        argv = list(settings.command)
        stdin = prompt
        if PROMPT_PLACEHOLDER in argv:
            argv = [prompt if arg == PROMPT_PLACEHOLDER else arg
                    for arg in argv]
            stdin = ""
        env = {}
        if settings.model:
            env["QUEST_GRADER_MODEL"] = settings.model
        if settings.effort:
            env["QUEST_GRADER_EFFORT"] = settings.effort
        return Invocation(argv, stdin=stdin, env=env)


BACKENDS = {b.name: b for b in (ClaudeBackend(), PiBackend(),
                                CommandBackend())}


def _read_config(path):
    if not path:
        return {}
    try:
        with open(path, "rb") as fh:
            data = tomllib.load(fh)
    except FileNotFoundError:
        return {}
    except (OSError, tomllib.TOMLDecodeError) as exc:
        raise ConfigError(f"config {path}: {exc}") from exc
    table = data.get("grader", {})
    if not isinstance(table, dict):
        raise ConfigError(f"config {path}: [grader] must be a table")
    return table


def _config_string(table, key, path):
    value = table.get(key, "")
    if not isinstance(value, str):
        raise ConfigError(f"config {path}: grader.{key} must be a string")
    return value.strip()


def load_settings(env, config_path):
    """Resolve grader settings from the environment and the config file."""
    table = _read_config(config_path)
    backend = (env.get("GM_GRADER") or "").strip() or \
        _config_string(table, "backend", config_path) or DEFAULT_BACKEND
    model = (env.get("GM_MODEL") or "").strip() or \
        _config_string(table, "model", config_path)
    effort = (env.get("GM_EFFORT") or "").strip() or \
        _config_string(table, "effort", config_path)

    raw = (env.get("GM_GRADER_COMMAND") or "").strip()
    if raw:
        try:
            command = tuple(shlex.split(raw))
        except ValueError as exc:
            raise ConfigError(f"GM_GRADER_COMMAND: {exc}") from exc
    else:
        value = table.get("command", [])
        if not isinstance(value, list) or \
                not all(isinstance(arg, str) for arg in value):
            raise ConfigError(
                f"config {config_path}: grader.command must be an array "
                "of strings")
        command = tuple(value)
    return Settings(backend.lower(), model, effort, command)


def resolve(settings):
    """Validate the settings and return their backend."""
    backend = BACKENDS.get(settings.backend)
    if backend is None:
        raise ConfigError(
            f"unknown grader backend '{settings.backend}'; use one of: "
            + ", ".join(BACKENDS))
    backend.validate(settings)
    return backend


def describe(settings):
    """A one-line summary for the launcher's banner."""
    parts = [settings.backend]
    if settings.backend == "command":
        parts.append(shlex.join(settings.command))
    if settings.model:
        parts.append(f"model {settings.model}")
    if settings.effort:
        parts.append(f"effort {settings.effort}")
    return ", ".join(parts)
