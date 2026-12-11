/** @type {import('tailwindcss').Config} */
export default {
    content: ['./index.html', './src/**/*.{js,ts,jsx,tsx}'],
    theme: {
        extend: {
            colors: {
                harmoni: {
                    shell: 'var(--harmoni-canvas)',
                    surface: 'var(--harmoni-surface)',
                    inset: 'var(--harmoni-field)',
                    border: 'var(--harmoni-boundary)',
                    divider: 'var(--harmoni-divider)',
                    ivory: 'var(--harmoni-text)',
                    muted: 'var(--harmoni-secondary)',
                    primary: 'var(--harmoni-primary)',
                    'on-primary': 'var(--harmoni-on-primary)',
                    masthead: 'var(--harmoni-masthead)',
                    'on-masthead': 'var(--harmoni-on-masthead)',
                    gold: 'var(--harmoni-gold-text)',
                    accent: 'var(--harmoni-gold)',
                    focus: 'var(--harmoni-focus)',
                    live: 'var(--harmoni-live)',
                    caution: 'var(--harmoni-caution)',
                    fault: 'var(--harmoni-fault)',
                },
            },
            fontFamily: { sans: ['DM Sans', 'system-ui', 'sans-serif'] },
        },
    },
    plugins: [],
}
