// Unit tests for the KiroCrew WebUI sign-in edge function.
// Run by tests/test-webui-auth-edge.sh, which sets EDGE_DIR to a copy of
// packs/kirocrew/webui-auth-edge with its locked dependencies installed.
//
// The real cognito-at-edge Authenticator is used. Only its two network calls
// (token endpoint, JWKS) are replaced, so the nonce check and the redirects
// are the library's own.

const test = require('node:test');
const assert = require('node:assert/strict');
const path = require('node:path');

const EDGE_DIR = process.env.EDGE_DIR;
const { _internals } = require(path.join(EDGE_DIR, 'index.js'));
const { Authenticator } = require(path.join(EDGE_DIR, 'node_modules', 'cognito-at-edge'));
const { route, safeReturnTarget, RETURN_COOKIE } = _internals;

const HOST = 'd111111abcdef8.cloudfront.net';
const COGNITO = 'example-auth.auth.us-east-1.amazoncognito.com';
const CLIENT = 'exampleclientid';
const TOKENS = { idToken: 'id.jwt', accessToken: 'access.jwt', refreshToken: 'refresh.jwt' };

function newAuth({ validIdTokens = ['id.jwt'] } = {}) {
  const auth = new Authenticator({
    region: 'us-east-1',
    userPoolId: 'us-east-1_EXAMPLE',
    userPoolAppId: CLIENT,
    userPoolDomain: COGNITO,
    parseAuthPath: '/auth/callback',
    cookieExpirationDays: 1,
    cookiePath: '/',
    httpOnly: true,
    sameSite: 'Lax',
    disableCookieDomain: true,
    logoutConfiguration: { logoutUri: '/logout', logoutRedirectUri: '/' },
    logLevel: 'silent',
    csrfProtection: { nonceSigningSecret: 'unit-test-signing-key' },
  });
  auth.calls = { code: [], refresh: [] };
  auth._jwtVerifier = {
    verify: async (token) => {
      if (!validIdTokens.includes(token)) throw new Error('token expired');
      return { 'cognito:username': 'admin' };
    },
  };
  auth._fetchTokensFromCode = async (redirectUri, code) => {
    auth.calls.code.push({ redirectUri, code });
    return TOKENS;
  };
  auth._fetchTokensFromRefreshToken = async (redirectUri, refreshToken) => {
    auth.calls.refresh.push({ redirectUri, refreshToken });
    return { idToken: 'id.jwt', accessToken: 'access.jwt' };
  };
  return auth;
}

function event(uri, qs = '', cookies = '', host = HOST, fetchMode = '') {
  const headers = { host: [{ key: 'Host', value: host }] };
  if (fetchMode) headers['sec-fetch-mode'] = [{ key: 'Sec-Fetch-Mode', value: fetchMode }];
  if (cookies) headers.cookie = [{ key: 'Cookie', value: cookies }];
  return { Records: [{ cf: { config: {}, request: { method: 'GET', uri, querystring: qs, headers } } }] };
}

const location = (res) => res.headers.location[0].value;
const setCookies = (res) => (res.headers['set-cookie'] || []).map((c) => c.value);
// What a browser would send back: name=value of every cookie not being cleared.
function jar(res) {
  return setCookies(res)
    .filter((c) => !/Max-Age=0/.test(c))
    .map((c) => c.split(';')[0])
    .filter((c) => !c.endsWith('='))
    .join('; ');
}
const b64 = (s) => Buffer.from(s, 'utf8').toString('base64url');
const sessionCookies = (id = 'id.jwt', refresh = '') =>
  `CognitoIdentityServiceProvider.${CLIENT}.admin.idToken=${id}` +
  (refresh ? `; CognitoIdentityServiceProvider.${CLIENT}.admin.refreshToken=${refresh}` : '');

// Signed out -> Cognito -> callback. Returns the first landing URL.
async function signIn(auth, uri, qs, host = HOST) {
  const toCognito = await route(auth, COGNITO, event(uri, qs, '', host));
  assert.equal(toCognito.status, '302');
  const authorize = new URL(location(toCognito));
  assert.equal(authorize.host, COGNITO);
  assert.equal(authorize.searchParams.get('redirect_uri'), `https://${host}/auth/callback`);
  const state = authorize.searchParams.get('state');
  const landed = await route(
    auth,
    COGNITO,
    event('/auth/callback', `code=abc123&state=${state}`, jar(toCognito), host),
  );
  return { toCognito, authorize, landed };
}

test('link with token: first landing keeps the path and the token', async () => {
  const auth = newAuth();
  const { toCognito, authorize, landed } = await signIn(auth, '/', 'token=tok-123');
  assert.equal(landed.status, '302');
  assert.equal(location(landed), `https://${HOST}/?token=tok-123`);
  assert.deepEqual(auth.calls.code, [{ redirectUri: `https://${HOST}/auth/callback`, code: 'abc123' }]);
  // The token never goes to Cognito: not in the authorize URL, not in state.
  assert.ok(!authorize.href.includes('tok-123'));
  assert.ok(!Buffer.from(authorize.searchParams.get('state'), 'base64').toString().includes('tok-123'));
  // The return cookie is host-locked, short-lived, and cleared on landing.
  const ret = setCookies(toCognito).find((c) => c.startsWith(`${RETURN_COOKIE}=`));
  assert.match(ret, /; Path=\/; Secure; HttpOnly; SameSite=Lax; Max-Age=600$/);
  assert.ok(!/Domain=/i.test(ret));
  assert.ok(setCookies(landed).some((c) => c.startsWith(`${RETURN_COOKIE}=;`) && /Max-Age=0/.test(c)));
  // Session cookies are still set by the library.
  assert.ok(setCookies(landed).some((c) => c.includes('.admin.idToken=id.jwt')));
});

test('link without token lands on /', async () => {
  const { landed } = await signIn(newAuth(), '/', '');
  assert.equal(location(landed), `https://${HOST}/`);
});

test('host without a trailing slash (empty path) lands on /', async () => {
  const { landed } = await signIn(newAuth(), '', 'token=tok-123');
  assert.equal(location(landed), `https://${HOST}/?token=tok-123`);
});

test('deep path with a query survives sign-in', async () => {
  const { landed } = await signIn(newAuth(), '/chat/session-1/files', 'tab=logs&q=a%20b&token=tok-123');
  assert.equal(location(landed), `https://${HOST}/chat/session-1/files?tab=logs&q=a%20b&token=tok-123`);
});

test('no doubled host: the landing URL has the host once', async () => {
  const { landed } = await signIn(newAuth(), '/', 'token=tok-123');
  assert.equal(location(landed).split(HOST).length - 1, 1);
  assert.ok(!location(landed).includes('/auth/callback'));
});

test('already signed in: the request is forwarded as it came', async () => {
  const auth = newAuth();
  const ev = event('/chat', 'token=tok-123&code=keepme', sessionCookies());
  const res = await route(auth, COGNITO, ev);
  assert.equal(res, ev.Records[0].cf.request);
  assert.equal(res.querystring, 'token=tok-123&code=keepme');
});

test('expired sign-in cookie, no refresh token: back to Cognito, target remembered', async () => {
  const auth = newAuth({ validIdTokens: [] });
  const res = await route(auth, COGNITO, event('/chat', 'token=tok-123', sessionCookies('old.jwt')));
  assert.equal(res.status, '302');
  assert.equal(new URL(location(res)).host, COGNITO);
  const ret = setCookies(res).find((c) => c.startsWith(`${RETURN_COOKIE}=`));
  assert.equal(ret.split(';')[0], `${RETURN_COOKIE}=${b64('/chat?token=tok-123')}`);
});

test('expired sign-in cookie with a refresh token: renewed, same page, query kept', async () => {
  const auth = newAuth({ validIdTokens: [] });
  auth._fetchTokensFromRefreshToken = async () => {
    auth._jwtVerifier.verify = async () => ({ 'cognito:username': 'admin' });
    return { idToken: 'new.jwt', accessToken: 'access.jwt' };
  };
  const res = await route(auth, COGNITO, event('/chat', 'token=tok-123', sessionCookies('old.jwt', 'refresh.jwt')));
  assert.equal(res.status, '302');
  assert.equal(location(res), `https://${HOST}/chat?token=tok-123`);
  assert.ok(setCookies(res).some((c) => c.includes('.admin.idToken=new.jwt')));
});

test('hostile return targets are reduced to /', () => {
  const hostile = [
    'https://evil.example/',
    'http://evil.example/',
    '//evil.example/x',
    '///evil.example/x',
    '/\\evil.example',
    '\\\\evil.example',
    '/ok\\..\\x',
    'evil.example',
    '@evil.example',
    'javascript:alert(1)',
    '/x\r\nSet-Cookie: a=b',
    '/x\u0000',
    '/.//evil.example',
    `https://${HOST}/auth/callback`,
    '/auth/callback',
    '/auth/callback?code=x',
    '/logout',
    `/${'a'.repeat(3000)}`,
    '',
    undefined,
    null,
    42,
    { toString: () => '/x' },
  ];
  for (const target of hostile) assert.equal(safeReturnTarget(target, HOST), '/', String(target));
  assert.equal(safeReturnTarget('/chat?x=1#frag', HOST), '/chat?x=1');
  assert.equal(safeReturnTarget('/a/../b?next=https://evil.example/', HOST), '/b?next=https://evil.example/');
});

test('hostile return cookie: sign-in still lands on the own host, at /', async () => {
  const auth = newAuth();
  const toCognito = await route(auth, COGNITO, event('/', ''));
  const state = new URL(location(toCognito)).searchParams.get('state');
  for (const evil of ['https://evil.example/', '//evil.example', '/\\evil.example', 'not-base64-%%%']) {
    const cookies = jar(toCognito).replace(/__Host-lowkey-return-to=[^;]*/, `${RETURN_COOKIE}=${b64(evil)}`);
    const res = await route(auth, COGNITO, event('/auth/callback', `code=abc&state=${state}`, cookies));
    assert.equal(location(res), `https://${HOST}/`, evil);
  }
});

test('hostile state: a forged state is refused and no code is traded', async () => {
  const auth = newAuth();
  const toCognito = await route(auth, COGNITO, event('/', 'token=tok-123'));
  const forged = b64(JSON.stringify({ nonce: 'x', redirect_uri: 'https://evil.example/' }));
  const res = await route(auth, COGNITO, event('/auth/callback', `code=abc&state=${forged}`, jar(toCognito)));
  assert.equal(res.status, '400');
  assert.equal(auth.calls.code.length, 0);
  assert.ok(!res.headers.location);
  assert.ok(!/evil|Expected|nonce/i.test(res.body));

  // A state the browser never started (no nonce cookies at all) is refused too.
  const state = new URL(location(toCognito)).searchParams.get('state');
  const noCookies = await route(auth, COGNITO, event('/auth/callback', `code=abc&state=${state}`));
  assert.equal(noCookies.status, '400');
  assert.equal(auth.calls.code.length, 0);

  // Garbage state does not crash the handler open.
  const garbage = await route(auth, COGNITO, event('/auth/callback', 'code=abc&state=%7Bnot-json', jar(toCognito)));
  assert.equal(garbage.status, '400');
});

test('a code on any other path is never traded for a session', async () => {
  const auth = newAuth();
  const res = await route(auth, COGNITO, event('/', 'code=attacker-code&state=x'));
  assert.equal(res.status, '302');
  assert.equal(new URL(location(res)).host, COGNITO);
  assert.equal(auth.calls.code.length, 0);
});

test('callback without a code restarts sign-in; a Cognito error is a plain 400', async () => {
  const auth = newAuth();
  const restart = await route(auth, COGNITO, event('/auth/callback', ''));
  assert.equal(restart.status, '302');
  assert.equal(location(restart), `https://${HOST}/`);
  const denied = await route(auth, COGNITO, event('/auth/callback', 'error=access_denied'));
  assert.equal(denied.status, '400');
});

test('nothing skips Cognito: signed out never gets the request forwarded', async () => {
  const auth = newAuth();
  for (const [uri, qs] of [['/', ''], ['/chat', 'token=tok-123'], ['/api/x', 'code=1'], ['/auth/callbackx', ''], ['/auth/callback/', 'code=1']]) {
    const ev = event(uri, qs);
    const res = await route(auth, COGNITO, ev);
    assert.notEqual(res, ev.Records[0].cf.request, uri);
    assert.equal(res.status, '302', uri);
    assert.equal(new URL(location(res)).host, COGNITO, uri);
  }
});

test('signed out, background request: 401, and a sign-in under way is not disturbed', async () => {
  const auth = newAuth();
  // A page load starts the sign-in.
  const toCognito = await route(auth, COGNITO, event('/', 'token=tok-123', '', HOST, 'navigate'));
  assert.equal(toCognito.status, '302');
  const state = new URL(location(toCognito)).searchParams.get('state');
  // Meanwhile another tab of the dashboard polls its API, signed out.
  for (const mode of ['cors', 'no-cors', 'same-origin', 'websocket']) {
    const ev = event('/api/sessions', 'poll=1', '', HOST, mode);
    const res = await route(auth, COGNITO, ev);
    assert.notEqual(res, ev.Records[0].cf.request, mode);
    assert.equal(res.status, '401', mode);
    assert.ok(!res.headers['set-cookie'], mode);
    assert.ok(!res.headers.location, mode);
  }
  // The sign-in still ends on the page that was asked for.
  const landed = await route(auth, COGNITO, event('/auth/callback', `code=abc&state=${state}`, jar(toCognito), HOST, 'navigate'));
  assert.equal(location(landed), `https://${HOST}/?token=tok-123`);
  // Signed in, background requests are forwarded as before.
  const ev = event('/api/sessions', '', sessionCookies(), HOST, 'cors');
  assert.equal(await route(auth, COGNITO, ev), ev.Records[0].cf.request);
});

test('logout is left to the library', async () => {
  const auth = newAuth();
  const res = await route(auth, COGNITO, event('/logout', ''));
  assert.equal(res.status, '302');
  assert.equal(location(res), '/');
  assert.ok(!setCookies(res).some((c) => c.startsWith(`${RETURN_COOKIE}=`) && !/Max-Age=0/.test(c)));
});

test('the token is never logged', async (t) => {
  const lines = [];
  for (const level of ['log', 'info', 'warn', 'error']) {
    t.mock.method(console, level, (...args) => lines.push(args.join(' ')));
  }
  const auth = newAuth();
  await signIn(auth, '/', 'token=tok-123');
  const toCognito = await route(auth, COGNITO, event('/', 'token=tok-123'));
  await route(auth, COGNITO, event('/auth/callback', 'code=abc&state=bad', jar(toCognito)));
  assert.ok(lines.length > 0);
  assert.ok(!lines.join('\n').includes('tok-123'));
  assert.ok(!lines.join('\n').includes(b64('/?token=tok-123')));
});
