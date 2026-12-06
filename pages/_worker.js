// Cloudflare Pages worker for the Curio repository.
//
// Routing:
//   /               → curio repository index page (static HTML)
//   /alpha          → curio-alpha repository index page (static HTML)
//   /install.sh     → redirect to GitHub raw install script
//   /curio/...      → static asset first, then R2 proxy
//   /curio-alpha/...→ static asset first, then R2 proxy

const R2_PUBLIC_URL = 'https://pub-16e17398c78d4116b7b9c32824128bc9.r2.dev';
const INSTALL_SCRIPT_URL = 'https://github.com/cestrenium/curio/raw/refs/heads/alpha/scripts/install.sh';

const REPO_NAMES = ['curio', 'curio-alpha'];

export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    const path = url.pathname;

    // /install.sh → redirect to GitHub.
    if (path === '/install.sh') {
      return Response.redirect(INSTALL_SCRIPT_URL, 302);
    }

    // / → serve the curio (stable) index page.
    if (path === '/' || path === '') {
      return env.ASSETS.fetch(new Request(url.origin + '/curio/index.html', {
        method: request.method,
        headers: request.headers,
      }));
    }

    // /alpha → serve the curio-alpha index page.
    if (path === '/alpha' || path === '/alpha/') {
      return env.ASSETS.fetch(new Request(url.origin + '/curio-alpha/index.html', {
        method: request.method,
        headers: request.headers,
      }));
    }

    // For paths under a known repo name, try static assets first.
    // If the asset doesn't exist (404), proxy to R2.
    for (const repo of REPO_NAMES) {
      const prefix = '/' + repo + '/';
      if (path.startsWith(prefix)) {
        // Try static assets first (index.html, _worker.js, etc.).
        const assetResp = await env.ASSETS.fetch(request);
        if (assetResp.status !== 404) {
          return assetResp;
        }
        // Asset not found — proxy to R2.
        const r2Url = R2_PUBLIC_URL + path;
        const r2Req = new Request(r2Url, {
          method: request.method,
          headers: request.headers,
        });
        r2Req.headers.delete('host');
        return fetch(r2Req);
      }
    }

    // Fall through to static assets for everything else.
    return env.ASSETS.fetch(request);
  },
};
