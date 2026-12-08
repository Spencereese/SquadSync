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

Deno.test("the banner names who bumped in the title and previews the original in the body", () => {
  assertEquals(bumpBanner({ kind: "bump", bumper_name: "Jordan", original_sender_name: "Alex", original_body: "Who's on tonight?" }), {
    title: "Jordan bumped a message",
    body: "Alex: Who's on tonight?",
  });
  assertEquals(bumpBanner({ bumper_name: "  Jordan  ", original_sender_name: " Alex ", original_body: "  line one\n\nline two " }), {
    title: "Jordan bumped a message",
    body: "Alex: line one line two",
  });
  assertEquals(bumpBanner({ bumper_name: "Jordan", original_body: "Who's on tonight?" }), {
    title: "Jordan bumped a message",
    body: "Who's on tonight?",
  }, "before 0040 there's no original sender name: the preview alone");
  assertEquals(bumpBanner({ bumper_name: "Jordan", original_body: null }), {
    title: "Jordan bumped a message",
    body: "Open the chat to see it",
  }, "the original is gone");
  assertEquals(bumpBanner(null), { title: "Someone bumped a message", body: "Open the chat to see it" },
    "nothing invented when the read failed");
  const long = "x".repeat(300);
  const body = bumpBanner({ bumper_name: "Jordan", original_body: long }).body;
  assertEquals(Array.from(body).length, 100);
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
      alert: { title: "Alex bumped a message", body: "gg" },
      "thread-id": `squad:${record.squad_id}`,
      sound: "default",
    },
    type: "squad_message",
    squad_id: record.squad_id,
    message_id: record.id,
  });
  const fcm = buildBumpFcmMessage({ token: "t", record: bump, banner }).message;
  assertEquals(fcm.data, { type: "squad_message", squad_id: record.squad_id, message_id: record.id });
  assertEquals(fcm.notification, { title: "Alex bumped a message", body: "gg" });
  assertEquals((fcm.android as Record<string, unknown>).collapse_key, `squad:${record.squad_id}`);
});

Deno.test("an unsent original is never quoted, and never prefixed with its sender", () => {
  const title = "Jordan bumped a message";
  assertEquals(bumpBanner({ bumper_name: "Jordan", original_sender_name: "Alex", original_body: "Message unsent" }), {
    title,
    body: "Message unsent",
  });
  assertEquals(bumpBanner({ bumper_name: "Jordan", original_sender_name: "Alex", original_body: "Bumped: Message unsent" }).body,
    "Message unsent");
  assertEquals(bumpBanner({
    bumper_name: "Jordan",
    original_sender_name: "Alex",
    original_body: "the old text",
    original_unsent: true,
  }).body, "Message unsent", "0040's flag wins even if a body slipped through");
});

Deno.test("a photo original is quoted as Photo, with its sender when known", () => {
  assertEquals(bumpBanner({ bumper_name: "Jordan", original_sender_name: "Alex", original_body: "Photo" }).body, "Alex: Photo");
  assertEquals(bumpBanner({ bumper_name: "Jordan", original_sender_name: "Alex", original_body: "3 photos: Lobby's up" }).body,
    "Alex: 3 photos: Lobby's up");
  assertEquals(bumpBanner({ bumper_name: "Jordan", original_body: "Photo: nice" }).body, "Photo: nice");
});

// Compatibility between the deployed v13 function and proposed 0040. 0040 adds
// original_sender_name and original_unsent to the context rows; the rows below
// are what PostgREST returns for each shape.
const oldShapeRow = { kind: "bump", bumper_name: "Jordan", original_body: "Who's on tonight?" };
const newShapeRow = { ...oldShapeRow, original_sender_name: "Alex", original_unsent: false };

Deno.test("the new banner code reads the old context shape (0040 not applied)", () => {
  assertEquals(bumpBanner(oldShapeRow), { title: "Jordan bumped a message", body: "Who's on tonight?" });
  assertEquals(
    bumpBanner({ ...oldShapeRow, original_body: "Message unsent" }),
    { title: "Jordan bumped a message", body: "Message unsent" },
    "0036 already writes Message unsent into an unsent original's body",
  );
  assertEquals(bumpBanner({ ...oldShapeRow, original_body: "2 photos: Lobby's up" }).body, "2 photos: Lobby's up");
});

Deno.test("the new banner code reads the new context shape (0040 applied)", () => {
  assertEquals(bumpBanner(newShapeRow), { title: "Jordan bumped a message", body: "Alex: Who's on tonight?" });
  assertEquals(
    bumpBanner({ ...newShapeRow, original_body: "Message unsent", original_unsent: true }),
    { title: "Jordan bumped a message", body: "Message unsent" },
  );
});
