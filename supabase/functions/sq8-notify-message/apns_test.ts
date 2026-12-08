import { assertEquals } from "https://deno.land/std@0.224.0/assert/mod.ts";
import {
  apnsEnvironmentFor,
  apnsRetryLogLine,
  apnsTopicFor,
  buildApnsPayload,
  isBadDeviceToken,
  missingApnsSecrets,
  otherApnsEnvironment,
} from "./apns.ts";

Deno.test("a message tap carries the squad and the message", () => {
  const payload = buildApnsPayload({
    squadId: "00000000-0000-0000-0000-000000000010",
    messageId: "00000000-0000-0000-0000-00000000a001",
  });
  assertEquals(payload.type, "squad_message");
  assertEquals(payload.squad_id, "00000000-0000-0000-0000-000000000010");
  assertEquals(payload.message_id, "00000000-0000-0000-0000-00000000a001");
});

Deno.test("a squad tap has no message id", () => {
  const payload = buildApnsPayload({
    squadId: "00000000-0000-0000-0000-000000000010",
    kind: "squad",
  });
  assertEquals(payload.type, "squad");
  assertEquals(payload.message_id, undefined);
});

Deno.test("the APNs key names are the human gate", () => {
  assertEquals(missingApnsSecrets({}), [
    "APNS_KEY_P8",
    "APNS_KEY_ID",
    "APNS_TEAM_ID",
    "APNS_BUNDLE_ID",
  ]);
  assertEquals(
    missingApnsSecrets({
      APNS_KEY_P8: "present",
      APNS_KEY_ID: "present",
      APNS_TEAM_ID: "present",
      APNS_BUNDLE_ID: "present",
    }),
    [],
  );
});

Deno.test("apns-topic follows the bundle that registered the token", () => {
  const fallback = "com.spencereese.squadsync";
  // Not recorded (server without 0039, or an older build): the secret, as before.
  assertEquals(apnsTopicFor(undefined, fallback), fallback);
  assertEquals(apnsTopicFor(null, fallback), fallback);
  assertEquals(apnsTopicFor("  ", fallback), fallback);
  // A known app.
  assertEquals(apnsTopicFor("com.example.codSquadApp", fallback), "com.example.codSquadApp");
  assertEquals(apnsTopicFor("com.spencereese.squadsync", fallback), "com.spencereese.squadsync");
  // Unknown bundles never become a topic.
  assertEquals(apnsTopicFor("com.someone.else", fallback), fallback);
  // If the secret itself is the SquadPulse bundle, a SquadSync token still gets its own.
  assertEquals(apnsTopicFor("com.spencereese.squadsync", "com.example.codSquadApp"), "com.spencereese.squadsync");
});

Deno.test("the APNs host follows the token's recorded environment", () => {
  assertEquals(apnsEnvironmentFor("production", true), "production");
  assertEquals(apnsEnvironmentFor("sandbox", false), "sandbox");
  assertEquals(apnsEnvironmentFor(" Production ", true), "production");
  // Not recorded, or unknown: the global APNS_SANDBOX setting, as before.
  assertEquals(apnsEnvironmentFor(undefined, true), "sandbox");
  assertEquals(apnsEnvironmentFor(null, false), "production");
  assertEquals(apnsEnvironmentFor("staging", false), "production");
  assertEquals(otherApnsEnvironment("sandbox"), "production");
  assertEquals(otherApnsEnvironment("production"), "sandbox");
});

Deno.test("only a 400 BadDeviceToken earns the other-host retry", () => {
  assertEquals(isBadDeviceToken(400, { reason: "BadDeviceToken" }), true);
  assertEquals(isBadDeviceToken(400, { reason: "DeviceTokenNotForTopic" }), false);
  assertEquals(isBadDeviceToken(403, { reason: "BadDeviceToken" }), false);
  assertEquals(isBadDeviceToken(400, null), false);
  const line = apnsRetryLogLine({ from: "sandbox", to: "production", outcome: "sent", status: 200 });
  assertEquals(line, "sq8-notify-message apns retry other host from=sandbox to=production outcome=sent status=200");
});
