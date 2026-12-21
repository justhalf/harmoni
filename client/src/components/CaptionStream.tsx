import { useMemo } from 'react';
import { focusRing, Icon } from './HarmoniUi';

export interface TextSpan {
    id: string;
    en: string;
    orig: string;
    start_ms?: number;
    end_ms?: number;
    isLineBreak?: boolean;
    isSystemMessage?: boolean;
}

interface CaptionParagraph {
    id: string;
    spans: TextSpan[];
    divider?: string;
}

interface CaptionStreamProps {
    language: 'en' | 'id';
    spans: TextSpan[];
    draft: string;
    emptyTitle: string;
    emptyDescription?: string;
    sizeClass: string;
    selectedId?: string;
    onSelect?: (span: TextSpan, trigger: HTMLElement) => void;
}

function groupParagraphs(spans: TextSpan[], language: CaptionStreamProps['language']): CaptionParagraph[] {
    const paragraphs: CaptionParagraph[] = [];
    let paragraph: CaptionParagraph | undefined;

    for (const span of spans) {
        if (span.isSystemMessage) {
            paragraphs.push({ id: span.id, spans: [], divider: span.en });
            paragraph = undefined;
        } else if (span.isLineBreak) {
            paragraph = undefined;
        } else if (language === 'en' ? span.en : span.orig) {
            if (!paragraph) {
                paragraph = { id: span.id, spans: [] };
                paragraphs.push(paragraph);
            }
            paragraph.spans.push(span);
        }
    }

    return paragraphs;
}

export default function CaptionStream({ language, spans, draft, emptyTitle, emptyDescription, sizeClass, selectedId, onSelect }: CaptionStreamProps) {
    const paragraphs = useMemo(() => groupParagraphs(spans, language), [spans, language]);
    const lastIndex = paragraphs.length - 1;
    const lastSpan = spans[spans.length - 1];
    const draftStartsParagraph = !lastSpan || lastSpan.isLineBreak || lastSpan.isSystemMessage ||
        !(language === 'en' ? lastSpan.en : lastSpan.orig);
    const draftText = draft ? <span className="text-muted-light dark:text-muted">{draft}</span> : null;

    if (!paragraphs.length && !draft) {
        return (
            <div className="grid min-h-full place-items-center px-5 py-7 text-center sm:px-10">
                <div className="max-w-sm">
                    <span className="mx-auto mb-4 grid size-12 place-items-center rounded-2xl border border-gold/40 bg-gold/10 text-gold-ink dark:text-gold">
                        <Icon name={language === 'en' ? 'captions' : 'wave'} className="size-6" />
                    </span>
                    <p className="text-lg font-semibold tracking-tight sm:text-xl">{emptyTitle}</p>
                    {emptyDescription && <p className="mt-2 text-sm leading-relaxed text-muted-light dark:text-muted">{emptyDescription}</p>}
                </div>
            </div>
        );
    }

    return (
        <div className={`mx-auto max-w-[50rem] space-y-5 break-words px-4 py-5 leading-[1.55] tracking-[-.015em] sm:space-y-6 sm:px-8 sm:py-7 ${sizeClass}`} lang={language}>
            {paragraphs.map((paragraph, index) => paragraph.divider ? (
                <p key={paragraph.id} lang="en" className="flex items-center gap-3 text-center text-xs font-semibold leading-relaxed tracking-normal text-muted-light before:h-px before:flex-1 before:bg-line-light after:h-px after:flex-1 after:bg-line-light dark:text-muted dark:before:bg-line dark:after:bg-line">
                    {paragraph.divider}
                </p>
            ) : (
                <p key={paragraph.id} className={index === lastIndex ? 'text-ink dark:text-ivory' : 'text-[#3d4b60] dark:text-[#bac5d0]'}>
                    {paragraph.spans.map((span) => {
                        const text = language === 'en' ? span.en : span.orig;
                        if (onSelect && text.trim() && span.orig.trim()) {
                            const selected = selectedId === span.id;
                            return (
                                <span
                                    key={span.id}
                                    role="button"
                                    tabIndex={0}
                                    aria-expanded={selected}
                                    aria-controls={selected ? 'indonesian-excerpt' : undefined}
                                    onClick={(event) => onSelect(span, event.currentTarget)}
                                    onKeyDown={(event) => {
                                        if (event.key === 'Enter' || event.key === ' ') {
                                            event.preventDefault();
                                            onSelect(span, event.currentTarget);
                                        }
                                    }}
                                    className={`cursor-pointer rounded-sm decoration-gold-ink/60 underline-offset-4 hover:bg-gold/10 hover:underline dark:decoration-gold ${selected ? 'bg-gold/20 underline' : ''} ${focusRing}`}
                                >{text}</span>
                            );
                        }
                        return <span key={span.id}>{text}</span>;
                    })}
                    {index === lastIndex && !draftStartsParagraph && draftText}
                </p>
            ))}
            {draftStartsParagraph && draftText && <p>{draftText}</p>}
        </div>
    );
}
