import { useEffect, useId, useRef, useState } from 'react';
import { toDataURL } from 'qrcode';
import { ACTION, formatSingaporeTime } from '../serviceDesk';
import { inviteLink, type Handoff } from '../verifierAccess';

interface VerifierHandoffProps {
    handoff: Handoff;
    origin: string;
    serviceLabel: string;
    now: number;
    pending: boolean;
    notice: string;
    onCopy: (field: 'code' | 'link') => void;
    onClose: () => void;
}

function timeRemaining(seconds: number) {
    const minutes = Math.ceil(Math.max(0, seconds) / 60);
    if (minutes < 60) return `${minutes} min`;
    const hours = Math.floor(minutes / 60);
    const remainder = minutes % 60;
    return `${hours} ${hours === 1 ? 'hour' : 'hours'}${remainder ? ` ${remainder} min` : ''}`;
}

export default function VerifierHandoff({ handoff, origin, serviceLabel, now, pending, notice, onCopy, onClose }: VerifierHandoffProps) {
    const heading = useId();
    const dialog = useRef<HTMLDialogElement>(null);
    const close = useRef<HTMLButtonElement>(null);
    const [qr, setQr] = useState<{ link: string; src: string }>();
    const link = inviteLink(origin, handoff.verification_code);

    useEffect(() => {
        const element = dialog.current;
        if (!element) return;
        if (typeof element.showModal === 'function') element.showModal();
        else element.setAttribute('open', '');
        close.current?.focus();
        return () => { if (typeof element.close === 'function') element.close(); };
    }, []);

    useEffect(() => {
        let active = true;
        void toDataURL(link, { width: 184, margin: 4, errorCorrectionLevel: 'M' }).then(src => {
            if (active) setQr({ link, src });
        }).catch(() => { if (active) setQr({ link, src: '' }); });
        return () => { active = false; };
    }, [link]);

    return <dialog ref={dialog} aria-labelledby={heading}
        className="m-auto max-h-[90dvh] w-11/12 max-w-lg overflow-y-auto rounded-xl border border-harmoni-border bg-harmoni-surface p-5 text-harmoni-ivory shadow-xl backdrop:bg-harmoni-masthead/60"
        onCancel={event => { event.preventDefault(); onClose(); }}>
        <div className="flex items-start justify-between gap-3">
            <h2 id={heading} className="min-w-0 break-words text-xl font-bold">Invitation for {handoff.name}</h2>
            <button ref={close} type="button" className={ACTION} onClick={onClose}>Close</button>
        </div>
        <p className="mt-1 break-words text-sm text-harmoni-muted">{serviceLabel}</p>
        <p className="mt-3 text-sm">Accept invitation by <strong>{formatSingaporeTime(handoff.expires_at)}</strong> <span className="text-harmoni-muted">· {timeRemaining(handoff.expires_at - now)} left</span></p>
        <div className="mt-4 grid gap-3 rounded-lg border border-harmoni-border bg-harmoni-inset p-3">
            {qr?.link === link && (qr.src
                ? <img src={qr.src} alt="QR code for this private verifier invitation" width="184" height="184" className="max-w-full rounded-lg" />
                : <p className="text-sm text-harmoni-muted">QR unavailable. Share the link or code below.</p>)}
            <div>
                <p className="text-xs font-semibold text-harmoni-muted">Private link</p>
                <a className="select-all break-all text-sm underline" href={link} target="_blank" rel="noreferrer">{link}</a>
            </div>
            <div>
                <p className="text-xs font-semibold text-harmoni-muted">Manual code</p>
                <code className="select-all break-all text-lg font-bold">{handoff.verification_code}</code>
            </div>
            <div className="flex flex-wrap gap-2">
                <button type="button" disabled={pending} className={ACTION} onClick={() => onCopy('link')}>Copy private link</button>
                <button type="button" disabled={pending} className={ACTION} onClick={() => onCopy('code')}>Copy code</button>
            </div>
            {notice && <p role="status" className="text-sm">{notice}</p>}
        </div>
    </dialog>;
}
