import { assertEquals } from "https://deno.land/std@0.224.0/assert/mod.ts";
import {
  buildPhotoApnsPayload,
  buildPhotoFcmMessage,
  photoBanner,
  readPhotoRecord,
} from "./photo.ts";

const record = {
  id: "00000000-0000-0000-0000-00000000d001",
  squad_id: "00000000-0000-0000-0000-000000000010",
  sender_id: "00000000-0000-0000-0000-000000000002",
  kind: "photo",
  bump_of_id: null,
};

Deno.test("only a record with kind photo is a photo", () => {
  assertEquals(readPhotoRecord(record), {
    id: record.id,
    squad_id: record.squad_id,
    sender_id: record.sender_id,
  });
  assertEquals(readPhotoRecord({ ...record, kind: "text" }), null);
  assertEquals(readPhotoRecord({ ...record, kind: "bump" }), null);
  assertEquals(readPhotoRecord({ ...record, kind: undefined }), null, "the webhook before 0033 has no kind");
  assertEquals(readPhotoRecord({ ...record, kind: "PHOTO" }), null);
  assertEquals(readPhotoRecord(null), null);
  assertEquals(readPhotoRecord("photo"), null);
  for (const key of ["id", "squad_id", "sender_id"]) {
    const partial: Record<string, unknown> = { ...record };
    delete partial[key];
    assertEquals(readPhotoRecord(partial), null, key);
  }
});

Deno.test("the banner says who sent a photo, how many, and the caption", () => {
  assertEquals(photoBanner({ kind: "photo", sender_name: "Alex", caption: null, photo_count: 1 }), {
    title: "SquadSync",
    body: "Alex sent a photo",
  });
  assertEquals(photoBanner({ kind: "photo", sender_name: "Alex", caption: "Lobby's up", photo_count: 1 }).body, "Alex sent a photo: Lobby's up");
  assertEquals(photoBanner({ kind: "photo", sender_name: "Jordan", caption: null, photo_count: 3 }).body, "Jordan sent 3 photos");
  assertEquals(photoBanner({ kind: "photo", sender_name: "Jordan", caption: "gg", photo_count: 2 }).body, "Jordan sent 2 photos: gg");
});

Deno.test("nothing is invented when the context is missing or odd", () => {
  assertEquals(photoBanner(null).body, "Someone sent a photo");
  assertEquals(photoBanner({ sender_name: "  ", caption: "  ", photo_count: null }).body, "Someone sent a photo");
  assertEquals(photoBanner({ sender_name: "Alex", photo_count: 0 }).body, "Alex sent a photo");
});

Deno.test("a long caption is folded and cut, never inside an emoji", () => {
  const long = "line one\n\nline   two " + "🎮".repeat(200);
  const body = photoBanner({ sender_name: "Alex", caption: long, photo_count: 1 }).body;
  const caption = body.slice("Alex sent a photo: ".length);
  assertEquals(caption.startsWith("line one line two 🎮"), true, caption);
  assertEquals(Array.from(caption).length, 100);
  assertEquals(caption.endsWith("…"), true);
});

Deno.test("APNs and FCM bodies thread with the chat and open the message", () => {
  const banner = photoBanner({ sender_name: "Alex", caption: "gg", photo_count: 1 });
  const photo = readPhotoRecord(record)!;
  assertEquals(buildPhotoApnsPayload(photo, banner), {
    aps: {
      alert: { title: "SquadSync", body: "Alex sent a photo: gg" },
      "thread-id": `squad:${record.squad_id}`,
      sound: "default",
    },
    type: "squad_message",
    squad_id: record.squad_id,
    message_id: record.id,
  });
  const fcm = buildPhotoFcmMessage({ token: "t", record: photo, banner }).message;
  assertEquals(fcm.token, "t");
  assertEquals(fcm.notification, { title: "SquadSync", body: "Alex sent a photo: gg" });
  assertEquals(fcm.data, { type: "squad_message", squad_id: record.squad_id, message_id: record.id });
  assertEquals((fcm.android as Record<string, unknown>).collapse_key, `squad:${record.squad_id}`);
});
