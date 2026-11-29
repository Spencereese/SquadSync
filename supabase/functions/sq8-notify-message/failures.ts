// Push sends that neither went through nor got cleaned up. Each one is
// counted, logged and returned with the provider's status and reason, so a
// webhook result can't read "sent: 0" with nothing to say why. A token is
// never logged or returned in full: only its last six characters.

export type PushFailure = {
  platform: "ios" | "android";
  status: number;
  reason: string;
  token: string;
};

/// At most this many failures go back in one response body.
export const maxReportedFailures = 20;

export function tokenHint(token: string): string {
  const trimmed = token.trim();
  if (trimmed.length <= 6) return "…";
  return `…${trimmed.slice(-6)}`;
}

/// APNs answers a refused send with `{"reason": "BadDeviceToken"}` and the
/// status. An empty or non-JSON body keeps the status and says so.
export function apnsFailure(token: string, status: number, body: unknown): PushFailure {
  let reason = "no reason given";
  if (body && typeof body === "object") {
    const value = (body as { reason?: unknown }).reason;
    if (typeof value === "string" && value.length > 0) reason = value;
  }
  return { platform: "ios", status, reason, token: tokenHint(token) };
}

type FcmErrorBody = {
  error?: {
    status?: string;
    message?: string;
    details?: Array<{ errorCode?: string }>;
  };
};

/// FCM's v1 error: the detail errorCode when there is one, else its status.
export function fcmFailure(token: string, status: number, body: unknown): PushFailure {
  let reason = "no reason given";
  const error = (body as FcmErrorBody | null)?.error;
  if (error) {
    const code = error.details?.find((detail) => detail.errorCode)?.errorCode;
    reason = code ?? error.status ?? error.message ?? reason;
  }
  return { platform: "android", status, reason, token: tokenHint(token) };
}

/// A request that never got an HTTP answer (DNS, TLS, reset).
export function networkFailure(platform: "ios" | "android", token: string, error: unknown): PushFailure {
  const reason = error instanceof Error && error.name ? `network: ${error.name}` : "network";
  return { platform, status: 0, reason, token: tokenHint(token) };
}

/// One log line per failure. No token beyond its hint, no headers, no body.
export function failureLogLine(failure: PushFailure): string {
  return `sq8-notify-message push failed platform=${failure.platform} status=${failure.status} reason=${failure.reason} token=${failure.token}`;
}
