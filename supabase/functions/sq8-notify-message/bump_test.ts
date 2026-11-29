import { assertEquals } from "https://deno.land/std@0.224.0/assert/mod.ts";
import {
  buildBumpApnsPayload,
  buildBumpFcmMessage,
  bumpBanner,
  readBumpRecord,
} from "./bump.ts";

const record = {
  id: "00000000-0000-0000-0000-00000000c001",
  squad_id: "00000000-0000-0000-0000-000000000010",
  sender_id: "00000000-0000-0000-0000-000000000002",
  kind: "bump",
  bump_of_id: "00000000-0000-0000-0000-00000000a001",
};

Deno.test("only a record with kind bump is a bump", () => {
  assertEquals(readBumpRecord(record), {
    id: record.id,
    squad_id: record.squad_id,
    sender_id: record.sender_id,
    bump_of_id: record.bump_of_id,
  });
  assertEquals(readBumpRecord({ ...record, kind: "text" }), null);
  assertEquals(readBumpRecord({ ...record, kind: undefined }), null, "the webhook before 0033 has no kind");
  assertEquals(readBumpRecord({ ...record, kind: "BUMP" }), null);
  assertEquals(readBumpRecord(null), null);
  assertEquals(readBumpRecord("bump"), null);
  for (const key of ["id", "squad_id", "sender_id"]) {
    const partial: Record<string, unknown> = { ...record };
    delete partial[key];
    assertEquals(readBumpRecord(partial), null, key);
  }
  assertEquals(readBumpRecord({ ...record, bump_of_id: null })?.bump_of_id, null, "an original deleted later");
});

Deno.test("the banner names who bumped and quotes the original", () => {
  assertEquals(bumpBanner({ kind: "bump", bumper_name: "Alex", original_body: "Who's on tonight?" }), {
    title: "SquadSync",
    body: "Alex bumped a message: Who's on tonight?",
  });
  assertEquals(bumpBanner({ bumper_name: "  Alex  ", original_body: "  line one\n\nline two " }).body,
    "Alex bumped a message: line one line two");
  assertEquals(bumpBanner({ bumper_name: "Alex", original_body: null }).body, "Alex bumped a message");
  assertEquals(bumpBanner(null).body, "Someone bumped a message", "nothing invented when the read failed");
  const long = "x".repeat(300);
  const body = bumpBanner({ bumper_name: "Alex", original_body: long }).body;
  assertEquals(Array.from(body.replace("Alex bumped a message: ", "")).length, 100);
  assertEquals(body.endsWith("…"), true);
  const emoji = "🎮".repeat(150);
  const cut = bumpBanner({ bumper_name: "Alex", original_body: emoji }).body;
  assertEquals(cut.includes("\uFFFD"), false, "an emoji is never split");
});

Deno.test("a bump's tap opens the chat at the bump card", () => {
  const bump = readBumpRecord(record)!;
  const banner = bumpBanner({ bumper_name: "Alex", original_body: "gg" });
  assertEquals(buildBumpApnsPayload(bump, banner), {
    aps: {
      alert: { title: "SquadSync", body: "Alex bumped a message: gg" },
      "thread-id": `squad:${record.squad_id}`,
      sound: "default",
    },
    type: "squad_message",
    squad_id: record.squad_id,
    message_id: record.id,
  });
  const fcm = buildBumpFcmMessage({ token: "t", record: bump, banner }).message;
  assertEquals(fcm.data, { type: "squad_message", squad_id: record.squad_id, message_id: record.id });
  assertEquals(fcm.notification, { title: "SquadSync", body: "Alex bumped a message: gg" });
  assertEquals((fcm.android as Record<string, unknown>).collapse_key, `squad:${record.squad_id}`);
});
