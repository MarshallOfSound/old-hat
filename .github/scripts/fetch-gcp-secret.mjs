// Reads one secret from Google Secret Manager using this job's GitHub OIDC identity, and writes it
// to a file only this user can read. No stored credentials: the job's identity token is exchanged
// for a short-lived access token. Tokens stay inside this process; none is placed on a command line.
//
// Usage: node fetch-gcp-secret.mjs <output-file>
// Environment: WORKLOAD_IDENTITY_PROVIDER, SECRET (a secret version resource name), plus the
// ACTIONS_ID_TOKEN_REQUEST_* variables GitHub sets when the job has "id-token: write".
import { writeFileSync } from 'node:fs';

const [output] = process.argv.slice(2);
const { WORKLOAD_IDENTITY_PROVIDER: provider, SECRET: secret,
  ACTIONS_ID_TOKEN_REQUEST_URL: requestUrl, ACTIONS_ID_TOKEN_REQUEST_TOKEN: requestToken } = process.env;
if (!output || !provider || !secret || !requestUrl || !requestToken) {
  console.error('usage: WORKLOAD_IDENTITY_PROVIDER=… SECRET=… node fetch-gcp-secret.mjs <output-file> (needs id-token: write)');
  process.exit(2);
}

async function call(what, url, options = {}) {
  const response = await fetch(url, { ...options, signal: AbortSignal.timeout(30_000) });
  if (!response.ok) throw new Error(`${what} failed (HTTP ${response.status})`);
  return response.json();
}

const audience = `//iam.googleapis.com/${provider}`;
const idUrl = new URL(requestUrl);
idUrl.searchParams.set('audience', audience);
const id = await call('Requesting the GitHub OIDC token', idUrl, { headers: { Authorization: `Bearer ${requestToken}` } });

const exchanged = await call('Exchanging the OIDC token with Google', 'https://sts.googleapis.com/v1/token', {
  method: 'POST',
  headers: { 'Content-Type': 'application/json' },
  body: JSON.stringify({
    audience,
    grantType: 'urn:ietf:params:oauth:grant-type:token-exchange',
    requestedTokenType: 'urn:ietf:params:oauth:token-type:access_token',
    scope: 'https://www.googleapis.com/auth/cloud-platform',
    subjectTokenType: 'urn:ietf:params:oauth:token-type:jwt',
    subjectToken: id.value,
  }),
});

const version = await call('Reading the secret', `https://secretmanager.googleapis.com/v1/${secret}:access`, {
  headers: { Authorization: `Bearer ${exchanged.access_token}` },
});
writeFileSync(output, Buffer.from(version.payload.data, 'base64'), { mode: 0o600 });
