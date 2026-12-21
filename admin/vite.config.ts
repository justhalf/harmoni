import { defineConfig } from 'vitest/config'
import { fileURLToPath, URL } from 'node:url';
import react from '@vitejs/plugin-react'

export default defineConfig({
    plugins: [react() as any],
    server: { fs: { allow: [fileURLToPath(new URL('..', import.meta.url))] } },
    test: {
        globals: true,
        environment: 'jsdom',
        setupFiles: './src/test-setup.ts',
    },
})
