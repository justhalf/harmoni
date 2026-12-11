import { focusRing, Icon } from './HarmoniUi';

export type FontSize = 'small' | 'regular' | 'large';

interface DisplaySettingsProps {
    fontSize: FontSize;
    onFontSizeChange: (value: FontSize) => void;
    isDarkMode: boolean;
    onThemeChange: (value: boolean) => void;
    speechAvailable: boolean;
    ttsVolume: number;
    onVolumeChange: (value: number) => void;
    voices: SpeechSynthesisVoice[];
    selectedVoiceURI: string;
    onVoiceChange: (value: string) => void;
    onClose: () => void;
}

const sizeOptions = [
    { value: 'small', label: 'Smaller' },
    { value: 'regular', label: 'Regular' },
    { value: 'large', label: 'Larger' },
] as const;

const optionStyle = `min-h-10 rounded-lg px-2 py-1 text-sm font-semibold aria-pressed:bg-paper-raised aria-pressed:text-ink aria-pressed:shadow-sm dark:aria-pressed:bg-surface-raised dark:aria-pressed:text-ivory ${focusRing}`;
const sizeStyle = `flex min-h-10 items-center justify-center gap-1 rounded-lg px-1 py-1 text-sm aria-pressed:bg-[var(--harmoni-primary)] aria-pressed:font-bold aria-pressed:text-[var(--harmoni-on-primary)] ${focusRing}`;

export default function DisplaySettings({ fontSize, onFontSizeChange, isDarkMode, onThemeChange, speechAvailable, ttsVolume, onVolumeChange, voices, selectedVoiceURI, onVoiceChange, onClose }: DisplaySettingsProps) {
    return (
        <section id="caption-settings" aria-labelledby="caption-settings-title" className="absolute bottom-full right-0 z-20 mb-2 max-h-[min(65dvh,30rem)] w-[min(100%,22rem)] overflow-y-auto rounded-2xl border border-line-light bg-paper-raised p-4 shadow-xl shadow-navy/15 dark:border-line dark:bg-surface dark:shadow-black/30 sm:p-5">
            <div className="mb-3 flex items-center justify-between gap-2">
                <h2 id="caption-settings-title" className="font-semibold">Display settings</h2>
                <button type="button" aria-label="Close display settings" onClick={onClose} className={`grid size-10 shrink-0 place-items-center rounded-lg text-muted-light hover:bg-paper dark:text-muted dark:hover:bg-surface-raised ${focusRing}`}>
                    <Icon name="close" className="size-4" />
                </button>
            </div>
            <fieldset className="mb-4">
                <legend className="mb-2 text-xs font-semibold text-muted-light dark:text-muted">Caption size</legend>
                <div className="grid grid-cols-3 gap-1 rounded-xl bg-paper p-1 dark:bg-navy">
                    {sizeOptions.map(({ value, label }) => (
                        <button key={value} type="button" className={sizeStyle} aria-pressed={fontSize === value} onClick={() => onFontSizeChange(value)}>
                            <span aria-hidden="true" className={fontSize === value ? undefined : 'invisible'}>✓</span>{label}
                        </button>
                    ))}
                </div>
            </fieldset>
            <fieldset>
                <legend className="mb-2 text-xs font-semibold text-muted-light dark:text-muted">Theme</legend>
                <div className="grid grid-cols-2 gap-1 rounded-xl bg-paper p-1 dark:bg-navy">
                    <button type="button" className={optionStyle} aria-pressed={isDarkMode} onClick={() => onThemeChange(true)}>Night</button>
                    <button type="button" className={optionStyle} aria-pressed={!isDarkMode} onClick={() => onThemeChange(false)}>Day</button>
                </div>
            </fieldset>
            {speechAvailable && (
                <div className="mt-4 space-y-3 border-t border-line-light pt-4 dark:border-line">
                    <p className="text-xs leading-relaxed text-muted-light dark:text-muted">Listen reads live English captions aloud and skips older lines if it falls behind. Use headphones during the service.</p>
                    <label className="block text-xs font-semibold text-muted-light dark:text-muted">
                        Voice volume <span className="float-right tabular-nums">{Math.round(ttsVolume * 100)}%</span>
                        <input type="range" min="0" max="1" step="0.1" value={ttsVolume} onChange={(event) => onVolumeChange(Number(event.target.value))} className={`mt-2 block min-h-6 w-full accent-gold ${focusRing}`} />
                    </label>
                    {voices.length > 0 && (
                        <label className="block text-xs font-semibold text-muted-light dark:text-muted">
                            English voice
                            <select value={selectedVoiceURI} onChange={(event) => onVoiceChange(event.target.value)} className={`mt-2 block min-h-10 w-full rounded-lg border border-line-light bg-paper p-2 text-sm text-ink dark:border-line dark:bg-navy dark:text-ivory ${focusRing}`}>
                                <option value="">Device default</option>
                                {voices.map((voice) => <option key={voice.voiceURI} value={voice.voiceURI}>{voice.name}</option>)}
                            </select>
                        </label>
                    )}
                </div>
            )}
        </section>
    );
}
