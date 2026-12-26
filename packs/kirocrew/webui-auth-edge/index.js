/**
 * KiroCrew WebUI Cognito Auth — Lambda@Edge (viewer-request trigger).
 *
 * Validates a Cognito session cookie set by cognito-at-edge. Unauthenticated
 * requests are redirected to the Cognito hosted UI. Requests to /auth/callback
 * exchange the auth code for tokens and set the session cookie.
 *
 * Lambda@Edge constraints:
 *   - No environment variables (config baked in below OR fetched from Secrets Manager)
 *   - Node.js 22.x runtime
 *   - Must be deployed in us-east-1 (enforced by CFN Rule WebUIEdgeRequiresUsEast1)
 *
 * Only CONFIG_SECRET_NAME is substituted at build time. All other config
 * (pool ID, client ID, domain, signing key) is fetched from Secrets Manager
 * on cold start, cached in module scope for warm invocations.
 *
 * This lets us zip the Lambda code BEFORE CFN creates the Cognito pool —
 * the Lambda only needs the secret's name, which is a deterministic function
 * of the stack's environment name.
 */

const querystring = require('querystring');
const { Authenticator } = require('cognito-at-edge');

const CONFIG_SECRET_NAME = '__CONFIG_SECRET_NAME__';
const SECRETS_REGION = 'us-east-1';

const AUTHENTICATOR_CACHE_TTL_MS = 15 * 60 * 1000;
let authenticatorPromise = null;
let authenticatorCacheTimestamp = 0;

async function loadConfig() {
  // Required here, not at the top: the Lambda runtime provides this SDK, and
  // the unit tests load this file without it.
  const { SecretsManagerClient, GetSecretValueCommand } = require('@aws-sdk/client-secrets-manager');
  const sm = new SecretsManagerClient({ region: SECRETS_REGION });
  const resp = await sm.send(new GetSecretValueCommand({ SecretId: CONFIG_SECRET_NAME }));
  const parsed = JSON.parse(resp.SecretString);
  const required = ['poolId', 'clientId', 'cognitoDomain', 'signingKey', 'cognitoRegion'];
  const missing = required.filter((k) => !parsed[k] || typeof parsed[k] !== 'string' || parsed[k] === 'pending');
  if (missing.length > 0) {
    throw new Error(`Edge config secret missing or pending fields: ${missing.join(', ')}`);
  }
  return parsed;
}

async function getAuthenticator() {
  const now = Date.now();
  if (authenticatorPromise && now - authenticatorCacheTimestamp <= AUTHENTICATOR_CACHE_TTL_MS) {
    return authenticatorPromise;
  }
  authenticatorPromise = null;
  authenticatorCacheTimestamp = now;
  authenticatorPromise = (async () => {
    const cfg = await loadConfig();
    const auth = new Authenticator({
      // cognito-at-edge uses this region for JWKS + token validation and
      // Cognito API calls. It must match the region the user pool lives in
      // (which is the main stack's DEPLOY_REGION, NOT us-east-1 where the
      // Lambda@Edge itself is hosted).
      region: cfg.cognitoRegion,
      userPoolId: cfg.poolId,
      userPoolAppId: cfg.clientId,
      userPoolDomain: cfg.cognitoDomain,
      // Must match a CallbackURL registered on the Cognito user pool client
      // in the main-stack template (`/auth/callback`). Without this,
      // cognito-at-edge defaults to `/parseauth`, which Cognito rejects
      // because it's not in the client's CallbackURLs allowlist.
      parseAuthPath: '/auth/callback',
      cookieExpirationDays: 1,
      cookiePath: '/',
      httpOnly: true,
      sameSite: 'Lax',
      disableCookieDomain: true,
      logoutConfiguration: {
        logoutUri: '/logout',
        logoutRedirectUri: '/',
      },
      logLevel: 'warn',
      csrfProtection: {
        nonceSigningSecret: cfg.signingKey,
      },
    });
    return { auth, cognitoDomain: cfg.cognitoDomain };
  })().catch((err) => {
    authenticatorPromise = null;
    authenticatorCacheTimestamp = 0;
    throw err;
  });
  return authenticatorPromise;
}

// ---------------------------------------------------------------------------
// Return target: where the browser goes after sign-in.
//
// With csrfProtection on, cognito-at-edge puts the CALLBACK URL in `state`
// instead of the page that was asked for, then prefixes the host again. The
// first open of `https://<host>/?token=...` so ended on
// `https://<host>/https://<host>/auth/callback`, with the query lost.
//
// We carry the asked path and query ourselves, in a short-lived cookie on the
// stack's own host. It never goes to Cognito, and it is cleaned on read: the
// browser is only ever sent to a relative path on the host it called.
// ---------------------------------------------------------------------------

const CALLBACK_PATH = '/auth/callback';
const LOGOUT_PATH = '/logout';
// `__Host-`: browsers accept it only with Secure, Path=/ and no Domain, so a
// sibling host cannot plant it.
const RETURN_COOKIE = '__Host-lowkey-return-to';
const RETURN_COOKIE_ATTRS = 'Path=/; Secure; HttpOnly; SameSite=Lax';
const RETURN_COOKIE_MAX_AGE_S = 600; // same life as the library's nonce cookies
const RETURN_MAX_LEN = 2048;

/**
 * Reduce a wanted return target to a relative path (+ query) on `host`.
 * Anything else — absolute or protocol-relative URL, backslash, control
 * character, too long, or the sign-in paths themselves — becomes '/'.
 */
function safeReturnTarget(candidate, host) {
  if (typeof candidate !== 'string' || candidate.length === 0 || candidate.length > RETURN_MAX_LEN) return '/';
  if (!candidate.startsWith('/') || candidate.startsWith('//')) return '/';
  if (/[\\\u0000-\u001f\u007f]/.test(candidate)) return '/';
  let url;
  try {
    url = new URL(candidate, `https://${host}`);
  } catch (_) {
    return '/';
  }
  if (url.protocol !== 'https:' || url.host !== String(host).toLowerCase()) return '/';
  const path = url.pathname;
  if (path.startsWith('//')) return '/';
  if (path === CALLBACK_PATH || path.startsWith(`${CALLBACK_PATH}/`) || path.startsWith(LOGOUT_PATH)) return '/';
  return path + url.search;
}

function requestTarget(request) {
  return (request.uri || '/') + (request.querystring ? `?${request.querystring}` : '');
}

// Browsers label every request with Sec-Fetch-Mode. No label (curl, an old
// browser) is treated as a page load, as before.
function isPageLoad(request) {
  const mode = request.headers['sec-fetch-mode'];
  return !mode || !mode[0] || mode[0].value === 'navigate';
}

function readReturnCookie(request) {
  for (const header of request.headers.cookie || []) {
    for (const part of String(header.value).split(';')) {
      const eq = part.indexOf('=');
      if (eq > 0 && part.slice(0, eq).trim() === RETURN_COOKIE) {
        return Buffer.from(part.slice(eq + 1).trim(), 'base64url').toString('utf8');
      }
    }
  }
  return undefined;
}

function addCookie(response, cookie) {
  response.headers = response.headers || {};
  response.headers['set-cookie'] = [
    ...(response.headers['set-cookie'] || []),
    { key: 'Set-Cookie', value: cookie },
  ];
}

function setLocation(response, host, target) {
  response.headers.location = [{ key: 'Location', value: `https://${host}${target}` }];
}

function plain(status, statusDescription, body) {
  return {
    status,
    statusDescription,
    headers: {
      'content-type': [{ key: 'Content-Type', value: 'text/plain' }],
      'cache-control': [{ key: 'Cache-Control', value: 'no-store' }],
    },
    body,
  };
}

// The request without its `code` parameter. Only the callback path may trade
// a code for a session, and only after the nonce check.
function withoutCode(request) {
  if (!request.querystring || !('code' in querystring.parse(request.querystring))) return request;
  const kept = request.querystring
    .split('&')
    .filter((pair) => querystring.unescape(pair.split('=')[0].replace(/\+/g, ' ')) !== 'code');
  return { ...request, querystring: kept.join('&') };
}

async function finishSignIn(auth, request, host) {
  const params = querystring.parse(request.querystring || '');
  if (!params.code) {
    if (params.error) return plain('400', 'Bad Request', 'Sign-in was not completed. Open the dashboard link again.');
    // No code to trade (a reload, a bookmark): start again from the front door.
    return { status: '302', headers: { location: [{ key: 'Location', value: `https://${host}/` }] } };
  }
  // handleParseAuth checks the nonce cookies against `state` before it trades the code.
  const response = await auth.handleParseAuth({ Records: [{ cf: { request } }] });
  if (!response || response.status !== '302') {
    // The library's body can quote signature values; log and show neither.
    const reason = String((response && response.body) || 'unknown').split('!')[0].replace(/[^\x20-\x7e]/g, '?').slice(0, 120);
    console.warn('[edge-auth] sign-in callback refused:', reason);
    return plain('400', 'Bad Request', 'Sign-in could not be completed. Open the dashboard link again.');
  }
  setLocation(response, host, safeReturnTarget(readReturnCookie(request), host));
  addCookie(response, `${RETURN_COOKIE}=; ${RETURN_COOKIE_ATTRS}; Max-Age=0`);
  return response;
}

async function route(auth, cognitoDomain, event) {
  const { request } = event.Records[0].cf;
  const host = request.headers.host[0].value;

  if (request.uri === CALLBACK_PATH) return finishSignIn(auth, request, host);

  const probe = withoutCode(request);
  const result = await auth.handle({ Records: [{ cf: { ...event.Records[0].cf, request: probe } }] });
  if (result === probe) return request; // signed in: forward the request as it came
  if (!result || result.status !== '302' || request.uri.startsWith(LOGOUT_PATH)) return result;

  const location = (result.headers.location || [{}])[0].value || '';
  const target = safeReturnTarget(requestTarget(request), host);
  if (location.startsWith(`https://${cognitoDomain}/`)) {
    // Only a page load starts a sign-in. A background request (fetch, image,
    // websocket) from a signed-out page gets a plain 401: its redirect could
    // not be followed anyway, and its cookies would replace the nonce and the
    // return target of a sign-in that is under way in the same browser.
    if (!isPageLoad(request)) return plain('401', 'Unauthorized', 'Sign-in required.');
    // Off to the Cognito sign-in page: remember where the browser was going.
    const value = Buffer.from(target, 'utf8').toString('base64url');
    addCookie(result, `${RETURN_COOKIE}=${value}; ${RETURN_COOKIE_ATTRS}; Max-Age=${RETURN_COOKIE_MAX_AGE_S}`);
  } else {
    // Session renewed with the refresh token: come back to the same page, query included.
    setLocation(result, host, target);
  }
  return result;
}

exports._internals = { route, safeReturnTarget, RETURN_COOKIE, CALLBACK_PATH };

exports.handler = async (event) => {
  try {
    const { auth, cognitoDomain } = await getAuthenticator();
    // `await`, so a rejection lands in the catch below and fails closed.
    return await route(auth, cognitoDomain, event);
  } catch (err) {
    console.error('[edge-auth] handler error:', err && err.message);
    // Fail closed — do NOT forward an unauthenticated request
    return {
      status: '503',
      statusDescription: 'Service Unavailable',
      headers: {
        'content-type': [{ key: 'Content-Type', value: 'text/plain' }],
        'cache-control': [{ key: 'Cache-Control', value: 'no-store' }],
      },
      body: 'Auth service temporarily unavailable. Retry in a moment.',
    };
  }
};
