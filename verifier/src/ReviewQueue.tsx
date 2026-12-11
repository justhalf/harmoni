import { formatPosition, singaporeTime, type Passage, type ReviewCase, type Suggestion } from './api';
import { card, secondary } from './ui';
import { BilingualText } from './PassageEditor';

export default function ReviewQueue({ reports, suggestions, passages, message, onReport, onSuggestion }: {
    reports: ReviewCase[];
    suggestions: Suggestion[];
    passages: Passage[];
    message: string;
    onReport: (report: ReviewCase) => void;
    onSuggestion: (suggestion: Suggestion) => void;
}) {
    const cases = reports.filter((report) => report.state === 'open');
    const pending = suggestions.filter((suggestion) => suggestion.state === 'open' || suggestion.state === 'pending');

    return <section aria-label="Private review queue" className="grid gap-2">
        {message && <p role="status" className="px-3 text-sm">{message}</p>}
        {cases.length === 0 && pending.length === 0 && !message && <p className="px-3">No open review items.</p>}
        {cases.map((report) => {
            const passage = passages.find((item) => item.passage_id === report.passage_id) ?? report.current;
            const count = report.counts && Object.values(report.counts).reduce((sum, amount) => sum + amount, 0);
            return <article key={report.case_id} className={`${card} grid gap-2 p-3`}>
                <h3 className="font-semibold">{report.source === 'audience' ? 'Audience flag' : 'Verifier flag'}</h3>
                <p className="text-sm">{passage && `${formatPosition(passage.start_ms)} · `}Revision {report.observed_revision}{count != null && ` · ${count} reporting browsers`}</p>
                {report.created_at > 0 && <p className="text-sm text-[var(--harmoni-secondary)]">{singaporeTime(report.created_at)}</p>}
                {passage && <BilingualText text={passage} />}
                <button type="button" className={`${secondary} justify-self-start`} disabled={!passage} onClick={() => onReport(report)}>Open flag</button>
            </article>;
        })}
        {pending.map((suggestion) => {
            const passage = passages.find((item) => item.passage_id === suggestion.passage_id);
            return <article key={suggestion.suggestion_id} className={`${card} grid gap-2 p-3`}>
                <h3 className="font-semibold">Automated suggestion</h3>
                <p className="text-sm">{passage && `${formatPosition(passage.start_ms)} · `}Revision {suggestion.base_revision}</p>
                {suggestion.created_at && <p className="text-sm text-[var(--harmoni-secondary)]">{singaporeTime(suggestion.created_at)}</p>}
                {passage && <BilingualText text={passage} />}
                <button type="button" className={`${secondary} justify-self-start`} disabled={!passage} onClick={() => onSuggestion(suggestion)}>Open suggestion</button>
            </article>;
        })}
    </section>;
}
