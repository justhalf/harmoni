/**
 * Monitors the server's 16 kHz Int16 PCM feed over the authenticated admin WebSocket.
 * Shows the first two channels when the input is multichannel.
 */
import { useEffect, useRef } from 'react';

interface VisualizerProps {
    wsEndpoint: string;
    adminSessionToken: string;
    numChannels: number;
    playAudio?: boolean;
}

const SAMPLE_RATE = 16000;
const NYQUIST = SAMPLE_RATE / 2;

export default function AudioVisualizer({ wsEndpoint, adminSessionToken, numChannels, playAudio = false }: VisualizerProps) {
    const canvasRef = useRef<HTMLCanvasElement>(null);
    const gainRef = useRef<GainNode | null>(null);
    const playAudioRef = useRef(playAudio);
    const monitoredChannels = Math.min(2, numChannels);

    useEffect(() => {
        playAudioRef.current = playAudio;
        if (gainRef.current) gainRef.current.gain.value = playAudio ? 1 : 0;
    }, [playAudio]);

    useEffect(() => {
        const context = canvasRef.current?.getContext('2d');
        if (!context || !adminSessionToken || monitoredChannels < 1) return;
        const canvas = context.canvas;
        const AudioContextClass = window.AudioContext || (window as Window & { webkitAudioContext?: typeof AudioContext }).webkitAudioContext;
        if (!AudioContextClass) return;

        let audioContext: AudioContext;
        try {
            audioContext = new AudioContextClass({ sampleRate: SAMPLE_RATE });
        } catch {
            return;
        }
        const output = audioContext.createGain();
        output.gain.value = playAudioRef.current ? 1 : 0;
        output.connect(audioContext.destination);
        gainRef.current = output;

        const spectrum = Array.from({ length: monitoredChannels }, () => {
            const analyser = audioContext.createAnalyser();
            analyser.fftSize = 256;
            analyser.connect(output);
            return { analyser, data: new Uint8Array(analyser.frequencyBinCount) };
        });
        const splitter = audioContext.createChannelSplitter(monitoredChannels);
        spectrum.forEach(({ analyser }, channel) => splitter.connect(analyser, channel));

        let ws: WebSocket;
        let reconnectTimer: ReturnType<typeof setTimeout>;
        let stopped = false;
        let accessToken = adminSessionToken;
        let authenticationRetried = false;
        let lastFrame = -Infinity;
        let nextStartTime = 0;

        const resumeOnInteraction = () => {
            if (audioContext.state === 'suspended') void audioContext.resume().catch(() => {});
        };
        document.addEventListener('click', resumeOnInteraction);

        const connect = () => {
            ws = new WebSocket(wsEndpoint);
            ws.binaryType = 'arraybuffer';
            ws.onopen = () => ws.send(JSON.stringify({ token: accessToken, is_admin: true }));

            ws.onmessage = (event) => {
                if (!(event.data instanceof ArrayBuffer) || event.data.byteLength % 2 !== 0) return;
                const pcm = new Int16Array(event.data);
                const samplesPerChannel = Math.floor(pcm.length / numChannels);
                if (!samplesPerChannel) return;

                lastFrame = performance.now();
                authenticationRetried = false;
                if (audioContext.state !== 'running') return;

                const buffer = audioContext.createBuffer(monitoredChannels, samplesPerChannel, audioContext.sampleRate);
                for (let channel = 0; channel < monitoredChannels; channel++) {
                    const samples = buffer.getChannelData(channel);
                    for (let i = 0; i < samplesPerChannel; i++) {
                        samples[i] = pcm[i * numChannels + channel] / 32768;
                    }
                }

                const source = audioContext.createBufferSource();
                source.buffer = buffer;
                source.connect(splitter);
                const now = audioContext.currentTime;
                if (nextStartTime < now || nextStartTime > now + 0.3) nextStartTime = now;
                source.start(nextStartTime);
                nextStartTime += buffer.duration;
            };

            ws.onclose = async (event) => {
                lastFrame = -Infinity;
                if (event.code !== 1008) {
                    reconnectTimer = setTimeout(connect, 2000);
                    return;
                }

                const refreshToken = localStorage.getItem('admin_refresh_token');
                if (authenticationRetried || !refreshToken) return;
                authenticationRetried = true;
                try {
                    const response = await fetch('/api/admin/refresh', {
                        method: 'POST',
                        headers: { 'Content-Type': 'application/json' },
                        body: JSON.stringify({ refresh_token: refreshToken }),
                    });
                    if (!response.ok || stopped) return;
                    const data = await response.json();
                    if (stopped || typeof data.access_token !== 'string' || !data.access_token) return;
                    accessToken = data.access_token;
                    reconnectTimer = setTimeout(connect, 1000);
                } catch {
                    // The admin can sign in again when the server is reachable.
                }
            };

            ws.onerror = () => ws.close();
        };

        let animationId: number;
        const draw = () => {
            animationId = requestAnimationFrame(draw);
            if (canvas.width !== canvas.clientWidth || canvas.height !== canvas.clientHeight) {
                canvas.width = canvas.clientWidth;
                canvas.height = canvas.clientHeight;
            }

            context.fillStyle = '#101b27';
            context.fillRect(0, 0, canvas.width, canvas.height);
            const axisY = canvas.height - 22;
            const channelWidth = canvas.width / monitoredChannels;
            const hasRecentAudio = performance.now() - lastFrame < 1000;

            spectrum.forEach(({ analyser, data }, channel) => {
                const offset = channelWidth * channel;
                context.beginPath();
                context.strokeStyle = '#344556';
                context.lineWidth = 1;
                context.moveTo(offset, axisY);
                context.lineTo(offset + channelWidth, axisY);
                if (channel > 0) {
                    context.moveTo(offset, 6);
                    context.lineTo(offset, axisY);
                }
                context.stroke();

                if (hasRecentAudio && audioContext.state === 'running') {
                    analyser.getByteFrequencyData(data);
                    context.beginPath();
                    context.strokeStyle = channel === 0 ? '#83d9bd' : '#e4bb71';
                    context.lineWidth = 2;
                    data.forEach((level, i) => {
                        const x = offset + i * channelWidth / data.length;
                        const y = axisY - level * (axisY - 4) / 255;
                        if (i === 0) context.moveTo(x, y);
                        else context.lineTo(x, y);
                    });
                    context.stroke();
                }

                const frequencies = monitoredChannels === 1 ? [0, 1000, 2000, 4000, NYQUIST] : [0, NYQUIST];
                context.fillStyle = '#a8b5c3';
                context.font = '10px system-ui';
                context.textAlign = 'center';
                frequencies.forEach(frequency => {
                    const x = offset + Math.max(9, Math.min(channelWidth - 12, frequency * channelWidth / NYQUIST));
                    context.fillText(frequency === 0 ? '0' : `${frequency / 1000}k`, x, axisY + 14);
                });
            });
        };

        connect();
        draw();
        return () => {
            stopped = true;
            document.removeEventListener('click', resumeOnInteraction);
            clearTimeout(reconnectTimer);
            cancelAnimationFrame(animationId);
            ws.onopen = null;
            ws.onclose = null;
            ws.onmessage = null;
            ws.onerror = null;
            ws.close();
            void audioContext.close();
            gainRef.current = null;
        };
    }, [wsEndpoint, adminSessionToken, monitoredChannels, numChannels]);

    return (
        <div className="overflow-hidden rounded-lg border border-harmoni-border bg-harmoni-inset">
            <div className="flex flex-wrap justify-between gap-2 px-3 pt-2 text-xs font-semibold text-harmoni-muted">
                <span>Input spectrum</span>
                <span>{monitoredChannels === 2 ? 'Channels 1 and 2' : 'Mono'}</span>
            </div>
            <div className="h-20 w-full sm:h-24">
                <canvas ref={canvasRef} aria-hidden="true" className="block h-full w-full" />
            </div>
        </div>
    );
}
