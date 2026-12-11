/** @type {import('tailwindcss').Config} */
export default {
    content: [
        './index.html',
        './src/**/*.{js,ts,jsx,tsx}',
    ],
    darkMode: 'class',
    theme: {
        extend: {
            colors: {
                navy: '#111c29',
                surface: '#172536',
                'surface-raised': '#1d2e41',
                line: '#324153',
                ivory: '#f6f0df',
                muted: '#a8b5c3',
                gold: '#e4bb71',
                'gold-ink': '#76501f',
                live: '#83d9bd',
                'live-ink': '#226454',
                paper: '#f4f1ea',
                'paper-raised': '#fffcf6',
                ink: '#19283b',
                'muted-light': '#546174',
                'line-light': '#ded7c9',
            },
            fontFamily: {
                display: ['Georgia', 'Cambria', 'serif'],
            },
        },
    },
    plugins: [],
}
