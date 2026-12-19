// Broken variants of packs/kirocrew/webui-auth-edge/index.js. Each one removes
// or weakens one guard. mutants.sh checks that the gate check catches each.
// `from` must be the exact current text of the guard: when the code changes,
// mutants.sh says which entry no longer applies, and that entry is updated here.
module.exports = [
  {
    name: 'background-requests-pass',
    breaks: 'GATE',
    why: 'a signed-out background request is forwarded instead of refused',
    from: "if (!isPageLoad(request)) return plain('401', 'Unauthorized', 'Sign-in required.');",
    to: 'if (!isPageLoad(request)) return request;',
  },
  {
    name: 'code-not-stripped',
    breaks: 'CODE',
    why: 'the library sees ?code= on every path and trades it without a nonce check',
    from: 'const probe = withoutCode(request);',
    to: 'const probe = request;',
  },
  {
    name: 'code-stripped-without-decoding',
    breaks: 'CODE',
    why: 'a code written as %63ode=... slips past the strip',
    from: "querystring.unescape(pair.split('=')[0].replace(/\\+/g, ' ')) !== 'code'",
    to: "pair.split('=')[0] !== 'code'",
  },
  {
    name: 'callback-skips-nonce-check',
    breaks: 'CODE',
    why: 'the callback trades a code whatever the state and nonce cookies say',
    from: 'const response = await auth.handleParseAuth({ Records: [{ cf: { request } }] });',
    to: 'const response = await auth.handle({ Records: [{ cf: { request } }] });',
  },
  {
    name: 'return-cookie-not-cleaned',
    breaks: 'REDIRECT',
    why: 'after sign-in the browser goes wherever the return cookie says',
    from: 'setLocation(response, host, safeReturnTarget(readReturnCookie(request), host));',
    to: "setLocation(response, host, readReturnCookie(request) || '/');",
  },
  {
    name: 'asked-path-not-cleaned',
    breaks: 'REDIRECT',
    why: 'a path such as //evil.example/x is remembered and sent back as it came',
    from: 'const target = safeReturnTarget(requestTarget(request), host);',
    to: 'const target = requestTarget(request);',
  },
  {
    name: 'sign-in-paths-allowed-as-target',
    breaks: 'REDIRECT',
    why: 'sign-in can land on /auth/callback or /logout',
    from: "if (path === CALLBACK_PATH || path.startsWith(`${CALLBACK_PATH}/`) || path.startsWith(LOGOUT_PATH)) return '/';",
    to: '',
  },
  {
    name: 'fail-open',
    breaks: 'CLOSED',
    why: 'an error inside the function forwards the request',
    from: "    // Fail closed — do NOT forward an unauthenticated request\n    return {",
    to: "    if (event && event.Records) return event.Records[0].cf.request;\n    return {",
  },
  {
    name: 'background-requests-start-sign-in',
    breaks: 'QUIET',
    why: 'a signed-out background request gets a redirect that replaces the nonce cookies',
    from: "if (!isPageLoad(request)) return plain('401', 'Unauthorized', 'Sign-in required.');",
    to: '',
  },
];
