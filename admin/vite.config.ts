import { defineConfig } from 'vitest/config'
import { readFileSync } from 'node:fs'
import { transformWithEsbuild } from 'vite'
import { fileURLToPath, URL } from 'node:url';
import react from '@vitejs/plugin-react'

export default defineConfig({
    plugins: [react() as any, {
        name: 'admin-tab-bootstrap',
        async transformIndexHtml(html) {
            const source = readFileSync(new URL('./src/adminTab.ts', import.meta.url), 'utf8');
            const { code } = await transformWithEsbuild(source + '\nstartAdminTab();', 'adminTab.ts', {
                format: 'iife', target: 'es2020', minify: true,
            });
            return html.replace('<!-- admin-tab -->', () => '<script>' + code + '</script>');
        },
    }],
    server: { fs: { allow: [fileURLToPath(new URL('..', import.meta.url))] } },
    test: {
        globals: true,
        environment: 'jsdom',
        setupFiles: './src/test-setup.ts',
    },
})
