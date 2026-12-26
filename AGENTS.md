# GPBB Harmoni — Agent Instructions & Codebase Guidelines

Welcome to the GPBB Harmoni codebase. This document outlines the commands, architectural paradigms, and code style rules you must follow when operating in this repository. 

**CRITICAL RULE FOR ALL AGENTS**: Before modifying any core logic, you MUST read `lessons.md` to ensure you do not re-introduce previously solved bugs (e.g., PyAudio segmentation faults, WebSocket reconnect loops, mobile browser constraints).

In Windows PowerShell, make sure to activate Conda using this command (through cmd.exe):
```
C:/ProgramData/Miniconda3/Scripts/activate
conda activate d:\Documents\code\GPBB\code\harmoni\.conda
```

---

## 1. Build, Lint, and Test Commands

### Backend (Server - FastAPI / Python)
Use the [Windows developer setup](README.md#developer-setup) for the Python 3.13 environment, FFmpeg and dependency installation. Run these commands from `server/` in that environment.

* **Development server**: `uvicorn main:app --reload`. Use private development credentials and follow the [standalone invitation setup](docs/maintainer-runbook.md#verifier-invitations).
* **All backend tests**: `python -m pytest -q tests`
* **One test file**: `python -m pytest tests/test_main.py`
* **One test case**: `python -m pytest tests/test_main.py::TestAdminLogin::test_valid_password_returns_session_tokens`
* **Include stdout and verbose results**: `python -m pytest -s -v tests/test_main.py`

### Frontends (Admin, Viewer and Verifier - React / Vite / TypeScript)
Use Node.js 24 and npm in `admin/`, `client/` or `verifier/`. Run the checks for all three apps before the [browser journeys](README.md#exercise-all-three-roles-locally).

* **Install dependencies**: `npm ci`
* **Development server**: `npm run dev`
* **Production build**: `npm run build`
* **Lint**: `npm run lint`
* **All tests once**: `npm test`
* **Watch mode**: `npx vitest --watch`
* **One file or case**: `npm test -- path/to/test.test.tsx` or `npm test -- -t "test name matching"`

---

## 2. Code Style & Naming Conventions

### Python (Backend)
*   **Naming**: Use `snake_case` for variables, functions, and file names. Use `PascalCase` for Classes and Pydantic Models.
*   **Types**: Explicit type hinting is mandatory. Use the `typing` module (`Optional`, `List`, `Dict`, `Set`) heavily.
*   **Formatting**: Standard PEP 8 rules apply. 
*   **Imports**: Standard library first, third-party packages second, internal module imports (`models`, `audio_ingest`) last.
*   **Models**: Use Pydantic `BaseModel` for all request/response payloads and complex internal state structures.

### TypeScript / React (Frontend)
*   **Naming**: Use `PascalCase` for React Components and their filenames (e.g., `TokenPrompt.tsx`). Use `camelCase` for functions, hooks, and standard variables.
*   **Types**: Define strict `interface` or `type` aliases for component props and state objects. Avoid `any`.
*   **Components**: Use functional components and React Hooks exclusively. No class components.
*   **CSS**: Tailwind utility classes are mandatory. Do not write custom CSS unless strictly necessary for animations/keyframes that Tailwind cannot handle.
*   **Imports**: React/React-DOM imports first, third-party libraries second, internal components third, and CSS/assets last.

---

## 3. Architecture & Error Handling Guidelines

### Backend Directives
*   **Asynchronous C-Level Calls (CRITICAL)**: When wrapping blocking C-level calls (like PyAudio's `stream.read()`) in `asyncio.to_thread()`, **NEVER use `task.cancel()`**. Cancellation mid-execution causes fatal segmentation faults. Always use a cooperative shutdown loop via a boolean flag (e.g., `session.stop_audio_ingest = True`).
*   **Audio Pipelines**: Pass raw multi-channel PCM to Soniox natively. Avoid using the `audioop` module to downmix audio locally, as it has been removed in Python 3.13.
*   **State Management**: Keep transient capture and provider state in `ActiveSession`. Preserve service transitions, passages, revisions, attendance, access and receipts in the [local SQLite store](architecture_summary.md).
*   **Exception Handling**: Use FastAPI's `HTTPException` to return specific API errors. For background task resilience (like Soniox connectivity), use infinite `while True` retry loops with `asyncio.sleep()` backoffs instead of letting the task crash.

### Frontend Directives
*   **React Hook Dependency Management**: If a `useEffect` manages a long-lived connection (like a WebSocket) but needs access to frequently changing state (like TTS settings), **do not** put the state in the dependency array. Instead, mirror the state to a `useRef` and read from the ref inside the connection handler.
*   **Mobile Web Optimization**: 
    *   Prefer `dvh` (Dynamic Viewport Height, e.g., `h-[100dvh]`) over `vh` for full-screen master layouts to dynamically account for the mobile URL bar collapsing.
    *   **Never** use `overflow-x: hidden` on global `html` or `body` tags, as it fundamentally breaks mobile Safari's scroll intent behaviors. Apply `overflow-hidden` locally to the specific clipping container instead.
*   **Authentication Flow**: Do not use optimistic UI authentication. The frontend must issue a POST request (e.g., `/api/admin/login`) and successfully `await` a 200 OK response containing a session token before updating the `isAuthenticated` React state.
*   **Graceful Degradation**: Always check for modern browser API availability before calling them. Features like `crypto.randomUUID()` and `navigator.wakeLock` fail in non-HTTPS local development. Keep fallback display IDs separate from access credentials. Follow the [maintainer guidance](docs/maintainer-runbook.md#verifier-invitations) for private invitation keys.
*   **WebSocket Close Codes**: Handle explicit WebSocket close codes intelligently. For code `1008` (policy violation), stop automatic retries with the rejected credentials. Follow the [live protocol](docs/live-service-protocol.md#snapshot-and-replay) to refresh or return to authorization. Treat temporary transport loss separately.
