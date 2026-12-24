import { createRequire } from 'node:module';
import { resolve } from 'node:path';

// Each site installs its own tools, including when built independently.
const require = createRequire(resolve('package.json'));

export default [{
    files: ['src/**/*.{ts,tsx}'],
    languageOptions: { parser: require('@typescript-eslint/parser') },
    plugins: { 'react-hooks': require('eslint-plugin-react-hooks') },
    rules: {
        'no-dupe-else-if': 'error',
        'no-duplicate-case': 'error',
        'no-fallthrough': 'error',
        'no-unreachable': 'error',
        'react-hooks/rules-of-hooks': 'error',
    },
}];
