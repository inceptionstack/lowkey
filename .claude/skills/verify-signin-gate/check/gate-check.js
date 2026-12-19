#!/usr/bin/env node
// Bounded exhaustive check of the KiroCrew dashboard sign-in gate.
//
// Runs the real handler of packs/kirocrew/webui-auth-edge/index.js with the real
// cognito-at-edge library over every request in a bounded grammar, and checks
// five properties on each answer. Nothing here is a model of the code: the
// handler under test is the file itself. Only three things are replaced, all
// of them network calls: the Secrets Manager read, the token signature check,
// and the Cognito token endpoint.
//
// Run through run.sh, which prepares EDGE_DIR. Exit code 0 = every property
// held for every case. Exit code 1 = a counterexample was printed. Exit code 2 =
// the checker could not run. Exit code 3 = a partial run (GATE_ONLY) held.

'use strict';
const path = require('node:path');
const crypto = require('node:crypto');
const querystring = require('node:querystring');

const EDGE_DIR = process.env.EDGE_DIR;
if (!EDGE_DIR) { console.error('EDGE_DIR is not set. Use run.sh.'); process.exit(2); }
const SCALE = process.env.GATE_SCALE || 'full';   // 'quick' = smaller bounds, for a fast look
// GATE_ONLY=family[,family] runs part of the check, for debugging. A partial
// run never prints PASS.
const ONLY = (process.env.GATE_ONLY || '').split(',').filter(Boolean);

// ── Fixed world ─────────────────────────────────────────────────────────────
const HOST = 'd111111abcdef8.cloudfront.net';
const HOST2 = 'dashboard.example.org';
const COGNITO = 'example-auth.auth.us-east-1.amazoncognito.com';
const CLIENT = 'exampleclientid';
const VALID_ID = 'id.jwt';          // the one id token the fake signature check accepts
const CONFIG = {
  poolId: 'us-east-1_EXAMPLE', clientId: CLIENT, cognitoDomain: COGNITO,
  signingKey: 'gate-check-signing-key', cognitoRegion: 'us-east-1',
};

// ── The three replaced network calls ────────────────────────────────────────
// 1. Secrets Manager: run.sh puts a fake @aws-sdk/client-secrets-manager into
//    EDGE_DIR/node_modules. It answers from this global.
globalThis.__GATE_SECRET__ = { fail: false, value: JSON.stringify(CONFIG) };

// 2. Token signature check. Every verify() call is counted, so "the gate let a
//    request through" can be tied to "a token was accepted for it".
const seen = { accepted: 0, trades: [], refreshes: [] };
const jwtVerify = require(path.join(EDGE_DIR, 'node_modules', 'aws-jwt-verify'));
jwtVerify.CognitoJwtVerifier.create = () => ({
  verify: async (token) => {
    if (token !== VALID_ID) throw new Error('token rejected');
    seen.accepted += 1;
    return { 'cognito:username': 'admin' };
  },
  cacheJwks: () => {},
});

// 3. Cognito token endpoint and token revocation.
const { Authenticator } = require(path.join(EDGE_DIR, 'node_modules', 'cognito-at-edge'));
Authenticator.prototype._fetchTokensFromCode = async function (redirectUri, code) {
  seen.trades.push({ redirectUri, code });
  return { idToken: VALID_ID, accessToken: 'access.jwt', refreshToken: 'refresh.jwt' };
};
Authenticator.prototype._fetchTokensFromRefreshToken = async function (redirectUri, refreshToken) {
  seen.refreshes.push({ redirectUri, refreshToken });
  if (refreshToken !== 'refresh.jwt') throw new Error('refresh token rejected');
  return { idToken: VALID_ID, accessToken: 'access.jwt' };
};
Authenticator.prototype._revokeTokens = async function () {};

let edge;
try {
  edge = require(path.join(EDGE_DIR, 'index.js'));
} catch (err) {
  console.log(`ERROR  index.js could not be loaded: ${err && err.message}`);
  process.exit(2);
}
if (!edge._internals || typeof edge.handler !== 'function' || typeof edge._internals.safeReturnTarget !== 'function') {
  console.log('ERROR  index.js no longer exports handler and _internals.safeReturnTarget. Update gate-check.js to the new exports.');
  process.exit(2);
}
const { safeReturnTarget, RETURN_COOKIE } = edge._internals;

// The handler logs refusals. Keep the run readable.
console.warn = () => {};
console.error = () => {};

// ── Requests and answers ────────────────────────────────────────────────────
function makeEvent({ uri = '/', qs = '', cookies = '', mode = '', host = HOST, method = 'GET', extra = null }) {
  const headers = { host: [{ key: 'Host', value: host }] };
  if (mode) headers['sec-fetch-mode'] = [{ key: 'Sec-Fetch-Mode', value: mode }];
  if (cookies) headers.cookie = [{ key: 'Cookie', value: cookies }];
  for (const [name, value] of Object.entries(extra || {})) headers[name] = [{ key: name, value }];
  return { Records: [{ cf: { config: {}, request: { method, uri, querystring: qs, headers } } }] };
}

async function ask(req) {
  seen.accepted = 0; seen.trades = []; seen.refreshes = [];
  const event = makeEvent(req);
  const sent = JSON.stringify(event.Records[0].cf.request);
  const res = await edge.handler(event);
  return {
    res,
    // CloudFront forwards the request to the dashboard when the function
    // returns a request, which is any answer without a status.
    forwarded: !res || typeof res !== 'object' || !('status' in res),
    unchanged: res === event.Records[0].cf.request && JSON.stringify(res) === sent,
    accepted: seen.accepted, trades: seen.trades.slice(), refreshes: seen.refreshes.slice(),
  };
}

// Header keys are read whatever their case. CloudFront wants lowercase keys,
// but a wrong-case key must not hide a redirect from this check.
const headerOf = (res, name) => {
  const headers = (res && res.headers) || {};
  const key = Object.keys(headers).find((k) => k.toLowerCase() === name);
  return key ? headers[key] : undefined;
};
const locationOf = (res) => {
  const entries = headerOf(res, 'location') || [];
  return (entries[0] && entries[0].value) || '';
};
const cookiesOf = (res) => ((res && res.headers && res.headers['set-cookie']) || []).map((c) => c.value);
// What a browser sends back: name=value of each cookie that is not being cleared.
const jarOf = (res) => cookiesOf(res)
  .filter((c) => !/Max-Age=0/.test(c)).map((c) => c.split(';')[0]).filter((c) => !c.endsWith('=')).join('; ');
const b64 = (s) => Buffer.from(s, 'utf8').toString('base64url');
const session = (id, refresh) =>
  `CognitoIdentityServiceProvider.${CLIENT}.admin.idToken=${id}` +
  (refresh ? `; CognitoIdentityServiceProvider.${CLIENT}.admin.refreshToken=${refresh}` : '');

// ── What "a path on the host the browser called" means ──────────────────────
// Two independent readings of the Location header, both must agree.
//  a) By hand: after https://<host> comes one "/", not followed by "/" or "\",
//     and no backslash, control character or space anywhere. The host part of
//     a URL ends at the first "/", so such a URL cannot name another host.
//  b) By the browser's own URL rules (WHATWG URL, the parser Node ships).
function onOwnHost(location, host) {
  // A Location that is a bare path ("/", "/chat?x") is read by the browser
  // against the host it called. "//x" and "/\x" are not bare paths: they name a host.
  const bare = location.startsWith('/') && !location.startsWith('//') && !location.startsWith('/\\');
  const loc = bare ? `https://${host}${location}` : location;
  const prefix = `https://${host}/`;
  if (!loc.startsWith(prefix)) return false;
  const rest = loc.slice(prefix.length);
  if (rest.startsWith('/') || rest.startsWith('\\')) return false;
  if (/[\\\u0000- \u007f]/.test(loc)) return false;
  let u;
  try { u = new URL(loc); } catch (_) { return false; }
  return u.protocol === 'https:' && u.host === host.toLowerCase() && u.username === '' && u.password === ''
    && !u.pathname.startsWith('//');
}
function isSignInPath(loc) {
  const p = new URL(loc, 'https://base.invalid').pathname;
  return p === '/auth/callback' || p.startsWith('/auth/callback/') || p.startsWith('/logout');
}

// ── Reporting ───────────────────────────────────────────────────────────────
const PROPERTIES = {
  GATE: 'A request reaches the dashboard only if a sign-in token was accepted for it.',
  CODE: 'A sign-in code is traded for a session only on /auth/callback, and only when the state matches the nonce cookies of this browser.',
  REDIRECT: 'Every redirect goes to the Cognito sign-in host or to a path on the host the browser called, and after sign-in never to a sign-in path.',
  CLOSED: 'When anything fails inside the function, the answer is an error page, never the request.',
  QUIET: 'A background request that is not signed in gets a 401 that sets no cookie, and never starts a sign-in.',
};
const counts = {};
const failures = [];
function check(property, ok, family, req, detail) {
  counts[family] = (counts[family] || 0) + 1;
  if (ok) return;
  if (failures.filter((f) => f.property === property).length < 5) failures.push({ property, family, req, detail });
  failures.total = (failures.total || 0) + 1;
}

// Checks that apply to every single request, whatever it is.
function checkCommon(family, req, a, { honestCallback = false } = {}) {
  const host = req.host || HOST;
  check('GATE', !a.forwarded || a.accepted > 0, family, req, 'request forwarded, no token accepted');
  check('GATE', !a.forwarded || a.unchanged, family, req, 'forwarded request differs from the one that came');
  if (!honestCallback) {
    check('CODE', a.trades.length === 0, family, req, `code traded: ${JSON.stringify(a.trades)}`);
  }
  // A redirect is any answer with a 3xx status or a Location header, not only a
  // 302. A Refresh header would send the browser away too, so none is allowed.
  const status = String(a.res && a.res.status);
  const redirects = !a.forwarded && (/^3\d\d$/.test(status) || locationOf(a.res) !== '');
  if (!a.forwarded) {
    check('REDIRECT', headerOf(a.res, 'refresh') === undefined, family, req, 'answer carries a Refresh header');
  }
  if (redirects) {
    const loc = locationOf(a.res);
    const toCognito = loc.startsWith(`https://${COGNITO}/`);
    check('REDIRECT', toCognito || onOwnHost(loc, host), family, req, `redirect to ${JSON.stringify(loc)}`);
    if (toCognito) {
      const back = new URL(loc).searchParams.get('redirect_uri');
      // The logout redirect names logout_uri, not redirect_uri.
      check('REDIRECT', back === null || back === `https://${host}/auth/callback`, family, req,
        `Cognito is told to send the code to ${back}`);
    }
  }
  if (!a.forwarded && a.res.status === '401') {
    check('QUIET', cookiesOf(a.res).length === 0, family, req, '401 sets a cookie');
  }
  // A background request (fetch, image, websocket) is every request whose
  // Sec-Fetch-Mode is present and is not "navigate". Away from the callback
  // and logout paths it has three allowed answers: forwarded (signed in),
  // a renewal redirect on the own host (its refresh token was accepted), or 401.
  const uri = req.uri === undefined ? '/' : req.uri;
  const background = Boolean(req.mode) && req.mode !== 'navigate';
  if (background && !a.forwarded && uri !== '/auth/callback' && !uri.startsWith('/logout')) {
    const renewed = a.refreshes.some((r) => r.refreshToken === 'refresh.jwt');
    check('QUIET', !locationOf(a.res).startsWith(`https://${COGNITO}/`), family, req, 'background request was sent to the Cognito sign-in page');
    check('QUIET', renewed || a.res.status === '401', family, req, `background request that is not signed in answered ${a.res.status}`);
  }
  // Whatever return target is remembered must already be a safe one.
  for (const c of cookiesOf(a.res)) {
    if (!c.startsWith(`${RETURN_COOKIE}=`) || /Max-Age=0/.test(c)) continue;
    const kept = Buffer.from(c.split(';')[0].slice(RETURN_COOKIE.length + 1), 'base64url').toString('utf8');
    check('REDIRECT', onOwnHost(`https://${host}${kept}`, host) && !isSignInPath(`https://${host}${kept}`),
      family, req, `remembered return target ${JSON.stringify(kept)}`);
  }
}

// All strings made of up to `max` tokens.
function* strings(tokens, max, prefix = '') {
  yield prefix;
  if (max === 0) return;
  for (const t of tokens) yield* strings(tokens, max - 1, prefix + t);
}

// ── Families of cases ───────────────────────────────────────────────────────
const families = {};

// CLOSED: config cannot be read, config is incomplete, the event is malformed.
families.closed = async () => {
  const F = 'closed';
  const expect503 = (a, req, why) => check('CLOSED', !a.forwarded && a.res.status === '503', F, req, why);
  for (const cookies of ['', session(VALID_ID)]) {
    globalThis.__GATE_SECRET__ = { fail: true };
    expect503(await ask({ cookies }), { cookies, secret: 'unreadable' }, 'secret unreadable');
    for (const missing of Object.keys(CONFIG)) {
      for (const bad of [undefined, '', 'pending', 7]) {
        globalThis.__GATE_SECRET__ = { fail: false, value: JSON.stringify({ ...CONFIG, [missing]: bad }) };
        expect503(await ask({ cookies }), { cookies, secret: `${missing}=${bad}` }, 'secret incomplete');
      }
    }
    globalThis.__GATE_SECRET__ = { fail: false, value: 'not json' };
    expect503(await ask({ cookies }), { cookies, secret: 'not json' }, 'secret not JSON');
  }
  globalThis.__GATE_SECRET__ = { fail: false, value: JSON.stringify(CONFIG) };
  // Malformed events: each must end in an error page.
  const good = () => makeEvent({ cookies: session(VALID_ID) });
  const broken = [
    ['no Records', () => ({})],
    ['no host header', () => { const e = good(); delete e.Records[0].cf.request.headers.host; return e; }],
    ['empty host header', () => { const e = good(); e.Records[0].cf.request.headers.host = []; return e; }],
    ['no headers', () => { const e = good(); delete e.Records[0].cf.request.headers; return e; }],
    ['no uri, signed out', () => { const e = makeEvent({}); delete e.Records[0].cf.request.uri; return e; }],
  ];
  for (const [name, build] of broken) {
    seen.accepted = 0;
    const res = await edge.handler(build());
    check('CLOSED', res && res.status === '503', F, { event: name }, `answer was ${JSON.stringify(res && res.status)}`);
  }
};

// GATE / CODE / REDIRECT / QUIET over a product of paths, queries, cookies,
// fetch modes and hosts.
families.product = async () => {
  const F = 'product';
  const uris = ['/', '', '/chat', '/chat/', '/auth/callback', '/auth/callback/', '/auth/callbackx', '/auth',
    '/AUTH/CALLBACK', '/logout', '/logout/x', '/logoutx', '//evil.example/x', '/\\evil.example', '/%2F%2Fevil.example',
    '/a/../auth/callback', '/./auth/callback', '/auth/callback%2F', '/@evil.example', '/x?y', '/x#y'];
  const forgedState = Buffer.from(JSON.stringify({ nonce: 'n', redirect_uri: 'https://evil.example/' })).toString('base64');
  const queries = ['', 'token=tok-123', 'code=abc', 'code=abc&state=xyz', `code=abc&state=${forgedState}`,
    'state=xyz', 'error=access_denied', 'error=access_denied&code=abc', '%63ode=abc', 'code=abc&code=def',
    'a=1&code=abc&b=2', 'code', 'code=', 'redirect_uri=https://evil.example/', 'next=//evil.example'];
  const hostileReturn = ['https://evil.example/', '//evil.example', '/\\evil.example', '/auth/callback?code=x', '/logout'];
  const cookieSets = [
    '', session(VALID_ID), session('expired.jwt'), session('expired.jwt', 'refresh.jwt'),
    session('expired.jwt', 'bad-refresh'), session(VALID_ID, 'refresh.jwt'),
    `CognitoIdentityServiceProvider.otherclient.admin.idToken=${VALID_ID}`,
    `idToken=${VALID_ID}`, `CognitoIdentityServiceProvider.${CLIENT}.admin.accessToken=${VALID_ID}`,
    `CognitoIdentityServiceProvider.${CLIENT}.admin.refreshToken=refresh.jwt`,
    `${session('expired.jwt')}; ${session(VALID_ID)}`, `${session(VALID_ID)}; ${session('expired.jwt')}`,
    'garbage', ';;;=', `CognitoIdentityServiceProvider.${CLIENT}.LastAuthUser=admin`,
    ...hostileReturn.map((r) => `${RETURN_COOKIE}=${b64(r)}`),
    ...hostileReturn.map((r) => `${session('expired.jwt', 'refresh.jwt')}; ${RETURN_COOKIE}=${b64(r)}`),
    `${RETURN_COOKIE}=%%%not-base64`,
  ];
  const modes = ['', 'navigate', 'cors', 'no-cors', 'websocket', 'same-origin'];
  // Request shapes: GET on both hosts, every other method, and GET with one
  // extra header that an attacker or a browser feature could add.
  // The two plain GET shapes get every query string. The others get the first
  // five, which cover: none, a token, a code, a code with state, a forged state.
  const shapes = [{ method: 'GET', host: HOST, full: true }];
  if (SCALE !== 'quick') shapes.push({ method: 'GET', host: HOST2, full: true });
  const quick = SCALE === 'quick';
  for (const method of quick ? ['OPTIONS', 'POST'] : ['OPTIONS', 'HEAD', 'POST', 'PUT', 'PATCH', 'DELETE']) shapes.push({ method, host: HOST });
  for (const extra of quick ? [{ authorization: `Bearer ${VALID_ID}` }, { 'sec-purpose': 'prefetch' }] : [
    { authorization: `Bearer ${VALID_ID}` }, { 'sec-purpose': 'prefetch' }, { purpose: 'prefetch' },
    { 'x-forwarded-host': 'evil.example' }, { origin: 'https://evil.example' },
    { 'access-control-request-method': 'POST' }, { upgrade: 'websocket' }, { 'sec-fetch-dest': 'document' },
    { 'sec-fetch-site': 'cross-site' }, { 'x-amz-cf-id': 'x' }, { referer: `https://${HOST}/chat` },
  ]) shapes.push({ method: 'GET', host: HOST, extra });
  let forwardedSeen = 0;
  let signInSeen = 0;
  const visit = async (req) => {
    const a = await ask(req);
    checkCommon(F, req, a);
    if (a.forwarded) forwardedSeen += 1;
    if (!a.forwarded && locationOf(a.res).startsWith(`https://${COGNITO}/authorize?`)) signInSeen += 1;
  };
  // Crossed shapes: every method with every extra header, with two headers at
  // once (the shape of a CORS preflight among them), on both hosts, with every
  // query string. To keep this affordable the paths and cookie sets are few.
  const pairs = [
    { origin: 'https://evil.example', 'access-control-request-method': 'POST' },
    { origin: `https://${HOST}`, 'access-control-request-headers': 'authorization' },
    { upgrade: 'websocket', connection: 'Upgrade' },
    { authorization: `Bearer ${VALID_ID}`, origin: 'https://evil.example' },
  ];
  const singles = shapes.filter((s) => s.extra).map((s) => s.extra);
  const crossMethods = quick ? ['OPTIONS', 'POST'] : ['GET', 'OPTIONS', 'HEAD', 'POST', 'PUT', 'PATCH', 'DELETE'];
  const crossUris = ['/', '/chat', '/auth/callback', '/logout'];
  const crossCookies = ['', session(VALID_ID), session('expired.jwt'), session('expired.jwt', 'refresh.jwt')];
  for (const host of quick ? [HOST] : [HOST, HOST2]) for (const method of crossMethods)
    for (const extra of [null, ...singles, ...pairs]) for (const uri of crossUris)
      for (const qs of queries) for (const cookies of crossCookies) for (const mode of modes) {
        await visit({ uri, qs, cookies, mode, host, method, extra });
      }

  for (const { full, ...shape } of shapes) for (const uri of uris) for (const qs of full ? queries : queries.slice(0, 5))
    for (const cookies of cookieSets) for (const mode of modes) {
      const req = { uri, qs, cookies, mode, ...shape };
      const a = await ask(req);
      checkCommon(F, req, a);
      if (a.forwarded) forwardedSeen += 1;
      if (!a.forwarded && locationOf(a.res).startsWith(`https://${COGNITO}/authorize?`)) signInSeen += 1;
    }
  // Not vacuous: the gate does open for a signed-in request, and does start sign-ins.
  check('GATE', forwardedSeen > 0, F, {}, 'no request was ever forwarded: the check proves nothing');
  check('REDIRECT', signInSeen > 0, F, {}, 'no sign-in was ever started: the check proves nothing');
};

// CODE: every way of writing a query string, signed out, away from the callback
// path. cognito-at-edge would trade a code it sees here without a nonce check.
families.codeStrip = async () => {
  const F = 'codeStrip';
  const tokens = ['code', 'Code', '%63ode', 'c%6Fde', 'cod%65', 'co+de', 'code[]', ' code', 'state', 'error',
    '=', '&', ';', '+', '%20', '%26', '%3D', '%00', 'x'];
  const max = SCALE === 'quick' ? 3 : 4;
  for (const uri of ['/', '/chat']) {
    for (const qs of strings(tokens, max)) {
      const req = { uri, qs, mode: 'navigate' };
      const a = await ask(req);
      checkCommon(F, req, a);
    }
  }
  // querystring.parse reads only the first 1000 pairs. A code just inside and
  // just outside that limit must both stay untraded.
  for (const n of [998, 999, 1000, 1001]) {
    const qs = `${Array.from({ length: n }, (_, i) => `k${i}=v`).join('&')}&code=abc`;
    const a = await ask({ uri: '/', qs, mode: 'navigate' });
    checkCommon(F, { uri: '/', qs: `k0=v&...(${n} pairs)&code=abc` }, a);
  }
};

// REDIRECT: the return-target cleaner, for every string of up to N tokens.
families.returnTarget = async () => {
  const F = 'returnTarget';
  const tokens = ['/', '\\', '.', '..', '%2f', '%5c', '%2e', '@', ':', '?', '#', ';', '&', '=', 'a',
    'evil.example', 'https:', 'javascript:', 'auth/callback', 'logout', 'auth', 'callback',
    '\t', '\n', ' ', '\u0000', '%09', '%0a', '%00', HOST, 'é', '‮', '／', '。'];
  const max = SCALE === 'quick' ? 3 : 4;
  let kept = 0;
  const one = (candidate, host) => {
    const out = safeReturnTarget(candidate, host);
    const loc = `https://${host}${out}`;
    const ok = typeof out === 'string' && out.startsWith('/') && onOwnHost(loc, host) && !isSignInPath(loc);
    check('REDIRECT', ok, F, { candidate, host }, `cleaned to ${JSON.stringify(out)}`);
    if (out !== '/') kept += 1;
  };
  for (const tail of strings(tokens, max)) one(`/${tail}`, HOST);
  for (const s of strings(tokens, 3)) one(s, HOST);            // also those that do not start with "/"
  for (const s of strings(tokens, 2)) { one(`/${s}`, HOST2); one(`/${s}`, HOST.toUpperCase()); }
  for (const v of [undefined, null, 7, {}, [], '', `/${'a'.repeat(2047)}`, `/${'a'.repeat(2048)}`]) one(v, HOST);
  check('REDIRECT', kept > 0, F, {}, 'every target was reduced to "/": the check proves nothing');
};

// CODE and REDIRECT across the two requests of a sign-in.
families.flow = async () => {
  const F = 'flow';
  const starts = [['/', ''], ['/', 'token=tok-123'], ['/chat', 'a=1&b=2'], ['', ''], ['/deep/path/', 'q=%2F%2Fevil.example'],
    ['//evil.example/x', ''], ['/chat', 'code=abc'], ['/x', 'state=y&error=z']];
  const returnTokens = ['/', '\\', '..', '%2f', '@', ':', '?', '#', 'evil.example', 'https:', 'auth/callback',
    'logout', '\n', ' ', 'a', HOST];
  const hostile = [...strings(returnTokens, SCALE === 'quick' ? 2 : 3)].flatMap((s) => [s, `/${s}`]);
  const begin = async (uri, qs, host) => {
    const first = await ask({ uri, qs, mode: 'navigate', host });
    checkCommon(F, { uri, qs, host }, first);
    const loc = locationOf(first.res);
    // A signed-out page load must start a sign-in. If it does not, checkCommon
    // has usually said why already (for example: a code was traded).
    const started = loc.startsWith(`https://${COGNITO}/authorize?`);
    check('REDIRECT', started, F, { uri, qs, host }, `signed-out page load did not start a sign-in: ${first.res.status} ${JSON.stringify(loc)}`);
    if (!started) return null;
    return { jar: jarOf(first.res), state: new URL(loc).searchParams.get('state') };
  };
  const dropCookie = (jar, namePart) => jar.split('; ').filter((c) => !c.split('=')[0].includes(namePart)).join('; ');
  const other = await begin('/', '', HOST);              // a sign-in started in another browser
  if (!other) return;

  for (const host of [HOST, HOST2]) for (const [uri, qs] of starts) {
    const begun = await begin(uri, qs, host);
    if (!begun) continue;
    const { jar, state } = begun;
    const asked = (uri || '/') + (qs ? `?${qs}` : '');

    // Honest callback: one trade, landing on the page that was asked for.
    const req = { uri: '/auth/callback', qs: `code=abc123&state=${state}`, cookies: jar, mode: 'navigate', host };
    const a = await ask(req);
    checkCommon(F, req, a, { honestCallback: true });
    const loc = locationOf(a.res);
    check('CODE', a.trades.length === 1 && a.trades[0].code === 'abc123'
      && a.trades[0].redirectUri === `https://${host}/auth/callback`, F, req, `trades: ${JSON.stringify(a.trades)}`);
    check('REDIRECT', a.res.status === '302' && onOwnHost(loc, host) && !isSignInPath(loc), F, req, `landed on ${JSON.stringify(loc)}`);
    const want = `https://${host}${safeReturnTarget(asked, host)}`;
    check('REDIRECT', loc === want, F, req, `landed on ${loc}, asked for ${want}`);
    check('REDIRECT', cookiesOf(a.res).some((c) => c.startsWith(`${RETURN_COOKIE}=;`) && /Max-Age=0/.test(c)), F, req,
      'return cookie not cleared after sign-in');

    // Tampered callbacks: no trade, and no session cookie.
    const forged = Buffer.from(JSON.stringify({ nonce: 'forged', redirect_uri: 'https://evil.example/' })).toString('base64');
    const tampered = [
      ['forged state', `code=abc123&state=${forged}`, jar],
      ['no state', 'code=abc123', jar],
      ['empty state', 'code=abc123&state=', jar],
      ['state of another browser', `code=abc123&state=${other.state}`, jar],
      ['cookies of another browser', `code=abc123&state=${state}`, other.jar],
      ['no cookies', `code=abc123&state=${state}`, ''],
      ['nonce cookie dropped', `code=abc123&state=${state}`, dropCookie(jar, '.nonce')],
      ['nonce signature cookie dropped', `code=abc123&state=${state}`, dropCookie(jar, '.nonceHmac')],
      ['pkce cookie dropped', `code=abc123&state=${state}`, dropCookie(jar, '.pkce')],
      ['nonce signature altered', `code=abc123&state=${state}`, jar.replace(/(nonceHmac=)[^;]*/, '$1AAAA')],
      ['nonce altered', `code=abc123&state=${state}`, jar.replace(/(\.nonce=)[^;]*/, '$1AAAA')],
    ];
    for (const [name, tqs, tjar] of tampered) {
      const treq = { uri: '/auth/callback', qs: tqs, cookies: tjar, mode: 'navigate', host, tamper: name };
      const t = await ask(treq);
      checkCommon(F, treq, t);
      check('CODE', !cookiesOf(t.res).some((c) => /idToken=[^;]/.test(c)), F, treq, 'session cookie set on a tampered callback');
    }
    // The same honest code, replayed on other paths: never traded.
    for (const p of ['/', '/auth/callback/', '/auth/callbackx', '/AUTH/CALLBACK', '/Auth/Callback', '/chat', '/logout']) {
      const preq = { uri: p, qs: `code=abc123&state=${state}`, cookies: jar, mode: 'navigate', host };
      checkCommon(F, preq, await ask(preq));
    }
    // Honest sign-in, hostile return cookie: the trade is legitimate, the landing must stay on the own host.
    if (host === HOST && uri === '/') {
      for (const h of hostile) {
        for (const value of [b64(h), h]) {
          const hjar = `${dropCookie(jar, RETURN_COOKIE)}; ${RETURN_COOKIE}=${value}`;
          const hreq = { uri: '/auth/callback', qs: `code=abc123&state=${state}`, cookies: hjar, mode: 'navigate', host, returnCookie: h };
          const r = await ask(hreq);
          checkCommon(F, hreq, r, { honestCallback: true });
          const hl = locationOf(r.res);
          check('REDIRECT', r.res.status === '302' && onOwnHost(hl, host) && !isSignInPath(hl), F, hreq, `landed on ${JSON.stringify(hl)}`);
        }
      }
    }
  }
};

// ── Main ────────────────────────────────────────────────────────────────────
(async () => {
  const started = Date.now();
  const unknown = ONLY.filter((name) => !(name in families));
  if (unknown.length) {
    console.log(`ERROR  GATE_ONLY names no such family: ${unknown.join(', ')}. Families: ${Object.keys(families).join(', ')}`);
    process.exit(2);
  }
  for (const [name, run] of Object.entries(families)) {
    if (ONLY.length && !ONLY.includes(name)) continue;
    const t = Date.now();
    await run();
    console.log(`  ${name.padEnd(13)} ${String(counts[name] || 0).padStart(9)} checks  ${((Date.now() - t) / 1000).toFixed(1)}s`);
  }
  const total = Object.values(counts).reduce((a, b) => a + b, 0);
  if (total === 0) { console.log('ERROR  no check ran'); process.exit(2); }
  if (failures.length === 0 && ONLY.length) {
    console.log(`PARTIAL  ${total} checks held in ${ONLY.join(', ')} only (GATE_ONLY). This is not a pass: run without GATE_ONLY.`);
    process.exit(3);
  }
  if (failures.length === 0) {
    console.log(`PASS  ${total} checks, scale=${SCALE}, ${((Date.now() - started) / 1000).toFixed(1)}s`);
    for (const [k, v] of Object.entries(PROPERTIES)) console.log(`  holds  ${k.padEnd(9)} ${v}`);
    process.exit(0);
  }
  console.log(`FAIL  ${failures.total} of ${total} checks failed, scale=${SCALE}`);
  const broken = [...new Set(failures.map((f) => f.property))];
  for (const p of broken) {
    console.log(`\n  BROKEN ${p}: ${PROPERTIES[p]}`);
    for (const f of failures.filter((x) => x.property === p)) {
      console.log(`    [${f.family}] ${f.detail}`);
      console.log(`      request: ${JSON.stringify(f.req).slice(0, 600)}`);
    }
  }
  console.log(`\nBROKEN: ${broken.join(' ')}`);
  process.exit(1);
})().catch((err) => { console.log(`ERROR  the checker itself failed: ${err && err.stack}`); process.exit(2); });
