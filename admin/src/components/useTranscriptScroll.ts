import { useCallback, useEffect, useLayoutEffect, useRef, useState } from 'react';
import type { KeyboardEvent, TouchEvent, UIEvent, WheelEvent } from 'react';

interface Anchor {
    id: string;
    offset: number;
}

const motionThreshold = 1;

function firstVisibleRow(pane: HTMLElement): Anchor | null {
    const paneTop = pane.getBoundingClientRect().top;
    for (const row of pane.children) {
        const id = (row as HTMLElement).dataset.captionRow;
        if (!id) continue;
        const bounds = row.getBoundingClientRect();
        if (bounds.bottom > paneTop) return { id, offset: bounds.top - paneTop };
    }
    return null;
}

function transcriptRow(pane: HTMLElement, id: string) {
    return Array.from(pane.children).find(row => (row as HTMLElement).dataset.captionRow === id);
}

function bottom(pane: HTMLElement) {
    return Math.max(0, pane.scrollHeight - pane.clientHeight);
}

export default function useTranscriptScroll(service: string | number | undefined, visible: boolean) {
    const scroller = useRef<HTMLDivElement>(null);
    const detail = useRef<HTMLParagraphElement>(null);
    const previousService = useRef(service);
    const requestedDetail = useRef(false);
    const [following, setFollowing] = useState(true);
    const autoFollow = useRef(true);
    const position = useRef(0);
    const anchor = useRef<Anchor | null>(null);
    const previousTouch = useRef<number | null>(null);

    const follow = useCallback((active: boolean) => {
        if (autoFollow.current === active) return;
        autoFollow.current = active;
        setFollowing(active);
    }, []);

    const pause = () => {
        if (!autoFollow.current) return;
        const pane = scroller.current;
        if (pane) anchor.current = firstVisibleRow(pane);
        follow(false);
    };

    const move = useCallback((pane: HTMLElement, top: number) => {
        if (Math.abs(top - pane.scrollTop) > motionThreshold) pane.scrollTop = top;
        position.current = pane.scrollTop;
    }, []);

    const adjust = useCallback(() => {
        const pane = scroller.current;
        if (!visible || !pane) return;
        const edge = bottom(pane);
        const serviceChanged = previousService.current !== service;
        if (serviceChanged) {
            previousService.current = service;
            anchor.current = null;
            follow(true);
        } else if (pane.scrollTop < Math.min(position.current, edge) - motionThreshold) {
            // Native scrolling can update scrollTop before the browser dispatches onScroll.
            position.current = pane.scrollTop;
            anchor.current = firstVisibleRow(pane);
            follow(false);
        }

        if (requestedDetail.current && detail.current) {
            requestedDetail.current = false;
            const bounds = detail.current.getBoundingClientRect();
            const paneBounds = pane.getBoundingClientRect();
            const top = paneBounds.top + pane.clientTop;
            const end = top + pane.clientHeight;
            let delta = 0;
            if (bounds.top < top || bounds.height > pane.clientHeight) delta = bounds.top - top - 8;
            else if (bounds.bottom > end - 8) delta = bounds.bottom - end + 8;
            move(pane, pane.scrollTop + delta);
            // A short browser window can also clip the pane itself. Move the page only for an explicit open.
            const detailBounds = detail.current.getBoundingClientRect();
            const viewport = window.visualViewport;
            const viewportTop = viewport?.offsetTop ?? 0;
            const viewportHeight = viewport?.height ?? window.innerHeight;
            const overflow = detailBounds.bottom - viewportTop - viewportHeight + 8;
            if (overflow > 0 && detailBounds.height <= viewportHeight) {
                window.scrollBy({ top: overflow, behavior: 'instant' });
            }
            anchor.current = firstVisibleRow(pane);
            return;
        }

        if (autoFollow.current) {
            move(pane, edge);
        } else if (anchor.current) {
            const row = transcriptRow(pane, anchor.current.id);
            if (row) {
                const offset = row.getBoundingClientRect().top - pane.getBoundingClientRect().top;
                move(pane, pane.scrollTop + offset - anchor.current.offset);
            } else {
                anchor.current = firstVisibleRow(pane);
            }
        }
    }, [follow, move, service, visible]);

    // Every snapshot can change the height of a row before the reading position.
    useLayoutEffect(adjust);
    useEffect(() => {
        const pane = scroller.current;
        if (!pane || !visible || typeof ResizeObserver === 'undefined') return;
        const observer = new ResizeObserver(adjust);
        observer.observe(pane);
        return () => observer.disconnect();
    }, [adjust, visible]);

    const jumpToLive = () => {
        requestedDetail.current = false;
        anchor.current = null;
        follow(true);
        const pane = scroller.current;
        if (!pane) return;
        pane.focus({ preventScroll: true });
        move(pane, bottom(pane));
    };

    return {
        scroller,
        detail,
        following,
        jumpToLive,
        reveal: () => {
            pause();
            requestedDetail.current = true;
        },
        onScroll: (event: UIEvent<HTMLDivElement>) => {
            const pane = event.currentTarget;
            const delta = pane.scrollTop - position.current;
            // Keep the live baseline until small scroll events add up. Once
            // paused, even a single pixel changes the reader's anchor.
            if (!delta || (autoFollow.current && Math.abs(delta) <= motionThreshold)) return;
            position.current = pane.scrollTop;
            anchor.current = firstVisibleRow(pane);
            // A wider pane can wrap fewer lines and clamp scrollTop to a
            // smaller bottom edge without the reader scrolling away.
            if (delta < 0 && pane.scrollTop < bottom(pane) - motionThreshold) follow(false);
        },
        onWheel: (event: WheelEvent<HTMLDivElement>) => {
            if (event.deltaY < 0 && bottom(event.currentTarget) > 0) pause();
        },
        onTouchStart: (event: TouchEvent<HTMLDivElement>) => { previousTouch.current = event.touches[0]?.clientY ?? null; },
        onTouchMove: (event: TouchEvent<HTMLDivElement>) => {
            const y = event.touches[0]?.clientY;
            if (y === undefined) return;
            if (previousTouch.current !== null && y - previousTouch.current > 3 && bottom(event.currentTarget) > 0) pause();
            previousTouch.current = y;
        },
        onKeyDown: (event: KeyboardEvent<HTMLDivElement>) => {
            if (bottom(event.currentTarget) > 0 && (['ArrowUp', 'PageUp', 'Home'].includes(event.key) || (event.key === ' ' && event.shiftKey))) pause();
        },
    };
}
