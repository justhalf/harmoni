export interface CaptionToken {
    text: string;
    is_final?: boolean;
    translation_status?: 'original' | 'translation' | 'none';
    start_ms?: number | null;
    end_ms?: number | null;
}

export interface CaptionSpan {
    id: string;
    orig: string;
    en: string;
    start_ms?: number;
    end_ms?: number;
    sessionStartedAt?: number;
    isLineBreak?: boolean;
    isSystemMessage?: boolean;
    changed?: Array<'id' | 'en'>;
}

export function readCaptionBatch(
    tokens: CaptionToken[],
    openSpan: CaptionSpan | null,
    sessionStartedAt: number | undefined,
    createId: () => string,
) {
    const spans: CaptionSpan[] = [];
    let span = openSpan ? { ...openSpan } : null;
    let changed = false;
    let draftOrig = '';
    let draftEn = '';

    for (const token of tokens) {
        if (token.text === '<end>' || token.text === '<fin>') {
            if (token.is_final && span) {
                if (changed) spans.push(span);
                spans.push({ id: createId(), orig: '', en: '', isLineBreak: true, sessionStartedAt });
                span = null;
                changed = false;
            }
            continue;
        }

        const isOriginal = token.translation_status !== 'translation';
        const isEnglish = token.translation_status === 'translation' || token.translation_status === 'none';

        if (!token.is_final) {
            if (isOriginal) draftOrig += token.text;
            if (isEnglish) draftEn += token.text;
            continue;
        }

        if (!token.text) continue;
        span ??= { id: createId(), orig: '', en: '', sessionStartedAt };
        changed = true;
        if (isOriginal) span.orig += token.text;
        if (isEnglish) span.en += token.text;

        // Translated tokens have no timestamps. Keep the source timing across
        // messages so both exports align to the same spoken utterance.
        if (isOriginal && typeof token.start_ms === 'number') {
            span.start_ms = Math.min(span.start_ms ?? token.start_ms, token.start_ms);
        }
        if (isOriginal && typeof token.end_ms === 'number') {
            span.end_ms = Math.max(span.end_ms ?? token.end_ms, token.end_ms);
        }
    }

    if (span && changed) spans.push(span);
    return { spans, openSpan: span, draftOrig, draftEn };
}

export function selectSrtSpans(spans: CaptionSpan[], sessionStartedAt?: number) {
    const exportSession = sessionStartedAt ?? spans.reduce<number | undefined>(
        (latest, span) => span.sessionStartedAt ?? latest,
        undefined,
    );
    return exportSession === undefined
        ? spans
        : spans.filter(span => span.sessionStartedAt === exportSession);
}

function formatSrtTimestamp(ms: number) {
    const parts = [
        Math.floor(ms / 3600000),
        Math.floor(ms / 60000) % 60,
        Math.floor(ms / 1000) % 60,
    ];
    return `${parts.map(part => String(part).padStart(2, '0')).join(':')},${String(ms % 1000).padStart(3, '0')}`;
}

export function generateSrt(spans: CaptionSpan[], language: 'en' | 'orig') {
    const cues: string[] = [];
    let fallbackStart = 0;

    for (const span of spans) {
        const text = span[language].trim();
        if (span.isLineBreak || span.isSystemMessage || !text || text === '<end>') continue;

        const startMs = Math.max(0, Math.round(span.start_ms ?? fallbackStart));
        const endMs = Math.max(startMs + 1, Math.round(span.end_ms ?? (startMs + Math.max(1000, text.length * 50))));
        cues.push(`${cues.length + 1}\n${formatSrtTimestamp(startMs)} --> ${formatSrtTimestamp(endMs)}\n${text}\n\n`);
        fallbackStart = endMs + 500;
    }

    return cues.join('');
}
