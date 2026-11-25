import { expect, test } from "bun:test";
import {
  focusAfterStep,
  moreBeyond,
  pageTarget,
  position,
  stepForKey,
  stepForSwipe,
  thumbWidth,
  tileWidth,
} from "./gallery";

test("a tile's width follows its image's shape at 150 px, between 48 and 400", () => {
  // The batch the design shows: coast, phone, panorama, iPad, valley.
  expect([
    tileWidth(3000, 2000),
    tileWidth(1170, 2532),
    tileWidth(4000, 1000),
    tileWidth(1536, 2048),
    tileWidth(2048, 1536),
  ]).toEqual([225, 69, 400, 113, 200]);
  expect(tileWidth(100, 2000)).toBe(48);
  expect(tileWidth(undefined, undefined)).toBe(150);
  expect(tileWidth(0, 10)).toBe(150);
});

test("a strip shows paging at the ends with more beyond them", () => {
  expect(moreBeyond(0, 380, 1000)).toEqual({ back: false, forward: true });
  expect(moreBeyond(300, 380, 1000)).toEqual({ back: true, forward: true });
  expect(moreBeyond(620, 380, 1000)).toEqual({ back: true, forward: false });
  expect(moreBeyond(619.5, 380, 1000)).toEqual({ back: true, forward: false });
  expect(moreBeyond(0, 380, 380)).toEqual({ back: false, forward: false });
});

test("paging moves by the strip's width less a tile's worth, and stops at the ends", () => {
  expect(pageTarget(0, 688, 1400, 1)).toBe(640);
  expect(pageTarget(640, 688, 1400, 1)).toBe(712);
  expect(pageTarget(712, 688, 1400, -1)).toBe(72);
  expect(pageTarget(72, 688, 1400, -1)).toBe(0);
  // A narrow strip still moves by at least half its width.
  expect(pageTarget(0, 80, 1000, 1)).toBe(40);
});

test("the viewer's keys step through the batch and stop at its ends", () => {
  expect(stepForKey("ArrowRight", 2, 5)).toBe(3);
  expect(stepForKey("ArrowRight", 4, 5)).toBe(4);
  expect(stepForKey("ArrowLeft", 2, 5)).toBe(1);
  expect(stepForKey("ArrowLeft", 0, 5)).toBe(0);
  expect(stepForKey("Home", 3, 5)).toBe(0);
  expect(stepForKey("End", 1, 5)).toBe(4);
  expect(stepForKey("Enter", 1, 5)).toBeUndefined();
});

test("a sideways swipe steps the viewer; a short or mostly vertical one doesn't", () => {
  expect(stepForSwipe(-80, 10)).toBe(1);
  expect(stepForSwipe(80, -10)).toBe(-1);
  expect(stepForSwipe(-40, 0)).toBe(0);
  expect(stepForSwipe(-80, 120)).toBe(0);
});

test("the viewer's bar says where it is in a batch, and nothing for one image", () => {
  expect(position(2, 5)).toBe("3 of 5");
  expect(position(0, 1)).toBe("");
});

test("the viewer's thumbnails keep the tiles' shapes at 56 px", () => {
  expect([thumbWidth(3000, 2000), thumbWidth(1170, 2532), thumbWidth(4000, 1000)]).toEqual([84, 26, 149]);
  expect(thumbWidth(undefined, undefined)).toBe(56);
});

test("stepping onto an end moves focus from its disabled button to the other", () => {
  expect(focusAfterStep("forward", 4, 5)).toBe("back");
  expect(focusAfterStep("back", 0, 5)).toBe("forward");
  expect(focusAfterStep("forward", 3, 5)).toBeUndefined();
  expect(focusAfterStep("back", 4, 5)).toBeUndefined();
  expect(focusAfterStep(undefined, 4, 5)).toBeUndefined();
});
