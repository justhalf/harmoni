import { useEffect, useState } from 'react';

export type Appearance = 'system' | 'day' | 'night';
export const appearances: Appearance[] = ['system', 'day', 'night'];

export function useAppearance() {
    const [appearance, setAppearance] = useState<Appearance>(() => {
        try {
            const saved = localStorage.getItem('harmoni-appearance');
            if (saved === 'day' || saved === 'night') return saved;
        } catch { /* Storage may be disabled. */ }
        return 'system';
    });

    useEffect(() => {
        document.documentElement.dataset.harmoniTheme = appearance;
        try {
            localStorage.setItem('harmoni-appearance', appearance);
        } catch { /* The choice still applies for the current visit. */ }
    }, [appearance]);

    return { appearance, setAppearance };
}
