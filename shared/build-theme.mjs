import { readFileSync, writeFileSync } from 'node:fs';

const manifest = JSON.parse(readFileSync(new URL('./theme.json', import.meta.url)));
const cssFile = new URL('./theme.css', import.meta.url);
const palette = (mode, indent) => Object.entries(manifest[mode])
    .map(([name, color]) => `${indent}--harmoni-${name}: ${color};`)
    .join('\n');
const css = `/* Generated from theme.json by build-theme.mjs. */
:root {
    color-scheme: light;
${palette('day', '    ')}
}

:root[data-harmoni-theme="night"] {
    color-scheme: dark;
${palette('night', '    ')}
}

@media (prefers-color-scheme: dark) {
    :root:not([data-harmoni-theme="day"]):not([data-harmoni-theme="night"]) {
        color-scheme: dark;
${palette('night', '        ')}
    }
}

@media (forced-colors: active) {
    :root {
        --harmoni-focus: Highlight;
    }
}
`;

if (process.argv.includes('--check')) {
    const checkedInCss = readFileSync(cssFile, 'utf8').replaceAll('\r\n', '\n');
    if (checkedInCss !== css) throw new Error('Regenerate shared/theme.css with node shared/build-theme.mjs.');
} else {
    writeFileSync(cssFile, css);
}
