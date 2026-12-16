// Google Gemini credentials for libfx agents: the Gemini API key endpoint and
// the local Google AI Ultra plan endpoint, plus the headers that carry each
// mode's host-supplied credential. `subscription.js` adds them at the fetch
// edge; credentials never enter the engine. Neither mode refreshes tokens: the
// host owns consent, account selection, renewal, and sign-out.
import { tokenString } from "./subscription.js";

const googleOrigin = "https://generativelanguage.googleapis.com";
const interactionsPath = "/v1beta/interactions";
const planInteractionsPath = "/v1beta/interactions:createPerUserQuota";
const interactionsEndpoint = `${googleOrigin}${interactionsPath}`;
const planInteractionsEndpoint = `${googleOrigin}${planInteractionsPath}`;

function endpointOf(url) {
  try {
    const parsed = new URL(String(url));
    return `${parsed.origin}${parsed.pathname}`;
  } catch {
    return null;
  }
}

/** True only for the Gemini API key endpoint the engine calls. */
export function isGoogleRequest(url) {
  return endpointOf(url) === interactionsEndpoint;
}

/** True only for the Google plan per-user quota endpoint the engine calls. */
export function isGooglePlanRequest(url) {
  return endpointOf(url) === planInteractionsEndpoint;
}

/**
 * Google Gemini API key spec for `createSubscriptionAuthorizer()`: the host's
 * API key in `x-goog-api-key`, on `/v1beta/interactions` only. A key has no
 * refresh token, so it is never refreshed, and a rejected request returns as it is.
 */
export function googleApiKeySpec(sessionId) {
  return {
    provider: "google",
    matches: isGoogleRequest,
    sessionId: () => sessionId(),
    normalize(value) {
      if (!value || typeof value !== "object" || Array.isArray(value)) {
        throw new TypeError('credentials() must return { apiKey } for provider "google"');
      }
      if (value.accessToken !== undefined || value.refreshToken !== undefined) {
        throw new TypeError('Google plan credentials are not supported in API key mode. Set googlePlan: true and return only { accessToken }.');
      }
      return { accessToken: tokenString(value.apiKey, "apiKey", true, "Google") };
    },
    authorize(headers, _endpoint, credentials) {
      headers.delete("authorization");
      headers.delete("dpop");
      headers.set("x-goog-api-key", credentials.accessToken);
    },
  };
}

/**
 * Local Google AI Ultra plan spec for `createSubscriptionAuthorizer()`: the
 * host's short-lived OAuth access token in `Authorization: Bearer`, on
 * `/v1beta/interactions:createPerUserQuota` only. Never sends `x-goog-api-key`
 * or `DPoP`, and never refreshes tokens; a rejected request returns as it is so
 * the host can renew or sign in again.
 */
export function googlePlanSpec(sessionId) {
  return {
    provider: "google",
    matches: isGooglePlanRequest,
    sessionId: () => sessionId(),
    normalize(value) {
      if (!value || typeof value !== "object" || Array.isArray(value)) {
        throw new TypeError('credentials() must return { accessToken } for provider "google" with googlePlan: true');
      }
      if (!Object.hasOwn(value, "accessToken") || Object.keys(value).some((key) => key !== "accessToken")) {
        throw new TypeError('With googlePlan: true, credentials() must return only { accessToken }. Your app handles renewal.');
      }
      return { accessToken: tokenString(value.accessToken, "accessToken", true, "Google plan") };
    },
    authorize(headers, _endpoint, credentials) {
      headers.delete("x-goog-api-key");
      headers.delete("dpop");
      headers.set("authorization", `Bearer ${credentials.accessToken}`);
    },
  };
}
