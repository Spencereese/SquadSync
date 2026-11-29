import { assertEquals, assertStringIncludes } from "https://deno.land/std@0.224.0/assert/mod.ts";
import { apnsFailure, failureLogLine, fcmFailure, networkFailure, tokenHint } from "./failures.ts";

const token = "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f9f";

Deno.test("a token hint keeps only the last six characters", () => {
  assertEquals(tokenHint(token), "…7e8f9f");
  assertEquals(tokenHint("short"), "…");
  assertEquals(tokenHint(" abcdefgh "), "…cdefgh");
});

Deno.test("an APNs refusal keeps its status and reason", () => {
  assertEquals(apnsFailure(token, 400, { reason: "BadDeviceToken" }), {
    platform: "ios",
    status: 400,
    reason: "BadDeviceToken",
    token: "…7e8f9f",
  });
  assertEquals(apnsFailure(token, 403, { reason: "InvalidProviderToken" }).reason, "InvalidProviderToken");
  assertEquals(apnsFailure(token, 500, null).reason, "no reason given");
  assertEquals(apnsFailure(token, 400, { reason: "" }).reason, "no reason given");
});

Deno.test("an FCM refusal prefers the detail error code", () => {
  const body = {
    error: {
      status: "PERMISSION_DENIED",
      message: "SenderId mismatch",
      details: [{ "@type": "type.googleapis.com/google.firebase.fcm.v1.FcmError", errorCode: "SENDER_ID_MISMATCH" }],
    },
  };
  assertEquals(fcmFailure(token, 403, body), {
    platform: "android",
    status: 403,
    reason: "SENDER_ID_MISMATCH",
    token: "…7e8f9f",
  });
  assertEquals(fcmFailure(token, 503, { error: { status: "UNAVAILABLE" } }).reason, "UNAVAILABLE");
  assertEquals(fcmFailure(token, 500, null).reason, "no reason given");
});

Deno.test("a send with no HTTP answer is status 0", () => {
  assertEquals(networkFailure("ios", token, new TypeError("connection reset")), {
    platform: "ios",
    status: 0,
    reason: "network: TypeError",
    token: "…7e8f9f",
  });
});

Deno.test("the log line names status and reason and never the full token", () => {
  const line = failureLogLine(apnsFailure(token, 400, { reason: "BadDeviceToken" }));
  assertStringIncludes(line, "status=400");
  assertStringIncludes(line, "reason=BadDeviceToken");
  assertStringIncludes(line, "platform=ios");
  assertEquals(line.includes(token), false);
  assertEquals(line.includes(token.slice(0, 12)), false);
});
