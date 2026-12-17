import { defineConfig, loadEnv } from 'vite';
import react from '@vitejs/plugin-react';
import tailwindcss from '@tailwindcss/vite';

export default defineConfig(({ mode }) => {
  const env = loadEnv(mode, '.', '');
  const base = normalizeBasePath(env.VITE_BASE_PATH);
  const harnessApi = (env.VITE_HARNESS_API_URL || '').trim() || 'http://127.0.0.1:8080';

  return {
    plugins: [react(), tailwindcss()],
    base,
    ...(mode === 'development'
      ? {
          server: {
            host: '127.0.0.1',
            port: 5173,
            proxy: {
              '/healthz': harnessApi,
              '/v1': harnessApi,
            },
          },
        }
      : {}),
  };
});

function normalizeBasePath(value: string | undefined): string {
  const trimmed = value?.trim() || '/';
  if (trimmed === '/') return '/';
  const withLeadingSlash = trimmed.charAt(0) === '/' ? trimmed : `/${trimmed}`;
  return withLeadingSlash.charAt(withLeadingSlash.length - 1) === '/'
    ? withLeadingSlash
    : `${withLeadingSlash}/`;
}
