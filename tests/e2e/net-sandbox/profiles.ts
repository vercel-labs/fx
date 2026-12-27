// Built-in real-world network link profiles for the chaos sandbox.
// Values reflect typical observed RTT, jitter, asymmetry, handover spikes, and
// obstruction windows. Callers can pass `timeScale` to compress timelines.
import type { LinkProfile } from "./types";

export const PROFILES: Record<string, LinkProfile> = {
  "wifi-good": {
    name: "wifi-good",
    description: "Healthy broadband Wi-Fi (8 ms RTT, 50 Mbps, no stalls).",
    behavior: "normal",
    rttMs: 8,
    jitterMs: 2,
    upKbps: 50_000,
    downKbps: 50_000,
    stallProb: 0,
  },
  "wifi-weak": {
    name: "wifi-weak",
    description: "Weak/edge-of-range Wi-Fi (55 ms RTT, high jitter, micro-stalls).",
    behavior: "normal",
    rttMs: 55,
    jitterMs: 35,
    upKbps: 1_200,
    downKbps: 2_500,
    stallProb: 0.08,
    stallMinMs: 120,
    stallMaxMs: 450,
  },
  "wifi-congested": {
    name: "wifi-congested",
    description: "Bufferbloated cafe/hotel Wi-Fi (110 ms RTT, bursty stalls).",
    behavior: "normal",
    rttMs: 110,
    jitterMs: 70,
    upKbps: 800,
    downKbps: 1_500,
    stallProb: 0.12,
    stallMinMs: 180,
    stallMaxMs: 700,
  },
  "lte-good": {
    name: "lte-good",
    description: "Strong urban 4G/LTE (40 ms RTT, 15 Mbps down / 5 Mbps up).",
    behavior: "normal",
    rttMs: 40,
    jitterMs: 12,
    upKbps: 5_000,
    downKbps: 15_000,
    stallProb: 0.01,
    stallMinMs: 60,
    stallMaxMs: 180,
  },
  "lte-poor": {
    name: "lte-poor",
    description: "Highway/weak LTE (95 ms RTT, asymmetric 600 Kbps up / 2 Mbps down, retransmit stalls).",
    behavior: "normal",
    rttMs: 95,
    jitterMs: 50,
    upKbps: 600,
    downKbps: 2_000,
    stallProb: 0.08,
    stallMinMs: 250,
    stallMaxMs: 1_100,
  },
  "starlink-clear": {
    name: "starlink-clear",
    description: "Clear-sky LEO satellite (32 ms RTT, 80/10 Mbps, 15 s handover spike).",
    behavior: "normal",
    rttMs: 32,
    jitterMs: 8,
    upKbps: 10_000,
    downKbps: 80_000,
    stallProb: 0.005,
    stallMinMs: 40,
    stallMaxMs: 120,
    handoverEveryMs: 15_000,
    handoverSpikeMs: 110,
  },
  "starlink-obstructed": {
    name: "starlink-obstructed",
    description: "Obstructed LEO satellite (38 ms RTT, handover spikes + periodic 2-3.5 s blackholes).",
    behavior: "normal",
    rttMs: 38,
    jitterMs: 15,
    upKbps: 6_000,
    downKbps: 35_000,
    stallProb: 0.04,
    stallMinMs: 100,
    stallMaxMs: 350,
    handoverEveryMs: 15_000,
    handoverSpikeMs: 130,
    obstructionEveryMs: 6_000,
    obstructionMinMs: 1_800,
    obstructionMaxMs: 3_500,
  },
  "offline-refused": {
    name: "offline-refused",
    description: "Interface down: new connections are rejected immediately (RST / 503).",
    behavior: "refused",
    rttMs: 1,
    jitterMs: 0,
    upKbps: 0,
    downKbps: 0,
  },
  "offline-dns": {
    name: "offline-dns",
    description: "No DNS resolver: CONNECT tunnels fail immediately with 502 Bad Gateway.",
    behavior: "dns-fail",
    rttMs: 2,
    jitterMs: 0,
    upKbps: 0,
    downKbps: 0,
  },
  "offline-blackhole": {
    name: "offline-blackhole",
    description: "Silent dead link: sockets accept bytes and silently drop everything.",
    behavior: "blackhole",
    rttMs: 0,
    jitterMs: 0,
    upKbps: 0,
    downKbps: 0,
  },
  "captive-portal": {
    name: "captive-portal",
    description: "Captive portal: HTTP/CONNECT redirects or returns an HTML sign-in page.",
    behavior: "captive-portal",
    rttMs: 15,
    jitterMs: 3,
    upKbps: 0,
    downKbps: 0,
  },
  "proxy-auth-required": {
    name: "proxy-auth-required",
    description: "Corporate proxy rejecting tunnels with HTTP 407 Proxy Authentication Required.",
    behavior: "proxy-auth",
    rttMs: 10,
    jitterMs: 2,
    upKbps: 0,
    downKbps: 0,
  },
};

export function resolveProfile(spec: string | LinkProfile): LinkProfile {
  if (typeof spec !== "string") {
    return { behavior: "normal", ...spec };
  }
  const found = PROFILES[spec];
  if (!found) {
    throw new Error(`Unknown link profile "${spec}". Known profiles: ${Object.keys(PROFILES).join(", ")}`);
  }
  return { ...found };
}

export function listProfiles(): LinkProfile[] {
  return Object.values(PROFILES);
}
