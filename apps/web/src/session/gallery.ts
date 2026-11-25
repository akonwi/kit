// How a batch of images shows: the filmstrip's tile sizes and paging, and
// how the viewer steps through the batch. Kept free of the DOM so the rules
// are tested on their own.

/** A filmstrip tile's height, in pixels. */
export const TILE_HEIGHT = 150;
/** The narrowest and widest a tile gets; a wider image is cropped to its middle. */
export const MIN_TILE_WIDTH = 48;
export const MAX_TILE_WIDTH = 400;
/** A swipe this far sideways, in pixels, steps the viewer. */
export const SWIPE_DISTANCE = 50;

/**
 * A tile's width for an image of the given size: its shape at the tile's
 * height, kept between the narrowest and widest. Square until the size is
 * known.
 */
export function tileWidth(width: number | undefined, height: number | undefined): number {
  if (!width || !height || width <= 0 || height <= 0) return TILE_HEIGHT;
  const fitted = Math.round((width / height) * TILE_HEIGHT);
  return Math.min(MAX_TILE_WIDTH, Math.max(MIN_TILE_WIDTH, fitted));
}

/** Which ends of a scrolled strip have more beyond them. */
export function moreBeyond(
  scrollLeft: number,
  clientWidth: number,
  scrollWidth: number,
): { back: boolean; forward: boolean } {
  // Fractional scrolling leaves a pixel short of the end.
  return { back: scrollLeft > 1, forward: scrollLeft + clientWidth < scrollWidth - 1 };
}

/**
 * Where a page goes from: the strip's left edge after paging by its own
 * width, less a tile's gap so the last tile cut off shows whole.
 */
export function pageTarget(
  scrollLeft: number,
  clientWidth: number,
  scrollWidth: number,
  direction: -1 | 1,
): number {
  const step = Math.max(clientWidth - 48, clientWidth / 2);
  const target = scrollLeft + direction * step;
  return Math.max(0, Math.min(scrollWidth - clientWidth, target));
}

/** The image a viewer key steps to, or undefined for a key it doesn't take. */
export function stepForKey(key: string, index: number, count: number): number | undefined {
  switch (key) {
    case "ArrowLeft":
      return Math.max(0, index - 1);
    case "ArrowRight":
      return Math.min(count - 1, index + 1);
    case "Home":
      return 0;
    case "End":
      return count - 1;
    default:
      return undefined;
  }
}

/** How a finished touch steps the viewer: back, forward, or not at all. */
export function stepForSwipe(dx: number, dy: number): -1 | 0 | 1 {
  if (Math.abs(dx) < SWIPE_DISTANCE || Math.abs(dx) <= Math.abs(dy)) return 0;
  return dx < 0 ? 1 : -1;
}

/** Where the viewer is in its batch, for its bar; nothing for a lone image. */
export function position(index: number, count: number): string {
  return count > 1 ? `${index + 1} of ${count}` : "";
}

/** A thumbnail's height in the viewer's strip, in pixels. */
export const THUMB_HEIGHT = 56;

/** A viewer thumbnail's width: its tile's, scaled to the thumbnail's height. */
export function thumbWidth(width: number | undefined, height: number | undefined): number {
  return Math.round((tileWidth(width, height) * THUMB_HEIGHT) / TILE_HEIGHT);
}

/**
 * Which step button takes focus after a step, when the focused one now sits
 * at an end and is disabled; undefined to leave focus where it is.
 */
export function focusAfterStep(
  focused: "back" | "forward" | undefined,
  next: number,
  count: number,
): "back" | "forward" | undefined {
  if (focused === "forward" && next === count - 1) return "back";
  if (focused === "back" && next === 0) return "forward";
  return undefined;
}
