import { expect, test } from "bun:test";
import type { Api } from "../api/client";
import { AttachmentLibrary } from "./library";

function settle(): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, 0));
}

test("a failed image loads again on retry, and only a failed one does", async () => {
  let reads = 0;
  let fail = true;
  const api = {
    readAttachment: async () => {
      reads += 1;
      if (fail) throw new Error("offline");
      return new Blob(["png"]);
    },
  } as unknown as Api;
  const library = new AttachmentLibrary(
    api,
    "session",
    () => "blob:image",
    () => {},
  );
  expect(library.image("a")).toBeUndefined();
  await settle();
  expect(library.image("a")).toBeNull();

  fail = false;
  library.retryImage("a");
  expect(library.image("a")).toBeUndefined();
  await settle();
  expect(library.image("a")).toBe("blob:image");
  expect(reads).toBe(2);

  library.retryImage("a");
  await settle();
  expect(reads).toBe(2);
  library.dispose();
});
