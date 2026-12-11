import { describe, it, expect } from 'vitest';
import { generateSrt, readCaptionBatch, selectSrtSpans } from '../components/captionStream';
import type { CaptionSpan, CaptionToken } from '../components/captionStream';

describe('SRT generation', () => {
    it('formats full timestamps and exports either language', () => {
        const spans: CaptionSpan[] = [
            { id: '1', orig: 'Halo', en: 'Hello', start_ms: 3723456, end_ms: 3724567 },
        ];

        expect(generateSrt(spans, 'en')).toBe('1\n01:02:03,456 --> 01:02:04,567\nHello\n\n');
        expect(generateSrt(spans, 'orig')).toContain('01:02:03,456 --> 01:02:04,567\nHalo');
    });

    it('uses fallback times only for cues without timestamps', () => {
        const spans: CaptionSpan[] = [
            { id: '1', orig: 'Halo', en: 'Hello' },
            { id: '2', orig: 'Dunia', en: 'World' },
        ];

        const srt = generateSrt(spans, 'en');
        expect(srt).toContain('00:00:00,000 --> 00:00:01,000');
        expect(srt).toContain('00:00:01,500 --> 00:00:02,500');
    });

    it('skips paragraph breaks, archive labels and empty captions', () => {
        const spans: CaptionSpan[] = [
            { id: '1', orig: 'Halo', en: 'Hello', start_ms: 0, end_ms: 1000 },
            { id: 'br', orig: '', en: '', isLineBreak: true },
            { id: 'archive', en: 'Loaded earlier captions', orig: '', isSystemMessage: true },
            { id: 'empty', orig: 'Baik', en: ' ' },
            { id: '2', orig: 'Ya', en: 'Yes', start_ms: 2000, end_ms: 3000 },
        ];

        expect(generateSrt(spans, 'en')).toBe(
            '1\n00:00:00,000 --> 00:00:01,000\nHello\n\n2\n00:00:02,000 --> 00:00:03,000\nYes\n\n',
        );
    });

    it('selects one service timeline while retaining support for legacy saved captions', () => {
        const legacy: CaptionSpan = { id: 'old', orig: 'Lama', en: 'Old' };
        const first: CaptionSpan = { id: 'first', sessionStartedAt: 1, orig: 'Pertama', en: 'First' };
        const second: CaptionSpan = { id: 'second', sessionStartedAt: 2, orig: 'Kedua', en: 'Second' };
        const spans = [legacy, first, second];

        expect(selectSrtSpans([legacy])).toEqual([legacy]);
        expect(selectSrtSpans(spans, 1)).toEqual([first]);
        expect(selectSrtSpans(spans, 2)).toEqual([second]);
        expect(selectSrtSpans(spans)).toEqual([second]);
        expect(selectSrtSpans(spans, 3)).toEqual([]);
    });
});

describe('live caption batches', () => {
    const source: CaptionToken = {
        text: 'Saudara-saudari yang dikasihi Tuhan.',
        is_final: true,
        translation_status: 'original',
        start_ms: 9500,
        end_ms: 11700,
    };

    it('shows final Indonesian immediately and pairs its timing with later English packets', () => {
        let number = 0;
        const createId = () => String(++number);
        const indonesia = readCaptionBatch([source], null, 1, createId);
        expect(indonesia.spans[0]).toMatchObject({ orig: source.text, en: '', sessionStartedAt: 1 });

        const english = readCaptionBatch(
            [{ text: 'Dear brothers and sisters', is_final: true, translation_status: 'translation' }],
            indonesia.openSpan,
            1,
            createId,
        );
        const finish = readCaptionBatch(
            [
                { text: ' in Christ.', is_final: true, translation_status: 'translation' },
                { text: '<end>', is_final: true },
            ],
            english.openSpan,
            1,
            createId,
        );

        expect(finish.spans[0].id).toBe(indonesia.spans[0].id);
        expect(finish.spans[0].orig).toBe(source.text);
        expect(finish.spans[1].isLineBreak).toBe(true);
        expect(finish.openSpan).toBeNull();
        expect(generateSrt(finish.spans, 'en')).toContain(
            '00:00:09,500 --> 00:00:11,700\nDear brothers and sisters in Christ.',
        );
    });

    it('keeps repeated source text in distinct ended utterances and updates drafts separately', () => {
        let number = 0;
        const createId = () => String(++number);
        const amen: CaptionToken[] = [
            { text: 'Amin.', is_final: true, translation_status: 'original' },
            { text: 'Amen.', is_final: true, translation_status: 'translation' },
            { text: '<end>', is_final: true },
        ];
        const batch = readCaptionBatch(
            [
                ...amen,
                ...amen.slice(0, -1),
                { text: '<fin>', is_final: true },
                { text: 'Next', translation_status: 'translation' },
            ],
            null,
            1,
            createId,
        );

        expect(batch.spans.filter(span => span.orig === 'Amin.')).toHaveLength(2);
        expect(batch.draftEn).toBe('Next');
        expect(batch.openSpan).toBeNull();
    });
});
