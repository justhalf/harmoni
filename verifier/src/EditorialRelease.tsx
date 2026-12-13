import { useEffect, useRef, useState } from 'react';
import { actionId, mutation, servicePath, type EditorialDraft, type EditorialState, type ReleaseReceipt, type Service } from './api';
import { card, primary, quiet, secondary } from './ui';

export default function EditorialRelease({ service, editorial, enabled, onReleased }: {
    service: Service;
    editorial: EditorialState;
    enabled: boolean;
    onReleased: () => void;
}) {
    const [preview, setPreview] = useState<EditorialDraft | null>(null);
    const [confirm, setConfirm] = useState(false);
    const [resend, setResend] = useState(false);
    const [busy, setBusy] = useState(false);
    const [receipt, setReceipt] = useState<ReleaseReceipt | null>(null);
    const [error, setError] = useState('');
    const [pdfUrl, setPdfUrl] = useState<string>();
    const [pdfError, setPdfError] = useState(false);
    const [pdfAttempt, setPdfAttempt] = useState(0);
    const retry = useRef<{ draftId: string; revision: number; resend: boolean; id: string } | undefined>(undefined);
    const dialog = useRef<HTMLDialogElement>(null);
    const openButton = useRef<HTMLButtonElement>(null);
    const { draft } = editorial;

    useEffect(() => {
        if (preview) dialog.current?.showModal();
    }, [preview]);

    useEffect(() => {
        if (!preview) return;
        const controller = new AbortController();
        let objectUrl: string | undefined;
        setPdfUrl(undefined);
        setPdfError(false);
        async function loadPdf(draft: EditorialDraft) {
            const url = `${servicePath(service.service_id)}/editorial/drafts/${encodeURIComponent(draft.draft_id)}/pdf?revision=${draft.revision}`;
            try {
                const response = await fetch(url, { credentials: 'same-origin', cache: 'no-store', signal: controller.signal });
                if (!response.ok || !response.headers.get('Content-Type')?.includes('application/pdf')) throw new Error('PDF unavailable');
                const blob = await response.blob();
                if (controller.signal.aborted) return;
                objectUrl = URL.createObjectURL(blob);
                setPdfUrl(objectUrl);
            } catch {
                if (!controller.signal.aborted) setPdfError(true);
            }
        }
        void loadPdf(preview);
        return () => {
            controller.abort();
            if (objectUrl) URL.revokeObjectURL(objectUrl);
        };
    }, [preview, service.service_id, pdfAttempt]);

    function close() {
        if (busy) return;
        dialog.current?.close();
        setPreview(null);
        setConfirm(false);
        setError('');
        setPdfUrl(undefined);
        setPdfError(false);
        openButton.current?.focus();
    }

    async function publish() {
        if (!preview || !pdfUrl || busy || !enabled || (draft && preview.revision !== draft.revision)) return;
        const operation = retry.current;
        const id = operation?.draftId === preview.draft_id && operation.revision === preview.revision && operation.resend === resend
            ? operation.id : actionId();
        retry.current = { draftId: preview.draft_id, revision: preview.revision, resend, id };
        setBusy(true);
        setError('');
        try {
            const result = await mutation<ReleaseReceipt>(`${servicePath(service.service_id)}/editorial/drafts/${encodeURIComponent(preview.draft_id)}/publish`, {
                base_revision: preview.revision, action_id: id, confirm: true, resend,
            });
            setReceipt(result);
            retry.current = undefined;
            dialog.current?.close();
            setPreview(null);
            setConfirm(false);
            onReleased();
        } catch {
            setError('Release could not be confirmed. Review the current draft before publishing again.');
        } finally {
            setBusy(false);
            openButton.current?.focus();
        }
    }

    const delivery = editorial.delivery ?? receipt?.delivery;

    return <section className={`${card} grid gap-2 p-3`} aria-label="Reader edition">
        {draft && <button ref={openButton} type="button" className={`${primary} justify-self-start`} disabled={!enabled}
            onClick={() => { setPreview(draft); setResend(false); }}>
            Preview reader edition
        </button>}
        {(receipt || editorial.current_edition_id) && <div className="grid gap-1" role="status">
            <strong>{service.name} edition published</strong>
            {receipt?.number && <span className="text-sm">Edition {receipt.number}</span>}
            {delivery && <p className="text-sm">Subscriber delivery · {delivery.queued} queued, {delivery.sent} sent, {delivery.failed} failed, {delivery.uncertain} awaiting confirmation</p>}
        </div>}
        {enabled && !draft && !receipt && !editorial.current_edition_id && <p className="text-sm">Open a private draft to preview the reader edition.</p>}
        {preview && <dialog ref={dialog} aria-labelledby="edition-preview-title" onCancel={(event) => { event.preventDefault(); close(); }}
            className="max-h-[85dvh] w-[min(92vw,56rem)] max-w-none rounded-lg border border-[var(--harmoni-boundary)] bg-[var(--harmoni-surface)] p-0 text-[var(--harmoni-text)] backdrop:bg-black/50">
            <div className="grid gap-4 p-4">
                <div className="flex flex-wrap items-center justify-between gap-2">
                    <div className="min-w-0">
                        <p className="text-sm">{service.day} · Singapore</p>
                        <h2 id="edition-preview-title" className="text-lg font-semibold">{service.name} · {confirm ? 'Confirm edition publication' : 'Reader edition'}</h2>
                        <p className="text-sm">Draft revision {preview.revision}</p>
                    </div>
                    <button type="button" className={quiet} disabled={busy} onClick={close}>Close</button>
                </div>
                {confirm ? <>
                    <p>Release the reviewed transcript to eligible readers of {service.name}.</p>
                    {!editorial.current_edition_id ? <p>Subscribers for {service.name} will receive one PDF containing the complete Indonesian and English sections.</p>
                        : <label className="flex items-center gap-2"><input type="checkbox" checked={resend} onChange={(event) => setResend(event.target.checked)} /> Send the revised PDF to this service’s subscribers</label>}
                    {error && <p role="alert" className="text-sm text-[var(--harmoni-fault)]">{error}</p>}
                    <div className="flex flex-wrap gap-2">
                        <button type="button" className={primary} disabled={busy || !enabled || !pdfUrl || (draft !== null && draft.revision !== preview.revision)} onClick={() => void publish()}>{busy ? 'Publishing…' : 'Publish edition'}</button>
                        <button type="button" className={secondary} disabled={busy} onClick={() => setConfirm(false)}>Back to preview</button>
                    </div>
                </> : <>
                    <div className="grid gap-4 md:grid-cols-2">
                        <section lang="id" className="grid content-start gap-2">
                            <h3 className="font-semibold">Bahasa Indonesia</h3>
                            {preview.passages.map((passage) => <p key={passage.passage_id} className="whitespace-pre-wrap break-words">{passage.id}</p>)}
                        </section>
                        <section lang="en" className="grid content-start gap-2">
                            <h3 className="font-semibold">English translation</h3>
                            {preview.passages.map((passage) => <p key={passage.passage_id} className="whitespace-pre-wrap break-words">{passage.en}</p>)}
                        </section>
                    </div>
                    <div className="flex flex-wrap gap-2">
                        {pdfUrl ? <a className={secondary} target="_blank" rel="noopener noreferrer" href={pdfUrl}>Open bilingual PDF</a>
                            : pdfError ? <button type="button" className={secondary} onClick={() => setPdfAttempt((attempt) => attempt + 1)}>Retry PDF preview</button>
                            : <p role="status" className="self-center text-sm">Preparing bilingual PDF…</p>}
                        <button type="button" className={primary} disabled={!enabled || !pdfUrl || (draft !== null && draft.revision !== preview.revision)} onClick={() => setConfirm(true)}>Review release</button>
                    </div>
                    {pdfError && <p role="alert" className="text-sm text-[var(--harmoni-fault)]">The PDF could not be loaded for this revision.</p>}
                    {draft && draft.revision !== preview.revision && <p role="alert" className="text-sm text-[var(--harmoni-fault)]">The draft changed. Close this preview and reopen the current draft.</p>}
                </>}
            </div>
        </dialog>}
    </section>;
}
