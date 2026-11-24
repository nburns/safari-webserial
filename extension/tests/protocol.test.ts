import { expect, test } from "vitest";
import { PROTOCOL_VERSION } from "../src/protocol";

test("protocol version is stable", () => {
  expect(PROTOCOL_VERSION).toBe(1);
});
