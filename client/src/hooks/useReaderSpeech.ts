import { useCallback, useEffect, useRef, useState } from 'react';
import { readPreference, savePreference } from '../readerProtocol';

export function useReaderSpeech(active: boolean, serviceId: string | undefined) {
    const available = typeof window.speechSynthesis !== 'undefined' && typeof window.SpeechSynthesisUtterance !== 'undefined';
    const [enabled, setEnabled] = useState(false);
    const [voices, setVoices] = useState<SpeechSynthesisVoice[]>([]);
    const [voiceURI, setVoiceURI] = useState(() => readPreference('ttsVoice') ?? '');
    const [volume, setVolume] = useState(() => {
        const value = Number(readPreference('ttsVolume') ?? '1');
        return Number.isFinite(value) ? Math.min(1, Math.max(0, value)) : 1;
    });
    const settings = useRef({ enabled, active, voiceURI, voices, volume });
    const speaking = useRef<SpeechSynthesisUtterance | null>(null);
    const pending = useRef('');

    useEffect(() => {
        settings.current = { enabled, active, voiceURI, voices, volume };
    }, [enabled, active, voiceURI, voices, volume]);

    useEffect(() => savePreference('ttsVoice', voiceURI), [voiceURI]);
    useEffect(() => savePreference('ttsVolume', String(volume)), [volume]);

    useEffect(() => {
        if (!available) return;
        const synth = window.speechSynthesis;
        const load = () => setVoices(synth.getVoices().filter(voice => voice.lang.toLowerCase().startsWith('en')));
        load();
        synth.addEventListener('voiceschanged', load);
        return () => synth.removeEventListener('voiceschanged', load);
    }, [available]);

    const cancel = useCallback(() => {
        pending.current = '';
        speaking.current = null;
        window.speechSynthesis?.cancel();
    }, []);

    useEffect(() => {
        // A fresh sign-in requires a new Listen tap. A transient outage keeps its service ID.
        if (!serviceId) setEnabled(false);
        return cancel;
    }, [serviceId, cancel]);
    useEffect(() => {
        if (!active || !enabled) cancel();
    }, [active, enabled, cancel]);

    const speakLatest = useCallback(function speak(text: string) {
        const current = settings.current;
        if (!available || !current.active || !current.enabled || !text.trim()) return;
        if (speaking.current) {
            pending.current = text;
            return;
        }
        const utterance = new SpeechSynthesisUtterance(text);
        utterance.lang = 'en';
        utterance.volume = current.volume;
        utterance.voice = current.voices.find(voice => voice.voiceURI === current.voiceURI) ?? null;
        const next = () => {
            if (speaking.current !== utterance) return;
            speaking.current = null;
            const latest = pending.current;
            pending.current = '';
            speak(latest);
        };
        utterance.onend = next;
        utterance.onerror = next;
        speaking.current = utterance;
        window.speechSynthesis.speak(utterance);
    }, [available]);

    const toggle = () => {
        if (!active || !available) return;
        if (!enabled) window.speechSynthesis.resume();
        setEnabled(!enabled);
    };

    return { available, enabled, voices, voiceURI, volume, setVoiceURI, setVolume, toggle, speakLatest, cancel };
}
