// Cloudflare Pages worker for the Curio repository.
//
// Routing:
//   /               → curio repository index page (static HTML)
//   /alpha          → curio-alpha repository index page (static HTML)
//   /install.sh     → redirect to GitHub raw install script
//   /curio/...      → proxy to R2 (curio repository files)
//   /curio-alpha/...→ proxy to R2 (curio-alpha repository files)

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
      return env.ASSETS.fetch(new Request(url.origin + '/curio/index.html', request));
    }

    // /alpha → serve the curio-alpha index page.
    if (path === '/alpha') {
      return env.ASSETS.fetch(new Request(url.origin + '/curio-alpha/index.html', request));
    }

    // Check if the path starts with a known repo name.
    for (const repo of REPO_NAMES) {
      const prefix = '/' + repo + '/';
      if (path === '/' + repo || path.startsWith(prefix)) {
        let r2Path = path;
        if (path === '/' + repo) {
          r2Path = path + '/';
        }
        const r2Url = R2_PUBLIC_URL + r2Path;
        const r2Req = new Request(r2Url, request);
        r2Req.headers.delete('host');
        const r2Resp = await fetch(r2Req);
        if (r2Resp.status === 404 && !path.endsWith('/')) {
          return Response.redirect(url.origin + path + '/', 301);
        }
        return r2Resp;
      }
    }

    return env.ASSETS.fetch(request);
  },
};
