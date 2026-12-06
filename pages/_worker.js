// Cloudflare Pages worker for the Curio repository.
//
// All routing is internal rewriting — no HTTP redirects for index
// pages. The only redirect is /install.sh → GitHub.
//
// Routing:
//   /                      → curio-alpha/index.html (rewrite)
//   /alpha                 → curio-alpha/index.html (rewrite)
//   /install.sh            → redirect to GitHub
//   /curio/<arch>/...      → R2 proxy
//   /curio-alpha/<arch>/...→ R2 proxy
//   everything else        → static assets

const R2_PUBLIC_URL = 'https://pub-16e17398c78d4116b7b9c32824128bc9.r2.dev';
const INSTALL_SCRIPT_URL = 'https://github.com/ancientcatz/curio-repository/raw/refs/heads/alpha/scripts/install.sh';

const REPO_NAMES = ['curio', 'curio-alpha'];
const ARCHES = ['x86_64', 'aarch64', 'arm', 'i686', 'any'];

function serveAsset(env, request, path) {
  // Rewrite the request to fetch the static asset at `path`.
  // This is an internal rewrite — the client URL does not change.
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

    // /install.sh → redirect to GitHub (external redirect is OK).
    if (path === '/install.sh') {
      return Response.redirect(INSTALL_SCRIPT_URL, 302);
    }

    // / → serve the curio-alpha index page (that's what we have now).
    if (path === '/' || path === '') {
      return serveAsset(env, request, '/curio-alpha/index.html');
    }

    // /alpha → serve the curio-alpha index page.
    if (path === '/alpha') {
      return serveAsset(env, request, '/curio-alpha/index.html');
    }

    // Check if the path is a repo file: /<repo>/<arch>/...
    // Only these paths go to R2. Static assets like /curio/index.html
    // do NOT match because they lack the arch segment.
    for (const repo of REPO_NAMES) {
      for (const arch of ARCHES) {
        const prefix = '/' + repo + '/' + arch + '/';
        if (path.startsWith(prefix) || path === '/' + repo + '/' + arch) {
          // Proxy to R2.
          let r2Path = path;
          if (path === '/' + repo + '/' + arch) {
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
    }

    // Everything else → static assets.
    return env.ASSETS.fetch(request);
  },
};
