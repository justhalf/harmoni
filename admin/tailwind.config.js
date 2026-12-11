/** @type {import('tailwindcss').Config} */
export default {
    content: [
        "./index.html",
        "./src/**/*.{js,ts,jsx,tsx}",
    ],
    theme: {
        extend: {
            colors: {
                harmoni: {
                    shell: '#111c29',
                    surface: '#172536',
                    inset: '#101b27',
                    border: '#344556',
                    ivory: '#f6f0df',
                    muted: '#a8b5c3',
                    gold: '#e4bb71',
                    live: '#83d9bd',
                },
            },
        },
    },
    plugins: [],
}
