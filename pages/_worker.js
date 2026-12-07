// Cloudflare Pages worker for the Curio repository.
//
// Routing:
//   /                      → curio-alpha/index.html (rewrite)
//   /alpha                 → curio-alpha/index.html (rewrite)
//   /install.sh            → redirect to GitHub
//   /curio/...             → R2 proxy (repo files)
//   /curio-alpha/...       → R2 proxy (repo files)
//
// For repo paths: static assets (index.html) are served first,
// everything else goes to R2.

const R2_PUBLIC_URL = 'https://pub-16e17398c78d4116b7b9c32824128bc9.r2.dev';
const INSTALL_SCRIPT_URL = 'https://github.com/ancientcatz/curio-repository/raw/refs/heads/alpha/scripts/install.sh';

const REPO_NAMES = ['curio', 'curio-alpha'];

function serveAsset(env, request, path) {
  const url = new URL(request.url);
  return env.ASSETS.fetch(new Request(url.origin + path, {
    method: request.method,
    headers: request.headers,
  }));
}

export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    const path = url.pathname;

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
        // Try static assets first (serves index.html if it exists).
        const assetResp = await env.ASSETS.fetch(request);
        if (assetResp.status !== 404) {
          return assetResp;
        }
        // Not a static asset — proxy to R2.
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
