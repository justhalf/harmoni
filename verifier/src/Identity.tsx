import brand from '../../shared/brand/assets/harmoni-lockup-night.svg';
import { appearances, type Appearance } from './appearance';
import { field } from './ui';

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
