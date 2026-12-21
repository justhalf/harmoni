import { useEffect, useId, useRef, type ReactNode } from 'react';
import { ACTION, PRIMARY } from '../serviceDesk';

interface ConfirmationProps {
    title: string;
    children: ReactNode;
    cancelLabel?: string;
    confirmLabel: string;
    onCancel: () => void;
    onConfirm: () => void;
}

export default function Confirmation({ title, children, cancelLabel = 'Cancel', confirmLabel, onCancel, onConfirm }: ConfirmationProps) {
    const heading = useId();
    const description = useId();
    const dialog = useRef<HTMLDialogElement>(null);
    const cancel = useRef<HTMLButtonElement>(null);
    useEffect(() => {
        const origin = document.activeElement;
        const target = dialog.current;
        if (!target) return;
        if (typeof target.showModal === 'function') target.showModal();
        else target.setAttribute('open', '');
        cancel.current?.focus();
        return () => {
            if (typeof target.close === 'function') target.close();
            if (origin instanceof HTMLElement && origin.isConnected) origin.focus();
        };
    }, []);
    return <dialog ref={dialog} aria-labelledby={heading} aria-describedby={description}
        className="m-auto w-11/12 max-w-lg rounded-xl border border-harmoni-border bg-harmoni-surface p-5 text-harmoni-ivory shadow-xl backdrop:bg-harmoni-masthead/60"
        onCancel={event => { event.preventDefault(); onCancel(); }}>
        <h2 id={heading} className="break-words text-xl font-bold">{title}</h2>
        <div id={description} className="mt-2 text-sm text-harmoni-muted">{children}</div>
        <div className="mt-5 flex flex-wrap justify-end gap-2">
            <button ref={cancel} type="button" className={ACTION} onClick={onCancel}>{cancelLabel}</button>
            <button type="button" className={`${PRIMARY} max-w-full [overflow-wrap:anywhere]`} onClick={onConfirm}>{confirmLabel}</button>
        </div>
    </dialog>;
}
