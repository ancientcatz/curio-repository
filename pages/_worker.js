// Cloudflare Pages worker for the Curio repository.
//
// Routing:
//   /                                → curio-alpha/index.html (rewrite)
//   /alpha                           → curio-alpha/index.html (rewrite)
//   /install.sh                      → redirect to GitHub
//   /keyserver/pks/lookup            → HKP keyserver lookup
//   /curio/...                       → R2 proxy (repo files)
//   /curio-alpha/...                 → R2 proxy (repo files)
//
// HKP keyserver protocol (RFC 2440):
//   GET /keyserver/pks/lookup?op=get&search=<keyid_or_fingerprint>
//     → Returns ASCII-armored public key from R2 keys/<fingerprint>.asc
//   GET /keyserver/pks/lookup?op=index&search=<query>
//     → Returns key index info from R2 keys/index.json

// R2 public URL. MUST be set via the R2_PUBLIC_URL environment variable
// in Cloudflare Pages settings. No hardcoded fallback — if missing, the
// worker returns an error.
const INSTALL_SCRIPT_URL = 'https://github.com/ancientcatz/curio-repository/raw/refs/heads/alpha/scripts/install.sh';

const REPO_NAMES = ['curio', 'curio-alpha'];

function serveAsset(env, request, path) {
  const url = new URL(request.url);
  return env.ASSETS.fetch(new Request(url.origin + path, {
    method: request.method,
    headers: request.headers,
  }));
}

// --- HKP keyserver implementation ----------------------------------

// Normalize a search term: strip 0x prefix, strip spaces, uppercase.
function normalizeSearch(search) {
  if (!search) return '';
  let s = search.trim().toUpperCase();
  if (s.startsWith('0X')) s = s.slice(2);
  return s.replace(/\s/g, '');
}

// Fetch the key index from R2.
async function fetchKeyIndex(r2PublicUrl) {
  const resp = await fetch(r2PublicUrl + '/keys/index.json');
  if (!resp.ok) return { keys: [] };
  try {
    return await resp.json();
  } catch {
    return { keys: [] };
  }
}

// Search the index for a key matching the search term.
// Matches on: fingerprint, keyid, subkey fingerprint, subkey keyid, uid email.
function searchKeys(index, search) {
  const normalized = normalizeSearch(search);
  if (!normalized) return [];
  return index.keys.filter(key => {
    // Match primary key fingerprint or keyid.
    if (key.fingerprint === normalized) return true;
    if (key.keyid === normalized) return true;
    if (key.fingerprint && key.fingerprint.endsWith(normalized)) return true;
    // Match subkey fingerprints or keyids.
    if (key.subkeys) {
      for (const sub of key.subkeys) {
        if (sub.fingerprint === normalized) return true;
        if (sub.keyid === normalized) return true;
        if (sub.fingerprint && sub.fingerprint.endsWith(normalized)) return true;
      }
    }
    // Match on email (case-insensitive).
    const lowerSearch = search.toLowerCase();
    if (key.uids) {
      for (const uid of key.uids) {
        if (uid.email && uid.email.toLowerCase() === lowerSearch) return true;
        if (uid.name && uid.name.toLowerCase().includes(lowerSearch)) return true;
      }
    }
    return false;
  });
}

// Handle HKP lookup request.
async function handleHkpLookup(url, r2PublicUrl) {
  const op = url.searchParams.get('op') || 'get';
  const search = url.searchParams.get('search') || '';

  if (!search) {
    return new Response('Missing search parameter', { status: 400 });
  }

  const index = await fetchKeyIndex(r2PublicUrl);
  const matches = searchKeys(index, search);

  if (matches.length === 0) {
    return new Response('No keys found', { status: 404 });
  }

  if (op === 'get') {
    // Fetch the ASCII-armored key from R2.
    const key = matches[0];
    const keyUrl = r2PublicUrl + '/keys/' + key.fingerprint + '.asc';
    const keyResp = await fetch(keyUrl);
    if (!keyResp.ok) {
      return new Response('Key not found in storage', { status: 404 });
    }
    const keyData = await keyResp.text();
    // GPG's dirmngr expects text/plain content type and no CORS headers.
    // application/pgp-keys is technically correct but not recognized
    // by all GPG versions.
    return new Response(keyData, {
      status: 200,
      headers: {
        'Content-Type': 'text/plain',
      },
    });
  }

  if (op === 'index' || op === 'vindex') {
    // Return key index information in HKP format.
    const verbose = op === 'vindex';
    let output = '';
    for (const key of matches) {
      const uidStr = key.uids && key.uids.length > 0
        ? key.uids.map(u => u.email ? `${u.name} <${u.email}>` : u.name).join(',')
        : '';
      if (verbose) {
        output += `pub:${key.keyid}:${key.algorithm || 'ed25519'}:${key.keylength || 256}:${key.created || ''}:${key.expires || ''}:${key.fingerprint}\n`;
        if (key.subkeys) {
          for (const sub of key.subkeys) {
            output += `sub:${sub.keyid}:${sub.algorithm || 'ed25519'}:${sub.keylength || 256}:${sub.created || ''}:${sub.expires || ''}:${sub.fingerprint}\n`;
          }
        }
        if (key.uids) {
          for (const uid of key.uids) {
            const uidFull = uid.email ? `${uid.name} <${uid.email}>` : uid.name;
            output += `uid:${uidFull}:${key.created || ''}:${key.expires || ''}\n`;
          }
        }
      } else {
        output += `pub:${key.keyid}:${key.created || ''}:${key.fingerprint} ${uidStr}\n`;
      }
    }
    return new Response(output, {
      status: 200,
      headers: {
        'Content-Type': 'text/plain',
        'Access-Control-Allow-Origin': '*',
      },
    });
  }

  return new Response('Unsupported operation: ' + op, { status: 400 });
}

// --- Main worker ---------------------------------------------------

export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    const path = url.pathname;
    const R2_PUBLIC_URL = env.R2_PUBLIC_URL;
    if (!R2_PUBLIC_URL) {
      return new Response('R2_PUBLIC_URL environment variable not set', { status: 500 });
    }

    // HKP keyserver: /keyserver/pks/lookup
    if (path === '/keyserver/pks/lookup' || path === '/pks/lookup') {
      return handleHkpLookup(url, R2_PUBLIC_URL);
    }

    // /install.sh → redirect to GitHub.
    if (path === '/install.sh') {
      return Response.redirect(INSTALL_SCRIPT_URL, 302);
    }

    // / → serve the curio-alpha index page.
    if (path === '/' || path === '') {
      return serveAsset(env, request, '/curio-alpha/index.html');
    }

    // /alpha → serve the curio-alpha index page.
    if (path === '/alpha') {
      return serveAsset(env, request, '/curio-alpha/index.html');
    }

    // For paths under a known repo name, try static assets first
    // (for index.html), then proxy to R2 for everything else.
    for (const repo of REPO_NAMES) {
      const prefix = '/' + repo + '/';
      if (path.startsWith(prefix) || path === '/' + repo) {
        const assetResp = await env.ASSETS.fetch(request);
        if (assetResp.status !== 404) {
          return assetResp;
        }
        let r2Path = path;
        if (path === '/' + repo) {
          r2Path = path + '/';
        }
        const r2Url = R2_PUBLIC_URL + r2Path;
        const r2Req = new Request(r2Url, {
          method: request.method,
          headers: request.headers,
        });
        r2Req.headers.delete('host');
        return fetch(r2Req);
      }
    }

    // Everything else → static assets.
    return env.ASSETS.fetch(request);
  },
};
