/**
 * Ask Apigee proxy code inspection & dev-only policy update unit tests.
 *
 * Verifies completely offline:
 *  - pure Node ZIP pack/unpack round-trip + Zip Slip rejection,
 *  - shorthand path resolution, ambiguity detection, and bounded line slicing,
 *  - XML well-formedness / XXE / policy name-prefix checks and JS syntax checks,
 *  - `mcp` read-only inspection vs. write refusal (`UI_MANAGED_PROXIES`),
 *  - `consult_skill` enforcement, Admin persona scoping (`platform` / `ai_coe` vs `finance`), and `user` scope refusal,
 *  - Apigee Space preservation (`&space=...`) on bundle import,
 *  - strict `dev`-only deployment (`prod` stays pinned on its revision),
 *  - 1-click `revertChange` redeploying the exact prior `dev` revision.
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import {
  zipBundle,
  unzipBundle,
  assertWritableDevProxy,
  normalizeServiceAccount,
  resolveBundleFilePath,
  validateProxyXml,
  validateProxyJs,
  validateProxyArgs,
  summarizeProxyBundle,
  sliceBundleFile,
  applyBundleFileEdit,
} from '../server/proxyBundles.js';
import {
  PROXY_TOOL_NAMES,
  buildFunctionDeclarations,
  truncateToolResult,
} from '../server/adminAgentCore.js';
import { createAdminAgentService } from '../server/adminAgentService.js';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, '../..');

function sampleAiGatewayEntries() {
  return new Map([
    [
      'apiproxy/ai-gateway-v1.xml',
      `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<APIProxy revision="91" name="ai-gateway-v1">
    <DisplayName>ai-gateway-v1</DisplayName>
    <Policies>
        <Policy>LTQ-TokenEnforce</Policy>
        <Policy>JS-AutoRouting</Policy>
    </Policies>
    <ProxyEndpoints>
        <ProxyEndpoint>default</ProxyEndpoint>
    </ProxyEndpoints>
    <Resources>
        <Resource>jsc://AutoRouting.js</Resource>
    </Resources>
    <TargetEndpoints>
        <TargetEndpoint>gemini-vertex-target</TargetEndpoint>
    </TargetEndpoints>
</APIProxy>`,
    ],
    [
      'apiproxy/proxies/default.xml',
      `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<ProxyEndpoint name="default">
    <PreFlow name="PreFlow">
        <Request>
            <Step><Name>LTQ-TokenEnforce</Name></Step>
        </Request>
        <Response/>
    </PreFlow>
    <Flows>
        <Flow name="AutoRoutingFlow">
            <Request>
                <Step><Name>JS-AutoRouting</Name></Step>
            </Request>
            <Condition>(proxy.pathsuffix MatchesPath "/auto*")</Condition>
        </Flow>
    </Flows>
    <HTTPProxyConnection>
        <BasePath>/ai/v1</BasePath>
    </HTTPProxyConnection>
    <RouteRule name="gemini">
        <TargetEndpoint>gemini-vertex-target</TargetEndpoint>
    </RouteRule>
</ProxyEndpoint>`,
    ],
    [
      'apiproxy/targets/gemini-vertex-target.xml',
      `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<TargetEndpoint name="gemini-vertex-target">
    <PreFlow name="PreFlow"><Request/><Response/></PreFlow>
    <HTTPTargetConnection>
        <URL>https://aiplatform.googleapis.com/v1/projects/demo/locations/global</URL>
    </HTTPTargetConnection>
</TargetEndpoint>`,
    ],
    [
      'apiproxy/policies/LTQ-TokenEnforce.xml',
      `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<LLMTokenQuota async="false" continueOnError="false" enabled="true" name="LTQ-TokenEnforce">
    <DisplayName>LLM Token Quota Enforce</DisplayName>
    <UseQuotaConfigInAPIProduct stepName="VA-VerifyAPIKey">
        <DefaultConfig>
            <Allow>5000</Allow>
            <Interval>1</Interval>
            <TimeUnit>minute</TimeUnit>
        </DefaultConfig>
    </UseQuotaConfigInAPIProduct>
</LLMTokenQuota>`,
    ],
    [
      'apiproxy/policies/JS-AutoRouting.xml',
      `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Javascript async="false" continueOnError="false" enabled="true" timeLimit="200" name="JS-AutoRouting">
    <ResourceURL>jsc://AutoRouting.js</ResourceURL>
</Javascript>`,
    ],
    [
      'apiproxy/resources/jsc/AutoRouting.js',
      `var category = context.getVariable("routing.category") || "general";
var chosen = context.getVariable("verifyapikey.VA-VerifyAPIKey.apiproduct.routing.model." + category);
context.setVariable("target.model", chosen);
`,
    ],
  ]);
}

function sampleMcpEntries() {
  return new Map([
    [
      'apiproxy/mcp.xml',
      '<APIProxy name="mcp"><Policies><Policy>PP-MCP</Policy></Policies></APIProxy>',
    ],
    [
      'apiproxy/proxies/default.xml',
      '<ProxyEndpoint name="default"><HTTPProxyConnection><BasePath>/mcp</BasePath></HTTPProxyConnection></ProxyEndpoint>',
    ],
    [
      'apiproxy/targets/default.xml',
      '<TargetEndpoint name="default"><HTTPTargetConnection><URL>https://mcp.example.com</URL></HTTPTargetConnection></TargetEndpoint>',
    ],
    [
      'apiproxy/policies/PP-MCP.xml',
      '<PayloadProtection name="PP-MCP"><DisplayName>MCP Protocol Guard</DisplayName></PayloadProtection>',
    ],
  ]);
}

test('zipBundle and unzipBundle round-trip multi-file proxy bundles including empty and UTF-8 files', () => {
  const input = sampleAiGatewayEntries();
  input.set('apiproxy/resources/properties/empty.properties', '');
  input.set('apiproxy/resources/properties/rates.properties', '# UTF-8 comment — €0.00\ndefault=1.50\n');

  const zipped = zipBundle(input);
  assert.ok(Buffer.isBuffer(zipped) && zipped.length > 100);

  const unpacked = unzipBundle(zipped);
  assert.equal(unpacked.size, input.size);
  for (const [k, v] of input.entries()) {
    assert.equal(unpacked.get(k)?.text, v, `round-trip mismatch for ${k}`);
  }
});

test('real ai-gateway-v1 repo bundle round-trips and summarizes inside the 6000-char tool budget', () => {
  const root = path.join(repoRoot, 'apigee/proxies/ai-gateway-v1');
  const walk = (dir, out = []) => {
    for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
      const full = path.join(dir, e.name);
      if (e.isDirectory()) walk(full, out);
      else out.push(full);
    }
    return out;
  };
  const files = walk(path.join(root, 'apiproxy'));
  const map = new Map(files.map((f) => [path.relative(root, f), fs.readFileSync(f)]));
  const unpacked = unzipBundle(zipBundle(map));
  assert.equal(unpacked.size, map.size);

  const summary = summarizeProxyBundle({
    proxy: 'ai-gateway-v1',
    env: 'prod',
    revision: '92',
    space: 'ai-platform',
    entries: unpacked,
  });
  assert.ok(summary.policies.length >= 40);
  assert.ok(summary.scripts.some((s) => s.path.endsWith('AutoRouting.js')));
  const truncated = truncateToolResult(summary);
  assert.equal(truncated.truncated, undefined, 'summary must fit inside truncateToolResult without truncation');
});

test('guards, path resolution, ambiguity detection, and line pagination', () => {
  assert.equal(assertWritableDevProxy('AI-Gateway-V1'), 'ai-gateway-v1');
  assert.throws(() => assertWritableDevProxy('mcp'), /managed directly in the Apigee UI/);
  assert.throws(() => assertWritableDevProxy('../evil'), /not a valid Apigee proxy name/);
  assert.equal(
    normalizeServiceAccount('projects/-/serviceAccounts/ai-client@demo-project.iam.gserviceaccount.com'),
    'ai-client@demo-project.iam.gserviceaccount.com'
  );

  const gw = unzipBundle(zipBundle(sampleAiGatewayEntries()));
  assert.equal(resolveBundleFilePath(gw, 'LTQ-TokenEnforce'), 'apiproxy/policies/LTQ-TokenEnforce.xml');
  assert.equal(resolveBundleFilePath(gw, 'AutoRouting.js'), 'apiproxy/resources/jsc/AutoRouting.js');
  assert.equal(resolveBundleFilePath(gw, 'proxies/default.xml'), 'apiproxy/proxies/default.xml');
  assert.throws(() => resolveBundleFilePath(gw, '../secrets.xml'), /Invalid proxy file path/);

  // Ambiguous bare filename when both proxies/default.xml and targets/default.xml exist:
  const mcp = unzipBundle(zipBundle(sampleMcpEntries()));
  assert.throws(() => resolveBundleFilePath(mcp, 'default.xml'), /ambiguous/);
  assert.equal(resolveBundleFilePath(mcp, 'proxies/default.xml'), 'apiproxy/proxies/default.xml');

  const slice = sliceBundleFile({
    proxy: 'ai-gateway-v1',
    env: 'prod',
    revision: '92',
    entries: gw,
    requestedPath: 'LTQ-TokenEnforce',
    startLine: 2,
    endLine: 5,
  });
  assert.equal(slice.startLine, 2);
  assert.equal(slice.endLine, 5);
  assert.equal(slice.hasMore, true);
  assert.equal(slice.nextStartLine, 6);
  assert.match(slice.content, /^2: <LLMTokenQuota/);
});

test('XML and JS validators catch malformed markup, XXE, mismatched policy names, bad prefixes, and JS syntax errors', () => {
  assert.throws(
    () => validateProxyXml('<!DOCTYPE foo [<!ENTITY xxe SYSTEM "file:///etc/passwd">]><Root/>', 'apiproxy/policies/AM-Test.xml'),
    /DOCTYPE and ENTITY/
  );
  assert.throws(
    () => validateProxyXml('<AssignMessage name="AM-Test"><Set><Payload>hi</AssignMessage>', 'apiproxy/policies/AM-Test.xml'),
    /Mismatched XML tag/
  );
  assert.throws(
    () => validateProxyXml('<AssignMessage name="WrongName"/>', 'apiproxy/policies/AM-Test.xml'),
    /must declare name="AM-Test"/
  );
  assert.throws(
    () => validateProxyJs('function broken( { return 1; }', 'apiproxy/resources/jsc/Broken.js'),
    /JavaScript syntax error/
  );

  const entries = unzipBundle(zipBundle(sampleAiGatewayEntries()));
  assert.throws(
    () =>
      applyBundleFileEdit(entries, {
        proxy: 'ai-gateway-v1',
        path: 'BadPrefixPolicy',
        content: '<AssignMessage name="BadPrefixPolicy"/>',
      }),
    /established Apigee type prefix/
  );

  // Valid new policy registers itself in apiproxy/ai-gateway-v1.xml <Policies>:
  const added = applyBundleFileEdit(entries, {
    proxy: 'ai-gateway-v1',
    path: 'AM-CustomHeader',
    content: '<AssignMessage name="AM-CustomHeader"><DisplayName>Custom Header</DisplayName></AssignMessage>',
  });
  assert.equal(added.created, true);
  assert.equal(added.path, 'apiproxy/policies/AM-CustomHeader.xml');
  assert.match(added.nextEntries.get('apiproxy/ai-gateway-v1.xml').text, /<Policy>AM-CustomHeader<\/Policy>/);
});

test('proxy tools are exposed in admin scope only and validate arguments strictly', () => {
  const adminNames = buildFunctionDeclarations('admin').map((d) => d.name);
  for (const t of PROXY_TOOL_NAMES) assert.ok(adminNames.includes(t), `${t} missing from admin declarations`);
  const userNames = buildFunctionDeclarations('user').map((d) => d.name);
  for (const t of PROXY_TOOL_NAMES) assert.ok(!userNames.includes(t), `${t} leaked to user declarations`);

  assert.throws(
    () => validateProxyArgs('update_dev_proxy_policy', { proxy: 'ai-gateway-v1', path: 'LTQ-TokenEnforce', env: 'prod', content: '<a/>' }),
    /only deploys to "dev"/
  );
  assert.throws(
    () => validateProxyArgs('update_dev_proxy_policy', { proxy: 'mcp', path: 'PP-MCP', content: '<a/>' }),
    /managed directly in the Apigee UI/
  );
  assert.throws(
    () => validateProxyArgs('update_dev_proxy_policy', { proxy: 'ai-gateway-v1', path: 'LTQ-TokenEnforce', search: 'a', replace: 'b', content: 'c' }),
    /not both/
  );
});

function fakeProxyApigee() {
  const revisions = {
    'ai-gateway-v1': new Map([
      ['91', zipBundle(sampleAiGatewayEntries())],
      ['92', zipBundle(sampleAiGatewayEntries())],
    ]),
    mcp: new Map([['16', zipBundle(sampleMcpEntries())]]),
  };
  const deployments = {
    prod: {
      'ai-gateway-v1': {
        environment: 'prod',
        apiProxy: 'ai-gateway-v1',
        revision: '92',
        serviceAccount: 'projects/-/serviceAccounts/ai-client@demo-project.iam.gserviceaccount.com',
      },
      mcp: {
        environment: 'prod',
        apiProxy: 'mcp',
        revision: '16',
        serviceAccount: 'projects/-/serviceAccounts/ai-client@demo-project.iam.gserviceaccount.com',
      },
    },
    dev: {
      'ai-gateway-v1': {
        environment: 'dev',
        apiProxy: 'ai-gateway-v1',
        revision: '91',
        serviceAccount: 'projects/-/serviceAccounts/ai-client@demo-project.iam.gserviceaccount.com',
      },
    },
  };
  const spaces = { 'ai-gateway-v1': 'ai-platform', mcp: 'ai-platform' };
  const calls = [];
  let nextRev = 92;

  const jsonRes = (status, body) => ({
    ok: status >= 200 && status < 300,
    status,
    text: async () => JSON.stringify(body),
    headers: new Map(),
  });
  const binRes = (status, buf) => ({
    ok: status >= 200 && status < 300,
    status,
    arrayBuffer: async () => buf.buffer.slice(buf.byteOffset, buf.byteOffset + buf.byteLength),
    text: async () => '',
    headers: new Map(),
  });

  const fetchImpl = async (url, init = {}) => {
    const method = init.method || 'GET';
    calls.push({ url, method, body: init.body });
    const u = new URL(url);
    const p = u.pathname.replace(/^\/v1\/organizations\/[^/]+/, '');

    // Import new proxy revision: POST /apis?name=...&action=import&space=...
    if (p === '/apis' && method === 'POST' && u.searchParams.get('action') === 'import') {
      const name = u.searchParams.get('name');
      const space = u.searchParams.get('space') || '';
      if (spaces[name] && space !== spaces[name]) {
        return jsonRes(403, { error: { message: `ApiProxy "${name}" belongs to space "${spaces[name]}"` } });
      }
      const rev = String(++nextRev);
      revisions[name].set(rev, Buffer.from(init.body));
      return jsonRes(200, { name, revision: rev, space });
    }

    // Proxy metadata: GET /apis/{proxy}
    const metaMatch = /^\/apis\/([^/]+)$/.exec(p);
    if (metaMatch && method === 'GET') {
      const name = decodeURIComponent(metaMatch[1]);
      if (!revisions[name]) return jsonRes(404, { error: { message: 'not found' } });
      const latest = [...revisions[name].keys()].pop();
      return jsonRes(200, { name, space: spaces[name] || '', latestRevisionId: latest });
    }

    // Download revision bundle: GET /apis/{proxy}/revisions/{rev}?format=bundle
    const bundleMatch = /^\/apis\/([^/]+)\/revisions\/([^/]+)$/.exec(p);
    if (bundleMatch && method === 'GET' && u.searchParams.get('format') === 'bundle') {
      const [, name, rev] = bundleMatch.map(decodeURIComponent);
      const buf = revisions[name]?.get(rev);
      return buf ? binRes(200, buf) : jsonRes(404, { error: { message: 'bundle not found' } });
    }

    // Environment-wide deployments: GET /environments/{env}/deployments
    const envDepsMatch = /^\/environments\/([^/]+)\/deployments$/.exec(p);
    if (envDepsMatch && method === 'GET') {
      const env = envDepsMatch[1];
      return jsonRes(200, { deployments: Object.values(deployments[env] || {}) });
    }

    // Proxy deployment in env: GET /environments/{env}/apis/{proxy}/deployments
    const depMatch = /^\/environments\/([^/]+)\/apis\/([^/]+)\/deployments$/.exec(p);
    if (depMatch && method === 'GET') {
      const [, env, name] = depMatch.map(decodeURIComponent);
      const d = deployments[env]?.[name];
      return jsonRes(200, { deployments: d ? [d] : [] });
    }

    // Deploy revision: POST /environments/{env}/apis/{proxy}/revisions/{rev}/deployments
    const deployPost = /^\/environments\/([^/]+)\/apis\/([^/]+)\/revisions\/([^/]+)\/deployments$/.exec(p);
    if (deployPost && method === 'POST') {
      const [, env, name, rev] = deployPost.map(decodeURIComponent);
      const sa = u.searchParams.get('serviceAccount') || '';
      deployments[env][name] = {
        environment: env,
        apiProxy: name,
        revision: rev,
        serviceAccount: sa ? `projects/-/serviceAccounts/${sa}` : '',
      };
      return jsonRes(200, deployments[env][name]);
    }

    return jsonRes(404, { error: { message: `unhandled ${method} ${p}` } });
  };

  return { fetchImpl, calls, deployments, revisions };
}

function makeService(fake) {
  let seq = 0;
  return createAdminAgentService({
    getToken: async () => 'tok',
    fetchImpl: fake.fetchImpl,
    randomHex: () => (++seq).toString(16).padStart(8, '0'),
    insights: {},
    logger: { warn() {}, error() {} },
  });
}

test('list_proxy_files and read_proxy_file inspect both repo-backed proxies and UI-managed mcp', async () => {
  const fake = fakeProxyApigee();
  const svc = makeService(fake);
  const turn = { scope: 'admin', consulted: [] };

  const all = await svc._internals.executeTool({ name: 'list_proxy_files', args: {} }, [], 'finance', turn);
  assert.equal(all.count, 2);
  assert.equal(all.proxies[0].proxy, 'ai-gateway-v1');
  assert.equal(all.proxies[0].editableOnDev, true);
  assert.equal(all.proxies[1].proxy, 'mcp');
  assert.equal(all.proxies[1].editableOnDev, false);

  const mcpSummary = await svc._internals.executeTool({ name: 'list_proxy_files', args: { proxy: 'mcp' } }, [], 'finance', turn);
  assert.equal(mcpSummary.editableOnDev, false);
  assert.equal(mcpSummary.policies[0].name, 'PP-MCP');

  const mcpFile = await svc._internals.executeTool(
    { name: 'read_proxy_file', args: { proxy: 'mcp', path: 'PP-MCP' } },
    [],
    'finance',
    turn
  );
  assert.match(mcpFile.content, /MCP Protocol Guard/);

  // User scope is refused outright:
  const userDenied = await svc._internals.executeTool(
    { name: 'read_proxy_file', args: { proxy: 'ai-gateway-v1', path: 'AutoRouting.js' } },
    [],
    'platform',
    { scope: 'user', email: 'dev@example.com' }
  );
  assert.match(userDenied.error, /only available to admins/);
});

test('update_dev_proxy_policy enforces role + consult_skill, preserves Space, deploys ONLY to dev, and reverts to prior dev revision', async () => {
  const fake = fakeProxyApigee();
  const svc = makeService(fake);

  const editCall = {
    name: 'update_dev_proxy_policy',
    args: {
      proxy: 'ai-gateway-v1',
      path: 'LTQ-TokenEnforce',
      search: '<Allow>5000</Allow>',
      replace: '<Allow>8000</Allow>',
    },
  };

  // 1. Finance is refused:
  const finDenied = await svc._internals.executeTool(
    editCall,
    [],
    'finance',
    { scope: 'admin', consulted: ['apigee-proxy-builder/SKILL.md#Policies'] }
  );
  assert.match(finDenied.error, /Finance cannot change guardrails/);

  // 2. Without consult_skill in this turn, refused before any POST:
  const turn = { scope: 'admin', consulted: [] };
  const noSkill = await svc._internals.executeTool(editCall, [], 'platform', turn);
  assert.match(noSkill.error, /consult_skill/);
  assert.ok(!fake.calls.some((c) => c.method === 'POST'));

  // 3. Consult playbook, then apply:
  await svc._internals.executeTool(
    { name: 'consult_skill', args: { skill: 'ai-gateway-policy-manager', topic: 'LLMTokenQuota policy' } },
    [],
    'platform',
    turn
  );
  const events = [];
  const applied = await svc._internals.executeTool(editCall, events, 'ai_coe', turn);
  assert.equal(applied.applied, true);
  assert.equal(applied.previousDevRevision, '91');
  assert.equal(applied.newDevRevision, '93');
  assert.equal(applied.prodRevision, '92');

  // Prod stayed pinned on rev 92; only dev moved to rev 93:
  assert.equal(fake.deployments.prod['ai-gateway-v1'].revision, '92');
  assert.equal(fake.deployments.dev['ai-gateway-v1'].revision, '93');

  // Every POST targeted either /apis?...action=import&space=ai-platform or /environments/dev/... (never prod):
  const posts = fake.calls.filter((c) => c.method === 'POST');
  assert.equal(posts.length, 2);
  assert.match(posts[0].url, /action=import&space=ai-platform/);
  assert.match(posts[1].url, /\/environments\/dev\/apis\/ai-gateway-v1\/revisions\/93\/deployments\?override=true&serviceAccount=ai-client%40demo-project\.iam\.gserviceaccount\.com/);
  assert.ok(posts.every((c) => !c.url.includes('/environments/prod/')));

  // Reading dev immediately reflects <Allow>8000</Allow>, while prod still shows <Allow>5000</Allow>:
  const devRead = await svc._internals.executeTool(
    { name: 'read_proxy_file', args: { proxy: 'ai-gateway-v1', path: 'LTQ-TokenEnforce', env: 'dev' } },
    [],
    'platform',
    turn
  );
  assert.match(devRead.content, /<Allow>8000<\/Allow>/);
  const prodRead = await svc._internals.executeTool(
    { name: 'read_proxy_file', args: { proxy: 'ai-gateway-v1', path: 'LTQ-TokenEnforce', env: 'prod' } },
    [],
    'platform',
    turn
  );
  assert.match(prodRead.content, /<Allow>5000<\/Allow>/);

  // Change event carries unifiedDiff, repoPath, afterContent, and skillCitations:
  const change = events.find((e) => e.type === 'change').change;
  assert.equal(change.kind, 'proxy_policy');
  assert.equal(change.repoPath, 'apigee/proxies/ai-gateway-v1/apiproxy/policies/LTQ-TokenEnforce.xml');
  assert.match(change.unifiedDiff, /-<Allow>5000<\/Allow>|-            <Allow>5000<\/Allow>/);
  assert.match(change.unifiedDiff, /\+            <Allow>8000<\/Allow>/);
  assert.match(change.afterContent, /<Allow>8000<\/Allow>/);
  assert.ok(change.skillCitations.length > 0);

  // 4. Finance cannot revert; AI CoE / Platform Admin reverts dev back to rev 91:
  await assert.rejects(() => svc._internals.revertChange(change.changeId, 'finance'), /Finance cannot change/);
  const reverted = await svc._internals.revertChange(change.changeId, 'ai_coe');
  assert.equal(reverted.status, 'reverted');
  assert.equal(fake.deployments.dev['ai-gateway-v1'].revision, '91');
  assert.equal(fake.deployments.prod['ai-gateway-v1'].revision, '92');
});
