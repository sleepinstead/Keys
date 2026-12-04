import fs from 'node:fs';
import path from 'node:path';
import { defineConfig } from 'vite';
import type { Plugin } from 'vite';
import react from '@vitejs/plugin-react';

const apiOrigin = `http://127.0.0.1:${process.env.KEYS_PORT ?? 5174}`;

/** Forward backend failures to the browser as document-level HTTP errors in development. */
function checkBackendOnNavigation(): Plugin {
  return {
    name: 'keys:check-backend-on-navigation',
    configureServer(server) {
      server.middlewares.use(async (req, res, next) => {
        const pathname = req.url?.split('?')[0];
        if (req.method !== 'GET' || pathname !== '/' || !req.headers.accept?.includes('text/html')) return next();
        try {
          const status = await fetch(`${apiOrigin}/api/status`, {
            headers: { 'x-keys-request': '1' },
            signal: AbortSignal.timeout(2000),
          });
          await status.body?.cancel();
          if (status.ok) return next();
        } catch {
          // The frontend can be reachable while the local API server is stopped.
        }
        res.writeHead(502, { 'Cache-Control': 'no-store', 'Content-Length': '0' }).end();
      });
    },
  };
}

/** public/design holds source artwork (large PNGs, the .icns): kept in the repo, left out of the app. */
function dropDesignFiles(): Plugin {
  let outDir = 'dist';
  return {
    name: 'keys:drop-design-files',
    apply: 'build',
    configResolved(config) {
      outDir = path.resolve(config.root, config.build.outDir);
    },
    closeBundle() {
      fs.rmSync(path.join(outDir, 'design'), { recursive: true, force: true });
    },
  };
}

export default defineConfig({
  plugins: [react(), checkBackendOnNavigation(), dropDesignFiles()],
  server: {
    host: 'localhost',
    port: 5173,
    strictPort: true,
    // The API server only accepts its own origin, so dev requests are passed on as if from it.
    proxy: { '/api': { target: apiOrigin, configure: (proxy) => proxy.on('proxyReq', (req) => req.getHeader('origin') === 'http://localhost:5173' && req.setHeader('origin', apiOrigin)) } },
  },
  build: { outDir: 'dist', sourcemap: false, chunkSizeWarningLimit: 900 },
});
