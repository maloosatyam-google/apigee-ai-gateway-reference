/**
 * Pure Apigee proxy bundle helpers for Ask Apigee (`list_proxy_files`,
 * `read_proxy_file`, `update_dev_proxy_policy`).
 *
 * Kept 100% free of network and filesystem I/O so `adminAgentCore.js` and unit
 * tests can exercise ZIP round-tripping, path resolution, XML/JS validation,
 * and unified diff generation in memory. Uses Node's built-in `node:zlib` and
 * `node:vm` — zero external npm dependencies.
 */

import zlib from 'node:zlib';
import vm from 'node:vm';
import { AdminAgentError } from './adminAgentCore.js';

/**
 * Proxies maintained directly in the Apigee UI rather than from a bundle.
 * Read-only inspection (`list_proxy_files`, `read_proxy_file`) is allowed on
 * every proxy including `mcp`, while `update_dev_proxy_policy` refuses `mcp`
 * for the same reason `apigee/scripts/deploy_proxy.sh` does.
 */
export const UI_MANAGED_PROXIES = new Set(['mcp']);

export const PROXY_NAME_RE = /^[a-z0-9][a-z0-9_-]{0,63}$/;

/** Established Apigee policy prefixes in this repository (GEMINI.md Rule 1). */
export const ALLOWED_POLICY_PREFIXES = [
  'AM-',
  'CORS-',
  'DC-',
  'DJWT-',
  'EV-',
  'JS-',
  'KVM-',
  'LTQ-',
  'ML-',
  'MLC-',
  'OAS-',
  'PP-',
  'Q-',
  'QC-',
  'RF-',
  'SA-',
  'SC-',
  'SCL-',
  'SCP-',
  'SMR-',
  'SUP-',
  'VA-',
];

/** Keep single-read slices safely inside `truncateToolResult` (6000 chars). */
export const MAX_READ_CHARS = 4500;
export const DEFAULT_READ_LINES = 140;
export const MAX_READ_LINES = 250;
export const MAX_WRITE_FILE_CHARS = 120_000;

const TEXT_FILE_RE = /\.(xml|js|yaml|yml|json|properties|graphql|py|md|txt)$/i;

const EDITABLE_BUNDLE_PATTERNS = [
  /^apiproxy\/[A-Za-z0-9_-]+\.xml$/,
  /^apiproxy\/proxies\/[A-Za-z0-9_.-]+\.xml$/,
  /^apiproxy\/targets\/[A-Za-z0-9_.-]+\.xml$/,
  /^apiproxy\/policies\/[A-Za-z0-9_.-]+\.xml$/,
  /^apiproxy\/resources\/jsc\/[A-Za-z0-9_.-]+\.js$/,
  /^apiproxy\/resources\/oas\/[A-Za-z0-9_.-]+\.(yaml|yml|json)$/,
  /^apiproxy\/resources\/properties\/[A-Za-z0-9_.-]+\.properties$/,
];

// ---------------------------------------------------------------------------
// CRC-32 & Minimal Standard ZIP Reader / Writer (Node built-in zlib)
// ---------------------------------------------------------------------------

const CRC32_TABLE = (() => {
  const table = new Uint32Array(256);
  for (let i = 0; i < 256; i += 1) {
    let c = i;
    for (let k = 0; k < 8; k += 1) {
      c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    }
    table[i] = c >>> 0;
  }
  return table;
})();

export function crc32(buf) {
  let crc = 0xffffffff;
  for (let i = 0; i < buf.length; i += 1) {
    crc = CRC32_TABLE[(crc ^ buf[i]) & 0xff] ^ (crc >>> 8);
  }
  return (crc ^ 0xffffffff) >>> 0;
}

const ZIP_LOCAL_SIG = 0x04034b50;
const ZIP_CD_SIG = 0x02014b50;
const ZIP_EOCD_SIG = 0x06054b50;

function sanitizeZipEntryName(rawName) {
  const name = String(rawName || '').replace(/\\/g, '/');
  if (!name || name.startsWith('/') || name.includes('\0')) {
    throw new AdminAgentError(`Invalid bundle entry path "${rawName}".`);
  }
  const parts = name.split('/');
  if (parts.some((p) => p === '..')) {
    throw new AdminAgentError(`Refusing bundle entry with path traversal: "${rawName}".`);
  }
  return name;
}

/**
 * Unpack an Apigee proxy bundle ZIP (`?format=bundle`) into an ordered Map of
 * `path -> { raw: Buffer, text: string | null }`. Directory-only entries are
 * omitted.
 */
export function unzipBundle(input) {
  const buf = Buffer.isBuffer(input) ? input : Buffer.from(input || []);
  if (buf.length < 22) {
    throw new AdminAgentError('Proxy bundle archive is empty or truncated.', 'apigee_error');
  }

  let eocdOffset = -1;
  const minEocd = Math.max(0, buf.length - 65558);
  for (let pos = buf.length - 22; pos >= minEocd; pos -= 1) {
    if (buf.readUInt32LE(pos) === ZIP_EOCD_SIG) {
      const commentLen = buf.readUInt16LE(pos + 20);
      if (pos + 22 + commentLen <= buf.length) {
        eocdOffset = pos;
        break;
      }
    }
  }
  if (eocdOffset < 0) {
    throw new AdminAgentError('Proxy bundle is not a valid ZIP archive (missing EOCD).', 'apigee_error');
  }

  const totalEntries = buf.readUInt16LE(eocdOffset + 10);
  const cdSize = buf.readUInt32LE(eocdOffset + 12);
  const cdOffset = buf.readUInt32LE(eocdOffset + 16);
  if (cdOffset + cdSize > eocdOffset) {
    throw new AdminAgentError('Proxy bundle central directory is truncated.', 'apigee_error');
  }

  const entries = new Map();
  let cdPos = cdOffset;
  for (let i = 0; i < totalEntries && cdPos < cdOffset + cdSize; i += 1) {
    if (buf.readUInt32LE(cdPos) !== ZIP_CD_SIG) {
      throw new AdminAgentError('Corrupt central directory entry in proxy bundle.', 'apigee_error');
    }
    const compMethod = buf.readUInt16LE(cdPos + 10);
    const compSize = buf.readUInt32LE(cdPos + 20);
    const uncompSize = buf.readUInt32LE(cdPos + 24);
    const nameLen = buf.readUInt16LE(cdPos + 28);
    const extraLen = buf.readUInt16LE(cdPos + 30);
    const commentLen = buf.readUInt16LE(cdPos + 32);
    const localOffset = buf.readUInt32LE(cdPos + 42);
    const rawName = buf.subarray(cdPos + 46, cdPos + 46 + nameLen).toString('utf8');
    cdPos += 46 + nameLen + extraLen + commentLen;

    if (rawName.endsWith('/')) continue;
    const name = sanitizeZipEntryName(rawName);

    if (localOffset + 30 > buf.length || buf.readUInt32LE(localOffset) !== ZIP_LOCAL_SIG) {
      throw new AdminAgentError(`Missing local header for "${name}" in proxy bundle.`, 'apigee_error');
    }
    const localNameLen = buf.readUInt16LE(localOffset + 26);
    const localExtraLen = buf.readUInt16LE(localOffset + 28);
    const dataStart = localOffset + 30 + localNameLen + localExtraLen;
    const dataEnd = dataStart + compSize;
    if (dataEnd > buf.length) {
      throw new AdminAgentError(`Truncated compressed payload for "${name}".`, 'apigee_error');
    }
    const compSlice = buf.subarray(dataStart, dataEnd);

    let raw;
    if (compMethod === 0) {
      raw = Buffer.from(compSlice);
    } else if (compMethod === 8) {
      raw = zlib.inflateRawSync(compSlice);
    } else {
      throw new AdminAgentError(`Unsupported ZIP compression method ${compMethod} on "${name}".`, 'apigee_error');
    }
    if (raw.length !== uncompSize) {
      throw new AdminAgentError(`Size mismatch unpacking "${name}" (${raw.length} != ${uncompSize}).`, 'apigee_error');
    }

    const text = TEXT_FILE_RE.test(name) ? raw.toString('utf8') : null;
    entries.set(name, { raw, text });
  }

  return entries;
}

/**
 * Pack an entries Map (`path -> { raw?, text? } | string | Buffer`) into a
 * standard ZIP archive `Buffer` ready for Apigee `POST /apis?action=import`.
 */
export function zipBundle(entriesMap) {
  const localParts = [];
  const cdParts = [];
  let localOffset = 0;

  const paths = [...entriesMap.keys()].sort((a, b) => a.localeCompare(b));
  let count = 0;

  for (const rawPath of paths) {
    const name = sanitizeZipEntryName(rawPath);
    if (name.endsWith('/')) continue;
    const entry = entriesMap.get(rawPath);
    let raw;
    if (typeof entry === 'string') {
      raw = Buffer.from(entry, 'utf8');
    } else if (Buffer.isBuffer(entry)) {
      raw = entry;
    } else if (entry && typeof entry.text === 'string') {
      raw = Buffer.from(entry.text, 'utf8');
    } else if (entry && Buffer.isBuffer(entry.raw)) {
      raw = entry.raw;
    } else {
      raw = Buffer.alloc(0);
    }

    const nameBuf = Buffer.from(name, 'utf8');
    const sum = crc32(raw);
    const compMethod = raw.length > 0 ? 8 : 0;
    const compData = compMethod === 8 ? zlib.deflateRawSync(raw) : raw;
    const flags = 0x0800; // UTF-8 filename
    const dosTime = 0x0000;
    const dosDate = 0x0021; // 1980-01-01

    const localHeader = Buffer.alloc(30 + nameBuf.length);
    localHeader.writeUInt32LE(ZIP_LOCAL_SIG, 0);
    localHeader.writeUInt16LE(20, 4); // version needed (2.0)
    localHeader.writeUInt16LE(flags, 6);
    localHeader.writeUInt16LE(compMethod, 8);
    localHeader.writeUInt16LE(dosTime, 10);
    localHeader.writeUInt16LE(dosDate, 12);
    localHeader.writeUInt32LE(sum, 14);
    localHeader.writeUInt32LE(compData.length, 18);
    localHeader.writeUInt32LE(raw.length, 22);
    localHeader.writeUInt16LE(nameBuf.length, 26);
    localHeader.writeUInt16LE(0, 28); // extra len
    nameBuf.copy(localHeader, 30);

    const cdHeader = Buffer.alloc(46 + nameBuf.length);
    cdHeader.writeUInt32LE(ZIP_CD_SIG, 0);
    cdHeader.writeUInt16LE((3 << 8) | 20, 4); // Unix + ZIP 2.0
    cdHeader.writeUInt16LE(20, 6);
    cdHeader.writeUInt16LE(flags, 8);
    cdHeader.writeUInt16LE(compMethod, 10);
    cdHeader.writeUInt16LE(dosTime, 12);
    cdHeader.writeUInt16LE(dosDate, 14);
    cdHeader.writeUInt32LE(sum, 16);
    cdHeader.writeUInt32LE(compData.length, 20);
    cdHeader.writeUInt32LE(raw.length, 24);
    cdHeader.writeUInt16LE(nameBuf.length, 28);
    cdHeader.writeUInt16LE(0, 30);
    cdHeader.writeUInt16LE(0, 32);
    cdHeader.writeUInt16LE(0, 34);
    cdHeader.writeUInt16LE(0, 36);
    cdHeader.writeUInt32LE((0o100644 << 16) >>> 0, 38);
    cdHeader.writeUInt32LE(localOffset, 42);
    nameBuf.copy(cdHeader, 46);

    localParts.push(localHeader, compData);
    cdParts.push(cdHeader);
    localOffset += localHeader.length + compData.length;
    count += 1;
  }

  const cdBuf = Buffer.concat(cdParts);
  const eocd = Buffer.alloc(22);
  eocd.writeUInt32LE(ZIP_EOCD_SIG, 0);
  eocd.writeUInt16LE(0, 4);
  eocd.writeUInt16LE(0, 6);
  eocd.writeUInt16LE(count, 8);
  eocd.writeUInt16LE(count, 10);
  eocd.writeUInt32LE(cdBuf.length, 12);
  eocd.writeUInt32LE(localOffset, 16);
  eocd.writeUInt16LE(0, 20);

  return Buffer.concat([...localParts, cdBuf, eocd]);
}

// ---------------------------------------------------------------------------
// Proxy & Path Guards
// ---------------------------------------------------------------------------

export function normalizeProxyName(raw) {
  const name = String(raw || '').trim().toLowerCase();
  if (!name) throw new AdminAgentError('Proxy name is required.');
  if (!PROXY_NAME_RE.test(name)) {
    throw new AdminAgentError(`"${raw}" is not a valid Apigee proxy name.`);
  }
  return name;
}

export function assertWritableDevProxy(raw) {
  const name = normalizeProxyName(raw);
  if (UI_MANAGED_PROXIES.has(name)) {
    throw new AdminAgentError(
      `Refusing to modify "${name}": it is managed directly in the Apigee UI rather than from a proxy bundle. ` +
        'You can inspect its policies with read_proxy_file, or modify a repo-backed proxy such as ai-gateway-v1 on dev.',
      'forbidden_target'
    );
  }
  return name;
}

export function normalizeServiceAccount(raw) {
  const sa = String(raw || '').trim();
  if (!sa) return '';
  return sa.replace(/^projects\/[^/]+\/serviceAccounts\//, '');
}

export function repoPathForProxyFile(proxy, bundlePath = '') {
  if (!proxy || UI_MANAGED_PROXIES.has(proxy)) return null;
  return bundlePath ? `apigee/proxies/${proxy}/${bundlePath}` : `apigee/proxies/${proxy}`;
}

export function isEditableBundlePath(bundlePath) {
  return EDITABLE_BUNDLE_PATTERNS.some((re) => re.test(bundlePath));
}

function normalizeProxyEnv(rawEnv, defaultEnv = 'prod') {
  const env = rawEnv ? String(rawEnv).trim().toLowerCase() : defaultEnv;
  if (env !== 'prod' && env !== 'dev') {
    throw new AdminAgentError(`Unknown environment "${rawEnv}". Use "prod" or "dev".`);
  }
  return env;
}

function normalizeRequestedBundlePath(rawPath) {
  const p = typeof rawPath === 'string' ? rawPath.trim() : '';
  if (!p) throw new AdminAgentError('Proxy file "path" is required.');
  if (p.length > 240 || p.includes('..') || p.includes('\\') || /[\u0000-\u001f]/.test(p)) {
    throw new AdminAgentError(`Invalid proxy file path "${rawPath}".`);
  }
  return p;
}

/** Whitelist arguments for `list_proxy_files`, `read_proxy_file`, and `update_dev_proxy_policy`. */
export function validateProxyArgs(name, rawArgs) {
  const args = rawArgs && typeof rawArgs === 'object' ? rawArgs : {};
  switch (name) {
    case 'list_proxy_files': {
      const env = normalizeProxyEnv(args.env, 'prod');
      const proxy = args.proxy ? normalizeProxyName(args.proxy) : '';
      return proxy ? { proxy, env } : { proxy: '', env };
    }
    case 'read_proxy_file': {
      const proxy = normalizeProxyName(args.proxy);
      const path = normalizeRequestedBundlePath(args.path);
      const env = normalizeProxyEnv(args.env, 'prod');
      const out = { proxy, path, env };
      if (args.startLine !== undefined && args.startLine !== null && args.startLine !== '') {
        const s = Number(args.startLine);
        if (!Number.isInteger(s) || s < 1 || s > 100_000) {
          throw new AdminAgentError('startLine must be a positive integer.');
        }
        out.startLine = s;
      }
      if (args.endLine !== undefined && args.endLine !== null && args.endLine !== '') {
        const e = Number(args.endLine);
        if (!Number.isInteger(e) || e < 1 || e > 100_000) {
          throw new AdminAgentError('endLine must be a positive integer.');
        }
        if (out.startLine && e < out.startLine) {
          throw new AdminAgentError('endLine must be greater than or equal to startLine.');
        }
        out.endLine = e;
      }
      return out;
    }
    case 'update_dev_proxy_policy': {
      if (args.env !== undefined && String(args.env).trim().toLowerCase() !== 'dev') {
        throw new AdminAgentError(
          `Refusing to target "${args.env}": update_dev_proxy_policy only deploys to "dev". Production proxy changes go through a pull request in git.`,
          'forbidden_target'
        );
      }
      const proxy = assertWritableDevProxy(args.proxy);
      const path = normalizeRequestedBundlePath(args.path);
      const hasSearch = args.search !== undefined && args.search !== null && String(args.search).length > 0;
      const hasContent = args.content !== undefined && args.content !== null && String(args.content).length > 0;
      if (hasSearch && hasContent) {
        throw new AdminAgentError('Pass either ("search" and "replace") or "content", not both.');
      }
      if (!hasSearch && !hasContent) {
        throw new AdminAgentError('update_dev_proxy_policy needs either ("search" and "replace") or full "content".');
      }
      if (hasSearch && (args.replace === undefined || args.replace === null)) {
        throw new AdminAgentError('update_dev_proxy_policy needs "replace" (may be "") when "search" is provided.');
      }
      const out = { proxy, path };
      if (hasSearch) {
        const search = String(args.search);
        const replace = String(args.replace);
        if (search.length > MAX_WRITE_FILE_CHARS || replace.length > MAX_WRITE_FILE_CHARS) {
          throw new AdminAgentError(`Edit snippet is too large (max ${MAX_WRITE_FILE_CHARS} chars).`);
        }
        out.search = search;
        out.replace = replace;
      } else {
        const content = String(args.content);
        if (content.length > MAX_WRITE_FILE_CHARS) {
          throw new AdminAgentError(`File content is too large (max ${MAX_WRITE_FILE_CHARS} chars).`);
        }
        out.content = content;
      }
      if (args.summary) {
        out.summary = String(args.summary).trim().slice(0, 240);
      }
      return out;
    }
    default:
      throw new AdminAgentError(`Unknown tool "${name}".`, 'unknown_tool');
  }
}

/**
 * Resolve a bundle path or bare policy/script name (`SUP-UserPrompt`,
 * `AutoRouting.js`, `proxies/default.xml`, `apiproxy/policies/SUP-UserPrompt.xml`)
 * against the files actually inside `entries`.
 */
export function resolveBundleFilePath(entries, rawPath) {
  const trimmed = String(rawPath || '').trim().replace(/^\.\//, '');
  if (!trimmed || trimmed.includes('..') || trimmed.includes('\\') || trimmed.includes('\0')) {
    throw new AdminAgentError(`Invalid proxy file path "${rawPath}".`);
  }

  const keys = [...entries.keys()];
  if (entries.has(trimmed)) return trimmed;
  if (!trimmed.startsWith('apiproxy/') && entries.has(`apiproxy/${trimmed}`)) {
    return `apiproxy/${trimmed}`;
  }

  const policyExact = `apiproxy/policies/${trimmed.replace(/\.xml$/i, '')}.xml`;
  if (!trimmed.includes('/') && entries.has(policyExact)) return policyExact;

  const jsExact = `apiproxy/resources/jsc/${trimmed.replace(/\.js$/i, '')}.js`;
  if (!trimmed.includes('/') && entries.has(jsExact)) return jsExact;

  const lower = trimmed.toLowerCase();
  const matches = keys.filter((k) => {
    const kl = k.toLowerCase();
    const base = kl.split('/').pop() || '';
    const stem = base.replace(/\.(xml|js|yaml|yml|json|properties)$/i, '');
    return kl === lower || kl === `apiproxy/${lower}` || kl.endsWith(`/${lower}`) || base === lower || stem === lower;
  });

  if (matches.length === 1) return matches[0];
  if (matches.length > 1) {
    throw new AdminAgentError(
      `File "${trimmed}" is ambiguous — specify one of: ${matches.join(', ')}.`
    );
  }

  const sample = keys.slice(0, 12).join(', ');
  throw new AdminAgentError(
    `No file matching "${trimmed}" in this proxy bundle. Available files include: ${sample}${keys.length > 12 ? ', …' : ''}.`
  );
}

export function resolveWritableBundlePath(entries, rawPath, { allowCreate = false } = {}) {
  const trimmed = String(rawPath || '').trim().replace(/^\.\//, '');
  if (!trimmed || trimmed.includes('..') || trimmed.includes('\\') || trimmed.includes('\0')) {
    throw new AdminAgentError(`Invalid proxy file path "${rawPath}".`);
  }

  try {
    const existing = resolveBundleFilePath(entries, trimmed);
    if (!isEditableBundlePath(existing)) {
      throw new AdminAgentError(`"${existing}" is not an editable text resource.`);
    }
    return { path: existing, created: false };
  } catch (err) {
    if (!allowCreate || /ambiguous/i.test(err.message)) throw err;
  }

  // Creating a brand-new policy XML or JS callout.
  let candidate = trimmed;
  if (!candidate.includes('/')) {
    candidate = candidate.endsWith('.js')
      ? `apiproxy/resources/jsc/${candidate}`
      : `apiproxy/policies/${candidate.replace(/\.xml$/i, '')}.xml`;
  } else if (!candidate.startsWith('apiproxy/')) {
    candidate = `apiproxy/${candidate}`;
  }

  if (!isEditableBundlePath(candidate)) {
    throw new AdminAgentError(
      `Cannot create "${candidate}". New files must be under apiproxy/policies/*.xml or apiproxy/resources/jsc/*.js.`
    );
  }
  if (candidate.startsWith('apiproxy/policies/')) {
    const base = candidate.slice('apiproxy/policies/'.length, -'.xml'.length);
    if (!ALLOWED_POLICY_PREFIXES.some((p) => base.startsWith(p))) {
      throw new AdminAgentError(
        `New policy "${base}" must start with an established Apigee type prefix (${ALLOWED_POLICY_PREFIXES.join(', ')}).`
      );
    }
  }
  return { path: candidate, created: true };
}

// ---------------------------------------------------------------------------
// XML & JavaScript Validation
// ---------------------------------------------------------------------------

/**
 * Quote-aware XML structural validator. Rejects DTD/ENTITY declarations (XXE
 * prevention), mismatched or unclosed tags, and policy XMLs whose root `name`
 * attribute disagrees with the policy filename.
 */
export function validateProxyXml(xmlText, filePath = '') {
  const raw = String(xmlText || '');
  if (!raw.trim()) {
    throw new AdminAgentError(`XML content for "${filePath || 'file'}" cannot be empty.`);
  }
  if (/<!(?:DOCTYPE|ENTITY)\b/i.test(raw)) {
    throw new AdminAgentError(`DOCTYPE and ENTITY declarations are not allowed in Apigee XML ("${filePath}").`);
  }

  // Replace comments, CDATA, and XML processing instructions with whitespace of
  // equal newline count so line numbers stay accurate.
  const keepLines = (match) => match.replace(/[^\n]/g, ' ');
  const cleaned = raw
    .replace(/<!--[\s\S]*?-->/g, keepLines)
    .replace(/<!\[CDATA\[[\s\S]*?\]\]>/g, keepLines)
    .replace(/<\?xml[\s\S]*?\?>/gi, keepLines);

  if (/<!--/.test(cleaned)) {
    throw new AdminAgentError(`Unclosed XML comment in "${filePath}".`);
  }

  const stack = [];
  let rootTag = null;
  let rootAttrs = '';
  let rootClosed = false;
  let pos = 0;

  const lineAt = (idx) => {
    let line = 1;
    for (let k = 0; k < idx && k < cleaned.length; k += 1) {
      if (cleaned.charCodeAt(k) === 10) line += 1;
    }
    return line;
  };

  while (pos < cleaned.length) {
    const lt = cleaned.indexOf('<', pos);
    if (lt < 0) break;
    if (rootClosed && cleaned.slice(pos, lt).trim()) {
      throw new AdminAgentError(`Unexpected text after root element in "${filePath}" (line ${lineAt(lt)}).`);
    }

    // Scan to matching '>' while respecting single/double quotes inside attributes.
    let i = lt + 1;
    let quote = 0;
    while (i < cleaned.length) {
      const ch = cleaned.charCodeAt(i);
      if (quote) {
        if (ch === quote) quote = 0;
      } else if (ch === 34 || ch === 39) {
        quote = ch;
      } else if (ch === 62) {
        break;
      }
      i += 1;
    }
    if (i >= cleaned.length) {
      throw new AdminAgentError(`Unclosed "<" tag in "${filePath}" (line ${lineAt(lt)}).`);
    }

    const inside = cleaned.slice(lt + 1, i).trim();
    if (!inside) {
      throw new AdminAgentError(`Empty "<>" tag in "${filePath}" (line ${lineAt(lt)}).`);
    }

    if (inside.startsWith('/')) {
      const closeName = inside.slice(1).trim();
      if (!/^[A-Za-z_][A-Za-z0-9_.:-]*$/.test(closeName)) {
        throw new AdminAgentError(`Malformed closing tag "</${closeName}>" in "${filePath}" (line ${lineAt(lt)}).`);
      }
      const top = stack.pop();
      if (!top) {
        throw new AdminAgentError(`Unexpected closing tag "</${closeName}>" in "${filePath}" (line ${lineAt(lt)}).`);
      }
      if (top.name !== closeName) {
        throw new AdminAgentError(
          `Mismatched XML tag in "${filePath}" (line ${lineAt(lt)}): expected "</${top.name}>" (opened on line ${top.line}), found "</${closeName}>".`
        );
      }
      if (stack.length === 0) rootClosed = true;
    } else {
      if (rootClosed) {
        throw new AdminAgentError(`Multiple root elements in "${filePath}" (line ${lineAt(lt)}).`);
      }
      const selfClosing = inside.endsWith('/');
      const body = selfClosing ? inside.slice(0, -1).trim() : inside;
      const m = /^([A-Za-z_][A-Za-z0-9_.:-]*)([\s\S]*)$/.exec(body);
      if (!m) {
        throw new AdminAgentError(`Malformed opening tag "<${inside.slice(0, 30)}>" in "${filePath}" (line ${lineAt(lt)}).`);
      }
      const tagName = m[1];
      if (!rootTag) {
        rootTag = tagName;
        rootAttrs = m[2] || '';
      }
      if (selfClosing) {
        if (stack.length === 0) rootClosed = true;
      } else {
        stack.push({ name: tagName, line: lineAt(lt) });
      }
    }
    pos = i + 1;
  }

  if (!rootTag) {
    throw new AdminAgentError(`"${filePath}" does not contain a root XML element.`);
  }
  if (stack.length > 0) {
    const unclosed = stack[stack.length - 1];
    throw new AdminAgentError(`Unclosed XML tag "<${unclosed.name}>" (opened on line ${unclosed.line}) in "${filePath}".`);
  }

  if (filePath.startsWith('apiproxy/policies/') && filePath.endsWith('.xml')) {
    const expectedName = filePath.slice('apiproxy/policies/'.length, -'.xml'.length);
    const nameMatch = /\bname\s*=\s*(?:"([^"]+)"|'([^']+)')/.exec(rootAttrs);
    const declared = nameMatch ? nameMatch[1] ?? nameMatch[2] : '';
    if (declared !== expectedName) {
      throw new AdminAgentError(
        `Policy file "${filePath}" must declare name="${expectedName}" on its <${rootTag}> root element (got "${declared || '(missing)'}").`
      );
    }
  }

  return { rootTag };
}

/** Compile-only syntax check for `apiproxy/resources/jsc/*.js`. */
export function validateProxyJs(jsText, filePath = 'callout.js') {
  const raw = String(jsText || '');
  if (!raw.trim()) {
    throw new AdminAgentError(`JavaScript resource "${filePath}" cannot be empty.`);
  }
  try {
    // Compiles without executing so syntax errors fail before upload.
    new vm.Script(raw, { filename: filePath });
  } catch (err) {
    throw new AdminAgentError(`JavaScript syntax error in "${filePath}": ${err.message}`);
  }
}

// ---------------------------------------------------------------------------
// Bundle Inspection (`list_proxy_files` / `read_proxy_file`)
// ---------------------------------------------------------------------------

function extractTagValues(xml, tag) {
  const stripped = String(xml || '').replace(/<!--[\s\S]*?-->/g, '');
  const re = new RegExp(`<${tag}>([^<]+)</${tag}>`, 'g');
  const out = [];
  for (const m of stripped.matchAll(re)) {
    const v = m[1].trim();
    if (v && !out.includes(v)) out.push(v);
  }
  return out;
}

function extractFlowNames(xml) {
  const stripped = String(xml || '').replace(/<!--[\s\S]*?-->/g, '');
  const names = [];
  if (/<PreFlow\b/.test(stripped)) names.push('PreFlow');
  for (const m of stripped.matchAll(/<Flow\b[^>]*\bname\s*=\s*"([^"]+)"/g)) {
    if (m[1] && !names.includes(m[1])) names.push(m[1]);
  }
  if (/<EventFlow\b/.test(stripped)) names.push('EventFlow');
  if (/<PostFlow\b/.test(stripped)) names.push('PostFlow');
  if (/<PostClientFlow\b/.test(stripped)) names.push('PostClientFlow');
  return names;
}

/**
 * Summarize an unpacked proxy bundle in a compact object (~1–3.5 KB even for
 * `ai-gateway-v1`'s 65 files) so `truncateToolResult` never truncates it.
 */
export function summarizeProxyBundle({ proxy, env, revision, space, entries }) {
  const proxies = [];
  const targets = [];
  const policies = [];
  const scripts = [];
  const specs = [];

  for (const [path, entry] of [...entries.entries()].sort(([a], [b]) => a.localeCompare(b))) {
    const text = entry.text ?? '';
    if (path.startsWith('apiproxy/proxies/') && path.endsWith('.xml')) {
      const basePath = extractTagValues(text, 'BasePath')[0] || '';
      proxies.push({
        path,
        basePath,
        flows: extractFlowNames(text),
        steps: extractTagValues(text, 'Name'),
      });
    } else if (path.startsWith('apiproxy/targets/') && path.endsWith('.xml')) {
      const url = extractTagValues(text, 'URL')[0] || '';
      targets.push({
        path,
        ...(url ? { url } : {}),
        flows: extractFlowNames(text),
        steps: extractTagValues(text, 'Name'),
      });
    } else if (path.startsWith('apiproxy/policies/') && path.endsWith('.xml')) {
      const stripped = text.replace(/<!--[\s\S]*?-->/g, '').replace(/<\?xml[\s\S]*?\?>/gi, '').trim();
      const rootMatch = /^<([A-Za-z_][A-Za-z0-9_.:-]*)\b/.exec(stripped);
      const type = rootMatch ? rootMatch[1] : 'Policy';
      const name = path.slice('apiproxy/policies/'.length, -'.xml'.length);
      const disp = extractTagValues(text, 'DisplayName')[0] || '';
      policies.push({
        name,
        type,
        ...(disp && disp !== name ? { displayName: disp } : {}),
      });
    } else if (path.startsWith('apiproxy/resources/jsc/')) {
      scripts.push({
        path,
        lines: text ? text.split('\n').length : 0,
      });
    } else if (path.startsWith('apiproxy/resources/')) {
      specs.push({
        path,
        lines: text ? text.split('\n').length : 0,
      });
    }
  }

  return {
    proxy,
    env,
    revision: String(revision),
    ...(space ? { space } : {}),
    editableOnDev: !UI_MANAGED_PROXIES.has(proxy),
    ...(repoPathForProxyFile(proxy) ? { repoPath: repoPathForProxyFile(proxy) } : {}),
    proxies,
    targets,
    policies,
    scripts,
    ...(specs.length ? { specs } : {}),
  };
}

/**
 * Slice a bundle text file by 1-based line range, capping output characters so
 * `truncateToolResult` never mangles the JSON wrapper.
 */
export function sliceBundleFile({ proxy, env, revision, entries, requestedPath, startLine, endLine }) {
  const path = resolveBundleFilePath(entries, requestedPath);
  const entry = entries.get(path);
  if (!entry || entry.text === null) {
    throw new AdminAgentError(`"${path}" is a binary entry and cannot be read as text.`);
  }

  const allLines = entry.text.split('\n');
  const totalLines = allLines.length;
  const start = Math.max(1, Math.min(totalLines || 1, Number(startLine) || 1));
  const requestedSpan = endLine ? Math.max(start, Number(endLine)) - start + 1 : DEFAULT_READ_LINES;
  const maxEnd = Math.min(totalLines, start + Math.min(MAX_READ_LINES, Math.max(1, requestedSpan)) - 1);

  let actualEnd = start - 1;
  let charCount = 0;
  const picked = [];
  for (let ln = start; ln <= maxEnd; ln += 1) {
    const lineText = `${ln}: ${allLines[ln - 1]}`;
    if (picked.length > 0 && charCount + lineText.length + 1 > MAX_READ_CHARS) break;
    picked.push(lineText);
    charCount += lineText.length + 1;
    actualEnd = ln;
  }

  return {
    proxy,
    env,
    revision: String(revision),
    path,
    ...(repoPathForProxyFile(proxy, path) ? { repoPath: repoPathForProxyFile(proxy, path) } : {}),
    totalLines,
    startLine: start,
    endLine: actualEnd,
    hasMore: actualEnd < totalLines,
    ...(actualEnd < totalLines ? { nextStartLine: actualEnd + 1 } : {}),
    content: picked.join('\n'),
  };
}

// ---------------------------------------------------------------------------
// Bundle Editing & Diffing (`update_dev_proxy_policy`)
// ---------------------------------------------------------------------------

export function shortBundleFileLabel(bundlePath) {
  return String(bundlePath || '').replace(/^apiproxy\//, '');
}

/**
 * Compact unified diff (`---` / `+++` / `@@` hunks with 2 context lines) for
 * UI display and review.
 */
export function buildUnifiedLineDiff(beforeText, afterText, filePath, maxChars = 3200) {
  const a = beforeText === null || beforeText === undefined ? [] : String(beforeText).split('\n');
  const b = afterText === null || afterText === undefined ? [] : String(afterText).split('\n');

  let prefix = 0;
  while (prefix < a.length && prefix < b.length && a[prefix] === b[prefix]) prefix += 1;

  let suffix = 0;
  while (
    suffix < a.length - prefix &&
    suffix < b.length - prefix &&
    a[a.length - 1 - suffix] === b[b.length - 1 - suffix]
  ) {
    suffix += 1;
  }

  const ctx = 2;
  const aStart = Math.max(0, prefix - ctx);
  const aEnd = Math.min(a.length, a.length - suffix + ctx);
  const bStart = Math.max(0, prefix - ctx);
  const bEnd = Math.min(b.length, b.length - suffix + ctx);

  const removed = a.slice(prefix, a.length - suffix);
  const added = b.slice(prefix, b.length - suffix);
  const preCtx = a.slice(aStart, prefix);
  const postCtx = a.slice(a.length - suffix, aEnd);

  const lines = [
    `--- ${beforeText === null ? '/dev/null' : `a/${filePath}`}`,
    `+++ b/${filePath}`,
    `@@ -${a.length ? aStart + 1 : 0},${aEnd - aStart} +${b.length ? bStart + 1 : 0},${bEnd - bStart} @@`,
    ...preCtx.map((l) => ` ${l}`),
    ...removed.map((l) => `-${l}`),
    ...added.map((l) => `+${l}`),
    ...postCtx.map((l) => ` ${l}`),
  ];

  const full = lines.join('\n');
  return {
    unifiedDiff: full.length > maxChars ? `${full.slice(0, maxChars)}\n… (diff truncated)` : full,
    removedCount: removed.length,
    addedCount: added.length,
    firstRemoved: removed.find((l) => l.trim())?.trim() || null,
    firstAdded: added.find((l) => l.trim())?.trim() || null,
  };
}

function registerNewPolicyInManifest(entries, proxy, policyName) {
  const manifestPath = `apiproxy/${proxy}.xml`;
  const manifest = entries.get(manifestPath);
  if (!manifest || typeof manifest.text !== 'string') return false;
  if (new RegExp(`<Policy>\\s*${policyName}\\s*</Policy>`).test(manifest.text)) return false;

  if (/<\/Policies>/.test(manifest.text)) {
    const updated = manifest.text.replace(
      /<\/Policies>/,
      `        <Policy>${policyName}</Policy>\n    </Policies>`
    );
    entries.set(manifestPath, { raw: Buffer.from(updated, 'utf8'), text: updated });
    return true;
  }
  return false;
}

/**
 * Apply either a `search` + `replace` edit or a full-file `content` write to an
 * in-memory proxy bundle, validate XML/JS, and return `{ nextEntries, path,
 * created, beforeContent, afterContent, diff, unifiedDiff }`.
 */
export function applyBundleFileEdit(entries, { proxy, path: rawPath, search, replace, content }) {
  assertWritableDevProxy(proxy);
  const hasSearch = typeof search === 'string' && search.length > 0;
  const hasContent = typeof content === 'string' && content.length > 0;

  if (!hasSearch && !hasContent) {
    throw new AdminAgentError('update_dev_proxy_policy requires either ("search" and "replace") or full "content".');
  }

  const { path, created } = resolveWritableBundlePath(entries, rawPath, { allowCreate: hasContent && !hasSearch });
  const existing = entries.get(path);
  const beforeContent = existing ? existing.text : null;

  let afterContent;
  if (hasSearch) {
    if (beforeContent === null) {
      throw new AdminAgentError(`"${path}" does not exist yet; provide full "content" to create a new file.`);
    }
    const occurrences = beforeContent.split(search).length - 1;
    if (occurrences === 0) {
      throw new AdminAgentError(
        `The "search" snippet was not found in "${path}". Call read_proxy_file on "${path}" (env "dev") first and copy the exact lines.`
      );
    }
    if (occurrences > 1) {
      throw new AdminAgentError(
        `The "search" snippet matched ${occurrences} places in "${path}". Include a few surrounding lines so it matches uniquely.`
      );
    }
    afterContent = beforeContent.replace(search, () => String(replace ?? ''));
  } else {
    afterContent = content;
  }

  if (afterContent.length > MAX_WRITE_FILE_CHARS) {
    throw new AdminAgentError(`Updated file "${path}" is too large (max ${MAX_WRITE_FILE_CHARS} chars).`);
  }
  if (beforeContent === afterContent) {
    throw new AdminAgentError(`Nothing to change in "${path}": the file already has that exact content.`, 'no_op');
  }

  if (path.endsWith('.xml')) {
    validateProxyXml(afterContent, path);
  } else if (path.endsWith('.js')) {
    validateProxyJs(afterContent, path);
  }

  const nextEntries = new Map();
  for (const [k, v] of entries.entries()) {
    nextEntries.set(k, { raw: Buffer.from(v.raw), text: v.text });
  }
  nextEntries.set(path, { raw: Buffer.from(afterContent, 'utf8'), text: afterContent });

  let registeredInManifest = false;
  if (created && path.startsWith('apiproxy/policies/') && path.endsWith('.xml')) {
    const policyName = path.slice('apiproxy/policies/'.length, -'.xml'.length);
    registeredInManifest = registerNewPolicyInManifest(nextEntries, proxy, policyName);
  }

  const { unifiedDiff, removedCount, addedCount, firstRemoved, firstAdded } = buildUnifiedLineDiff(
    beforeContent,
    afterContent,
    path
  );

  const compactSnippet = (line, count, fallback) => {
    if (!line) return fallback;
    const clipped = line.length > 64 ? `${line.slice(0, 61)}…` : line;
    return count > 1 ? `${clipped} (${count} lines)` : clipped;
  };

  const diff = [
    {
      path,
      label: shortBundleFileLabel(path),
      before: created ? null : compactSnippet(firstRemoved, removedCount, `${removedCount} lines`),
      after: created
        ? `new file (${afterContent.split('\n').length} lines)`
        : compactSnippet(firstAdded, addedCount, `${addedCount} lines`),
    },
  ];
  if (registeredInManifest) {
    const policyName = path.slice('apiproxy/policies/'.length, -'.xml'.length);
    diff.push({
      path: `apiproxy/${proxy}.xml`,
      label: `${proxy}.xml manifest`,
      before: null,
      after: `<Policy>${policyName}</Policy>`,
    });
  }

  return {
    nextEntries,
    path,
    created,
    beforeContent,
    afterContent,
    diff,
    unifiedDiff,
  };
}
