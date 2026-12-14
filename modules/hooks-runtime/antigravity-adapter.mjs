// Antigravity command-hook adapter over hook-core.mjs.
//
// Antigravity runs plugin command hooks synchronously with cwd = <plugin-root>, passes camelCase
// protojson on stdin, and parses stdout strictly as protojson (exit 0 required; non-zero exits
// fail open). This adapter translates Antigravity's stdin payload into the Claude-shaped payload
// that shared hook scripts expect, runs the script with cwd/CLAUDE_PROJECT_DIR set to the user's
// workspace directory (and AGENT_HARNESS=antigravity, which selects model-tier-guard's tier map), and translates the script's decision back to Antigravity's strict schema.
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { claudeToolName, runHook } from "./hook-core.mjs";

const CONFIRM_PREFIX = "needs confirmation: ";

const stripConfirm = (reason) =>
  typeof reason === "string" && reason.startsWith(CONFIRM_PREFIX)
    ? reason.slice(CONFIRM_PREFIX.length)
    : reason;

const EVENT_TO_CLAUDE = {
  "session.start": "SessionStart",
  "prompt.submit": "UserPromptSubmit",
  "tool.before": "PreToolUse",
  "tool.after": "PostToolUse",
  stop: "Stop",
};

// agy denies a PreToolUse hook whose output is `{}` (empty reason), so "no opinion" must be an explicit allow.
// Other events treat `{}` as "nothing to do".
export const noOpinion = (event) => (event === "tool.before" ? { decision: "allow" } : {});

export function translateToolInput(nativeToolName, rawArgs) {
  const args = rawArgs && typeof rawArgs === "object" && !Array.isArray(rawArgs) ? rawArgs : {};
  switch (nativeToolName) {
    case "run_command":
      return { ...args, command: args.CommandLine ?? args.command ?? "" };
    case "read_file": {
      const out = { ...args, file_path: args.Path ?? args.file_path ?? "" };
      if (Number.isInteger(args.StartLine)) out.offset = args.StartLine;
      if (Number.isInteger(args.StartLine) && Number.isInteger(args.EndLine) && args.EndLine >= args.StartLine) {
        out.limit = args.EndLine - args.StartLine + 1;
      }
      return out;
    }
    case "edit_file":
      return {
        ...args,
        file_path: args.Path ?? args.file_path ?? "",
        old_string: args.Target ?? args.old_string ?? "",
        new_string: args.Replacement ?? args.new_string ?? "",
      };
    case "write_file":
      return {
        ...args,
        file_path: args.Path ?? args.file_path ?? "",
        content: args.Content ?? args.content ?? "",
      };
    case "invoke_subagent":
      return {
        ...args,
        prompt: args.Prompt ?? args.prompt ?? "",
        subagent_type: args.TypeName ?? args.subagent_type ?? "",
        description: args.Role ?? args.description ?? "",
        ...((args.Model ?? args.model) !== undefined && { model: args.Model ?? args.model }),
      };
    case "send_message":
      return {
        ...args,
        to: args.Recipient ?? args.to ?? "",
        message: args.Message ?? args.message ?? "",
      };
    default:
      return { ...args };
  }
}

const SUBAGENT_BACK = { model: "Model", prompt: "Prompt", subagent_type: "TypeName", description: "Role" };

export function reverseToolInput(nativeToolName, updatedInput) {
  if (!updatedInput || typeof updatedInput !== "object" || Array.isArray(updatedInput)) return null;
  const out = {};
  const mapped = {}; // applied last, so a rewritten value beats its untouched native twin whatever the key order
  for (const [k, v] of Object.entries(updatedInput)) {
    if (nativeToolName === "run_command" && k === "command") {
      out.CommandLine = v;
    } else if ((nativeToolName === "read_file" || nativeToolName === "edit_file" || nativeToolName === "write_file") && k === "file_path") {
      out.Path = v;
    } else if (nativeToolName === "edit_file" && k === "old_string") {
      out.Target = v;
    } else if (nativeToolName === "edit_file" && k === "new_string") {
      out.Replacement = v;
    } else if (nativeToolName === "write_file" && k === "content") {
      out.Content = v;
    } else if (nativeToolName === "invoke_subagent" && Object.hasOwn(SUBAGENT_BACK, k)) {
      // translateToolInput defaults these to "": do not write a default back as a real native field
      if (v !== "" || k === "model") mapped[SUBAGENT_BACK[k]] = v;
    } else {
      out[k] = v;
    }
  }
  Object.assign(out, mapped);
  return Object.keys(out).length > 0 ? out : null;
}

export function translateInput(event, agyPayload = {}) {
  const cwd = agyPayload.cwd || agyPayload.workspacePaths?.[0] || process.cwd();
  const base = {
    hook_event_name: EVENT_TO_CLAUDE[event] ?? event,
    session_id: agyPayload.conversationId ?? "",
    cwd,
  };
  if (typeof agyPayload.transcriptPath === "string" && agyPayload.transcriptPath) {
    base.transcript_path = agyPayload.transcriptPath;
  }
  const parentId = agyPayload.parentConversationId ?? agyPayload.parent_conversation_id;
  if (typeof parentId === "string" && parentId) {
    base.agent_id = parentId;
  } else if (agyPayload.isSubagent === true) {
    base.agent_id = agyPayload.conversationId || "subagent";
  }
  if (event === "tool.before" || event === "tool.after") {
    const nativeTool = agyPayload.toolCall?.name ?? "";
    const out = {
      ...base,
      tool_name: claudeToolName(nativeTool),
      tool_input: translateToolInput(nativeTool, agyPayload.toolCall?.args),
    };
    if (event === "tool.after" && typeof agyPayload.error === "string" && agyPayload.error) {
      out.tool_error = agyPayload.error;
    }
    return out;
  }
  if (event === "session.start") {
    return { ...base, source: "startup" };
  }
  if (event === "prompt.submit") {
    return { ...base, prompt: agyPayload.lastUserInput ?? "" };
  }
  if (event === "stop") {
    return { ...base, stop_hook_active: Boolean(agyPayload.continuationActive) };
  }
  return base;
}

export function translateOutput(event, enforce, nativeToolName, agyPayload, hookResult) {
  if (!hookResult || typeof hookResult !== "object") return noOpinion(event);
  if (event === "tool.before") {
    if (hookResult.asked) {
      return { decision: "ask", reason: stripConfirm(hookResult.reason) || "Hook requires confirmation." };
    }
    if (hookResult.deny) {
      if (enforce === "block") return { decision: "deny", reason: hookResult.reason };
      return { decision: "allow", reason: hookResult.reason };
    }
    const overwrite = reverseToolInput(nativeToolName, hookResult.updatedInput);
    if (overwrite) {
      const out = { decision: "allow", overwrite };
      if (hookResult.additionalContext) out.reason = hookResult.additionalContext;
      return out;
    }
    if (hookResult.additionalContext) {
      return { decision: "allow", reason: hookResult.additionalContext };
    }
    return noOpinion(event);
  }
  if (event === "tool.after") {
    return {};
  }
  if (event === "session.start") {
    if (hookResult.additionalContext) {
      return { injectSteps: [{ systemMessage: { systemMessage: hookResult.additionalContext } }] };
    }
    return {};
  }
  if (event === "prompt.submit") {
    if (hookResult.deny && enforce === "block") {
      return {
        injectSteps: [{ errorMessage: { userMessage: hookResult.reason } }],
        terminationBehavior: "terminate",
      };
    }
    if (hookResult.additionalContext) {
      return { injectSteps: [{ systemMessage: { systemMessage: hookResult.additionalContext } }] };
    }
    return {};
  }
  if (event === "stop") {
    if (hookResult.deny && enforce === "block" && !agyPayload?.continuationActive) {
      return { decision: "continue", reason: hookResult.reason };
    }
    return {};
  }
  return {};
}

function parseArgs(argv) {
  const out = { enforce: "warn" };
  for (let i = 0; i < argv.length; i++) {
    const k = argv[i];
    const v = argv[i + 1];
    if (k === "--event" && v) { out.event = v; i++; }
    else if (k === "--enforce" && v) { out.enforce = v; i++; }
    else if (k === "--script" && v) { out.script = v; i++; }
    else if (k === "--id" && v) { out.id = v; i++; }
    else if (k === "--timeout" && v) { out.timeout = Number(v); i++; }
  }
  return out;
}

async function readStdin() {
  const chunks = [];
  for await (const chunk of process.stdin) chunks.push(chunk);
  return Buffer.concat(chunks).toString("utf8");
}

async function main() {
  const args = parseArgs(process.argv.slice(2));
  if (!args.event || !args.script) {
    process.stdout.write(`${JSON.stringify(noOpinion(args.event))}\n`);
    return;
  }
  let agyPayload = {};
  try {
    const raw = await readStdin();
    if (raw.trim()) agyPayload = JSON.parse(raw);
  } catch {
    process.stdout.write(`${JSON.stringify(noOpinion(args.event))}\n`);
    return;
  }
  // PreInvocation fires before every model call in a turn; turn-level prompt hooks run once at invocation 0.
  if (args.event === "prompt.submit" && (agyPayload.invocationNum ?? 0) !== 0) {
    process.stdout.write("{}\n");
    return;
  }
  const scriptPath = resolve(process.cwd(), args.script);
  const workspaceCwd = agyPayload.cwd || agyPayload.workspacePaths?.[0] || process.cwd();
  const payload = translateInput(args.event, agyPayload);
  const timeoutMs = Number.isInteger(args.timeout) && args.timeout > 0 ? args.timeout * 1000 : undefined;
  const home = process.env.HOME || "";
  const defaultSkillsDirs = home ? `${home}/.gemini/config/skills:${home}/.gemini/config/plugins` : "";
  const hookEnv = { ...process.env, CLAUDE_PROJECT_DIR: workspaceCwd, AGENT_HARNESS: "antigravity" };
  if (!hookEnv.AGENT_SKILLS_DIRS && !hookEnv.AGENT_SKILLS_DIR && defaultSkillsDirs) {
    hookEnv.AGENT_SKILLS_DIRS = defaultSkillsDirs;
  }
  const r = await runHook({
    script: scriptPath,
    payload,
    timeoutMs,
    cwd: workspaceCwd,
    env: hookEnv,
  });
  if ((r.unrunnable || r.failed) && args.enforce === "block") {
    const why = r.unrunnable ? `cannot run ${scriptPath} (${r.unrunnable})` : `${scriptPath} ${r.failed}`;
    process.stderr.write(`agent-env hook ${args.id || args.script}: ${why}; its block gate did not run\n`);
  }
  const nativeTool = agyPayload.toolCall?.name ?? "";
  const out = translateOutput(args.event, args.enforce, nativeTool, agyPayload, r);
  process.stdout.write(`${JSON.stringify(out)}\n`);
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  await main();
}
