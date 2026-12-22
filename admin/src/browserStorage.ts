// A privacy setting can block both reads and writes, including the localStorage
// getter itself. The current sign-in still works without persisting credentials.
export const browserStorage = {
    getItem(key: string) {
        try { return localStorage.getItem(key); } catch { return null; }
    },
    setItem(key: string, value: string) {
        try { localStorage.setItem(key, value); } catch { /* Storage unavailable or full. */ }
    },
    removeItem(key: string) {
        try { localStorage.removeItem(key); } catch { /* Storage unavailable. */ }
    },
};
