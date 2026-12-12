import type { ReactNode } from 'react';
import { formatPosition, languageLabels, reportedLanguages, singaporeTime, type Passage, type ReviewCase, type Suggestion } from './api';
import { card, secondary } from './ui';
import { BilingualText } from './PassageEditor';

export default function ReviewQueue({ reports, suggestions, passages, message, checkingSuggestions, suggestionError, openFlagCount, onRetry, reportId, suggestionId, editor, onReport, onSuggestion }: {
    reports: ReviewCase[];
    suggestions: Suggestion[];
    passages: Passage[];
    message: string;
    checkingSuggestions: boolean;
    suggestionError: boolean;
    openFlagCount?: number;
    onRetry?: () => void;
    reportId?: string;
    suggestionId?: string;
    editor?: ReactNode;
    onReport: (report: ReviewCase, trigger: HTMLButtonElement) => void;
    onSuggestion: (suggestion: Suggestion, trigger: HTMLButtonElement) => void;
}) {
    const cases = reports.filter((report) => report.state === 'open' || report.case_id === reportId);
    const pending = suggestions.filter((suggestion) => suggestion.state === 'open' || suggestion.state === 'pending');

    return <section aria-label="Private review queue" className="grid gap-2">
        {(message || suggestionError) && <div className="flex flex-wrap items-center gap-2 px-3">
            <p role="status" className="text-sm text-[var(--harmoni-caution)]">
                {message} {message && openFlagCount !== undefined && 'Showing the last known flags.'}
                {suggestionError && ' Suggestions could not be refreshed.'}
            </p>
            {onRetry && <button className={secondary} type="button" onClick={onRetry}>Try again</button>}
        </div>}
        {!message && openFlagCount === undefined && <p className="px-3" role="status">Checking flags…</p>}
        {!message && !suggestionError && openFlagCount !== undefined && <p role="status" className="px-3 text-sm">
            {checkingSuggestions ? 'Checking suggestions…' : pending.length === 0 && cases.length === 0 ? 'No open review items.'
                : `${openFlagCount} open flag${openFlagCount === 1 ? '' : 's'} · ${pending.length} suggestion${pending.length === 1 ? '' : 's'}`}
        </p>}
        {cases.map((report) => {
            const passage = passages.find((item) => item.passage_id === report.passage_id) ?? report.current;
            const count = report.counts && Object.values(report.counts).reduce((sum, amount) => sum + amount, 0);
            const reported = reportedLanguages(report);
            const isOpen = report.case_id === reportId;
            return <article key={report.case_id} className={`${card} grid gap-2 p-3`}>
                <h3 className="flex flex-wrap justify-between gap-1 font-semibold">
                    {report.source === 'audience' ? 'Audience flag' : 'Verifier flag'}
                    <span className="text-sm text-[var(--harmoni-gold-text)]">{reported.length
                        ? reported.map(language => languageLabels[language]).join(' and ') : 'Whole passage'}</span>
                </h3>
                <p className="text-sm">{passage && `${formatPosition(passage.start_ms)} · `}Revision {report.observed_revision}
                    {count != null && ` · ${count} reporting browser${count === 1 ? '' : 's'}`}
                    {report.state === 'resolved' && ' · Resolved'}
                    {report.state === 'dismissed' && ' · Dismissed'}</p>
                {report.created_at > 0 && <p className="text-sm text-[var(--harmoni-secondary)]">{singaporeTime(report.created_at)}</p>}
                {passage && <BilingualText text={passage} />}
                <button type="button" className={`${secondary} justify-self-start`} disabled={!passage}
                    aria-expanded={isOpen} aria-controls={isOpen ? 'verifier-passage-editor' : undefined}
                    onClick={(event) => onReport(report, event.currentTarget)}>{isOpen ? 'Close flag' : 'Open flag'}</button>
                {isOpen && editor}
            </article>;
        })}
        {pending.map((suggestion) => {
            const passage = passages.find((item) => item.passage_id === suggestion.passage_id);
            const isOpen = suggestion.suggestion_id === suggestionId;
            return <article key={suggestion.suggestion_id} className={`${card} grid gap-2 p-3`}>
                <h3 className="font-semibold">Automated suggestion</h3>
                <p className="text-sm">{passage && `${formatPosition(passage.start_ms)} · `}Revision {suggestion.base_revision}</p>
                {suggestion.created_at && <p className="text-sm text-[var(--harmoni-secondary)]">{singaporeTime(suggestion.created_at)}</p>}
                {passage && <BilingualText text={passage} />}
                <button type="button" className={`${secondary} justify-self-start`} disabled={!passage}
                    aria-expanded={isOpen} aria-controls={isOpen ? 'verifier-passage-editor' : undefined}
                    onClick={(event) => onSuggestion(suggestion, event.currentTarget)}>{isOpen ? 'Close suggestion' : 'Open suggestion'}</button>
                {isOpen && editor}
            </article>;
        })}
    </section>;
}
