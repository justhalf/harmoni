import { useCallback, useEffectEvent, useLayoutEffect, useRef, useState, type UIEvent } from 'react';

type Anchor = { passage: string; offset: number };

function firstVisible(pane: HTMLElement): Anchor | undefined {
    const rows = pane.querySelectorAll<HTMLElement>('[data-passage]');
    const top = pane.getBoundingClientRect().top;
    let first = 0, last = rows.length;
    while (first < last) {
        const mid = Math.floor((first + last) / 2);
        if (rows[mid].getBoundingClientRect().bottom <= top) first = mid + 1;
        else last = mid;
    }
    const row = rows[first];
    if (row?.dataset.passage) return { passage: row.dataset.passage, offset: row.getBoundingClientRect().top - top };
}

function bottom(pane: HTMLElement) {
    return Math.max(0, pane.scrollHeight - pane.clientHeight);
}

export function usePassageScroll(latestOrder: number, hasEnded: boolean, inQueue: boolean) {
    const list = useRef<HTMLDivElement>(null);
    const anchor = useRef<Anchor | undefined>(undefined);
    const position = useRef(0);
    const [pausedAt, setPausedAt] = useState<number>();

    const attachList = useCallback((node: HTMLDivElement | null) => {
        list.current = node;
        if (node) {
            node.scrollTop = position.current;
            position.current = node.scrollTop;
        }
    }, []);

    function pause() {
        const node = list.current;
        if (node) {
            position.current = node.scrollTop;
            anchor.current = firstVisible(node);
        }
        setPausedAt((previous) => previous ?? latestOrder);
    }

    function resume() {
        anchor.current = undefined;
        position.current = 0;
        setPausedAt(undefined);
    }

    function follow(event: UIEvent<HTMLDivElement>) {
        const node = event.currentTarget;
        // Keep the last auto-follow position across tiny events. A programmatic
        // scroll or a clamp after resizing should never count as manual motion.
        if (hasEnded || pausedAt !== undefined) {
            if (node.scrollTop !== position.current) {
                position.current = node.scrollTop;
                anchor.current = firstVisible(node);
                // A verifier can start reading earlier rows during an accidental
                // stop. Preserve that position if this same service resumes.
                if (hasEnded && pausedAt === undefined && node.scrollTop < bottom(node) - 1) setPausedAt(latestOrder);
            }
        } else if (node.scrollTop < Math.min(position.current, bottom(node)) - 1) {
            pause();
        }
    }

    const adjust = useEffectEvent(() => {
        const node = list.current;
        if (!node || inQueue) return;
        const edge = bottom(node);
        const target = anchor.current;
        if (node.scrollTop < Math.min(position.current, edge) - 1) {
            // The native scroll position can change before onScroll fires.
            pause();
            return;
        }
        if (!hasEnded && pausedAt === undefined) {
            node.scrollTop = edge;
            anchor.current = undefined;
        } else if (target) {
            const row = Array.from(node.children).find(child => child.getAttribute('data-passage') === target.passage);
            if (row) {
                const offset = row.getBoundingClientRect().top - node.getBoundingClientRect().top;
                if (Math.abs(offset - target.offset) > 0.5) node.scrollTop += offset - target.offset;
            } else anchor.current = firstVisible(node);
        }
        position.current = node.scrollTop;
    });

    // Corrections, longer interim captions and editor layout can all move rows.
    useLayoutEffect(() => { adjust(); });
    useLayoutEffect(() => {
        const node = list.current;
        if (!node || typeof ResizeObserver === 'undefined') return;
        const observer = new ResizeObserver(() => adjust());
        observer.observe(node);
        return () => observer.disconnect();
    }, [inQueue]);

    return { attachList, follow, pausedAt, pause, resume };
}
