import { assertEquals } from "https://deno.land/std@0.224.0/assert/mod.ts";
import { isQuietMessageChange } from "./unsend.ts";

const record = {
  id: "00000000-0000-0000-0000-00000000a001",
  squad_id: "00000000-0000-0000-0000-000000000010",
  sender_id: "00000000-0000-0000-0000-000000000002",
};

Deno.test("a new message is not quiet, with or without a type", () => {
  assertEquals(isQuietMessageChange({ type: "INSERT", record }, record), false);
  assertEquals(isQuietMessageChange({ record }, record), false);
  assertEquals(isQuietMessageChange({ type: "INSERT", record: { ...record, deleted_at: null } }, { ...record, deleted_at: null }), false);
});

Deno.test("an update or delete is quiet", () => {
  assertEquals(isQuietMessageChange({ type: "UPDATE", record }, record), true);
  assertEquals(isQuietMessageChange({ type: "DELETE", old_record: record }, record), true);
});

Deno.test("an unsent record is quiet even as an insert", () => {
  const gone = { ...record, deleted_at: "2026-11-29T23:00:00+00:00" };
  assertEquals(isQuietMessageChange({ type: "INSERT", record: gone }, gone), true);
});

Deno.test("odd bodies don't throw", () => {
  assertEquals(isQuietMessageChange(null, null), false);
  assertEquals(isQuietMessageChange("x", record), false);
});
