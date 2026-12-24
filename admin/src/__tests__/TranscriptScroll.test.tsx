import { fireEvent, render, screen, within } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import LiveTranscription from '../components/LiveTranscription';
import type { Passage } from '../components/LiveTranscription';

const captions = (count: number): Passage[] => Array.from({ length: count }, (_, index) => ({
    passage_id: `passage-${index + 1}`,
    id: `Baris ${index + 1}.`,
    en: `Line ${index + 1}.`,
    revision: 1,
}));

function geometry(pane: HTMLElement) {
    let top = 0;
    let viewport = 160;
    // Read each fixture row once per measurement, including any expanded detail.
    const rowHeight = (element: Element) => {
        const text = element.textContent ?? '';
        return (text.includes('Long correction') ? 140 : 80) + (text.includes('Original Indonesian') ? 96 : 0);
    };
    const height = () => Array.from(pane.children).reduce((sum, row) => sum + rowHeight(row), 0);
    const offset = (element: Element) => {
        let y = -pane.scrollTop;
        for (const row of pane.children) {
            if (row === element) break;
            y += rowHeight(row);
        }
        return y;
    };
    Object.defineProperties(pane, {
        clientHeight: { get: () => viewport },
        scrollHeight: { get: height },
        scrollTop: {
            get: () => top,
            set: (value: number) => { top = Math.max(0, Math.min(value, height() - pane.clientHeight)); },
        },
    });
    const nativeBounds = HTMLElement.prototype.getBoundingClientRect;
    vi.spyOn(HTMLElement.prototype, 'getBoundingClientRect').mockImplementation(function (this: HTMLElement) {
        if (this === pane) return new DOMRect(0, 0, 320, viewport);
        if (this.dataset.captionRow) return new DOMRect(0, offset(this), 320, rowHeight(this));
        if (this.id.endsWith('-original') && this.closest('[data-caption-row]')) {
            return new DOMRect(0, offset(this.closest('[data-caption-row]')!) + 80, 320, 88);
        }
        return nativeBounds.call(this);
    });
    return (height: number) => {
        viewport = height;
        pane.scrollTop = pane.scrollTop;
        fireEvent.scroll(pane);
    };
}

afterEach(() => vi.restoreAllMocks());

describe('caption preview scroll', () => {
    it('shows a pressed, centered size without checkmarks and closes Options from the keyboard', () => {
        localStorage.removeItem('adminFontSize');
        render(<LiveTranscription />);
        const options = screen.getByRole('button', { name: 'Options' });
        fireEvent.click(options);
        const sizes = screen.getByRole('group', { name: 'Text size' });
        expect(sizes).not.toHaveTextContent('✓');
        const regular = within(sizes).getByRole('button', { name: /regular/i });
        expect(regular).toHaveAttribute('aria-pressed', 'true');
        const large = within(sizes).getByRole('button', { name: /large/i });
        fireEvent.click(large);
        expect(large).toHaveAttribute('aria-pressed', 'true');
        expect(regular).toHaveAttribute('aria-pressed', 'false');
        expect(localStorage.getItem('adminFontSize')).toBe('large');
        fireEvent.keyDown(large, { key: 'Escape' });
        expect(options).toHaveFocus();
        expect(options).toHaveAttribute('aria-expanded', 'false');
        localStorage.removeItem('adminFontSize');
    });

    it('picks up rehearsal text size changes when the live preview returns', () => {
        const { rerender } = render(<LiveTranscription />);
        const options = screen.getByRole('button', { name: 'Options' });
        fireEvent.click(options);
        rerender(<LiveTranscription visible={false} />);
        localStorage.setItem('adminFontSize', 'small');
        rerender(<LiveTranscription />);
        expect(options).toHaveAttribute('aria-expanded', 'false');
        fireEvent.click(options);
        expect(screen.getByRole('button', { name: /small/i })).toHaveAttribute('aria-pressed', 'true');
        localStorage.removeItem('adminFontSize');
    });

    it('continues following when a resize moves the bottom edge upwards', () => {
        const snapshot = (count: number) => <LiveTranscription snapshot={{ serviceId: 'KU1', passages: captions(count) }} />;
        const { rerender } = render(snapshot(12));
        const pane = screen.getByRole('region', { name: 'Bilingual transcript' });
        const resize = geometry(pane);
        rerender(snapshot(13));
        resize(360);
        rerender(snapshot(14));
        expect(pane.scrollTop).toBe(pane.scrollHeight - pane.clientHeight);
        expect(screen.queryByText('Jump to live', { selector: 'button' })).toBeNull();
    });

    it.each([60, 2, 1, 0.5])('preserves a 60 px scroll in %s px steps through new captions and corrections', step => {
        const snapshot = (passages: Passage[]) => <LiveTranscription snapshot={{ serviceId: 'KU1', passages }} />;
        const { rerender } = render(snapshot(captions(12)));
        const pane = screen.getByRole('region', { name: 'Bilingual transcript' });
        geometry(pane);
        rerender(snapshot(captions(13)));
        const edge = pane.scrollTop;
        for (let distance = 0; distance < 60; distance += step) {
            pane.scrollTop -= step;
            fireEvent.scroll(pane);
        }
        rerender(snapshot(captions(14)));
        expect(pane.scrollTop).toBe(edge - 60);

        // Another 1 px gesture while paused must update the anchor too.
        pane.scrollTop -= 1;
        fireEvent.scroll(pane);
        const corrected = captions(15);
        corrected[0] = { ...corrected[0], en: 'Long correction before the reading location.', revision: 2 };
        rerender(snapshot(corrected));
        expect(pane.scrollTop).toBe(edge - 61 + 60);
        fireEvent.click(screen.getByText('Jump to live', { selector: 'button' }));
        expect(pane.scrollTop).toBe(pane.scrollHeight - pane.clientHeight);
    });

    it('holds the first visible row through streaming, polling and height changes until Jump to live', () => {
        const snapshot = (passages: Passage[], serviceId = 'KU1') => <LiveTranscription snapshot={{ serviceId, passages }} />;
        const { rerender } = render(snapshot(captions(12)));
        const pane = screen.getByRole('region', { name: 'Bilingual transcript' });
        geometry(pane);
        rerender(snapshot(captions(13)));
        expect(pane.scrollTop).toBe(13 * 80 - 160);

        // A poll can render after the browser moved the scrollbar but before its scroll event.
        pane.scrollTop = 320;
        rerender(snapshot(captions(14)));
        expect(pane.scrollTop).toBe(320);
        const earlier = within(pane).getByText('Line 5.', { selector: 'button' });
        const before = earlier.closest('[data-caption-row]')!.getBoundingClientRect().top;

        const corrected = captions(15);
        corrected[0] = { ...corrected[0], en: 'Long correction before the reading location.', revision: 2 };
        rerender(snapshot(corrected));
        expect(pane.scrollTop).toBe(380);
        expect(earlier.closest('[data-caption-row]')!.getBoundingClientRect().top).toBe(before);

        fireEvent.click(screen.getByText('Jump to live', { selector: 'button' }));
        expect(pane.scrollTop).toBe(pane.scrollHeight - pane.clientHeight);
        expect(pane).toHaveFocus();
        expect(screen.queryByText('Jump to live', { selector: 'button' })).not.toBeInTheDocument();

        rerender(snapshot(captions(3), 'KU2'));
        expect(pane.scrollTop).toBe(80);
    });

    it('reveals the original below the last line without scrolling for an unrelated poll', () => {
        const snapshot = (passages: Passage[]) => <LiveTranscription snapshot={{ serviceId: 'KU1', passages }} />;
        const { rerender } = render(snapshot(captions(12)));
        const pane = screen.getByRole('region', { name: 'Bilingual transcript' });
        geometry(pane);
        rerender(snapshot(captions(13)));
        const last = within(pane).getByText('Line 13.', { selector: 'button' });

        fireEvent.click(last);

        expect(last).toHaveAttribute('aria-expanded', 'true');
        const detail = document.getElementById(last.getAttribute('aria-controls') ?? '');
        expect(detail).toHaveTextContent('Original IndonesianBaris 13.');
        expect(detail?.getBoundingClientRect().top).toBeGreaterThanOrEqual(0);
        expect(detail?.getBoundingClientRect().bottom).toBeLessThanOrEqual(pane.clientHeight);

        const readingTop = pane.scrollTop;
        rerender(snapshot(captions(14)));
        expect(pane.scrollTop).toBe(readingTop);
        expect(last).toHaveAttribute('aria-expanded', 'true');
        fireEvent.keyDown(last, { key: 'Escape' });
        expect(last).toHaveAttribute('aria-expanded', 'false');
    });
});
