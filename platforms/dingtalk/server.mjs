#!/usr/bin/env node
/**
 * Local stdio MCP server for DingTalk Docs.
 *
 * The official DingTalk Workspace CLI (`dws`) handles authentication, token
 * refresh, and MCP gateway requests.
 *
 * Requires Node.js 18 or later and a signed-in dws session.
 *   ./scripts/install-dws.sh
 *   ./scripts/dws.sh auth login --device
 *
 * The server uses newline-delimited JSON-RPC 2.0 over stdio and logs to stderr.
 */

import { spawn } from 'node:child_process';
import { mkdirSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const SERVER_NAME = 'dingtalk-doc-mcp';
const SERVER_VERSION = '0.1.0';
const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url));
const DWS_SCRIPT = path.join(SCRIPT_DIR, 'scripts', 'dws.sh');

/**
 * @param {string[]} args
 * @param {{input?: string|null, timeoutMs?: number}} opts
 * @returns {Promise<{code:number, stdout:string, stderr:string, timedOut:boolean}>}
 */
function runDws(args, { input = null, timeoutMs = 120_000 } = {}) {
  return new Promise((resolve) => {
    let child;
    try {
      child = spawn(DWS_SCRIPT, args, {
        stdio: ['pipe', 'pipe', 'pipe'],
      });
    } catch (err) {
      resolve({ code: -1, stdout: '', stderr: String(err), timedOut: false });
      return;
    }

    let stdout = '';
    let stderr = '';
    let settled = false;
    let timedOut = false;

    child.stdout.setEncoding('utf8');
    child.stderr.setEncoding('utf8');
    child.stdout.on('data', (d) => {
      stdout += d;
      if (stdout.length > 64 * 1024 * 1024) {
        stdout = stdout.slice(0, 64 * 1024 * 1024);
      }
    });
    child.stderr.on('data', (d) => {
      stderr += d;
    });

    const timer = setTimeout(() => {
      timedOut = true;
      child.kill('SIGKILL');
    }, timeoutMs);

    const finish = (code) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolve({ code, stdout, stderr, timedOut });
    };

    child.on('error', (err) => {
      stderr += `\n${String(err)}`;
      finish(-1);
    });
    child.on('close', (code) => finish(code ?? -1));

    if (input !== null) child.stdin.end(input);
    else child.stdin.end();
  });
}

function parseJson(text) {
  const trimmed = String(text || '').trim();
  if (!trimmed) return null;
  try {
    return JSON.parse(trimmed);
  } catch {
    // dws sometimes prints warnings or informational messages before the JSON.
    const start = trimmed.indexOf('{');
    const end = trimmed.lastIndexOf('}');
    if (start >= 0 && end > start) {
      try {
        return JSON.parse(trimmed.slice(start, end + 1));
      } catch {
        return null;
      }
    }
    return null;
  }
}

async function runJson(args, opts = {}) {
  const res = await runDws(args, opts);
  if (res.timedOut) {
    throw new Error(`dws ${args.join(' ')} timed out after ${opts.timeoutMs || 120_000} ms.`);
  }
  if (res.code !== 0) {
    const detail = (res.stderr || res.stdout || '').trim().slice(0, 4000);
    throw new Error(`dws exited with code ${res.code}. ${detail || 'No output.'}`);
  }
  const data = parseJson(res.stdout);
  if (data === null) {
    throw new Error(`Expected JSON from dws. ${res.stdout.trim().slice(0, 2000)}`);
  }
  if (data.error) {
    const e = data.error;
    const msg = typeof e === 'string' ? e : e.message || JSON.stringify(e);
    throw new Error(`dws returned an error. ${msg}`);
  }
  return data;
}

// ---------------------------------------------------------------------------
// Tool argument validation
// ---------------------------------------------------------------------------

function requireString(args, key, { allowEmpty = false } = {}) {
  const v = args?.[key];
  if (typeof v !== 'string' || (!allowEmpty && !v.trim())) {
    throw new Error(`${key} must be a nonempty string.`);
  }
  return v;
}

function optionalString(args, key) {
  const v = args?.[key];
  if (v === undefined || v === null || v === '') return undefined;
  if (typeof v !== 'string') throw new Error(`${key} must be a string.`);
  return v;
}

function optionalInt(args, key, { min, max } = {}) {
  const v = args?.[key];
  if (v === undefined || v === null) return undefined;
  const n = Number(v);
  if (!Number.isInteger(n)) throw new Error(`${key} must be an integer.`);
  if (min !== undefined && n < min) throw new Error(`${key} must be at least ${min}.`);
  if (max !== undefined && n > max) throw new Error(`${key} must be at most ${max}.`);
  return n;
}

function requireConfirm(args, action) {
  if (args?.confirm === true) return true;
  return (
    `The write operation (${action}) requires confirmation.\n` +
    'Confirm the target and content with the user, then call the tool again with `"confirm": true`.'
  );
}

function jsonText(obj) {
  return JSON.stringify(obj, null, 2);
}

function safeFilename(name) {
  const base = path.basename(String(name || ''));
  return base.replace(/[\\/:*?"<>|\u0000-\u001f]/g, '_').slice(0, 180) || 'export';
}

// ---------------------------------------------------------------------------
// Tool handlers
// ---------------------------------------------------------------------------

async function toolSearch(args) {
  const query = optionalString(args, 'query');
  const limit = optionalInt(args, 'limit', { min: 1, max: 30 }) ?? 10;
  const extensions = Array.isArray(args?.extensions)
    ? args.extensions.map((x) => String(x).replace(/^\./, '').toLowerCase())
    : [];

  const cmd = query
    ? ['drive', 'search', '--limit', String(limit), '--query', query, '-f', 'json']
    : // Use legacy doc search for recent documents because drive search requires --query.
      // parseJson handles the warning that precedes the JSON response.
      ['doc', 'search', '--limit', String(limit), '-f', 'json'];

  const data = await runJson(cmd);

  let docs = data.doc_results?.documents ?? data.documents ?? [];
  let files = data.drive_results?.items ?? [];

  if (extensions.length) {
    docs = docs.filter((d) => extensions.includes(String(d.extension || '').toLowerCase()));
    files = files.filter((f) => extensions.includes(String(f.extension || '').toLowerCase()));
  }

  return jsonText({
    query: query ?? null,
    documents: docs.map((d) => ({
      name: d.name,
      nodeId: d.nodeId,
      extension: d.extension,
      type: d.contentType,
      url: d.docUrl,
      updatedAt: d.updateTime || d.lastEditTime || null,
    })),
    driveFiles: files.map((f) => ({
      name: f.name,
      fileId: f.fileId,
      extension: f.extension,
      path: f.path,
      updatedAt: f.modifyTime || null,
    })),
    note: 'Pass nodeId to dingtalk_doc_read or dingtalk_doc_info.',
  });
}

async function toolInfo(args) {
  const node = requireString(args, 'node');
  const data = await runJson(['doc', 'info', '--node', node, '-f', 'json']);
  return jsonText(data);
}

async function toolRead(args) {
  const node = requireString(args, 'node');
  const version = optionalInt(args, 'version', { min: 0 });
  const maxChars = optionalInt(args, 'maxChars', { min: 500, max: 200_000 }) ?? 60_000;

  const cmd = ['doc', 'read', '--node', node, '-f', 'json'];
  if (version !== undefined) cmd.push('--version', String(version));
  const password = optionalString(args, 'password');
  if (password) cmd.push('--password', password);

  const data = await runJson(cmd);
  const markdown = data.markdown ?? data.content ?? '';
  if (!markdown) {
    return jsonText(data);
  }

  let text = markdown;
  if (text.length > maxChars) {
    text = text.slice(0, maxChars);
    text +=
      `\n\n> Showing the first ${maxChars} of ${markdown.length} characters. ` +
      'Increase maxChars or use dingtalk_doc_blocks to read the document in sections.';
  }

  const header = data.title ? `# ${data.title}\n\n` : '';
  const footer = data.docUrl ? `\n\n---\n[Source document](${data.docUrl})` : '';
  return `${header}${text}${footer}`;
}

async function toolBlocks(args) {
  const node = requireString(args, 'node');
  const start = optionalInt(args, 'startIndex', { min: 0 });
  const end = optionalInt(args, 'endIndex', { min: 0 });
  const blockType = optionalString(args, 'blockType');

  const cmd = ['doc', 'block', 'list', '--node', node, '-f', 'json'];
  if (start !== undefined) cmd.push('--start-index', String(start));
  if (end !== undefined) cmd.push('--end-index', String(end));
  if (blockType) cmd.push('--block-type', blockType);

  return jsonText(await runJson(cmd));
}

async function toolComments(args) {
  const node = requireString(args, 'node');
  const limit = optionalInt(args, 'limit', { min: 1, max: 50 }) ?? 20;
  const type = optionalString(args, 'type');
  const resolveStatus = optionalString(args, 'resolveStatus');

  const cmd = ['doc', 'comment', 'list', '--node', node, '--limit', String(limit), '-f', 'json'];
  if (type) cmd.push('--type', type);
  if (resolveStatus) cmd.push('--resolve-status', resolveStatus);

  return jsonText(await runJson(cmd));
}

async function toolCreate(args) {
  const gate = requireConfirm(args, 'create document');
  if (gate !== true) return gate;

  const name = requireString(args, 'name');
  const markdown = optionalString(args, 'markdown') ?? '';
  const folderId = optionalString(args, 'folderId');
  const workspaceId = optionalString(args, 'workspaceId');

  const cmd = ['doc', 'create', '--name', name, '--content', '-', '-f', 'json'];
  if (folderId) cmd.push('--folder', folderId);
  if (workspaceId) cmd.push('--workspace', workspaceId);

  const data = await runJson(cmd, { input: markdown, timeoutMs: 180_000 });
  return `Document created.\n\n${jsonText(data)}`;
}

async function toolUpdate(args) {
  const node = requireString(args, 'node');
  const mode = optionalString(args, 'mode') ?? 'append';
  if (!['append', 'overwrite'].includes(mode)) {
    throw new Error('mode must be append or overwrite.');
  }

  const gate = requireConfirm(args, `update document, mode=${mode}`);
  if (gate !== true) return gate;

  const markdown = optionalString(args, 'markdown');
  if (!markdown) throw new Error('markdown must be nonempty.');

  const cmd = ['doc', 'update', '--node', node, '--mode', mode, '--content', '-', '-f', 'json'];
  if (mode === 'overwrite') cmd.push('--yes');

  const index = optionalInt(args, 'index', { min: 0 });
  if (index !== undefined) cmd.push('--index', String(index));

  const data = await runJson(cmd, { input: markdown, timeoutMs: 180_000 });
  return `Document updated in ${mode} mode. Use dingtalk_doc_read to verify the result.\n\n${jsonText(data)}`;
}

async function toolExport(args) {
  const node = requireString(args, 'node');
  const format = optionalString(args, 'format') ?? 'markdown';
  const extMap = { markdown: 'md', docx: 'docx', pdf: 'pdf' };
  if (!extMap[format]) throw new Error('format must be markdown, docx, or pdf.');

  const exportDir = path.resolve(
    process.env.DINGTALK_MCP_EXPORT_DIR || path.join(process.cwd(), 'exports')
  );
  mkdirSync(exportDir, { recursive: true });

  const filename = safeFilename(args?.filename || `${node}.${extMap[format]}`);
  const output = path.join(exportDir, filename);
  if (!output.startsWith(exportDir + path.sep)) {
    throw new Error('Invalid export filename.');
  }

  // doc export uses --export-format. runJson skips the informational messages
  // that this command prints before the JSON response.
  const data = await runJson(
    ['doc', 'export', '--node', node, '--export-format', format, '--output', output],
    { timeoutMs: 330_000 }
  );

  return `Exported to ${output}.\n\n${jsonText(data)}`;
}

async function toolWikiSearch(args) {
  const workspace = requireString(args, 'workspace');
  const query = requireString(args, 'query');
  const limit = optionalInt(args, 'limit', { min: 1, max: 30 }) ?? 10;

  const data = await runJson([
    'wiki',
    'node',
    'search',
    '--workspace',
    workspace,
    '--query',
    query,
    '--limit',
    String(limit),
    '-f',
    'json',
  ]);
  return jsonText(data);
}

async function toolAuthStatus() {
  return jsonText(await runJson(['auth', 'status', '-f', 'json'], { timeoutMs: 30_000 }));
}

// ---------------------------------------------------------------------------
// Tool definitions
// ---------------------------------------------------------------------------

const TOOLS = [
  {
    name: 'dingtalk_doc_search',
    title: 'Search DingTalk Docs',
    description:
      'Search DingTalk documents and Drive files the current user can access. ' +
      'Returns names, IDs, types, and links when available. Omit query to list recently accessed documents. Read-only.',
    inputSchema: {
      type: 'object',
      additionalProperties: false,
      properties: {
        query: { type: 'string', description: 'Search keyword. Omit to list recently accessed documents.' },
        limit: { type: 'integer', minimum: 1, maximum: 30, description: 'Result limit. Defaults to 10.' },
        extensions: {
          type: 'array',
          items: { type: 'string' },
          description: 'Filter by file extension, such as ["adoc", "pdf", "axls"]. The adoc extension is for online text documents.',
        },
      },
    },
    handler: toolSearch,
  },
  {
    name: 'dingtalk_doc_info',
    title: 'Get Document Metadata',
    description: 'Get metadata for a document, folder, or file, including its title, type, URL, and knowledge base. Read-only.',
    inputSchema: {
      type: 'object',
      additionalProperties: false,
      required: ['node'],
      properties: {
        node: { type: 'string', description: 'Document ID or alidocs.dingtalk.com URL.' },
      },
    },
    handler: toolInfo,
  },
  {
    name: 'dingtalk_doc_read',
    title: 'Read Document Content',
    description:
      'Read the Markdown content of a DingTalk text document (adoc) by ID or URL. ' +
      'Supports earlier versions and a character limit. Read-only.',
    inputSchema: {
      type: 'object',
      additionalProperties: false,
      required: ['node'],
      properties: {
        node: { type: 'string', description: 'Document ID or alidocs.dingtalk.com URL.' },
        version: { type: 'integer', minimum: 0, description: 'Version number. Use 0 for the original or omit for the latest.' },
        password: { type: 'string', description: 'Access password for a password-protected public document.' },
        maxChars: {
          type: 'integer',
          minimum: 500,
          maximum: 200000,
          description: 'Character limit for the document body. Defaults to 60,000. The result indicates when content is truncated.',
        },
      },
    },
    handler: toolRead,
  },
  {
    name: 'dingtalk_doc_blocks',
    title: 'List Document Blocks',
    description:
      'List top-level blocks such as headings, paragraphs, lists, and tables. ' +
      'Use the returned block IDs and indices to locate blocks for editing. Read-only.',
    inputSchema: {
      type: 'object',
      additionalProperties: false,
      required: ['node'],
      properties: {
        node: { type: 'string', description: 'Document ID or URL.' },
        startIndex: { type: 'integer', minimum: 0, description: 'Start index, inclusive.' },
        endIndex: { type: 'integer', minimum: 0, description: 'End index, inclusive.' },
        blockType: {
          type: 'string',
          description: 'Filter by block type, such as heading, paragraph, table, or unorderedList.',
        },
      },
    },
    handler: toolBlocks,
  },
  {
    name: 'dingtalk_doc_comments',
    title: 'List Document Comments',
    description: 'List document-wide or inline comments, with an optional filter by resolution status. Read-only.',
    inputSchema: {
      type: 'object',
      additionalProperties: false,
      required: ['node'],
      properties: {
        node: { type: 'string', description: 'Document ID or URL.' },
        limit: { type: 'integer', minimum: 1, maximum: 50, description: 'Results per page. Defaults to 20.' },
        type: { type: 'string', enum: ['global', 'inline'], description: 'Comment type.' },
        resolveStatus: {
          type: 'string',
          enum: ['resolved', 'unresolved'],
          description: 'Resolution status.',
        },
      },
    },
    handler: toolComments,
  },
  {
    name: 'dingtalk_doc_create',
    title: 'Create Document',
    description:
      'Create a DingTalk text document with optional Markdown content in a folder or knowledge base. ' +
      'This write operation requires confirm to be true.',
    inputSchema: {
      type: 'object',
      additionalProperties: false,
      required: ['name', 'confirm'],
      properties: {
        name: { type: 'string', description: 'Document title.' },
        markdown: { type: 'string', description: 'Initial Markdown content.' },
        folderId: { type: 'string', description: 'Destination folder nodeId. The default destination is the My Documents root.' },
        workspaceId: { type: 'string', description: 'Destination knowledge base ID. If both IDs are given, folderId takes precedence.' },
        confirm: { type: 'boolean', description: 'Set to true after the user confirms.' },
      },
    },
    handler: toolCreate,
  },
  {
    name: 'dingtalk_doc_update',
    title: 'Update Document',
    description:
      'Add content with append mode (the default) or replace the entire document with overwrite mode. ' +
      'This write operation requires confirm to be true.',
    inputSchema: {
      type: 'object',
      additionalProperties: false,
      required: ['node', 'markdown', 'confirm'],
      properties: {
        node: { type: 'string', description: 'Document ID or URL.' },
        markdown: { type: 'string', description: 'Markdown content to write.' },
        mode: { type: 'string', enum: ['append', 'overwrite'], description: 'Defaults to append.' },
        index: {
          type: 'integer',
          minimum: 0,
          description: 'In append mode, insert before this block index. Omit to add content at the end.',
        },
        confirm: { type: 'boolean', description: 'Set to true after the user confirms.' },
      },
    },
    handler: toolUpdate,
  },
  {
    name: 'dingtalk_doc_export',
    title: 'Export Document',
    description:
      'Download an online document as Markdown, DOCX, or PDF to the local exports directory. ' +
      'Set DINGTALK_MCP_EXPORT_DIR to use a different directory.',
    inputSchema: {
      type: 'object',
      additionalProperties: false,
      required: ['node'],
      properties: {
        node: { type: 'string', description: 'Document ID or URL.' },
        format: {
          type: 'string',
          enum: ['markdown', 'docx', 'pdf'],
          description: 'Export format. Defaults to markdown.',
        },
        filename: { type: 'string', description: 'Output filename only.' },
      },
    },
    handler: toolExport,
  },
  {
    name: 'dingtalk_wiki_search',
    title: 'Search a Knowledge Base',
    description: 'Search for items by keyword in the specified knowledge base. Read-only.',
    inputSchema: {
      type: 'object',
      additionalProperties: false,
      required: ['workspace', 'query'],
      properties: {
        workspace: { type: 'string', description: 'Knowledge base ID (workspaceId) or URL.' },
        query: { type: 'string', description: 'Search keyword.' },
        limit: { type: 'integer', minimum: 1, maximum: 30, description: 'Result limit. Defaults to 10.' },
      },
    },
    handler: toolWikiSearch,
  },
  {
    name: 'dingtalk_auth_status',
    title: 'Check Sign-in Status',
    description: 'Check the active organization, user, and token expiration when troubleshooting sign-in or access errors. Read-only.',
    inputSchema: { type: 'object', additionalProperties: false, properties: {} },
    handler: toolAuthStatus,
  },
];

// ---------------------------------------------------------------------------
// MCP stdio request handling
// ---------------------------------------------------------------------------

function send(msg) {
  process.stdout.write(`${JSON.stringify(msg)}\n`);
}

function sendResult(id, result) {
  send({ jsonrpc: '2.0', id, result });
}

function sendError(id, code, message) {
  send({ jsonrpc: '2.0', id, error: { code, message } });
}

async function handle(msg) {
  const { id, method, params } = msg;
  const isNotification = id === undefined || id === null;

  if (method === 'initialize') {
    sendResult(id, {
      protocolVersion: params?.protocolVersion || '2025-06-18',
      capabilities: { tools: { listChanged: false } },
      serverInfo: { name: SERVER_NAME, version: SERVER_VERSION },
      instructions:
        'Use dingtalk_doc_read with a URL or nodeId to read a document. Use dingtalk_doc_search to search. ' +
        'Get the user\'s approval before creating or updating a document, then pass confirm as true.',
    });
    return;
  }

  if (isNotification) return;

  if (method === 'ping') {
    sendResult(id, {});
    return;
  }

  if (method === 'tools/list') {
    sendResult(id, {
      tools: TOOLS.map(({ name, title, description, inputSchema }) => ({
        name,
        title,
        description,
        inputSchema,
      })),
    });
    return;
  }

  if (method === 'tools/call') {
    const name = params?.name;
    const tool = TOOLS.find((t) => t.name === name);
    if (!tool) {
      sendError(id, -32602, `Unknown tool ${name}.`);
      return;
    }
    try {
      const text = await tool.handler(params?.arguments ?? {});
      sendResult(id, { content: [{ type: 'text', text: String(text) }] });
    } catch (err) {
      sendResult(id, {
        content: [{ type: 'text', text: `Calling ${name} failed. ${err?.message || String(err)}` }],
        isError: true,
      });
    }
    return;
  }

  sendError(id, -32601, `Unsupported method ${method}.`);
}

let buffer = '';
process.stdin.setEncoding('utf8');
process.stdin.on('data', (chunk) => {
  buffer += chunk;
  let idx;
  while ((idx = buffer.indexOf('\n')) >= 0) {
    const line = buffer.slice(0, idx).trim();
    buffer = buffer.slice(idx + 1);
    if (!line) continue;

    let msg;
    try {
      msg = JSON.parse(line);
    } catch {
      sendError(null, -32700, 'Could not parse JSON.');
      continue;
    }
    handle(msg).catch((err) => {
      if (msg?.id !== undefined && msg?.id !== null) {
        sendError(msg.id, -32603, `Internal error. ${err?.message || String(err)}`);
      }
    });
  }
});

process.stdin.on('end', () => {
  process.exit(0);
});

process.on('SIGTERM', () => process.exit(0));
process.on('SIGINT', () => process.exit(0));

process.stderr.write(
  `[${SERVER_NAME}] v${SERVER_VERSION} started with ${TOOLS.length} tools.\n`
);
