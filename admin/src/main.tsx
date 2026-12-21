import React from 'react'
import { flushSync } from 'react-dom'
import ReactDOM from 'react-dom/client'
import AdminApp, { Masthead } from './AdminApp.tsx'
import { ACTION, FOCUS, PANEL } from './serviceDesk'
import '../../shared/theme.css'
import './index.css'

const tab = window.harmoniAdminTab;
const root = ReactDOM.createRoot(document.getElementById('root')!, {
    onUncaughtError(error) {
        console.error(error);
        queueMicrotask(tab.failed);
    },
});

function WaitingTab() {
    const [checked, setChecked] = React.useState(0);
    const touch = navigator.maxTouchPoints > 0 || matchMedia('(pointer: coarse)').matches;
    const shortcut = /Mac/i.test(navigator.platform) ? '⌘ + W' : 'Ctrl + W';
    return <>
        <Masthead waiting />
        <main className="mx-auto max-w-xl px-4 py-10 sm:py-16">
            <section className={`${PANEL} overflow-hidden !p-0`}>
                <div className="space-y-4 px-5 py-6 sm:p-8">
                    <svg aria-hidden="true" className="size-12 text-harmoni-gold" viewBox="0 0 40 40" fill="none" stroke="currentColor" strokeWidth="2.3">
                        <rect x="3" y="11" width="26" height="23" rx="3" />
                        <path d="M3 18h26M11 7a3 3 0 0 1 3-3h20a3 3 0 0 1 3 3v17a3 3 0 0 1-3 3" />
                    </svg>
                    <h1 className="text-2xl font-bold leading-tight">Admin Dashboard is already open</h1>
                    <p className="text-lg font-semibold">Close this tab and return to the other Admin tab.</p>
                    <p className="text-harmoni-muted">{touch ? 'Use the × on this tab.' : <>Use the × on this tab or press <kbd className="whitespace-nowrap rounded border border-harmoni-divider bg-harmoni-inset px-2 py-1 font-sans text-sm font-semibold text-harmoni-ivory">{shortcut}</kbd>.</>}</p>
                    <p className="text-harmoni-muted">If the other Admin tab closes, the next waiting tab will open automatically.</p>
                </div>
                <details className="border-t border-harmoni-divider px-5 sm:px-8">
                    <summary className={`cursor-pointer py-4 font-semibold text-[var(--harmoni-link)] ${FOCUS}`}>Can’t find the other tab?</summary>
                    <div className="space-y-3 pb-5 text-sm">
                        <p>Check your other browser windows. If the Admin tab has stopped responding, close it in your browser.</p>
                        <p>Closing a tab running a private rehearsal ends the rehearsal.</p>
                        <button className={ACTION} onClick={() => { tab.check(); setChecked(n => n + 1); }}>Check again</button>
                        <div role="status">{checked > 0 && <span key={checked}>Still waiting. This tab will open automatically when it’s your turn.</span>}</div>
                    </div>
                </details>
            </section>
        </main>
    </>;
}

// Unmount synchronously on pagehide/freeze. A new lifetime always starts with
// fresh React state, including authentication, sockets and unconfirmed actions.
tab.connect(() => {
    const active = tab.state === 'active';
    flushSync(() => root.render(<React.StrictMode>
        <span className="sr-only" role="status">{active ? 'Admin Dashboard ready' :
            tab.state === 'waiting' ? 'Waiting for Admin Dashboard' : ''}</span>
        {active ? <>
            {tab.limited && <p className="bg-harmoni-surface p-3 text-center font-semibold text-harmoni-caution" role="status">Tab checks are limited. Keep one Admin tab open.</p>}
            <AdminApp lifetime={tab.signal} />
        </> : tab.state === 'waiting' ? <WaitingTab /> :
            <p className="p-6 text-center" role="status">{tab.state === 'embedded' ? 'Open Admin Dashboard in its own tab.' : 'Checking for another Admin tab…'}</p>}
    </React.StrictMode>));
});
