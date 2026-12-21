import { useEffect, useState } from 'react';
import brand from '../../shared/brand/assets/harmoni-lockup-night.svg';
import { refreshCurrentTab, watchWebUpdate } from '../../shared/web-update';
import { appearances, type Appearance } from './appearance';
import { field } from './ui';

export function UpdateNotice({ unsaved = false, busy = false }: { unsaved?: boolean; busy?: boolean }) {
    const [updated, setUpdated] = useState(false);
    useEffect(() => watchWebUpdate('verifier', setUpdated), []);
    if (!updated) return null;
    return <div className="mx-auto flex max-w-6xl items-center gap-3 border-t border-current/20 px-3 text-xs sm:text-sm">
        <span role="status">{unsaved ? 'Verifier updated. Save your edits before refreshing.' : 'Verifier updated.'}</span>
        <button type="button" className="min-h-11 shrink-0 font-semibold underline underline-offset-4 disabled:opacity-60"
            disabled={busy} onClick={() => refreshCurrentTab(unsaved)}>Refresh now</button>
        <button type="button" className="min-h-11 shrink-0 font-semibold underline underline-offset-4" onClick={() => setUpdated(false)}>Dismiss</button>
    </div>;
}

export function AppearanceSelect({ value, onChange }: { value: Appearance; onChange: (value: Appearance) => void }) {
    return <label className="flex flex-wrap items-center gap-2 text-sm font-semibold">
        Appearance
        <select className={`${field} w-auto capitalize`} value={value} onChange={(event) => onChange(event.target.value as Appearance)}>
            {appearances.map((appearance) => <option key={appearance} value={appearance}>{appearance}</option>)}
        </select>
    </label>;
}

export function Brand() {
    return <img src={brand} alt="Harmoni" width="107" height="24" className="h-6 w-auto max-w-[107px] shrink-0" />;
}
