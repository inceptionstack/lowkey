---
name: verify-signin-gate
description: Check that the KiroCrew dashboard sign-in gate (packs/kirocrew/webui-auth-edge/index.js, the Lambda@Edge function in front of the dashboard) still keeps signed-out requests out, trades sign-in codes only on the callback, and redirects only to its own host. Use on every change to that file, to its package-lock.json, or to the Cognito settings it relies on. Runs the real handler over every request in a bounded grammar, about 45 seconds.
---

# Verify the dashboard sign-in gate

The KiroCrew dashboard controls agents that can hold AWS administrator rights. One function stands between the internet and it: `packs/kirocrew/webui-auth-edge/index.js`, a Lambda@Edge viewer-request handler built on `cognito-at-edge`. This skill checks five promises of that function for every request in a stated scope, not only the cases the unit tests name.

## What is checked

| Id | Promise | Harm when it breaks |
| --- | --- | --- |
| `GATE` | A request reaches the dashboard only if a sign-in token was accepted for it. | Anyone with the URL drives agents that hold AWS rights. |
| `CODE` | A sign-in code is traded for a session only on `/auth/callback`, and only when the state matches the nonce cookies of this browser. | A link from an attacker signs the victim's browser into a session the attacker chose. |
| `REDIRECT` | Every redirect (any 3xx status, any `Location` header) goes to the Cognito sign-in host or to a path on the host the browser called, and after sign-in never to a sign-in path. No answer carries a `Refresh` header. | A sign-in link lands on another site, carrying the dashboard `?token=`, or loops. |
| `CLOSED` | When anything fails inside the function, the answer is an error page, never the request. | A broken secret or a malformed event opens the dashboard. |
| `QUIET` | A background request (one whose `Sec-Fetch-Mode` is present and is not `navigate`) that is not signed in gets a 401 that sets no cookie, and never starts a sign-in. Three cases are exempt: the path `/auth/callback`, paths that start with `/logout`, and a request whose refresh token was accepted (it gets a renewal redirect on the own host). | A background request replaces the nonce of a sign-in under way, and that sign-in fails. |

## When a change touches this

Run the check when a change touches any of:

| File | Covered code |
| --- | --- |
| `packs/kirocrew/webui-auth-edge/index.js` | all of it: `loadConfig`, `getAuthenticator`, `safeReturnTarget`, `requestTarget`, `isPageLoad`, `readReturnCookie`, `withoutCode`, `finishSignIn`, `route`, `exports.handler` |
| `packs/kirocrew/webui-auth-edge/package-lock.json`, `package.json` | the `cognito-at-edge` and `aws-jwt-verify` versions the check runs against |
| `deploy/cloudformation/template.yaml`, `edge-stack.yaml` | only the facts in "Assumptions" below: the callback URL `/auth/callback`, the logout URL, and that this function is the distribution's viewer-request trigger |

`git diff --name-only <sync commit>..HEAD -- packs/kirocrew/webui-auth-edge deploy/cloudformation` tells you whether the covered code moved since the last confirmed sync.

**Sync commit: `d9317cd`** (2026-12-19). At that commit the check was confirmed to describe the code: `index.js` last changed in `266aafd`, lock file in `2b0a79f`, `cognito-at-edge` 1.5.4. Both commands passed again on 2026-12-26 for the lock file change to `axios` 1.22.0 and `follow-redirects` 1.16.3; `cognito-at-edge` did not change. Move the sync commit forward only after you have run both commands below at the new commit and read the diff of the covered files against "What the check does" and "Assumptions".

## Run it

From the repo root:

```bash
.claude/skills/verify-signin-gate/check/run.sh            # the check: about 45 s, 7.5 million checks on about 3 million inputs
.claude/skills/verify-signin-gate/check/mutants.sh        # the check of the check: about 2 minutes
```

- `run.sh` exits 0 and prints `PASS` with one `holds` line per promise, or exits 1 and prints `FAIL`, the broken promises, and up to five counterexample requests for each. Exit 2 means the checker itself could not run (bad arguments, `index.js` does not load, `npm ci` failed). Only exit 0 with `PASS` is a pass.
- `run.sh --quick` uses smaller bounds (6 seconds). Use it while you edit, and the full run before you report.
- `GATE_ONLY=<family>` runs one family while you debug. It prints `PARTIAL` and exits 3, never `PASS`.
- `mutants.sh` runs the check on sixteen deliberately broken copies of `index.js` (listed in `check/mutants.js`) and requires that each is caught under the promise it breaks. `mutants.sh <name>` shows the checker's full output for one of them.
- Needs `node` 18 or later and `npm`. The first run installs the locked dependencies into `~/.cache/lowkey-signin-gate/<hash of package-lock.json>/` (needs the npm registry once); later runs reuse them. The real `index.js` is copied in fresh on every run, so the working tree is what is checked.

## What the check does

There is no model. `check/gate-check.js` loads the real `index.js`, calls its real `exports.handler` with the real `cognito-at-edge` library, and looks at each answer. JavaScript has no practical verifier that reasons about this code together with the library and the URL parser, so the check runs the code itself on every input of a bounded grammar. Three network calls are replaced, and nothing else:

- the Secrets Manager read in `loadConfig` (a stand-in SDK module that returns a fixed config, or fails on demand)
- the token signature check (`CognitoJwtVerifier`): it accepts exactly one token, `id.jwt`, and counts each acceptance
- the Cognito token endpoint (`_fetchTokensFromCode`, `_fetchTokensFromRefreshToken`, `_revokeTokens`): each trade is recorded

The cases, in five families:

| Family | Cases |
| --- | --- |
| `closed` | unreadable secret, each config field missing, empty, `pending` or of the wrong type, a secret that is not JSON, and five malformed events |
| `product` | 21 paths × 15 query strings × 26 cookie sets × 6 `Sec-Fetch-Mode` values, as `GET` on 2 hosts. Then the same paths, cookie sets and modes with 5 of the query strings, for each of 6 other methods (`OPTIONS`, `HEAD`, `POST`, `PUT`, `PATCH`, `DELETE`) and for `GET` with each of 11 extra headers (`Authorization`, `Sec-Purpose`, `Origin`, `X-Forwarded-Host`, `Upgrade` ...). Then a crossed grid: 7 methods × 16 header sets (none, the 11 single headers, and 4 pairs such as `Origin` with `Access-Control-Request-Method`, the shape of a CORS preflight) × 2 hosts × 15 query strings × 6 modes, on 4 paths with 4 cookie sets. Paths include the callback, its near misses, logout, and paths that try to name another host |
| `codeStrip` | signed out, on `/` and `/chat`: every query string made of up to 4 of 19 tokens (`code`, `Code`, `%63ode`, `c%6Fde`, `co+de`, `code[]`, `state`, `=`, `&`, `;`, `+`, `%26`, `%3D`, `%00` ...), and a code placed around the 1000-pair limit of the query parser |
| `returnTarget` | `safeReturnTarget` on `/` followed by every string of up to 4 of 34 tokens (slashes, backslashes, dots, encoded forms, `@`, `:`, `https:`, `javascript:`, another host, the sign-in paths, control characters, look-alike Unicode), plus all strings of up to 3 tokens with no leading slash |
| `flow` | a full sign-in from 8 starting pages on 2 hosts: the honest callback, 11 tampered callbacks (forged, missing or foreign state; each nonce cookie dropped or altered), the honest code replayed on 7 other paths (among them `/AUTH/CALLBACK`), and an honest sign-in with every hostile return cookie made of up to 3 of 16 tokens |

"On the host the browser called" is decided twice for each redirect and both readings must agree: by hand (after `https://<host>` comes one `/`, not followed by `/` or `\`, with no backslash, control character or space), and by the browser's URL rules (WHATWG URL, as Node implements them).

## Reading a result

- **`PASS`**: the five promises hold for every case above, under the assumptions below. It does not say more than that.
- **`FAIL` after your change**: read the counterexample. It is a request (path, query, cookies, fetch mode, host) and what the function answered. Replay it by hand in a small script against `exports._internals.route` or `exports.handler` if you need to step through.
  - If the answer is wrong for a user, your change has a bug. Fix the change. Do not weaken the property, shrink a family, or add an exception for the case.
  - If the answer is right and the checker is wrong, it is a modeling error: the checker's idea of the promise no longer fits an intended behavior. Typical causes: a new path that is meant to be public, a new redirect target that is meant to be allowed, a renamed cookie. Say so in your report, change `gate-check.js` to state the new promise exactly, and add a broken variant to `mutants.js` that the new statement catches.
- **`FAIL` on unchanged code** (for example after a dependency update): a finding. Report it with the counterexample. Do not change product code unless asked.
- **`mutants.sh` prints `STALE`**: the guard that a broken variant removes was reworded. Update that entry's `from` text in `check/mutants.js` to the new guard, keeping the same kind of break.
- **`mutants.sh` prints `MISSED`**: the check passes on code that breaks a promise. The check has a hole. Fix the checker before you trust a `PASS`.

When a change is intended to alter one of the five promises, change the table at the top, `PROPERTIES` in `gate-check.js`, and the mutants together, and say in the pull request that the promise changed.

## Assumptions and what is not covered

- **A bound, not a proof.** The check covers the grammar above. A break that needs a longer string, a token outside the lists, or a third request in a sequence is not covered.
- **Only these parts of a request vary:** path, query string, `Cookie`, `Sec-Fetch-Mode`, method, host (two values), and extra headers from a list of 11, alone or in 4 fixed pairs. They are combined only as the `product` row above says, not all with all: the crossed grid uses 4 paths and 4 cookie sets. Code that keys on any other header, on three headers at once, on a request body, on the client IP, on a third host, or on a combination outside those grids is not exercised. If a change makes the handler read something new from the request, add it to the grammar in `gate-check.js` and add a broken variant for it.
- **The library is trusted for what the stand-ins replace.** Token signature, expiry and audience checks (`aws-jwt-verify`) and Cognito's own behavior are not checked. "A token was accepted" means the library's verifier accepted it.
- **CloudFront passes the request as the event shape shows**: the `Host` header is the distribution's own host, the path is not percent-decoded, and this function runs on every viewer request. A cache behavior that skips the function is outside the check.
- **One browser at a time, no races.** Two requests of one browser interleaving, and the 15-minute authenticator cache expiring mid-flight, are not covered.
- **Not covered:** the Cognito user pool settings, the dashboard's own `?token=` check on the instance, cookie attributes set by the library (`Secure`, `HttpOnly`, `SameSite`), logging of secrets, and the build script `build.sh`.
- The unit tests `tests/webui-auth-edge.test.js` (run by `tests/test-webui-auth-edge.sh`) stay the place for named scenarios. This check does not replace them.

## Keeping this current

After a change to the covered files that did not rerun the check, rerun both commands, read the diff against this file, and move the sync commit. If the pstack plugin is installed, `/pstack:maintain-formal-verification-skill` does that walk for you.
