import React from 'react'
import ReactDOM from 'react-dom/client'
import Viewer from './Viewer.tsx'
import '../../shared/theme.css'
import './index.css'

ReactDOM.createRoot(document.getElementById('root')!).render(
    <React.StrictMode>
        <Viewer />
    </React.StrictMode>,
)

if (import.meta.env.PROD && 'serviceWorker' in navigator) {
    void navigator.serviceWorker.register(`${import.meta.env.BASE_URL}viewer-worker.js`).catch(() => {
        // An ordinary online reader still works when offline caching is unavailable.
    });
}
